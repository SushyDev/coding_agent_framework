defmodule CodingAgentFramework.Runs.HostAsker do
  @moduledoc """
  Asks the `CodingAgentFramework.Scheduler` for the leases of the heavy commands that agents on other hosts
  run there (F-891, unit 10; `model/tla/HostRun.tla`). It runs on an instance that has a host with a node,
  and reads `CodingAgentFramework.Runs.HostRuns`.

  It looks at its start and at each cue `host_runs:<host>`. Each open run with no answer has a process of
  its own, which is the request's caller:

  - It asks the pool for the run's own host alone, under the run's id. The class, what the command needs
    and its history key are the app's own (`entry:`), never the node's word.
  - A place in the queue goes to the node once, as an order. The answer is kept with its order.
  - Once the run is over, or its host was removed, the process ends, and the request goes with it.
  - A run with a snapshot of its worktree may go to any host of the pool, when `away:` is given
    (`CodingAgentFramework.Runs.Elsewhere`). Its process stays until the job there ended and its log was copied.
    One with no snapshot, or whose snapshot is gone, has its own host alone. It is refused `tree_gone` at once
    when that host can never take it. A run that went without an end has its job ended, also after a restart.

  The queue is the `Scheduler`'s memory. When the `Scheduler` ends, or this process does, each run with no
  answer is asked for again, under its id and with the time of its first ask. A lease that was granted
  meanwhile is handed back. **A grant for a run that is over** is written to nobody: the `Scheduler` asks
  `HostRuns.states/2` and releases it.

  **Quiet hours and holds** bar a run that waits as they bar one that asks. At its next look at the queue
  the `Scheduler` refuses it `no_member`, when its wait ends before the host takes work again. Otherwise it
  waits on. A command that runs is left alone.

  **A run whose steps fail** is asked for again each `again_after:` ms, and each failure is logged here. Its wrapper would
  hear nothing. So once no step worked for `say:` ms, the node gets `note waits 60 s: fetch; asked again each 5 s`,
  with one word of the last reason and no text of a program. It is said once, until a step works: one that ends well, or that
  sends the node an order. The time is kept in memory alone, so it may be said again after a restart. A run that
  has a job is not told so.

  Rows that are over go `keep:` ms after their end. The first look for them is `sweep:` ms after this
  process's start, when the `Scheduler` has read the ends.

  **The folders** of the runs that go to other hosts (`CodingAgentFramework.Runs.RunFolder`) go here too: at this
  process's start and at each look for old rows. One goes when its agent is over and no open run holds it. If
  either can't be read, as with a busy store, it stays until the next look. A process of its own does it, so no
  run waits for a removal.

  Options: `path:`, the instance's store; `hosts:`, the names of the hosts with a node; `scheduler:`, a
  function that answers the `Scheduler`'s pid or nil; `entry:`, a function of a row that answers `{:ok,
  %{needs, key, units}}` or a refusal, and with `away:` its `pool`, `db` and `forwards` too;
  `write:`, as `CodingAgentFramework.MCP.HostCaller` takes it; `max_wait:`,
  `CodingAgentFramework.Runs.max_wait/0` by default; `max_timeout:`, `Runs.max_timeout/0`; `again_after:`, 5,000; `say:`, 60,000; `keep:`, 7 days; `sweep:`, an hour; `away:`, as `Runs.Elsewhere` takes it, nil by default;
  and `folders:`, `%{at: at, over: fun}`, with `RunFolder`'s `at`. `fun` is called once for
  each look. It answers `{:ok, over?}`, which says of an agent whether it is over, or a refusal.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.{Runs, Scheduler, Store}
  alias CodingAgentFramework.Runs.{Elsewhere, HostRuns, RunFolder, RunLog}
  alias CodingAgentFramework.Store.Queued

  @hour 3_600_000
  # One folder's removal: it holds a tree, and no build.
  @removal 60_000

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "What it reads, for `Cues`: the runs of agents on other hosts."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(host_runs:*), cue: &cue/2}

  @doc "Asks for a look without waiting for it. Answers `:ok` at once."
  @spec cue(pid, map) :: :ok
  def cue(asker, _cue \\ %{}) do
    send(asker, :look)
    :ok
  end

  @impl true
  def init(opts) do
    # Linked, so no request goes on whose asker is gone. An exit of one is read here, and ends nothing.
    Process.flag(:trap_exit, true)

    case HostRuns.open(Keyword.fetch!(opts, :path)) do
      {:ok, db} ->
        send(self(), :look)
        send(self(), :folders)
        keys = ~w(path hosts scheduler entry write folders)a
        s = Map.new(keys, &{&1, Keyword.fetch!(opts, &1)})

        bounds = [
          max_wait: Runs.max_wait(),
          max_timeout: Runs.max_timeout(),
          again_after: 5_000,
          say: 60_000,
          keep: 7 * 24 * @hour,
          sweep: @hour,
          away: nil
        ]

        s =
          for {key, by_default} <- bounds, into: s, do: {key, Keyword.get(opts, key, by_default)}

        Process.send_after(self(), :sweep, s.sweep)
        if s.away, do: RunLog.clear(s.away.out)

        # `at`: the run that each process is at. `remover`: the process that removes folders, or nil.
        # `silent`: for each run, since when no step of it worked, why the last one failed, and whether that was said.
        {:ok, Map.merge(s, %{db: db, at: %{}, silent: %{}, again: nil, remover: nil})}

      {:refused, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_info(:look, s) do
    Queued.take(:look)
    due = HostRuns.due(s.db, s.hosts)
    keys = Enum.map(due, &HostRuns.key/1)
    # A run that is over while it waits: its process ends, and the `Scheduler` drops the request.
    for {pid, key} <- s.at, key not in keys, do: send(pid, :over)
    left = if s.away, do: HostRuns.left(s.db), else: []
    rows = Enum.reject(due ++ left, &(HostRuns.key(&1) in Map.values(s.at)))
    silent = Map.take(s.silent, keys ++ Enum.map(left, &HostRuns.key/1))
    silent = for row <- rows, into: silent, do: with_silence(silent, HostRuns.key(row))
    asker = self()

    at =
      for row <- rows, key = HostRuns.key(row), into: s.at do
        {spawn_link(fn ->
           say(s, row, silent[key], asker)
           step(telling(s, key, asker), row)
         end), key}
      end

    {:noreply, %{s | at: at, silent: silent}}
  rescue
    e in Store.Busy -> {:noreply, again(s, e)}
  end

  def handle_info({:told, key}, s), do: {:noreply, %{s | silent: Map.delete(s.silent, key)}}

  def handle_info({:said, key}, s) do
    silent = Map.replace_lazy(s.silent, key, &%{&1 | said: true})
    {:noreply, %{s | silent: silent}}
  end

  def handle_info(:sweep, s) do
    Process.send_after(self(), :sweep, s.sweep)
    send(self(), :folders)
    HostRuns.sweep(s.db, s.keep)
    {:noreply, s}
  rescue
    # The next one drops them.
    Store.Busy -> {:noreply, s}
  end

  def handle_info(:folders, %{remover: nil} = s),
    do: {:noreply, %{s | remover: spawn_link(fn -> remove_folders(s) end)}}

  # The one before is still at it.
  def handle_info(:folders, s), do: {:noreply, s}

  def handle_info({:EXIT, pid, reason}, %{remover: pid} = s) do
    if reason != :normal, do: stay(reason)
    {:noreply, %{s | remover: nil}}
  end

  def handle_info({:EXIT, pid, reason}, s) do
    {key, at} = Map.pop(s.at, pid)
    s = %{s | at: at}

    if reason == :normal do
      # A row may have become due while this process was at it.
      send(self(), :look)
      {:noreply, %{s | silent: Map.delete(s.silent, key)}}
    else
      {_, silence} = with_silence(s.silent, key)
      silent = Map.put(s.silent, key, %{silence | why: failed(reason)})
      {:noreply, again(%{s | silent: silent}, reason)}
    end
  end

  defp with_silence(silent, key),
    do: {key, Map.get(silent, key, %{since: mono(), why: nil, said: false})}

  # With its own `write`, so the note itself is no step that worked. One that is not written is tried at the next step.
  defp say(s, %{state: "open", job: nil} = row, %{why: why, said: false} = silence, asker)
       when why != nil do
    waited = mono() - silence.since

    line =
      "note waits #{div(waited, 1000)} s: #{why}; asked again each #{div(s.again_after, 1000)} s"

    if waited >= s.say and
         match?({:ok, _}, s.write.(row.host, fn _db -> HostRuns.queued(row, line) end)),
       do: send(asker, {:said, HostRuns.key(row)})
  end

  defp say(_s, _row, _silence, _asker), do: nil

  # Each order that a step sends the node ends the run's silence.
  defp telling(s, key, asker) do
    write = fn host, fun ->
      answer = s.write.(host, fun)
      if match?({:ok, [_ | _]}, answer), do: send(asker, {:told, key})
      answer
    end

    %{s | write: write}
  end

  defp failed({:shutdown, {_key, why}}), do: reason(why)
  defp failed(_crash), do: "crashed"

  # One word for the wrapper, never a program's text: that may name a path or an address.
  defp reason(%Store.Busy{}), do: "busy"
  defp reason({:git, step, _text}) when is_binary(step), do: step

  defp reason({kind, why}) when kind in [:unknown, :refused, :retry, :stream], do: reason(why)

  # A line of `Runs.Remote`, whose first word is a reason of its own.
  defp reason(line) when is_binary(line), do: ~r/\A[a-z_]*/ |> Regex.run(line) |> hd() |> word()
  defp reason(why), do: Runs.Plug.word(why)

  defp word(""), do: "other"
  defp word(word), do: word

  defp again(s, why) do
    Logger.warning("Runs: a run on another host waits #{s.again_after} ms: #{inspect(why)}")
    %{s | again: Queued.again({:unknown, why}, s.again, :look, s.again_after)}
  end

  # On a connection of its own: a removal may take long.
  defp remove_folders(%{path: path, folders: %{at: at, over: over}}) do
    with {:ok, db} <- HostRuns.open(path),
         {:ok, over?} <- over.(),
         free? = &(over?.(&1) == true and not HostRuns.folder_held?(db, &1, &2)),
         {:ok, %{left: []}} <- RunFolder.sweep(at, free?, timeout: @removal) do
      :ok
    else
      {:ok, %{left: left}} -> stay(left)
      refused -> stay(refused)
    end
  rescue
    e in Store.Busy -> stay(e)
  end

  defp stay(why),
    do: Logger.warning("Runs: folders of runs stay until the next look: #{inspect(why)}")

  defp step(s, %{state: "over"} = row) do
    elsewhere(s, row, &Elsewhere.over/1)
  rescue
    e in Store.Busy -> not_done(row, e)
  end

  defp step(s, row) do
    left = min(row.wait, s.max_wait + 1) - HostRuns.waited(row)

    answer =
      cond do
        row.wait > s.max_wait -> {:line, "refused long_wait -"}
        row.timeout != nil and row.timeout > s.max_timeout -> {:line, "refused bad_timeout -"}
        # Its wait was for the lease, which it had.
        row.job != nil -> elsewhere(s, row, &Elsewhere.follow/1)
        left <= 0 -> {:line, Runs.Plug.refused(:caller_gone, now())}
        true -> ask(s, row, left)
      end

    with {:line, line} <- answer,
         do: written(s, row, &HostRuns.answered(&1, row, line))
  rescue
    e in Store.Busy -> not_done(row, e)
  end

  defp at(%{away: away, folders: %{at: folders}} = s, row, db),
    do: %{row: row, away: away, folders: folders, db: db, write: &s.write.(row.host, &1)}

  # On a connection of its own: a job may run for long.
  defp elsewhere(s, row, fun) do
    {:ok, db} = HostRuns.open(s.path)

    case fun.(at(s, row, db)) do
      # The cancel is kept by now. Until this is written, the next look asks for it again.
      :over -> HostRuns.stopped(db, row)
      {:unknown, why} -> not_done(row, why)
      line_or_done -> line_or_done
    end
  end

  defp ask(s, row, left) do
    case s.entry.(row) do
      {:refused, why} ->
        {:line, "refused #{Runs.Plug.word(why)} -"}

      {:ok, app} ->
        cond do
          s.away == nil or not Map.get(app, :pool, false) -> own(s, row, app, left, false)
          row.tree != nil -> elsewhere(s, row, &ask_all(s, &1, app, left))
          # Its host alone, which the entry does not mean.
          app.needs[:host] not in [nil, row.host] -> {:line, "refused tree_gone -"}
          true -> own(s, row, app, left, true)
        end
    end
  end

  defp ask_all(s, %{row: row} = at, app, left) do
    if Elsewhere.sent?(at) do
      Elsewhere.follow(at)
    else
      case Elsewhere.tree(at, left) do
        {:ok, place} ->
          Elsewhere.run(at, place, app, left)

        :gone ->
          line = "note here only (the copy of the worktree is gone)"
          written(s, row, &HostRuns.alone(&1, row, line))
          ask(s, %{row | tree: nil}, left)

        unknown ->
          unknown
      end
    end
  end

  # The run's own host alone. `gone?`: it could have gone elsewhere with its tree, which is not there.
  defp own(s, row, app, left, gone?) do
    request = %{
      id: "host_run:" <> HostRuns.key(row),
      class: :heavy,
      module: row.agent,
      account: nil,
      units: app.units,
      holder: {"host_run", HostRuns.key(row)},
      where: :pool,
      needs: Map.put(app.needs, :host, row.host),
      key: app.key,
      place: row.place,
      wait: left,
      first: now() - HostRuns.waited(row)
    }

    row = Map.put(row, :gone?, gone?)

    case s.scheduler.() do
      nil -> not_done(row, :no_scheduler)
      pid -> wait(s, row, pid, request)
    end
  end

  defp wait(s, row, scheduler, request) do
    ref = Process.monitor(scheduler)

    case Scheduler.request(scheduler, request) do
      {:queued, queued} ->
        line = "queued (position #{queued.position}#{Runs.Plug.why_queued(queued[:barred])})"
        written(s, row, fn _db -> HostRuns.queued(row, line) end)

        receive do
          {:lease, id, answer} when id == request.id -> said(s, row, answer)
          :over -> :over
          {:DOWN, ^ref, :process, _, why} -> not_done(row, {:scheduler, why})
        after
          # The `Scheduler` answers at the wait's end. This one is for an answer that does not come.
          request.wait + s.again_after -> not_done(row, :no_answer)
        end

      answer ->
        said(s, row, answer)
    end
  end

  # F-1030: a run that accepts a share hears what it got, ahead of the answer that starts it.
  defp said(s, row, {:ok, %{released_at: nil} = lease} = answer) do
    got = Scheduler.Pool.got(lease)
    if got, do: written(s, row, fn _db -> HostRuns.queued(row, "note this run " <> got) end)
    said(row, answer)
  end

  defp said(_s, row, answer), do: said(row, answer)

  # A lease that this run had, and that is released, was another process's.
  defp said(_row, {:ok, %{released_at: nil, id: id}}), do: {:line, "granted #{id}"}
  defp said(_row, {:ok, _released}), do: {:line, "refused used -"}
  # A stop's drain, or a `Scheduler` that is gone: it is asked for again.
  defp said(row, {:refused, {:stopping, _}}), do: not_done(row, :stopping)
  defp said(row, {:refused, :no_scheduler}), do: not_done(row, :no_scheduler)
  defp said(row, {:unknown, why}), do: not_done(row, why)

  defp said(_row, {:refused, {reason, at, %{place: _, until: _} = kept}}),
    do: {:line, Runs.Plug.kept(reason, at, kept)}

  # Every other member is out by name. The run's own host says why it takes nothing.
  defp said(row, {:refused, {:no_member, whys}}) do
    why = with {_host, why} <- List.keyfind(whys, row.host, 0, :not_a_member), do: why

    if row.gone? and (why == :not_a_member or match?({:lacks, _}, why)),
      do: {:line, "refused tree_gone -"},
      else: {:line, "refused no_member #{until(why)} #{Runs.Plug.word(why)}#{more(why)}"}
  end

  defp said(_row, {:refused, {reason, at}}) when is_integer(at),
    do: {:line, Runs.Plug.refused(reason, at)}

  defp said(_row, {:refused, why}), do: {:line, Runs.Plug.refused(why, nil)}

  # When the host takes work again, for a quiet window alone.
  defp until({:quiet, at}) when is_integer(at), do: Runs.Plug.time(at)
  defp until(_why), do: "-"

  # What a person said of a hold, and which label a host lacks.
  defp more({:held, why}), do: ": " <> Runs.Plug.folded(why)
  defp more({:lacks, what}), do: ": " <> inspect(what)
  defp more(_why), do: ""

  defp written(s, row, fun) do
    case s.write.(row.host, fun) do
      {:ok, _} -> :ok
      not_written -> not_done(row, not_written)
    end
  end

  defp not_done(row, why), do: exit({:shutdown, {HostRuns.key(row), why}})

  defp now, do: System.system_time(:millisecond)
  defp mono, do: System.monotonic_time(:millisecond)
end
