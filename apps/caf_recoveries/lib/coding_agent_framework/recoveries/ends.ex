defmodule CodingAgentFramework.Recoveries.Ends do
  @moduledoc """
  Ends on a node what an end left running (F-891; `model/tla/HostSeat.tla`, rule 7). It runs on a
  node only, and it does nothing else of `CodingAgentFramework.Recoveries`.

  `Sessions.Node.ends_owed/2` says which runs are owed an end: one whose end was told `unknown`, and
  an orphan. This process ends each by its record alone, the pid and the start time: TERM, a grace,
  then KILL. `Sessions` then settles the row, and `Sessions.Node` tells `gone`. All of it is read from
  the node's own store, so it goes on while the link is down and after the node starts again.

  **Each look reads the process first.** One that is gone, or whose pid another process has now, is
  never signaled: `Sessions` is cued to settle its row. That is no try.

  **A try is a row in `Acts`**, claimed before the act, so a try that a restart cut counts as used.
  There are at most `tries:` for an end, `every:` ms apart. A read that failed is a used try too, and
  its reason says `read_failed`. An end that a person orders later has a number of its own, and so
  tries of its own.

  **After the last try the fact `left` is told**, once: its body has `run`, `pid`, `start`, `tries` and
  the last `reason`. An end with no recorded process is told so at once. Nothing is signaled from then
  on. The process is still read every `every:` ms, so an end that comes by itself is told `gone`.

  The reason is `not_dead` (it lives after KILL), `signal_failed`, `read_failed`, `interrupted` (a
  restart cut the try), `claimed` (the try was made, but the store was too busy to keep how it went) or
  `no_pid`. The whole answer is in the row in `Acts`.

      {:ok, ends} = Recoveries.Ends.start_link(db: path, host: "linux-1", holder: holder,
        programs: programs, acts: acts, sessions: sessions, write: &Link.Node.write(link, &1))
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.{Acts, Holder, Programs, Sessions, Store}
  alias CodingAgentFramework.Recoveries.Cut
  alias CodingAgentFramework.Sessions.Orders
  alias CodingAgentFramework.Store.Queued

  @schema "CREATE TABLE IF NOT EXISTS ends_told (state TEXT PRIMARY KEY)"

  @doc """
  Starts it. Options:

  - `db:`, the node's store file, and `host:`, the host its rows name;
  - `holder:`, `programs:` and `sessions:`, the host's, and `acts:`, where each try is a row;
  - `write:`, a function of a function of the store that answers facts, which runs it in one
    transaction and answers `{:ok, numbers}` or why not (`Link.Node.write/2`);
  - optionally `tries:` (3 by default), `every:` (ms between two tries, 60 000 by default), `grace:`
    (ms between TERM and KILL, 5 000 by default), `again_after:` (ms after a look that could not read
    or write, 5 000 by default) and `clock:`, a function answering the same ms as that of `Acts`.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "What it reads, for `Cues`: `sessions:<host>`."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(sessions:*), cue: fn ends, _cue -> look(ends) end}

  @doc "Asks for a look: a row or an outcome may have changed. Answers `:ok` at once."
  @spec look(pid) :: :ok
  def look(ends) do
    send(ends, :look)
    :ok
  end

  @impl true
  def init(opts) do
    programs = Keyword.fetch!(opts, :programs)
    holder = Keyword.fetch!(opts, :holder)

    with {:ok, procs} <- Holder.Process.new(programs, holder),
         {:ok, env} <- Programs.fetch(programs, :env),
         {:ok, ps} <- Programs.fetch(programs, :ps),
         {:ok, db} <- Store.open(Keyword.fetch!(opts, :db), @schema) do
      look(self())
      given = for key <- ~w(host acts sessions write)a, do: {key, Keyword.fetch!(opts, key)}

      {:ok,
       Map.merge(Map.new(given), %{
         db: db,
         procs: procs,
         on: holder.host,
         ps: [env: env, ps: ps, timeout: 5_000],
         actor: "ends:#{opts[:host]}",
         tries: Keyword.get(opts, :tries, 3),
         every: Keyword.get(opts, :every, 60_000),
         grace: Keyword.get(opts, :grace, 5_000),
         again: Keyword.get(opts, :again_after, 5_000),
         clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
         cut: nil,
         timer: nil
       })}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_info(:look, s) do
    Queued.take(:look)
    s = Cut.take(s, fn _row -> :ok end)
    waits = if s.cut == :done, do: look_all(s), else: [s.again]
    if s.timer, do: Process.cancel_timer(s.timer)
    # With nothing owed, the next cue brings the next look.
    {:noreply, %{s | timer: waits != [] && Process.send_after(self(), :look, Enum.min(waits))}}
  end

  # The ms until each run that is owed an end is looked at again.
  defp look_all(s) do
    for owed <- Sessions.Node.ends_owed(s.db, s.host), do: one(s, owed)
  rescue
    e in Store.Busy -> [later(s, e)]
  end

  defp one(s, %{record: nil} = owed), do: left(s, owed, key(owed), 0, "no_pid")

  defp one(s, %{record: %{pid: pid, start: start}} = owed) do
    case Holder.Process.liveness(s.on, [{pid, start}], s.ps) do
      %{{^pid, ^start} => over} when over in [:gone, :replaced] ->
        Sessions.cue(s.sessions, %{topic: "stream:#{s.host}"})
        s.every

      %{{^pid, ^start} => read} ->
        due(s, owed, key(owed), read)
    end
  end

  defp due(s, owed, key, read) do
    with {:ok, rows} <- Acts.rows(s.acts, actor: s.actor, target: owed.name, act: "end") do
      tries = Enum.filter(rows, &String.starts_with?(&1.state, key <> ":try:"))
      last = List.last(tries)
      wait = if last, do: wait(s, last), else: 0

      cond do
        length(tries) >= s.tries -> left(s, owed, key, length(tries), last.reason || last.status)
        wait > 0 -> wait
        true -> try_end(s, owed, "#{key}:try:#{length(tries) + 1}", read)
      end
    else
      no -> later(s, no)
    end
  end

  # A clock that was set back must not hold a try up for as long as it was set back.
  defp wait(s, last) do
    since = s.clock.() - (last.ended_at || last.claimed_at)
    if since < 0, do: 0, else: s.every - since
  end

  defp try_end(s, owed, state, read) do
    with {:ok, id} <- Acts.claim(s.acts, s.actor, owed.name, state, :end),
         {outcome, fields} = ended(s, owed, read),
         {:ok, _} <- Acts.settle(s.acts, id, outcome, fields) do
      one(s, owed)
    else
      no -> later(s, no)
    end
  end

  defp ended(_s, _owed, :unknown), do: {:unknown, reason: "read_failed"}

  defp ended(s, owed, :live) do
    case Holder.Process.end_held(s.procs, owed.socket, owed.record, s.grace) do
      {:ok, :ended} -> {:recovered, answer: "ended", acted: true}
      {:unknown, why} -> {:unknown, reason: reason(why), answer: why, acted: true}
    end
  end

  defp reason({:not_dead, %{}}), do: "not_dead"
  defp reason({:not_dead, _unread}), do: "read_failed"
  defp reason({:signal, _}), do: "signal_failed"

  # The mark and the fact are one commit, so it is told once.
  defp left(s, owed, key, tries, reason) do
    {pid, start} = if r = owed.record, do: {r.pid, r.start}, else: {nil, nil}
    body = %{"run" => owed.run, "pid" => pid, "start" => start, "tries" => tries}

    fact = %{
      agent: owed.name,
      kind: "left",
      fence: Orders.fence(%{start_order: owed.run}),
      body: Map.put(body, "reason", reason)
    }

    tell = fn db ->
      if told?(db, key) do
        []
      else
        Store.insert(db, "ends_told", state: key)
        [fact]
      end
    end

    case told?(s.db, key) || s.write.(tell) do
      true -> s.every
      {:ok, _numbers} -> s.every
      no -> later(s, no)
    end
  end

  defp told?(db, key),
    do: Store.query(db, "SELECT 1 FROM ends_told WHERE state = ?1", [key]) != []

  defp key(%{name: name, run: run, end: n, record: record}) do
    of = if record, do: "#{record.pid}:#{Holder.Process.normal(record.start)}", else: "none"
    "end:#{name}:#{run}:#{n}:#{of}"
  end

  defp later(s, why) do
    Logger.warning("recoveries: an owed end waits, again in #{s.again} ms: #{inspect(why)}")
    s.again
  end
end
