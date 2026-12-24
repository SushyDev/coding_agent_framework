defmodule CodingAgentFramework.Feeds do
  @moduledoc """
  The feed process of one fed kind (`docs/design.md`, "Feeds"): it holds the rows at its
  position and sends each subscription its scope's net change after each read. The one kind
  is `:agents`, the rows of `agents` and `delegates` (`Feeds.Agents`).

  **Wake-ups.** It reads when a writer's cue comes (`reads/0`: the topics `sessions` and
  `delegates`, which `Sessions` and `Delegates` send after each write's commit), and when a
  subscription starts. A cue is a hint, never the data, and a feed that starts reads the whole
  table first. Nothing polls.

  **Bounds it states.** Before each send it reads the subscriber's mailbox length. Over
  `bound:` (1,000 messages unless given) it sends one `behind :too_slow` and ends the
  subscription. A busy read sends `behind :store_busy` once, and the feed reads again after
  `busy_wait:`, `Store.busy_bound/0` unless given.

  **A new file.** A read whose clock has another `born` than the feed's ends the feed: a
  version of another file means nothing to a subscriber, which sees the `:DOWN` and
  subscribes again.

  **Other ends.** A read that fails for another reason than a busy store, such as a missing
  table, ends the feed too. It is the last part of the instance's tree, so its restart restarts
  no other part, but each end counts against the tree's restart budget.

      {:ok, feed} = Feeds.start_link(path: "caf.db", host: "laptop", registry: {names, :feed_agents})
      {:ok, %{ref: ref, version: v, rows: rows}} = Feeds.subscribe(names, :agents, :all, self())
      #=> later: {:caf_feed, ^ref, {:changes, %{prev: ^v, ...}}}
  """

  use GenServer

  alias CodingAgentFramework.Feeds.Agents
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Queued

  @kinds %{agents: :feed_agents}
  @timeout 5_000

  @type kind :: :agents
  @type subscribed :: %{
          ref: reference,
          feed: pid,
          epoch: String.t(),
          version: non_neg_integer,
          rows: [{Agents.key(), non_neg_integer, map}]
        }

  @doc """
  Starts the feed of agents. Options: `path:` (the store file) and `host:`, both required;
  `registry: {name, key}`, a `Registry` it registers itself in, `{name, :feed_agents}` for
  `subscribe/4`; `bound:`, the mailbox length past which a subscriber is too slow; and
  `busy_wait:`, the milliseconds a busy read waits to read again, `Store.busy_bound/0` unless
  given.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The key a feed of `kind` registers under in the instance's `Registry`."
  @spec key(kind) :: atom
  def key(kind), do: Map.fetch!(@kinds, kind)

  @doc """
  The feed's declaration for `Cues`: the cues of the writers of its rows wake it.

      iex> CodingAgentFramework.Feeds.reads().topics
      ["sessions", "delegates"]
  """
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(sessions delegates), cue: &wake/2}

  @doc "Wakes the feed to read. Answers `:ok` at once."
  @spec wake(pid, term) :: :ok
  def wake(feed, _cue) do
    send(feed, :wake)
    :ok
  end

  @doc """
  Subscribes `pid` to the rows of `kind` in `scope`, through the instance's `Registry`
  `registry`. The answer is the snapshot; then `pid` gets `{:caf_feed, ref, …}` messages, in
  order. A new subscription of `pid` to the same scope replaces its old one. Another
  process's subscription to that scope is refused `{:subscribed, ref}`. A `pid` of another
  node is refused `{:remote_pid, pid}`: the feed reads each subscriber's mailbox length, which
  only a local process has.
  """
  @spec subscribe(atom, term, term, pid) ::
          {:ok, subscribed}
          | {:refused,
             {:unknown_kind, term}
             | {:bad_scope, term}
             | {:subscribed, reference}
             | {:remote_pid, pid}}
          | {:unknown, :store_busy}
          | {:unknown, {:no_answer, term}}
  def subscribe(registry, kind, scope, pid) when is_pid(pid) do
    with {:ok, key} <- kind(kind),
         :ok <- scope(scope),
         true <- node(pid) == node() or {:refused, {:remote_pid, pid}},
         {:ok, feed} <- lookup(registry, key) do
      GenServer.call(feed, {:subscribe, scope, pid}, @timeout)
    end
  catch
    :exit, reason -> {:unknown, {:no_answer, reason}}
  end

  defp kind(kind) do
    case Map.fetch(@kinds, kind) do
      {:ok, key} -> {:ok, key}
      :error -> {:refused, {:unknown_kind, kind}}
    end
  end

  defp scope(:all), do: :ok
  defp scope({tag, name}) when tag in [:project, :agent] and is_binary(name), do: :ok
  defp scope(scope), do: {:refused, {:bad_scope, scope}}

  defp lookup(registry, key) do
    case Registry.lookup(registry, key) do
      [{feed, _}] -> {:ok, feed}
      [] -> {:unknown, {:no_answer, :no_feed}}
    end
  rescue
    ArgumentError -> {:unknown, {:no_answer, :no_registry}}
  end

  @impl true
  def init(opts) do
    with {name, key} <- Keyword.get(opts, :registry),
         do: {:ok, _} = Registry.register(name, key, nil)

    state = %{
      path: Keyword.fetch!(opts, :path),
      host: Keyword.fetch!(opts, :host),
      bound: Keyword.get(opts, :bound, 1_000),
      busy_wait: Keyword.get(opts, :busy_wait, Store.busy_bound()),
      start: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
      born: nil,
      position: -1,
      entries: %{},
      subs: %{},
      busy: false,
      timer: nil
    }

    {:ok, state, {:continue, :read}}
  end

  @impl true
  def handle_continue(:read, s), do: read(s)

  @impl true
  def handle_call({:subscribe, scope, pid}, _from, s) do
    # Every answer keeps the state after the read: its batches went out, and a busy read's
    # `behind` and timer are set.
    case read(s) do
      {:stop, reason, s} -> {:stop, reason, {:unknown, {:no_answer, reason}}, s}
      {:noreply, s} -> subscribed(s, scope, pid)
    end
  end

  defp subscribed(s, _scope, _pid) when s.busy or s.born == nil,
    do: {:reply, {:unknown, :store_busy}, s}

  defp subscribed(s, scope, pid) do
    case free(s, scope, pid) do
      :ok ->
        {s, ref} = add(drop(s, pid, scope), scope, pid)
        {:reply, {:ok, snapshot(s, ref)}, s}

      refused ->
        {:reply, refused, s}
    end
  end

  @impl true
  # Wake-ups that came while the feed read are one read (`Queued.take/1`, F-860). A read a busy
  # store refused reads again at `:busy_over`, with no wake.
  def handle_info(:wake, s) do
    Queued.take(:wake)
    read(s)
  end

  def handle_info(:busy_over, s), do: read(%{s | timer: nil})

  def handle_info({:DOWN, mon, :process, _pid, _}, s),
    do: {:noreply, %{s | subs: Map.reject(s.subs, fn {_, sub} -> sub.mon == mon end)}}

  defp free(s, scope, pid) do
    case Enum.find(s.subs, fn {_, sub} -> sub.scope == scope and sub.pid != pid end) do
      {ref, _} -> {:refused, {:subscribed, ref}}
      nil -> :ok
    end
  end

  defp drop(s, pid, scope) do
    {gone, kept} =
      Map.split_with(s.subs, fn {_, sub} -> sub.pid == pid and sub.scope == scope end)

    for {_, sub} <- gone, do: Process.demonitor(sub.mon, [:flush])
    %{s | subs: kept}
  end

  defp add(s, scope, pid) do
    ref = make_ref()
    in_scope = for {key, e} <- s.entries, Agents.in_scope?(e, scope), into: MapSet.new(), do: key

    sub = %{
      pid: pid,
      scope: scope,
      mon: Process.monitor(pid),
      known: in_scope,
      version: s.position
    }

    {put_in(s.subs[ref], sub), ref}
  end

  defp snapshot(s, ref) do
    sub = s.subs[ref]
    rows = for key <- sub.known, e = s.entries[key], do: {key, e.version, e.row}
    %{ref: ref, feed: self(), epoch: epoch(s), version: s.position, rows: Enum.sort(rows)}
  end

  defp epoch(s), do: "#{s.born}:#{s.start}"

  defp read(s) do
    case Agents.read(s.path, s.host, s.position) do
      {:ok, %{born: born}} when s.born != nil and born != s.born ->
        {:stop, {:shutdown, :new_file}, s}

      {:ok, read} ->
        {:noreply, changed(%{s | born: read.born}, read)}

      {:refused, {:sqlite, :busy}} ->
        {:noreply, busy(s)}

      {:refused, reason} ->
        {:stop, reason, s}
    end
  end

  defp busy(s) do
    for {ref, sub} <- s.subs, not s.busy, do: send(sub.pid, behind(s, ref, :store_busy))
    timer = s.timer || Process.send_after(self(), :busy_over, s.busy_wait)
    %{s | busy: true, timer: timer}
  end

  defp behind(s, ref, reason), do: {:caf_feed, ref, {:behind, %{epoch: epoch(s), reason: reason}}}

  # Each subscription gets its scope's net change; one with none gets nothing, unless a busy
  # read told it `behind`, which an empty batch ends.
  defp changed(s, read) do
    entries = Map.merge(s.entries, Map.new(read.entries, &{&1.key, &1}))
    s = %{s | entries: entries, position: read.version}

    subs =
      Enum.reduce(s.subs, %{}, fn {ref, sub}, subs ->
        {ups, dels, known} = Agents.net(read.entries, sub.scope, sub.known)

        cond do
          ups == [] and dels == [] and not s.busy -> Map.put(subs, ref, sub)
          too_slow?(sub.pid, s.bound) -> gone(s, ref, sub, subs)
          true -> sent(s, ref, sub, subs, {ups, dels, known})
        end
      end)

    %{s | subs: subs, busy: false}
  end

  defp too_slow?(pid, bound) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} -> n > bound
      nil -> false
    end
  end

  defp gone(s, ref, sub, subs) do
    send(sub.pid, behind(s, ref, :too_slow))
    Process.demonitor(sub.mon, [:flush])
    subs
  end

  defp sent(s, ref, sub, subs, {ups, dels, known}) do
    batch = %{
      epoch: epoch(s),
      prev: sub.version,
      version: s.position,
      upserts: ups,
      deletes: dels
    }

    send(sub.pid, {:caf_feed, ref, {:changes, batch}})
    Map.put(subs, ref, %{sub | known: known, version: s.position})
  end
end
