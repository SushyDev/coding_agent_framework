defmodule CodingAgentFramework.MCP.NodeCaller do
  @moduledoc """
  Carries a tool call of a node's agent to the instance, and its answer back to the agent's connection
  (F-891, unit 8; `model/tla/HostCall.tla`, the node's half). It runs on a node only.

  `call/3` runs in the request's own process, which alone can write to the connection. This process keeps
  who waits, and reads the orders `answer` at its start, at `look/1` (an order came), and `again_after:` ms
  after a step that failed.

  - A client that is gone before its call is stored gets nothing made (`model/tla/LateCall.tla`).
  - The call's row and its fact are one commit, and only then is the call made. One that can't be stored
    is refused, and nothing crosses.
  - When the bound passes, or the link was down for 15 s, the row is `later` first. Then the agent hears
    that its outcome comes as a message. A call that is made while the link is down that long hears it at
    once. One with `when_down: :refuse` is then refused `{:link_down, since}`, and is not stored.
  - An answer is marked `writing` before it is written. An answer that finds nobody is refused, and one
    whose write failed, or was cut, is `unknown`. The instance sends the outcome of both as a message.

  Options: `path:`, the node's store; `write:` and `orders:`, as `CodingAgentFramework.Link.Node.write/2` and
  `orders/2` with their link and 0; `up?:`, a function that answers whether the link is up now; `down_after:`, 15,000 by default; and `again_after:`, 5,000 by default.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.MCP.NodeCalls
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Queued

  # The link's own bound for a write is shorter, so its answer comes first.
  @ask 30_000

  @typedoc """
  What the agent gets: the outcome as the instance said it; that it comes later as a message, and since
  when the link is down, nil when it is up; or why nothing was made.
  """
  @type said ::
          {:outcome, %{String.t() => term}}
          | {:later, String.t(), since :: integer | nil}
          | {:refused, term}
          | {:unknown, term}

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Asks for a look at the orders, without waiting for it."
  @spec look(GenServer.server()) :: :ok
  def look(server), do: GenServer.cast(server, :look)

  @doc "The link's state changed, so it is read again. Any but up counts as down: no fact crosses then."
  @spec link(GenServer.server()) :: :ok
  def link(server), do: GenServer.cast(server, :link)

  @doc """
  Makes `call`, and answers what `write` answered. `call` is a `t:NodeCalls.call/0` with `when_down:`,
  `:store` or `:refuse`.

  Options, all required: `client:`, a function that reads whether the caller still waits, as
  `CodingAgentFramework.MCP.Plug.client/1`; `write:`, a function of a `t:said/0` that writes it to the
  connection and answers `{:ok, _}` once the socket took it; and `bound:`, how long the agent waits, in ms.
  """
  @spec call(GenServer.server(), map, keyword) :: term
  def call(server, call, opts) do
    [client, write, bound] = for key <- [:client, :write, :bound], do: Keyword.fetch!(opts, key)

    if gone?(client) do
      write.({:refused, :caller_gone})
    else
      case ask(server, {:call, call}) do
        {:ok, id} -> await(server, id, client, write, bound)
        said -> write.(said)
      end
    end
  after
    # A connection that is kept alive has a process that lives on. So the server hears that this request is
    # over, whatever it still held for it: an `ask` that came too late, or a write that raised.
    GenServer.cast(server, {:left, self()})
  end

  # Past the bound the row is `later` first, then the agent hears so. A write of that which fails is owed,
  # and goes with the next one. The server may have handed over the answer before: it is in this process's
  # queue then. Else the outcome comes as a message, also when the server ended (`NodeCalls.restarted/1`).
  defp await(server, id, client, write, bound) do
    hear(server, id, client, write, bound, fn ->
      ask(server, {:later, id})
      hear(server, id, client, write, 0, fn -> write.({:later, id, nil}) end)
    end)
  end

  defp hear(server, id, client, write, bound, else_do) do
    receive do
      {:node_answer, ^id, n, outcome} -> answer(server, id, n, outcome, client, write)
      {:node_later, ^id, since} -> write.({:later, id, since})
    after
      bound -> else_do.()
    end
  end

  # The client is read just before the write, as the answer may have taken long.
  defp answer(server, id, n, outcome, client, write) do
    if gone?(client) do
      GenServer.cast(server, {:over, n, "refused"})
      write.({:refused, :caller_gone})
    else
      case ask(server, {:writing, n}) do
        :ok ->
          written = write.({:outcome, outcome})
          word = if match?({:ok, _}, written), do: "done", else: "unknown"
          GenServer.cast(server, {:over, n, word})
          written

        # It can't be marked, so it is not written: its outcome comes as a message.
        _not_marked ->
          GenServer.cast(server, {:over, n, "refused"})
          write.({:later, id, nil})
      end
    end
  end

  defp gone?(client), do: match?({:gone, _}, client.())

  defp ask(server, request) do
    GenServer.call(server, request, @ask)
  catch
    :exit, {:noproc, _} -> {:refused, :no_link}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    case NodeCalls.open(Keyword.fetch!(opts, :path)) do
      {:ok, db} ->
        send(self(), :look)

        s = %{
          db: db,
          write: Keyword.fetch!(opts, :write),
          orders: Keyword.fetch!(opts, :orders),
          up?: Keyword.fetch!(opts, :up?),
          down_after: Keyword.get(opts, :down_after, 15_000),
          again_after: Keyword.get(opts, :again_after, 5_000),
          again: nil,
          # Who waits for each call, and the order that was handed to it.
          waits: %{},
          # What the next write does first, oldest first.
          owed: [:restarted],
          # When the link went down, and whether that is long ago.
          since: nil,
          late: false,
          timer: nil
        }

        {:ok, linked(s)}

      {:refused, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:call, call}, from, s) do
    # A change of the link that came as this process started may have been told to nobody.
    s = linked(s)

    if s.late and call.when_down == :refuse,
      do: {:reply, {:refused, {:link_down, s.since}}, s},
      else: store(call, from, s)
  end

  def handle_call({:later, id}, _from, s) do
    case s.waits do
      %{^id => {_pid, _ref, nil}} ->
        {_, s} = s |> leaves(id) |> owe({:later, id}) |> write(fn _ -> [] end)
        {:reply, :ok, s}

      _handed_or_told ->
        {:reply, :ok, s}
    end
  end

  def handle_call({:writing, n}, _from, s) do
    case handed(s, n) do
      nil ->
        {:reply, {:refused, :not_handed}, s}

      {_id, order} ->
        case write(s, &NodeCalls.writing(&1, order)) do
          {{:ok, _}, s} -> {:reply, :ok, s}
          {not_marked, s} -> {:reply, not_marked, s}
        end
    end
  end

  @impl true
  def handle_cast(:look, s), do: {:noreply, look_now(s)}

  def handle_cast({:over, n, word}, s) do
    case handed(s, n) do
      nil -> {:noreply, s}
      {id, order} -> {:noreply, s |> leaves(id) |> owe({:over, order, word}) |> look_now()}
    end
  end

  # After every other word of that request, since casts of one process keep their order.
  def handle_cast({:left, pid}, s) do
    case for {id, {^pid, _, _}} <- s.waits, do: id do
      [] -> {:noreply, s}
      ids -> {:noreply, ids |> Enum.reduce(s, &broken/2) |> look_now()}
    end
  end

  def handle_cast(:link, s), do: {:noreply, linked(s)}

  @impl true
  def handle_info(:look, s) do
    Queued.take(:look)
    {:noreply, look_now(s)}
  end

  # An older timer's word: the link came up, or went down again since.
  def handle_info({:late, since}, %{since: now} = s) when since != now, do: {:noreply, s}

  def handle_info({:late, since}, s) do
    s = linked(s)
    if s.since == since, do: {:noreply, late(s)}, else: {:noreply, s}
  end

  # The request's process ended, so its connection broke.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, s) do
    case Enum.find(s.waits, fn {_id, {_, waits, _}} -> waits == ref end) do
      nil -> {:noreply, s}
      {id, _} -> {:noreply, id |> broken(s) |> look_now()}
    end
  end

  # Nobody waits for call `id` any more, and the agent did not hear how it ended.
  defp broken(id, s) do
    {_pid, _ref, order} = s.waits[id]
    s |> leaves(id) |> owe(if(order, do: {:cut, order}, else: {:later, id}))
  end

  defp linked(s) do
    case {s.up?.(), s.since} do
      {true, nil} ->
        s

      {true, _} ->
        Process.cancel_timer(s.timer)
        %{s | since: nil, late: false, timer: nil}

      {false, nil} ->
        since = now()
        %{s | since: since, timer: Process.send_after(self(), {:late, since}, s.down_after)}

      {false, _} ->
        s
    end
  end

  defp leaves(s, id) do
    {{_pid, ref, _order}, waits} = Map.pop!(s.waits, id)
    Process.demonitor(ref, [:flush])
    %{s | waits: waits}
  end

  defp handed(s, n) do
    Enum.find_value(s.waits, fn {id, {_, _, order}} ->
      if order && order.n == n, do: {id, order}
    end)
  end

  defp owe(s, write), do: %{s | owed: s.owed ++ [write]}

  # What is owed goes first, in one commit with what `fun` does.
  defp write(s, fun) do
    case s.write.(&(owed(&1, s.owed) ++ fun.(&1))) do
      {:ok, _} = done -> {done, %{s | owed: []}}
      not_done -> {not_done, s}
    end
  end

  defp look_now(s) do
    # The prune comes after what is owed, in the same commit: an answer that is over is not due again.
    with {:ok, orders} <- s.orders.(),
         {{:ok, _}, s} <- write(s, &NodeCalls.prune(&1, orders)) do
      hand_out(s, NodeCalls.due(s.db, orders))
    else
      {why, %{owed: _} = s} -> again(s, why)
      why -> again(s, why)
    end
  rescue
    e in Store.Busy -> again(s, e)
  end

  defp owed(db, writes) do
    Enum.flat_map(writes, fn
      :restarted -> NodeCalls.restarted(db)
      {:later, id} -> NodeCalls.later(db, id)
      {:over, order, word} -> NodeCalls.over(db, order, word)
      {:cut, order} -> NodeCalls.over(db, order, NodeCalls.cut(db, order))
    end)
  end

  defp hand_out(s, orders) do
    {left, s} =
      Enum.flat_map_reduce(orders, s, fn %{body: %{"call" => id}} = order, s ->
        case s.waits do
          %{^id => {pid, ref, nil}} ->
            send(pid, {:node_answer, id, order.n, order.body["outcome"]})
            {[], put_in(s.waits[id], {pid, ref, order})}

          %{^id => {_pid, _ref, %{n: n}}} when n == order.n ->
            {[], s}

          _nobody ->
            {[{:over, order, "refused"}], s}
        end
      end)

    if left == [], do: s, else: refuse(s, left)
  end

  defp refuse(s, left) do
    case s.write.(&owed(&1, left)) do
      {:ok, _} -> s
      # They are due still, and the next look finds them.
      why -> again(s, why)
    end
  end

  defp again(s, why) do
    warn(s, why)
    %{s | again: Queued.again({:unknown, why}, s.again, :look, s.again_after)}
  end

  defp warn(s, why),
    do: Logger.warning("MCP: a node's calls wait #{s.again_after} ms: #{inspect(why)}")

  defp now, do: System.system_time(:millisecond)

  defp uuid do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<u::128>> = <<a::48, 4::4, b::12, 2::2, c::62>>
    hex = u |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(32, "0")
    <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> = hex
    Enum.join([a, b, c, d, e], "-")
  end

  defp store(call, {pid, _}, s) do
    id = uuid()
    state = if s.late, do: "later", else: "open"

    case write(s, &NodeCalls.call(&1, id, call, state)) do
      {{:ok, _}, s} when s.late -> {:reply, {:later, id, s.since}, s}
      {{:ok, _}, s} -> {:reply, {:ok, id}, put_in(s.waits[id], {pid, Process.monitor(pid), nil})}
      # It may be stored. Nobody waits for it then, so its outcome comes as a message.
      {{:unknown, why}, s} -> {:reply, {:unknown, {:call, id, why}}, owe(s, {:later, id})}
      {not_stored, s} -> {:reply, not_stored, s}
    end
  end

  defp late(%{since: since} = s) do
    ids = for {id, {_pid, _ref, nil}} <- s.waits, do: id
    late = fn db -> Enum.flat_map(ids, &NodeCalls.later(db, &1)) end

    case write(s, late) do
      {{:ok, _}, s} ->
        for id <- ids, do: send(elem(s.waits[id], 0), {:node_later, id, since})
        Enum.reduce(ids, %{s | late: true}, &leaves(&2, &1))

      {why, s} ->
        warn(s, why)
        Process.send_after(self(), {:late, since}, s.again_after)
        %{s | late: true}
    end
  end
end
