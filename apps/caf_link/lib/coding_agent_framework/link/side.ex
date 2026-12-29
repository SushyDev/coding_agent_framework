defmodule CodingAgentFramework.Link.Side do
  @moduledoc """
  The process of one side of a link: `CodingAgentFramework.Link` in the instance and
  `CodingAgentFramework.Link.Node` on the other host, which own the tables. It sends the side's
  own numbered rows until the other side says it stored them, and takes the other side's rows by
  the next number only (`model/tla/Link.tla`, rules 1, 2 and 4).

  **The carrier** is a process that brings lines to the other side in order, or dies. It gets
  `{:link_out, side, line}` and sends `{:link_in, carrier, line}`. Its exit is a cut, and so is a
  line that does not parse. It is told `{:link_close, side, reason}` when the side lets it go.
  The side never dials: a cut lasts until the next `connect`. A carrier watches its side, whose
  restart is a cut too.

  **States**: `:down`; `:greeting`, a carrier with no hello yet; `:up`; and four in which both
  sides keep their rows and repair nothing by themselves:

  - `{:old, version, commit}`: the other side speaks another version.
  - `{:ahead, numbers}`: it holds more than this store can explain, as after this store was put
    back from a copy. `numbers` are both sides'. The node reads only `:ahead`.
  - `{:behind, numbers}`: it holds less than it said it stored.
  - `{:stuck, n, reason}`: the other side's row `n` could not be taken. What the callback wrote is
    undone, the cursor stays, and no later row is taken. This side's own rows still go out, so an
    end reaches its host. The next `connect` tries row `n` again. `n` is `:lost` when it was the
    `lost:` callback, and then nothing goes out either. A person can pass over row `n`
    (`CodingAgentFramework.Link.pass/3`). That lets the carrier go: the rows behind `n` were
    dropped, and the other side sends them again only after a hello.

  **Events**, by `notify:`, each after its commit: `{:state, state}`, `{:took, n}` (the other
  side's row `n` is stored or applied here), `{:cue, cue}` (one that a callback answered),
  `{:said, n}` (the other side has ours up to `n`) and `{:cut, reason}`. And `:removed`, once a person
  removed the host, and at each start after that. Its state reads `:removed` from then on, until
  `:returned`: a person took the host back.

  A store that stays busy cuts the link with `:store_busy`, and nothing is lost: the rows are
  sent again after the next hello. `write` answers it as a refusal.

  **A store that is busy at the start.** The instance's side starts all the same, *closed*: it has
  no store, and each request tries to open it first. While that fails, the answer is `{:refused,
  {:sqlite, :busy}}`. To the node this is a dial that failed. An attempt that failed answers each
  request that was sent before it ended, so none waits for a second one. An open is all or nothing,
  and any other refusal of it ends the process. The node's side does not start on a busy store.

  **A node that hangs** (`model/tla/Carrier.tla`, rule 5). A carrier may live on while the node behind
  it does nothing. So once no line came for `ask:` ms the instance's side sends `:ask`, and the
  node answers `:here` in every state, before it reads its store. With no line at all for `answer:`
  ms after the question, the link is cut with `:no_answer`. It asks after a hello of its own version
  only. The node's side asks nothing: a dead carrier there goes when the next one comes.

  **Questions** (`CodingAgentFramework.Link.Reads`) are lines that no side stores. This process only
  passes them on, so it never waits for a read. The part that holds them names the kinds it answers,
  and each hello has them. It is told `{:link_now, side, {:up, hello, kinds} | :down}`, `kinds` the
  other side's, and `{:link_line, hello, message}`. It sends `{:read_out, hello, line}`, which is
  dropped once `hello` is over.

  **A connection has a name** (`model/tla/HostIdle.tla`, rule 4). The instance makes a random one for each hello
  that it takes in, and its own hello carries it. So an order can say for which connection it is. Each hello also
  has what its side knows besides the version, its option `knows:`. `connection` answers both.

  **Bounds**: a line is at most `Wire.longest/0`, at most 32 rows are out before the other side
  said it has them, and each row is taken in a transaction of its own. So a long backlog holds the
  store's write lock for one row at a time.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Link.Wire
  alias CodingAgentFramework.Store

  # Rows sent and not yet said to be stored. It bounds what a slow carrier holds in memory.
  @window 32
  @call 5_000

  @type state ::
          (:down | :greeting | :up | :ahead | :behind | :stuck)
          | {:old, integer, String.t()}
          | {:ahead | :behind, map}
          | {:stuck, pos_integer | :lost, term}
  @type cursors :: %{written: integer, said: integer, taken: integer}

  # A side that is stuck at a row of the other side still sends its own.
  defguardp carries(state)
            when state == :up or
                   (is_tuple(state) and elem(state, 0) == :stuck and is_integer(elem(state, 1)))

  @doc "Opens the side's tables, and leaves no connection open when it refuses."
  @callback open(keyword) :: {:ok, map} | {:refused, term}
  @doc "Whether this side speaks first, once a carrier is there."
  @callback first?() :: boolean
  @doc "What this side's hello says, `state` its reading of the other side's."
  @callback hello(side :: map, state) :: map
  @doc "Reads the other side's hello, of the same version."
  @callback greeted(side :: map, hello :: map) :: {state, map, cues :: list} | {:refused, term}
  @doc "Stores new rows of this side, those `fun` answers, with what `fun` writes itself."
  @callback store(side :: map, (Store.db() -> [map])) ::
              {:ok, {[pos_integer], map}} | {:refused, term}
  @doc "Stores the other side's next row, with all it changes, in one transaction."
  @callback take(side :: map, pos_integer, map) :: {:ok, {map, cues :: list}} | {:refused, term}
  @doc "The other side has this side's rows up to a number."
  @callback said(side :: map, pos_integer) :: map
  @doc "This side's rows past a number, oldest first."
  @callback rows(side :: map, non_neg_integer, pos_integer) :: [{pos_integer, map}]
  @doc "When the oldest of its rows past a number was written, in ms, or nil."
  @callback since(side :: map, non_neg_integer) :: integer | nil
  @doc "How far each numbering is."
  @callback cursors(side :: map) :: cursors
  @doc "Moves past the row it holds, `%{n, row, reason, at}`, for `who`. Only the instance's side does."
  @callback pass_over(side :: map, held :: map, who :: String.t()) ::
              {:ok, {map, cues :: list}} | {:refused, term}
  @doc "If fact `n` of the store `node` was passed over before."
  @callback passed_over?(side :: map, node :: String.t(), n :: pos_integer) :: boolean
  @doc """
  Closes the side for good, with what `fun` writes itself: its map says `removed: true` from then on. Only
  the instance's side does.
  """
  @callback close_for_good(side :: map, (Store.db(), [map] -> term)) ::
              {:ok, {answer :: term, map, cues :: list}} | {:refused, term}
  @doc "Opens a side that was closed for good, with what `fun` writes and the orders it answers."
  @callback open_again(side :: map, instead :: map, (Store.db(), pos_integer -> term)) ::
              {:ok, {answer :: term, map, cues :: list}} | {:refused, term}
  @optional_callbacks pass_over: 3, passed_over?: 3, close_for_good: 2, open_again: 3

  @doc false
  def start_link(role, opts), do: GenServer.start_link(__MODULE__, {role, opts})

  @doc false
  def call(side, request) do
    GenServer.call(side, {System.monotonic_time(), request}, @call)
  catch
    :exit, {:noproc, _} -> {:refused, :no_link}
    :exit, {:timeout, _} -> {:unknown, {:timeout, @call}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc false
  # A callback and the rows it answers are saved together or not at all. The reason names where it
  # raised, and never what: an error's text may hold a message's.
  def atomic(db, fun) do
    {:ok, Store.transaction(db, fun)}
  rescue
    busy in Store.Busy ->
      reraise busy, __STACKTRACE__

    error ->
      [{m, f, a, _} | _] = __STACKTRACE__
      at = Exception.format_mfa(m, f, arity(a))
      Logger.error("link: #{inspect(error.__struct__)} at #{at}; its transaction is undone")
      {:refused, {:raised, error.__struct__, at}}
  catch
    :throw, {:refused, reason} -> {:refused, reason}
    kind, _ -> {:refused, {:raised, kind}}
  end

  defp arity(args) when is_list(args), do: length(args)
  defp arity(n), do: n

  @doc false
  def fits!(n, row), do: with({:refused, _} = no <- Wire.fits(n, row), do: throw(no))

  @impl true
  def init({role, opts}) do
    notify = Keyword.get(opts, :notify, fn _ -> :ok end)
    # Only `Link` gives the two bounds.
    quiet = %{ask: opts[:ask], answer: opts[:answer], timer: nil}
    s = %{role: role, opts: opts, side: nil, failed: nil, notify: notify, reads: nil, kinds: []}
    s = Map.merge(s, %{name: nil, known: []})

    case open(down(Map.merge(quiet, s))) do
      {:refused, reason} -> {:stop, reason}
      {_, s} -> {:ok, s}
    end
  end

  # Only `Link` gives `open:`, the ms its open may wait, and so may be closed.
  defp open(s) do
    case s.role.open(s.opts) do
      {:ok, side} ->
        if side[:removed], do: s.notify.(:removed)
        {:ok, %{s | side: side}}

      {:refused, {:sqlite, {:busy, _, _}}} = busy ->
        if s.opts[:open], do: {:closed, %{s | failed: System.monotonic_time()}}, else: busy

      refused ->
        refused
    end
  end

  # `held` is the row it is stuck at, as long as the carrier that brought it is there.
  defp down(s) do
    s = Map.merge(s, %{state: :down, carrier: nil, mon: nil, sent: 0, commit: nil})
    s = Map.put(s, :runs_with, nil)
    Map.merge(s, %{hello: nil, held: nil, theirs: [], name: nil, known: []})
  end

  @impl true
  def handle_call({sent, request}, _from, s),
    do: Wire.hushed(fn -> opened(s, sent, &answer(request, &1)) end)

  # A step of its own: a busy read here must not lose the cursors that a step before it saved.
  @impl true
  def handle_continue(:send, s), do: Wire.hushed(fn -> {:noreply, or_cut(s, &pump/1)} end)

  @impl true
  def handle_info(message, s), do: Wire.hushed(fn -> info(message, s) end)

  defp opened(%{side: nil, failed: failed} = s, sent, _answer) when sent < failed,
    do: {:reply, {:refused, {:sqlite, :busy}}, s}

  defp opened(%{side: nil} = s, _sent, answer) do
    case open(s) do
      {:ok, s} -> answer.(s)
      {:closed, s} -> {:reply, {:refused, {:sqlite, :busy}}, s}
      {:refused, reason} = refused -> {:stop, reason, refused, s}
    end
  end

  defp opened(s, _sent, answer), do: answer.(s)

  # Its orders may not go out, and its facts would be of a host that is not taken back.
  defp answer({request, _}, %{side: %{removed: true}} = s)
       when request in [:connect, :write, :remove],
       do: {:reply, {:refused, :removed}, s}

  # No carrier is there, so nothing is to be sent yet.
  defp answer({:take_back, instead, fun}, %{side: %{removed: true}} = s) do
    case s.role.open_again(s.side, instead, fun) do
      {:ok, {answer, side, cues}} ->
        cue(s, cues)
        s.notify.(:returned)
        {:reply, {:ok, answer}, %{s | side: side}}

      refused ->
        {:reply, refused, s}
    end
  rescue
    Store.Busy -> {:reply, {:refused, {:sqlite, :busy}}, s}
  end

  defp answer({:take_back, _, _}, s), do: {:reply, {:refused, :not_removed}, s}

  defp answer({:remove, fun}, s) do
    case s.role.close_for_good(s.side, fun) do
      {:ok, {answer, side, cues}} ->
        cue(s, cues)
        s = %{s | side: side}
        # Before the cut, so no time without a word is counted for it.
        s.notify.(:removed)
        {:reply, {:ok, answer}, if(s.carrier, do: cut(s, :removed), else: s)}

      refused ->
        {:reply, refused, s}
    end
  rescue
    Store.Busy -> {:reply, {:refused, {:sqlite, :busy}}, s}
  end

  defp answer({:connect, carrier}, s) do
    s = if s.carrier, do: cut(s, :replaced), else: s
    s = %{s | carrier: carrier, mon: Process.monitor(carrier), state: :greeting}
    if s.role.first?(), do: say(s, hello(s, :greeting))
    {:reply, :ok, s}
  end

  defp answer({:write, fun}, s) do
    fun = if is_function(fun, 2), do: &fun.(&1, connection(s)), else: fun

    case s.role.store(s.side, fun) do
      {:ok, {numbers, side}} -> {:reply, {:ok, numbers}, %{s | side: side}, {:continue, :send}}
      no -> {:reply, no, s}
    end
  rescue
    Store.Busy -> {:reply, {:refused, {:sqlite, :busy}}, s}
  end

  defp answer(:status, s) do
    cursors = s.role.cursors(s.side)
    rows = cursors.written - cursors.said
    waiting = %{rows: rows, since: if(rows > 0, do: s.role.since(s.side, cursors.said))}

    status =
      s
      |> Map.take([:state, :commit, :runs_with, :hello])
      |> Map.merge(%{node: s.side.node, waiting: waiting})

    status = if s.side[:removed], do: %{status | state: :removed}, else: status

    {:reply, {:ok, Map.merge(cursors, status)}, s}
  rescue
    Store.Busy -> {:reply, {:refused, {:sqlite, :busy}}, s}
  end

  defp answer(:connection, s), do: {:reply, {:ok, connection(s)}, s}

  defp answer(:held, s) do
    held = if s.held, do: Map.put(s.held, :node, s.side.node)
    {:reply, {:ok, held}, s}
  end

  # Link.tla's Pass. A number says which row only together with the store that numbered it.
  defp answer({:pass, node, n, who}, %{held: %{n: n}, side: %{node: node}} = s) do
    case s.role.pass_over(s.side, s.held, who) do
      {:ok, {side, cues}} ->
        cue(s, cues)
        {:reply, {:ok, n}, cut(%{s | side: side}, {:passed, n})}

      refused ->
        {:reply, refused, s}
    end
  rescue
    Store.Busy -> {:reply, {:refused, {:sqlite, :busy}}, s}
  end

  # Asked again, after an answer that was lost, say: it is one act.
  defp answer({:pass, node, n, _who}, s) do
    answer =
      cond do
        s.role.passed_over?(s.side, node, n) -> {:ok, n}
        s.held -> {:refused, {:stuck_at, %{node: s.side.node, n: s.held.n}}}
        true -> {:refused, :not_stuck}
      end

    {:reply, answer, s}
  end

  defp answer({:read, fun}, s) do
    {:reply, {:ok, fun.(s.side)}, s}
  rescue
    Store.Busy -> {:reply, {:refused, {:sqlite, :busy}}, s}
  end

  # It needs no store, so a closed side takes it too.
  defp info({:reads, reads, kinds}, s) do
    s = %{s | reads: reads, kinds: kinds}
    tell(s, {:link_now, self(), now(s)})
    {:noreply, s}
  end

  defp info({:link_in, carrier, line}, %{carrier: carrier} = s) when carrier != nil do
    case Wire.decode(line) do
      {:ok, message} -> {:noreply, s |> or_cut(&read(&1, message)) |> word(), {:continue, :send}}
      {:refused, reason} -> {:noreply, cut(s, reason)}
    end
  end

  defp info({:read_out, hello, line}, %{hello: hello, state: state} = s) when carries(state) do
    send(s.carrier, {:link_out, self(), line})
    {:noreply, s}
  end

  # Carrier.tla's AskNode and GiveUp. Any other timer is of a time before the last line, or before
  # the last cut, and says nothing.
  defp info({:timeout, timer, :ask}, %{timer: timer} = s),
    do: {:noreply, s |> say(:ask) |> wait(:answer)}

  defp info({:timeout, timer, :answer}, %{timer: timer} = s),
    do: {:noreply, cut(s, :no_answer)}

  defp info({:DOWN, mon, :process, _, reason}, %{mon: mon} = s),
    do: {:noreply, cut(s, {:carrier, reason})}

  # A line of a carrier that was let go, or an old timer.
  defp info(_, s), do: {:noreply, s}

  @impl true
  def format_status(status), do: Wire.hide(status)

  # Any line is a word of the node, and its silence counts from here.
  defp word(%{ask: nil} = s), do: s
  defp word(%{state: {:old, _, _}} = s), do: still(s)
  defp word(%{state: state} = s) when state in [:down, :greeting], do: still(s)
  defp word(s), do: wait(s, :ask)

  defp wait(s, step) do
    s = still(s)
    %{s | timer: :erlang.start_timer(Map.fetch!(s, step), self(), step)}
  end

  defp still(s) do
    if s.timer, do: :erlang.cancel_timer(s.timer)
    %{s | timer: nil}
  end

  # First, and in every state: it says that this process lives, whatever its store does.
  defp read(s, :ask), do: say(s, :here)

  defp read(s, {:hello, %{"v" => v, "commit" => commit} = hello}) do
    greeted =
      if v == Wire.version(),
        do: s.role.greeted(s.side, hello),
        else: {{:old, v, commit}, s.side, []}

    case greeted do
      {:refused, reason} ->
        cut(s, reason)

      {state, side, cues} ->
        s = %{s | state: state, side: side, commit: commit, hello: make_ref()}
        s = %{s | sent: s.role.cursors(side).said}
        # A side of a release before the questions names none.
        s = %{s | theirs: if(is_list(hello["reads"]), do: hello["reads"], else: [])}
        # One of a release before the names has neither.
        s = %{s | known: if(is_list(hello["knows"]), do: hello["knows"], else: [])}
        s = %{s | name: name(s, hello), runs_with: runs_with(hello)}
        unless s.role.first?(), do: say(s, hello(s, state))
        tell(s, {:link_now, self(), now(s)})
        s.notify.({:state, state})
        cue(s, cues)
        s
    end
  end

  defp read(%{state: :up} = s, {:row, n, row}) do
    case s.role.cursors(s.side).taken do
      # Link.tla's TakeOrder and ApplyFact: the next number only, and one held is said again.
      taken when n == taken + 1 -> took(s, n, row, s.role.take(s.side, n, row))
      taken when n <= taken -> say(s, {:got, taken})
      _ -> s
    end
  end

  defp read(%{state: state} = s, {:got, n}) when carries(state) do
    if n > s.role.cursors(s.side).said and n <= s.sent do
      s = %{s | side: s.role.said(s.side, n)}
      s.notify.({:said, n})
      s
    else
      s
    end
  end

  defp read(%{state: state} = s, message)
       when carries(state) and is_tuple(message) and elem(message, 0) in [:q, :a] do
    tell(s, {:link_line, s.hello, message})
    s
  end

  # Without two hellos that agree the link carries nothing, and a stuck side takes no row.
  defp read(s, _), do: s

  defp took(s, n, row, {:refused, reason}) do
    held = %{n: n, row: row, reason: reason, at: System.os_time(:millisecond)}
    s = %{s | state: {:stuck, n, reason}, held: held}
    s.notify.({:state, s.state})
    s
  end

  # The word goes out after the commit (rule 2): `take` has written before it answers.
  defp took(s, n, _row, {:ok, {side, cues}}) do
    s = say(%{s | side: side}, {:got, n})
    s.notify.({:took, n})
    cue(s, cues)
    s
  end

  defp cue(s, cues), do: Enum.each(cues, &s.notify.({:cue, &1}))

  defp hello(s, state) do
    said = %{reads: s.kinds, knows: s.opts[:knows] || []}
    said = if s.role.first?(), do: said, else: Map.put(said, :name, s.name)
    {:hello, Map.merge(s.role.hello(s.side, state), said)}
  end

  defp connection(%{state: state} = s) when carries(state), do: %{name: s.name, knows: s.known}
  defp connection(_), do: nil

  # Only a node tells one, and only when its app gave it one.
  defp runs_with(%{"runs_with" => value}) when is_binary(value) and value != "", do: value
  defp runs_with(_hello), do: nil

  defp name(%{role: role}, hello) do
    cond do
      not role.first?() -> Base.encode16(:crypto.strong_rand_bytes(8))
      is_binary(hello["name"]) -> hello["name"]
      true -> nil
    end
  end

  defp now(%{state: state} = s) when carries(state), do: {:up, s.hello, s.theirs}
  defp now(_), do: :down

  defp tell(s, message), do: if(s.reads, do: send(s.reads, message))

  defp pump(%{state: state} = s) when carries(state) do
    room = @window - (s.sent - s.role.cursors(s.side).said)
    rows = if room > 0, do: s.role.rows(s.side, s.sent, room), else: []
    Enum.reduce(rows, s, fn {n, row}, s -> %{say(s, {:row, n, row}) | sent: n} end)
  end

  defp pump(s), do: s

  defp say(s, message) do
    send(s.carrier, {:link_out, self(), Wire.encode(message)})
    s
  end

  defp or_cut(s, fun) do
    fun.(s)
  rescue
    Store.Busy -> cut(s, :store_busy)
  end

  defp cut(s, reason) do
    Process.demonitor(s.mon, [:flush])
    send(s.carrier, {:link_close, self(), reason})
    s.notify.({:cut, reason})
    tell(s, {:link_now, self(), :down})
    s |> still() |> down()
  end
end
