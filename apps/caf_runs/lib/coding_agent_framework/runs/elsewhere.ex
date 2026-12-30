defmodule CodingAgentFramework.Runs.Elsewhere do
  @moduledoc """
  One run of an agent on a host with a node, which the pool may give another host (F-891, unit 10e;
  `model/tla/HostLog.tla`). It works in the process that `CodingAgentFramework.Runs.HostAsker` has for the run.

  1. **The tree.** `tree/3` brings the snapshot of the agent's worktree into a folder here (`RunFolder`), before
     the pool is asked, so no slot is held for it. A fetch that fails is tried again, within the run's wait. When
     the snapshot is gone on the agent's host, the run has its own host alone.
  2. **The ask.** `Runs.Remote` asks the pool once, and names the wrapper's own host too. That host's grant is the
     answer `granted <lease>`. On any other host the run is a job.
  3. **The job.** `Runs.Follow` has a row of the job from the ask on. This reads the row each second, and copies
     what the job's log has beyond the length of the file on the agent's host (`RunLog`).
  4. **The end** goes to the node once the whole log is there. When the rest can't come for `late:` ms after the
     end, it says that some is missing. While the link is down that time does not run: the end could not come either.
     The first refusal of the agent's host to take the log is logged here, as the end does not say why.
  5. **The files** that `--fetch` names come before the end does (`RunBack`), so `fetch done` says that they are in
     the agent's worktree. When they can't come for `late:` ms, the end says `fetch not_fetched unknown`.

  A cut link, an append with no answer and a restart of the instance are one case: the length is read again. The job
  runs on meanwhile. **Once the instance stored that the wrapper is gone**, its job is ended, by the cancel that
  `Runs.Follow` keeps and asks until the job reads ended. Its lease goes only then.

  `away` is a map: `remote:`, the options of `Runs.Plug`, as its `init/1` answers them; `place:`, a function of a row
  that answers `{:ok, %{project, repo}}`, with the project's repository here; `source:`, a function of a row that
  answers `{:ok, from}`, as `RunFolder.fill/4` takes it; `trees:` and `log:`, functions of a host that answer
  `{:ok, at}`, as `RunTree` and `RunLog` take it, each with that host's programs; `out:`, the `out` of `log:`'s `at`;
  `linked?:`, whether the link to a host is up; and optionally `each:`, 1,000 ms, and `late:`, 10 minutes. Each of the
  first four may answer a refusal or `{:unknown, why}` instead: it is then asked again.
  """

  require Logger

  alias CodingAgentFramework.Jobs
  alias CodingAgentFramework.Runs.{Follow, HostRuns, Remote, RunBack, RunFolder, RunLog, RunTree}

  @each 1_000
  @late 600_000
  # A first checkout of a large repository. The run's own wait bounds it too.
  @fill 120_000
  # As `RunLog.append/6` says, for a link from 25 KiB a second on.
  @append [timeout: 60_000, lock_wait: 10_000]
  @length [timeout: 15_000, lock_wait: 10_000]
  # An rsync that this cuts goes on at the next look.
  @back [timeout: 60_000, lock_wait: 10_000]
  @piece 1_048_576
  @final ~w(ended lost refused unknown)

  @typedoc """
  `row`: the run's, of `HostRuns`. `write`: a function of a function, which writes orders to the run's node.
  `folders`: where `RunFolder` has its folders and programs. `db`: a connection of the calling process.
  """
  @type at :: %{row: map, away: map, write: (function -> term), folders: map, db: term}

  @doc "Whether the job of the run may have started, so that `follow/1` goes on with it."
  @spec sent?(at) :: boolean
  def sent?(at) do
    case Follow.row(follow_of(at), id(at)) do
      {:ok, %{state: "sent", unsent: nil}} -> true
      {:ok, %{state: state}} -> state in @final
      _ -> false
    end
  end

  @doc """
  The tree of the run here, within `left` ms: `{:ok, %{project, name, worktree}}`, or `:gone` when it is gone on
  the agent's host. After any other answer the same call goes on.
  """
  @spec tree(at, pos_integer) :: {:ok, map} | :gone | {:unknown, term}
  def tree(%{row: row} = at, left) do
    with {:ok, _} <- at.write.(&HostRuns.take_folder(&1, row)),
         %{folder: number} when number != nil <- HostRuns.get(at.db, row.host, row.run),
         {:ok, place} <- at.away.place.(row),
         {:ok, from} <- at.away.source.(row) do
      run = %{agent: row.agent, folder: number, key: HostRuns.key(row), commit: row.tree}

      case RunFolder.fill(Map.put(at.folders, :repo, place.repo), run, from,
             timeout: min(left, @fill)
           ) do
        {:ok, tree} -> {:ok, %{project: place.project, name: row.agent, worktree: tree}}
        {_, why} -> gone_there(at, why)
      end
    else
      # Over by now.
      %{folder: nil} -> {:unknown, :over}
      not_written -> {:unknown, not_written}
    end
  end

  # git ends alike for a link that is cut and for a commit that is gone. So the agent's host is asked which.
  defp gone_there(%{row: row} = at, why) do
    with {:ok, trees} <- at.away.trees.(row.host),
         {:ok, false} <- RunTree.there?(trees, row.run, row.tree, timeout: @length[:timeout]),
         do: :gone,
         else: (_ -> {:unknown, why})
  end

  @doc """
  Asks the pool for the run in `place`, and follows it to its end. `app` is what the app's list says of its command,
  and `left` what is left of its wait. Answers `{:line, line}` for an answer that is not written yet, `:done`,
  `:over` once the wrapper is gone and its job is ended, or `{:unknown, why}`: the same call goes on.
  """
  @spec run(at, map, map, pos_integer) :: {:line, String.t()} | :done | :over | {:unknown, term}
  def run(at, place, app, left) do
    {me, tag} = {self(), make_ref()}

    write = fn out, text ->
      send(me, {tag, text})
      {:ok, out}
    end

    # The node read the process. A name that was only typed owns nothing.
    owner = if at.row.owner == "proven", do: {:ok, at.row.agent}, else: {:refused, :no_owner}
    opts = Map.merge(at.away.remote, %{write: write, log: false, owner: fn _ -> owner end})

    ask = asked(at.row, place, app, left)
    # Linked: neither goes on without the other.
    {pid, ref} =
      :erlang.spawn_opt(fn -> Remote.run(nil, opts, ask, app.units) end, [:link, :monitor])

    hear(Map.merge(at, %{stream: %{pid: pid, ref: ref, tag: tag}}))
  end

  defp asked(row, place, app, left) do
    %{
      id: row.run,
      class: :heavy,
      agent: row.agent,
      holder: caller(row),
      command: row.command,
      cwd: place.worktree,
      place: {:ok, place},
      place_key: row.place,
      host: nil,
      wait: left,
      total: row.wait,
      first: System.system_time(:millisecond) - HostRuns.waited(row),
      # Rows of this run's own caller say whether it asked before, and no other run has that caller.
      again: true,
      timeout: row.timeout,
      data: row.data,
      forwards: app.forwards,
      history: app.key,
      fetch: HostRuns.back(row),
      pool: Map.take(app, [:needs, :key, :db]),
      local: %{host: row.host, holder: {"host_run", HostRuns.key(row)}}
    }
  end

  # With the host, since two hosts can give two processes the same number and time.
  defp caller(row), do: "#{row.host} #{row.pid} #{row.start}"
  defp id(%{row: row}), do: "run-" <> row.run
  defp follow_of(at), do: at.away.remote.follow.()

  # What `Runs.Remote` says until its job starts, or the answer that ends the ask.
  defp hear(%{stream: %{ref: ref, tag: tag}} = at) do
    receive do
      :over -> gone(at)
      {^tag, text} -> text |> String.split("\n", trim: true) |> heard(at)
      {:DOWN, ^ref, :process, _, why} -> {:unknown, {:stream, why}}
    end
  end

  defp heard([], at), do: hear(at)

  defp heard([line | rest], at) do
    case line do
      "note " <> _ ->
        with :ok <- told(at, line), do: heard(rest, at)

      "granted " <> _ ->
        {:line, line}

      "refused " <> _ ->
        {:line, line}

      "retry " <> why ->
        {:unknown, {:retry, why}}

      "unknown " <> why ->
        {:unknown, why}

      # The job's row says the rest.
      _started_followed_or_ended ->
        follow(at)
    end
  end

  @doc "Follows the run's job to its end, from what its row and the log's file say. The answers are `run/4`'s."
  @spec follow(at) :: {:line, String.t()} | :done | :over | {:unknown, term}
  def follow(at) do
    # `length`: of the file, or nil when it must be read. `copied`: what the last look at the log found.
    # `since`: when the first of the looks that failed in a row was, once the run has its end.
    # `refused?`: whether a refusal is logged. Each look may meet it again.
    # `behind`: when the first of the tries to bring the files back was that failed in a row.
    more = %{job: at.row.job, length: nil, copied: nil, since: nil, refused?: false, behind: nil}
    at |> Map.put_new(:stream, nil) |> Map.merge(more) |> look()
  end

  defp look(at) do
    each = Map.get(at.away, :each, @each)

    with :ok <- notes(at),
         {:ok, seen} <- Follow.wait(follow_of(at), id(at), each),
         {:ok, at} <- started(at, seen) do
      at = if at.job, do: at |> copy() |> failing(seen), else: at

      cond do
        gone?() -> gone(at)
        seen.state in @final and at.job == nil -> {:line, seen.line}
        seen.state in @final and done?(at) -> files(at, seen.line, each)
        # A row that ended is answered at once, so the pace is kept here.
        seen.state in @final and at.copied != :more -> pause(at, each)
        true -> look(at)
      end
    else
      :over -> gone(at)
      {:refused, {:no_run, _}} -> {:line, "ended unknown no_run"}
      {_, why} -> {:unknown, why}
    end
  end

  defp gone? do
    receive do
      :over -> true
    after
      0 -> false
    end
  end

  defp pause(at, ms) do
    receive do
      :over -> gone(at)
    after
      ms -> look(at)
    end
  end

  # Only the notes: the row and the file have the rest.
  defp notes(%{stream: nil}), do: :ok

  defp notes(%{stream: %{tag: tag}} = at) do
    receive do
      :over ->
        :over

      {^tag, text} ->
        notes = text |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, "note "))

        with :ok <- Enum.reduce_while(notes, :ok, &tell(at, &1, &2)), do: notes(at)
    after
      0 -> :ok
    end
  end

  defp tell(at, line, :ok) do
    case told(at, line) do
      :ok -> {:cont, :ok}
      no -> {:halt, no}
    end
  end

  defp told(at, line), do: written(at, fn _db -> HostRuns.queued(at.row, line) end)

  defp written(at, fun) do
    with {:ok, _} <- at.write.(fun), do: :ok, else: (no -> {:unknown, no})
  end

  # A job that `Runs.Follow` read started: the first one, or another after that one was lost.
  defp started(%{job: job} = at, %{state: "sent", unsent: nil, job: new})
       when new not in [nil, job],
       do: started_on(at, new)

  # It ended before a look found it running.
  defp started(%{job: nil} = at, %{state: state, unsent: nil, job: new, fence: fence})
       when state in @final and new != nil and fence != nil,
       do: started_on(at, new)

  defp started(at, _seen), do: {:ok, at}

  defp started_on(at, job) do
    with {:ok, %{host: host}} when is_binary(host) <- Jobs.row(jobs(at), job),
         :ok <- written(at, &HostRuns.started(&1, at.row, job, host)) do
      {:ok, %{at | job: job, length: nil, copied: nil}}
    else
      {:ok, _} -> {:unknown, :no_host}
      no -> no
    end
  end

  defp jobs(at), do: at.away.remote.jobs.()

  # One piece. An append begins only after the answer of the one before, so a slow link makes larger pieces.
  defp copy(at) do
    with {:ok, log} <- file(at),
         {:length, {:ok, length}} <- {:length, length_of(at, log)},
         {:log, {:ok, %{text: text}}} <-
           {:log, Jobs.log(jobs(at), at.job, length, timeout: @append[:timeout], max: @piece)} do
      put(%{at | length: length}, log, text)
    else
      {:length, no} -> not_put(at, no)
      {:log, _} -> %{at | copied: :unread}
      _ -> %{at | length: nil, copied: :cut}
    end
  end

  # The node makes the file as it takes the order that names the job. Before that it is not lost, but not there yet.
  defp file(at) do
    case HostRuns.get(at.db, at.row.host, at.row.run) do
      %{taken: job} when job == at.job -> at.away.log.(at.row.host)
      _ -> {:waits, :order}
    end
  end

  defp length_of(%{length: nil} = at, log), do: RunLog.length(log, at.row.run, at.job, @length)
  defp length_of(%{length: length}, _log), do: {:ok, length}

  defp put(at, _log, ""), do: %{at | copied: :whole}

  defp put(at, log, text) do
    case RunLog.append(log, at.row.run, at.job, at.length, text, @append) do
      {:ok, length} -> %{at | length: length, copied: :more}
      {:refused, {:length, length}} -> %{at | length: length, copied: :more}
      no -> not_put(at, no)
    end
  end

  defp not_put(at, {:refused, :gone}), do: %{at | length: 0, copied: :gone}

  # `:busy`: another step of the run has the lock, and the next look may get it.
  defp not_put(%{refused?: false} = at, {:refused, why}) when why != :busy do
    Logger.warning("Runs: #{at.row.host} refuses the log of run #{at.row.run}: #{inspect(why)}")
    %{at | length: nil, copied: :cut, refused?: true}
  end

  defp not_put(at, _), do: %{at | length: nil, copied: :cut}

  # How long the rest of an ended run's log fails to come, while its end could.
  defp failing(%{copied: copied} = at, seen) do
    cond do
      copied not in [:cut, :unread] or seen.state not in @final -> %{at | since: nil}
      not at.away.linked?.(at.row.host) -> %{at | since: nil}
      true -> %{at | since: at.since || now()}
    end
  end

  defp done?(%{copied: copied}) when copied in [:whole, :gone], do: true
  defp done?(%{since: nil}), do: false
  defp done?(at), do: now() - at.since >= Map.get(at.away, :late, @late)

  # `Jobs` brought the files to the run's folder here, as its line says. The agent has them only after this.
  defp files(at, line, each) do
    if HostRuns.back(at.row) != [] and String.contains?(line, " fetch done"),
      do: brought(at, line, each, bring(at)),
      else: ended(at, line)
  end

  defp bring(%{row: row} = at) do
    # `row` may be from before the run had its folder.
    with %{folder: number} when number != nil <- HostRuns.get(at.db, row.host, row.run),
         from = RunFolder.worktree(at.folders, row.agent, number),
         {:ok, trees} <- at.away.trees.(row.host) do
      there = Map.merge(trees, %{here: at.folders.programs, out: at.away.out})
      RunBack.bring(there, row.run, {from, HostRuns.back(row)}, @back)
    else
      row when row == nil or is_map_key(row, :folder) -> {:refused, :no_folder}
      not_there -> not_there
    end
  end

  defp brought(at, line, _each, :done), do: ended(at, line)
  defp brought(at, line, _each, :conflict), do: ended(at, not_fetched(line, "conflict"))

  defp brought(at, line, _each, {:refused, why}) do
    Logger.warning("Runs: the files of run #{at.row.run} stay here: #{inspect(why)}")
    ended(at, not_fetched(line, "unknown"))
  end

  defp brought(at, line, each, {:unknown, why}) do
    behind = if at.away.linked?.(at.row.host), do: at.behind || now()

    if behind != nil and now() - behind >= Map.get(at.away, :late, @late),
      do: brought(at, line, each, {:refused, why}),
      else: pause(%{at | behind: behind}, each)
  end

  defp not_fetched(line, why),
    do: String.replace(line, " fetch done", " fetch not_fetched #{why}", global: false)

  defp ended(at, line) do
    gap = %{whole: nil, gone: "cut", cut: "cut", unread: "unread"}[at.copied]

    with :ok <- written(at, &HostRuns.ended(&1, at.row, line, at.length || 0, gap)), do: :done
  end

  # The asker says `:over` of a run that is not due any more. Only the row says that the wrapper is gone.
  defp gone(at) do
    case HostRuns.get(at.db, at.row.host, at.row.run) do
      %{state: "open"} -> {:unknown, :open}
      _ -> over(at)
    end
  end

  @doc """
  The wrapper of the run is gone: its ask ends, and so does a job that runs. `:over`, or `{:unknown, why}` when
  `Runs.Follow` did not take the cancel. The same call may come again.
  """
  @spec over(at) :: :over | {:unknown, term}
  def over(at) do
    # First its ask, so that no job of the run is sent after the cancel found none.
    with %{pid: pid, ref: ref} <- at[:stream] do
      Process.unlink(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      end
    end

    case Follow.cancel(follow_of(at), id(at), {:caller, caller(at.row)}) do
      {:unknown, why} -> {:unknown, why}
      # Kept, ended before, or never asked. A run of that id that is another caller's is not this one's.
      _ -> :over
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
