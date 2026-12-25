defmodule CodingAgentFramework.Link.Side do
  @moduledoc """
  The process of one side of a link: `CodingAgentFramework.Link` in the instance and
  `CodingAgentFramework.Link.Node` on the other host, which own the tables. It stores the
  side's own numbered rows, and reads the other side's hello (`model/tla/Link.tla`, rule 8).
  Sending the rows is still to come.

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
  - `{:stuck, :lost, reason}`: the `lost:` callback failed. What it wrote is undone, and the next
    `connect` tries it again. The node reads only `:stuck`.

  **Events**, by `notify:`, each after its commit: `{:state, state}`, `{:cue, cue}` (one that a
  callback answered) and `{:cut, reason}`.

  A store that stays busy cuts the link with `:store_busy`, and nothing is lost.
  `write` answers it as a refusal.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Link.Wire
  alias CodingAgentFramework.Store

  @call 5_000

  @type state ::
          (:down | :greeting | :up | :ahead | :behind | :stuck)
          | {:old, integer, String.t()}
          | {:ahead | :behind, map}
          | {:stuck, :lost, term}
  @type cursors :: %{written: integer, said: integer, taken: integer}

  @doc "Opens the side's tables."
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
  @doc "When the oldest of its rows past a number was written, in ms, or nil."
  @callback since(side :: map, non_neg_integer) :: integer | nil
  @doc "How far each numbering is."
  @callback cursors(side :: map) :: cursors

  @doc false
  def start_link(role, opts), do: GenServer.start_link(__MODULE__, {role, opts})

  @doc false
  def call(side, request) do
    GenServer.call(side, request, @call)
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
    case role.open(opts) do
      {:ok, side} ->
        notify = Keyword.get(opts, :notify, fn _ -> :ok end)
        {:ok, down(%{role: role, side: side, notify: notify})}

      {:refused, reason} ->
        {:stop, reason}
    end
  end

  defp down(s), do: Map.merge(s, %{state: :down, carrier: nil, mon: nil, commit: nil})

  @impl true
  def handle_call({:connect, carrier}, _from, s) do
    s = if s.carrier, do: cut(s, :replaced), else: s
    s = %{s | carrier: carrier, mon: Process.monitor(carrier), state: :greeting}
    if s.role.first?(), do: say(s, {:hello, s.role.hello(s.side, :greeting)})
    {:reply, :ok, s}
  end

  def handle_call({:write, fun}, _from, s) do
    case s.role.store(s.side, fun) do
      {:ok, {numbers, side}} -> {:reply, {:ok, numbers}, %{s | side: side}}
      no -> {:reply, no, s}
    end
  rescue
    Store.Busy -> {:reply, {:refused, {:sqlite, :busy}}, s}
  end

  def handle_call(:status, _from, s) do
    cursors = s.role.cursors(s.side)
    rows = cursors.written - cursors.said
    waiting = %{rows: rows, since: if(rows > 0, do: s.role.since(s.side, cursors.said))}
    status = %{state: s.state, commit: s.commit, node: s.side.node, waiting: waiting}
    {:reply, {:ok, Map.merge(cursors, status)}, s}
  rescue
    Store.Busy -> {:reply, {:refused, {:sqlite, :busy}}, s}
  end

  @impl true
  def handle_info({:link_in, carrier, line}, %{carrier: carrier} = s) when carrier != nil do
    case Wire.decode(line) do
      {:ok, message} -> {:noreply, or_cut(s, &read(&1, message))}
      {:refused, reason} -> {:noreply, cut(s, reason)}
    end
  end

  def handle_info({:DOWN, mon, :process, _, reason}, %{mon: mon} = s),
    do: {:noreply, cut(s, {:carrier, reason})}

  # A line of a carrier that was let go.
  def handle_info(_, s), do: {:noreply, s}

  defp read(s, {:hello, %{"v" => v, "commit" => commit} = hello}) do
    greeted =
      if v == Wire.version(),
        do: s.role.greeted(s.side, hello),
        else: {{:old, v, commit}, s.side, []}

    case greeted do
      {:refused, reason} ->
        cut(s, reason)

      {state, side, cues} ->
        s = %{s | state: state, side: side, commit: commit}
        unless s.role.first?(), do: say(s, {:hello, s.role.hello(side, state)})
        s.notify.({:state, state})
        cue(s, cues)
        s
    end
  end

  # No row is taken before both sides send them.
  defp read(s, _), do: s

  defp cue(s, cues), do: Enum.each(cues, &s.notify.({:cue, &1}))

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
    down(s)
  end
end
