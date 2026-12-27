defmodule CodingAgentFramework.StuckLinks do
  @moduledoc """
  The detector of what a person must do for the link to a host: `stuck_link` and `host_down`.

  **`host_down`** (F-958, `model/tla/HostDown.tla`): the host's processes ended for good, and stay down
  until a person starts them. `CodingAgentFramework.Prompts` shows its open row as a `restarts` prompt.
  The state is one for each end, `host_down:<host>:<at>`, and `since` is that `at`. The evidence has the
  name of what ended last and nothing that it held. It passes once the host runs, whoever started it, is
  at another end, or has no node any more. A host that is starting settles nothing, so its row stays and
  the check comes again.

  A host that is off or can't be reached is not down in this sense: its processes run, and dial again.

  **`stuck_link`** (F-925): the link to a host is stuck at a fact that this instance
  can't take, so it takes nothing more from that host. A symptom only: it is recorded in the `Watch`
  and shown, and nothing acts on it. A person reads the fact and passes over it
  (`CodingAgentFramework.pass_fact/4`), or a newer build of the instance takes it. A node's lost
  store that can't be taken is no fact: nobody can pass over it, and only a newer build helps.

  Its state is one for each such fact, `stuck_link:<host>:<node>:<n>`, by the id of the node's
  store and the fact's number there. Its target is `host:<host>`, as the acts on a link have it.

  A link that is stuck is not stuck at every moment: each new connection tries the
  fact again. So a state does not pass because the link reads as down, or up, or can't be read. It
  passes once the link took the fact, went past it, or belongs to another store, once a person removed
  the host, or once the config names no node on that host. What it compares is in the symptom's evidence, so a restart forgets
  nothing.

  The embedding app's tree starts one per instance, after the links. It checks at its start and at each
  cue of `links` (`reads/0`). A check that could not read a link, or could not write, comes again after
  `again_after:` ms. So does one that left a symptom whose link is not stuck now: no cue says that a
  link took a fact.

      iex> alias CodingAgentFramework.StuckLinks
      iex> stuck = %{state: {:stuck, 7, :bad_row}, node: "n1", taken: 6}
      iex> StuckLinks.over?(%{node: "n1", n: 7}, stuck)
      false
      iex> StuckLinks.over?(%{node: "n1", n: 7}, %{stuck | state: :down})
      false
      iex> StuckLinks.over?(%{node: "n1", n: 7}, %{stuck | state: :down, taken: 7})
      true
  """

  use GenServer

  alias CodingAgentFramework.Store.Queued
  alias CodingAgentFramework.Watch

  @kind "stuck_link"
  @down "host_down"
  @source "stuck_links"
  @timeout 30_000
  # The most characters of a crash's name that a person reads.
  @name 100

  @doc """
  Starts the detector. Options: `read:`, a function that answers `{:ok, rows}`, one for each host with a
  node, `%{host, state, link}`, with `state` as `CodingAgentFramework.Link.Hosts.read/1` has it, and `link`
  what `CodingAgentFramework.Link.status/1` answers, or nil while its processes are down; `watch:`; and optionally `clock:` (wall-clock ms) and `again_after:` (ms,
  5 000 by default).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Reads every link now. Answers `{:ok, %{down: states, stuck: states, waiting: states}}`, with in
  `waiting` the symptoms that stay while their link is not stuck, or while their host is starting; `{:unknown, {:unread, hosts}}` when it read only
  the others; or what `read:` or the `Watch` answered.
  """
  @spec check(GenServer.server()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def check(detector) do
    GenServer.call(detector, :check, @timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_detector}
    :exit, {:timeout, _} -> {:unknown, {:timeout, @timeout}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc "Asks for a check without waiting for it. Answers `:ok` at once."
  @spec cue(pid, map) :: :ok
  def cue(detector, _cue \\ %{}) do
    send(detector, :check)
    :ok
  end

  @doc "What it reads, for `Cues`: the hosts' links."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(links), cue: &cue/2}

  @doc """
  Whether the link with this `status` is past the fact `at`, `%{node, n}`. `n` is `"lost"` for a store
  whose loss the instance could not take, and that one is over once the link has the new store's id.
  The link of a host that was removed takes no fact any more, so there each is over. Pure.
  """
  @spec over?(%{node: String.t(), n: pos_integer | String.t()}, map) :: boolean
  def over?(_at, %{state: :removed}), do: true
  def over?(%{node: node}, %{node: other}) when node != other, do: true
  def over?(%{n: n}, %{taken: taken}), do: is_integer(n) and taken >= n

  @impl true
  def init(opts) do
    send(self(), :check)

    {:ok,
     %{
       read: Keyword.fetch!(opts, :read),
       watch: Keyword.fetch!(opts, :watch),
       clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
       again: nil,
       again_after: Keyword.get(opts, :again_after, 5_000)
     }}
  end

  @impl true
  def handle_call(:check, _from, s), do: {:reply, check_now(s), s}

  @impl true
  def handle_info(:check, s) do
    # One check answers every cue queued before it, since it reads afresh.
    Queued.take(:check)
    {:noreply, %{s | again: Queued.again(settled(check_now(s)), s.again, :check, s.again_after)}}
  end

  defp settled({:ok, %{waiting: [_ | _] = states}}), do: {:unknown, {:waiting, states}}
  defp settled(answer), do: answer

  defp check_now(s) do
    with {:ok, rows} <- s.read.(),
         {:ok, down, starting} <- check_down(s, rows),
         read = for(%{host: host, link: {:ok, status}} <- rows, into: %{}, do: {host, status}),
         stuck =
           for({host, %{state: {:stuck, n, why}} = l} <- read, do: symptom(s, host, l, n, why)),
         :ok <- record(s, stuck),
         {:ok, open} <- Watch.read(s.watch, kind: @kind, source: @source, status: "open"),
         hosts = MapSet.new(rows, & &1.host),
         stay = for(row <- open, stays?(JSON.decode!(row.evidence), hosts, read), do: row),
         present = %{targets: Enum.map(stay, & &1.target), states: Enum.map(stay, & &1.state)},
         {:ok, _} <- Watch.pass(s.watch, {@source, @kind}, present) do
      case for(%{host: host, link: {no, _}} when no != :ok <- rows, do: host) do
        [] ->
          states = Enum.map(stuck, & &1.state)
          {:ok, %{down: down, stuck: states, waiting: starting ++ (present.states -- states)}}

        unread ->
          {:unknown, {:unread, unread}}
      end
    end
  end

  # HostDown.tla's Records and Passes. First of all, so nothing that fails for a stuck link holds up a
  # person's prompt.
  defp check_down(s, rows) do
    ended = for %{host: host, state: {:ended, last, at}} <- rows, do: down(host, last, at)
    states = Enum.map(ended, & &1.state)
    starting = for %{host: host, state: :starting} <- rows, do: "host:#{host}"

    with :ok <- record(s, ended),
         {:ok, open} <- Watch.read(s.watch, kind: @down, source: @source, status: "open"),
         waiting = for(row <- open, row.target in starting, do: row.state),
         present = %{targets: [], states: states ++ waiting},
         {:ok, _} <- Watch.pass(s.watch, {@source, @down}, present),
         do: {:ok, states, waiting}
  end

  defp down(host, last, at) do
    last =
      case last do
        {part, name} -> "#{part}, #{String.slice(inspect(name), 0, @name)}"
        :not_known -> "not known"
      end

    %{
      kind: @down,
      target: "host:#{host}",
      state: "#{@down}:#{host}:#{at}",
      source: @source,
      since: at,
      evidence: %{host: host, last: last}
    }
  end

  defp stays?(%{"host" => host, "node" => node, "n" => n}, hosts, read) do
    case read do
      %{^host => status} -> not over?(%{node: node, n: n}, status)
      _ -> host in hosts
    end
  end

  defp symptom(s, host, %{node: node}, n, why) do
    n = if n == :lost, do: "lost", else: n

    %{
      kind: @kind,
      target: "host:#{host}",
      state: "#{@kind}:#{host}:#{node}:#{n}",
      source: @source,
      since: s.clock.(),
      evidence: %{host: host, node: node, n: n, reason: inspect(why)}
    }
  end

  defp record(s, symptoms) do
    Enum.reduce_while(symptoms, :ok, fn symptom, :ok ->
      case Watch.record(s.watch, symptom) do
        {:ok, _} -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end
end
