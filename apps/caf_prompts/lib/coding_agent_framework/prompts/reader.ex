defmodule CodingAgentFramework.Prompts.Reader do
  @moduledoc """
  Reads the inbox outside its process (F-785, `model/tla/Inbox.tla`): `Prompts.read/3` and
  `Prompts.answered/3` sent here answer as `Prompts` would, so a slow page holds no answer.

  Each read runs in a process of its own on one of `reads:` (4) sets of read-only handles. Up
  to `queue:` (16) more wait, and one past them is refused, `{:refused, :reads_full}`. A waiting
  read whose caller ended is dropped. A read that fails answers `{:unknown, reason}`. It writes
  nothing: a page's late close goes to `Prompts.close_late/3`.

  Start it after `Prompts`, with the `*_db:` paths, `host:`, `intake:`, `restart:` and `clock:` that
  `Prompts` gets, and `prompts:` and `name:`:

      {:ok, reader} = Prompts.Reader.start_link([prompts: inbox, host: "h", intake: intake] ++ paths)
      Prompts.read(reader, kind: "ask")
      #=> {:ok, [%{id: "ask:12", kind: "ask", …}]}
  """
  use GenServer

  alias CodingAgentFramework.{Prompts, Sessions, Store}

  @reads 4
  @queue 16
  @required ~w(intake_db sessions_db mailbox_db watch_db)a
  @optional ~w(logins_db stream_db delegates_db mains_db acts_db refusals_db hosts_db)a
  # The name `Prompts` gives each file's handle.
  @handles Enum.zip(~w(idb agents mbdb wdb ldb sdb ddb mdb adb rdb hdb)a, @required ++ @optional)

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @impl true
  def init(opts) do
    slots = Keyword.get(opts, :reads, @reads)

    with {:ok, free} <- open_slots(opts, slots) do
      prompts = Keyword.fetch!(opts, :prompts)

      {:ok,
       %{
         free: free,
         close: &Prompts.close_late(prompts, &1),
         room: Keyword.get(opts, :queue, @queue),
         # Calls that wait for a slot, oldest first, as {monitor, from, request}.
         queue: :queue.new(),
         # Each running read's process monitor -> {caller monitor, from, handles}.
         running: %{}
       }}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  defp open_slots(opts, n) do
    Enum.reduce_while(1..n, {:ok, []}, fn _, {:ok, free} ->
      case handles(opts) do
        {:ok, s} -> {:cont, {:ok, [s | free]}}
        refused -> {:halt, refused}
      end
    end)
  end

  # A state `Prompts.look/2` and `Prompts.page/3` read as the inbox's own. It knows no prompt
  # (`seen: :ledger`): the ledger's open answers stand for what the inbox knows.
  defp handles(opts) do
    host = Keyword.fetch!(opts, :host)

    paths =
      for(k <- @required, do: {k, Keyword.fetch!(opts, k)}) ++
        for k <- @optional, do: {k, opts[k]}

    with {:ok, dbs} <- open_all(paths) do
      {:ok,
       Map.new(@handles, fn {key, path} -> {key, dbs[path]} end)
       |> Map.merge(%{
         host: host,
         agents: %Sessions.Agents{db: dbs.sessions_db, host: host},
         owners: %{intake: Keyword.fetch!(opts, :intake), restart: opts[:restart]},
         clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
         tool_input_bound: Keyword.get(opts, :tool_input_bound, Prompts.tool_input_bound()),
         seen: :ledger
       })}
    end
  end

  defp open_all(paths) do
    Enum.reduce_while(paths, {:ok, %{}}, fn
      {key, nil}, {:ok, dbs} ->
        {:cont, {:ok, Map.put(dbs, key, nil)}}

      {key, path}, {:ok, dbs} ->
        case Store.open_read_only(path) do
          {:ok, db} -> {:cont, {:ok, Map.put(dbs, key, db)}}
          refused -> {:halt, refused}
        end
    end)
  end

  @impl true
  def handle_call({kind, _} = request, {pid, _} = from, s) when kind in [:read, :answered] do
    watch = Process.monitor(pid)

    cond do
      s.free != [] ->
        {:noreply, start(s, watch, from, request)}

      :queue.len(s.queue) < s.room ->
        {:noreply, %{s | queue: :queue.in({watch, from, request}, s.queue)}}

      true ->
        Process.demonitor(watch, [:flush]) && {:reply, {:refused, :reads_full}, s}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, reason}, s) do
    case Map.pop(s.running, ref) do
      {{watch, from, handles}, running} ->
        Process.demonitor(watch, [:flush])
        if reason != :normal, do: GenServer.reply(from, {:unknown, {:exit, reason}})
        {:noreply, next(%{s | running: running, free: [handles | s.free]})}

      # A caller ended: a read of its that waits is dropped; one that runs ends on its own.
      {nil, _} ->
        {:noreply, %{s | queue: :queue.filter(fn {w, _, _} -> w != ref end, s.queue)}}
    end
  end

  defp next(s) do
    case :queue.out(s.queue) do
      {{:value, {watch, from, request}}, queue} ->
        start(%{s | queue: queue}, watch, from, request)

      {:empty, _} ->
        s
    end
  end

  defp start(%{free: [handles | free]} = s, watch, from, request) do
    close = s.close
    {_, ref} = spawn_monitor(fn -> GenServer.reply(from, run(request, handles, close)) end)
    %{s | free: free, running: Map.put(s.running, ref, {watch, from, handles})}
  end

  defp run({:read, filter}, handles, _close), do: busy(fn -> Prompts.look(handles, filter) end)

  defp run({:answered, _}, %{adb: nil}, _close), do: {:refused, :no_ledger}

  defp run({:answered, page}, handles, close),
    do: busy(fn -> Prompts.page(handles, page, close) end)

  defp busy(read) do
    read.()
  rescue
    Store.Busy -> {:unknown, :store_busy}
  end
end
