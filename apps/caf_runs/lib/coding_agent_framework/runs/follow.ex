defmodule CodingAgentFramework.Runs.Follow do
  @moduledoc """
  Follows every run on another host to its end, through restarts of the framework (F-456,
  `model/tla/RunFollow.tla`; step 1 of durable waits in `docs/design.md`). One process with no
  name, started by the embedding app right after `Jobs`, which owns the `runs` table
  (`CodingAgentFramework.Runs.Table`).

  **The row first.** `Runs.Remote` writes a run's row before it acts: `queued` at the first
  ask (`ask/2`), the job it sends (`job/4`), `sent` once the job's row reads it started, with
  the fence of its lease (`sent/4`), and the end it streamed (`ended/4`). A request that
  streams the run attaches to it (`attach/3`): while it lives, this process leaves the run to
  it.

  **Pull, not push.** At its start and every `:interval` ms it reads each open row nobody
  attached to from `Jobs`, which reads the job's status file on its host (`Jobs.settle/2`).
  Each row is read in a process of its own, so this process answers calls while the reads
  go on: a new run's row is written meanwhile, and an ask again for a run already sent starts
  nothing (`Runs.Remote`), so no read waits on a new request. What a read finds:

    * an end, `exited` or `timedout`, is adopted: the run's paths are fetched
      (`Jobs.fetch/3`), and the row ends with the line the stream would have given;
    * a job still running is followed on;
    * a read with no answer decides nothing (**No answer**, below);
    * no record of the job (no live pid and no status file: `lost`, `refused` or
      `interrupted`, or no row) decides only once it lasted `:grace` ms (`RunFollow.tla`'s
      `miss`).

  The job it reads is the last one of the run that was sent (F-913, `LostJob.tla`'s `Adopt`), not
  always the one the row names: a run that lost its job asks for a new one, and that request may
  be withdrawn, or cut with its stream, with nothing sent. A rerun's job is the row's.

  The job rows `lost`, `refused` and `interrupted` are trusted as no record: `Jobs` writes them
  only once it took the job's fence, so that job never starts after.

  A row `queued` whose jobs were never sent waits for its wrapper's ask again (F-414), and is
  refused at its deadline, `refused deadline -`, never before its own wait passed (F-874).

  **The rerun.** A run the host has no record of is run again once, under a new job id and so
  a new fence, only when its kind is safe to repeat (`safe?/2`) and the host proves that no
  job of it is live: every job of the run reads no record. The rerun runs in a process linked
  to this one, with a deadline of its own, now plus the run's bound. The waiter is told
  (`:tell`), and told again at a final `lost`. Otherwise the run ends `lost`, `ended unknown
  lost`.

  **The deadline.** `deadline_at` is the first ask's time plus the larger of the run's kind's
  declared bound (`:bounds`, by heavy entry key), twice the 95th percentile of that kind's past
  times (`Jobs.history/2`), and the `:floor`. While nothing of the run was sent it is never
  before the first ask plus the run's own wait (`ask/2`'s `wait`), and a job read started sets it
  to the bound from then (F-874): a run may wait in the queue longer than its kind's bound.
  Once it passes, the host is read: a job still
  alive moves the deadline on by the same bound, and only no record decides `lost`. A run a
  stream still follows is only read at its deadline (its job's row), never settled nor
  fetched: the stream owns those.

  **No answer** (F-715, `RunFollow.tla`'s `phase`). A read past the deadline that `Jobs` or
  the host does not answer decides nothing. The quiet starts (`quiet_at`): the row is read
  again at each interval for `:quiet` ms. An end read then is the run's end, and a job read
  alive moves the deadline on. Still no answer when the quiet ends: the kill starts
  (`kill_at`), and for `:quiet` ms more each read first asks `Jobs.cancel/2`. The run ends
  `ended killed no_answer` once its job reads canceled or gone; an end read first is still
  its end. A job not read stopped by then ends the row `ended unknown not_stopped <reason>
  job <job> host <host> lease <fence>`, so a person can stop it.

  **The cancel** (F-879, `model/tla/KeptCancel.tla`). A stopped wrapper marks its run's cancel
  before it asks: an empty file in `:cancels` whose name says the run id and the wrapper's pid
  and start time (`Runs.cancels/1`). The marks are read at the start, before any row, on each
  tick, and on each ask. One counts only for a row whose `caller` is that wrapper, so an id used
  again never takes an older run's cancel. The cancel is written on the row, and only then is
  the mark removed: a stop between the two reads it again and changes nothing. A mark with no
  row of its wrapper stays, since the run's own ask may still be unread, until it is `:mark_age`
  old. A row that holds a cancel starts nothing (`job/4` refuses) and is never run again. Its
  stream is told to end, and each read asks `Jobs.cancel/2` of its jobs first, after a restart
  too, until the row ends. The run's owner cancels it the same way (`cancel/3`'s `:owner`).

  **The waiter.** `caf-run` reads its run's row by run id (`wait/3`, through `Runs.Plug`) until
  the row ends, within its own wait. `:tell`, a function of one map, is handed `%{run: id,
  agent: agent, what: :rerun | :ended | :lost | :refused | :unknown, line: line}`; the row is
  marked told once it answers `:ok` for an end, or once a waiter read the end. An end not told
  is told again at each read of the rows.

  **A cut run** (F-888, `model/tla/ScriptCut.tla`). A move ended the command that waited for it
  (`mark_cut/2`). `:tell` is not told its end: the wait that the move holds for the agent tells it.
  When it gave `--data`, and the app writes such results (`:owes`), the row says that they are owed
  until `results_by`. `Runs.Results` has them written, and `results/3` ends that.

      {:ok, follow} = Runs.Follow.start_link(dir: dir, jobs: jobs, bounds: %{"suite" => 900_000},
        tell: &MyApp.tell_agent/1)
  """

  use GenServer

  alias CodingAgentFramework.{Jobs, Runs}
  alias CodingAgentFramework.Runs.{Changed, Table}
  alias CodingAgentFramework.Store.Places

  @interval 5_000
  @grace 60_000
  @floor 600_000
  @quiet 60_000
  @call 5_000
  # How long past the longest wait and run timeout a wrapper's ask may still come.
  @mark_slack 600_000
  @final ~w(ended lost refused unknown)
  # The most bytes of an app's line about its results.
  @text_max 500
  @what %{"ended" => :ended, "lost" => :lost, "refused" => :refused, "unknown" => :unknown}
  # The job rows whose job the host has no record of: never sent, or dead with no status file.
  @no_record ~w(lost refused interrupted)
  @open_jobs ~w(asked starting running)
  # A bare `mix test …` or `bin/e2e …`: one line, one command, no chaining, redirection or
  # substitution. Only a space or a tab separates words: `\s` would take a newline, and the
  # shell runs the line after it as a second command.
  @safe ~r/\A(mix test|bin\/e2e)([ \t]+[^;&|`$()<>\n\r\\]*)?\z/

  @doc """
  Starts the part. Options: `:dir`, a directory of this machine of its own (the table); `:jobs`,
  the instance's `Jobs`; optionally `:interval` (ms between reads of the open rows, 5 000),
  `:grace` (ms the host must have no record of a job before it decides, 60 000), `:floor` (ms,
  the least deadline, 600 000), `:quiet` (ms of the quiet, and then of the kill, 60 000),
  `:bounds` (a heavy entry's key to its declared bound in ms),
  `:tell` (above), `:safe`, a function of a run's class and command that says whether its kind
  is safe to repeat (`safe?/2` by default), `:cancels`, the directory of the wrappers' marks
  (`Runs.cancels/1`; without it no mark is read), `:mark_age` (ms a mark that meets no row is
  kept, by default the longest wait and run timeout a wrapper may name and 10 minutes), `:owes` (ms the app has to write the results
  of a cut run; without it none are owed), and `:notify`, a function of one cue: after each write of a row it gets
  `%{topic: "runs", ids: [id]}`. One out of shape stops the start with `{:bad, option}`.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The topics of the cues it writes: `runs`, with the ids of the rows that changed."
  @spec writes() :: [String.t()]
  def writes, do: ~w(runs)

  @doc ~S"""
  Whether a run of `class` running `command` may be run again when its host lost it: a bare
  `mix test …` or `bin/e2e …` on one line, never a landing, and never a second command after
  a newline, `;`, `&&`, `||` or `|`.

      iex> CodingAgentFramework.Runs.Follow.safe?(:heavy, "mix test --seed 0")
      true
      iex> CodingAgentFramework.Runs.Follow.safe?(:heavy, "mix test\tapps/caf_runs")
      true
      iex> CodingAgentFramework.Runs.Follow.safe?(:heavy, "mix test && git push")
      false
      iex> CodingAgentFramework.Runs.Follow.safe?(:heavy, "mix test\ngit push")
      false
      iex> CodingAgentFramework.Runs.Follow.safe?(:heavy, "mix test \r\ngit push")
      false
      iex> CodingAgentFramework.Runs.Follow.safe?(:heavy, "mix test; git push")
      false
      iex> CodingAgentFramework.Runs.Follow.safe?(:heavy, "mix test || git push")
      false
      iex> CodingAgentFramework.Runs.Follow.safe?(:heavy, "bin/e2e | sh")
      false
      iex> CodingAgentFramework.Runs.Follow.safe?(:landing, "mix test")
      false
  """
  @spec safe?(atom, String.t()) :: boolean
  def safe?(:landing, _command), do: false
  def safe?(_class, command) when is_binary(command), do: command =~ @safe
  def safe?(_class, _command), do: false

  @doc """
  Writes run `run.id`'s row `queued` unless it has one: `run` is `%{id, agent, key, class,
  command}` and optionally `first` (wall-clock ms of its first ask), `wait` (ms, its whole
  wait from then), `caller` (the wrapper, `Runs.caller/2`), `owner` (`Own.owner/2`'s agent,
  `"-"` or `"?"`) and `data` (the wrapper's `--data`). Answers `{:ok, row}`, the row as it is now, with its `cancel` when the
  caller's mark is already there. An ask again of the same caller sets an owner that was not
  read. Another caller's row that ended gives way to a new one, and an open one is
  `{:refused, :run_exists}`.
  """
  @spec ask(GenServer.server(), map) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def ask(follow, run), do: call(follow, {:ask, run})

  @doc """
  Run `id`'s current job and how to send it again: `spec` is `%{where, worktree, argv, opts}`.
  Only data is stored: an option whose value is a function, a pid, a port or a reference is
  dropped, and so is `lease_wait`, which a rerun takes anew from the run's bound. A run whose
  cancel is kept is `{:refused, :canceled}`: its job must not be sent (F-879).
  """
  @spec job(GenServer.server(), String.t(), String.t(), map) ::
          :ok | {:refused, term} | {:unknown, term}
  def job(follow, id, job, spec), do: call(follow, {:job, id, job, spec})

  @doc "Run `id`'s job `job` read started on its host, under lease `fence`: the row is `sent`."
  @spec sent(GenServer.server(), String.t(), String.t(), integer | nil) :: :ok | {:unknown, term}
  def sent(follow, id, job, fence), do: call(follow, {:sent, id, job, fence})

  @doc """
  Ends run `id`'s row: `state` is `ended`, `lost` or `refused`, and `line` the wrapper's end
  line. A row that already holds an end keeps it.
  """
  @spec ended(GenServer.server(), String.t(), String.t(), String.t()) :: :ok | {:unknown, term}
  def ended(follow, id, state, line) when state in @final,
    do: call(follow, {:ended, id, state, line})

  @doc """
  Run `id`'s stream ended before the run, and why (F-562): the failed write's reason, such as
  `"timeout"` or `"closed"`, or `"host_away"`. An open row keeps it as its `cut`.
  """
  @spec cut(GenServer.server(), String.t(), String.t()) ::
          :ok | {:refused, term} | {:unknown, term}
  def cut(follow, id, why), do: call(follow, {:cut, id, why})

  @doc """
  Writes run `id`'s cancel on its row, and answers before the work of it (F-562, F-879). `by` is
  who asks: `{:caller, caller}`, the run's own wrapper; `:owner`, for a caller that proved the
  owner itself (`Own.signal/3`); or `{:agent, agent}`, the name on a wrapper's line, which only a
  wrapper from before F-879 asks by. Answers `{:ok, :kept, row}`, `{:ok, :ended, row}` for a run
  that ended before, or `{:ok, :marked}` when the wrapper's mark waits for its run's row.
  `{:refused, :not_yours}` when the row is another's, and `{:refused, {:no_run, id}}` with no
  row and no mark.
  """
  @spec cancel(
          GenServer.server(),
          String.t(),
          {:caller, String.t()} | {:agent, String.t()} | :owner
        ) ::
          {:ok, :kept | :ended, map} | {:ok, :marked} | {:refused, term} | {:unknown, term}
  def cancel(follow, id, by), do: call(follow, {:cancel, id, by})

  @doc "Process `pid` streams run `id`: the run is left to it while it lives, or until `detach/2`."
  @spec attach(GenServer.server(), String.t(), pid) :: :ok | {:unknown, term}
  def attach(follow, id, pid), do: call(follow, {:attach, id, pid})

  @doc "The stream of run `id` ended: this process follows the run from now, if it is open."
  @spec detach(GenServer.server(), String.t()) :: :ok | {:unknown, term}
  def detach(follow, id), do: call(follow, {:detach, id})

  @doc """
  Run `id`'s row once it ends, or as it is after `ms`: `{:ok, row}`, `{:refused, {:no_run,
  id}}`, or `{:unknown, reason}` when this process does not answer.
  """
  @spec wait(GenServer.server(), String.t(), pos_integer) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def wait(follow, id, ms), do: call(follow, {:wait, id, ms}, ms + @call)

  @doc "Run `id`'s row: `{:ok, row}` or `{:refused, {:no_run, id}}`."
  @spec row(GenServer.server(), String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def row(follow, id), do: call(follow, {:row, id})

  @doc """
  The runs whose caf-run is one of `callers` (`"<pid> <start>"`, a row's `caller`), with the cancels
  their marks ask taken first (`Runs.cancels/1`). Answers `{:ok, [%{id: id, caller: caller, state:
  state, data: data, said: said}]}`, or `{:unknown, reason}`. `state` and `data` are the row's,
  but `state` is `queued` too while a run whose job was lost asks for a host again (F-924).
  `said` is `:canceled` when the row holds a cancel, `:ended` when the run ended without one, and
  else `:open`. A run on this host has no row.

      Runs.Follow.called(follow, ["4242 Thu Nov 19 01:00:00 2026"])
      #=> {:ok, [%{id: "run-7", caller: "4242 Thu Nov 19 01:00:00 2026", state: "sent",
      #     data: nil, said: :canceled}]}
  """
  @spec called(GenServer.server(), [String.t()]) :: {:ok, [map]} | {:unknown, term}
  def called(follow, callers), do: call(follow, {:called, callers})

  @doc """
  The runs on another host that have not ended (F-918): `{:ok, %{open: [%{id, caller, owner,
  agent}]}}`, from their rows, or `{:unknown, reason}` past `timeout:` (#{@call} ms). `Runs.Open`
  asks it. A run whose cancel was asked is in it until its job is over.

      Runs.Follow.open_runs(follow)
      #=> {:ok, %{open: [%{id: "run-7", caller: "4242 Thu Nov 19 01:00:00 2026", owner: "fix-1",
      #=>   agent: "run-app"}]}}
  """
  @spec open_runs(GenServer.server(), keyword) :: {:ok, %{open: [map]}} | {:unknown, term}
  def open_runs(follow, opts \\ []),
    do: call(follow, :open_runs, Keyword.get(opts, :timeout, @call))

  @doc """
  The runs on another host that have ended and whose agent was not told yet (F-938): `{:ok, rows}`,
  each with the fields of `open_runs/2`'s, or `{:unknown, reason}` as there.

      Runs.Follow.untold_runs(follow)
      #=> {:ok, [%{id: "run-7", caller: "4242 Thu Nov 19 01:00:00 2026", owner: "fix-1",
      #=>   agent: "run-app"}]}
  """
  @spec untold_runs(GenServer.server(), keyword) :: {:ok, [map]} | {:unknown, term}
  def untold_runs(follow, opts \\ []),
    do: call(follow, :untold_runs, Keyword.get(opts, :timeout, @call))

  @doc """
  Marks each run whose caf-run is one of `callers` as cut (F-888, `ScriptCut.tla`'s `Mark`): a move
  ends the command that waited for it, so nothing of that command reads its end. The run goes on.
  The first mark's time stays (`cut_at`). All marks are one write, so after `{:unknown, reason}` all
  of these runs are marked or none is. Answers `:ok` also when no run has such a caller.

  `{:refused, {:ended, ids}}` names the runs that had ended with no mark, and then none is marked:
  their end may be told already, and the command does its work after it. `{:refused, {:queued, ids}}`
  names those whose last request is not sent, and none is marked either: that request would end with
  its caf-run (F-924). A run already marked is not refused, so the same mark may be asked again.

      Runs.Follow.mark_cut(follow, ["4242 Thu Nov 19 01:00:00 2026"])
      #=> :ok
  """
  @spec mark_cut(GenServer.server(), [String.t()]) ::
          :ok | {:refused, {:ended | :queued, [String.t()]}} | {:unknown, term}
  def mark_cut(follow, callers), do: call(follow, {:mark_cut, callers})

  @doc """
  The rows whose results are owed (`Runs.Results`): `{:ok, rows}`, or `{:unknown, reason}`. A row is
  owed in the write of its run's end, for a run that was cut and gave data.
  """
  @spec owed(GenServer.server()) :: {:ok, [map]} | {:unknown, term}
  def owed(follow), do: call(follow, :owed)

  @doc """
  What became of run `id`'s owed results: `{:written, text}`, with the app's line for the agent or
  nil, or `{:unwritten, why}`. A line over 500 bytes, with a line break, or that is no
  valid UTF-8, is left out, and the row says so (`results_why`). `{:refused, :not_owed}` for a run that owes none.

      Runs.Follow.results(follow, "run-7", {:written, "2 of 40 tests failed"})
      #=> :ok
  """
  @spec results(
          GenServer.server(),
          String.t(),
          {:written, String.t() | nil} | {:unwritten, String.t()}
        ) :: :ok | {:refused, :not_owed} | {:unknown, term}
  def results(follow, id, says), do: call(follow, {:results, id, says})

  @doc "Reads every open row nobody attached to now, as each tick does. Answers `:ok` at once."
  @spec check(GenServer.server()) :: :ok
  def check(follow), do: GenServer.cast(follow, :check)

  defp call(follow, request, timeout \\ @call) do
    GenServer.call(follow, request, timeout)
  catch
    :exit, reason -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    with {:ok, dir} <- fetch(opts, :dir, &is_binary/1),
         {:ok, jobs} <- fetch(opts, :jobs, &(&1 != nil)),
         {:ok, interval} <- option(opts, :interval, @interval, &pos_int?/1),
         {:ok, grace} <- option(opts, :grace, @grace, &pos_int?/1),
         {:ok, floor} <- option(opts, :floor, @floor, &pos_int?/1),
         {:ok, quiet} <- option(opts, :quiet, @quiet, &pos_int?/1),
         {:ok, bounds} <- option(opts, :bounds, %{}, &is_map/1),
         {:ok, tell} <- option(opts, :tell, nil, &(is_nil(&1) or is_function(&1, 1))),
         {:ok, notify} <- option(opts, :notify, nil, &(is_nil(&1) or is_function(&1, 1))),
         {:ok, safe} <- option(opts, :safe, &safe?/2, &is_function(&1, 2)),
         {:ok, cancels} <- option(opts, :cancels, nil, &(is_nil(&1) or is_binary(&1))),
         {:ok, mark_age} <- option(opts, :mark_age, mark_age(), &pos_int?/1),
         {:ok, owes} <- option(opts, :owes, nil, &(is_nil(&1) or pos_int?(&1))),
         :ok <- File.mkdir_p(dir),
         {:ok, db} <- Table.open(Path.join(dir, Places.file(:runs))) do
      s = %{db: db, jobs: jobs, interval: interval, grace: grace, floor: floor, bounds: bounds}

      s =
        Map.merge(s, %{
          tell: tell,
          quiet: quiet,
          notify: notify,
          safe: safe,
          cancels: cancels,
          mark_age: mark_age,
          owes: owes,
          attached: %{},
          busy: %{},
          waiters: %{}
        })

      {:ok, s, {:continue, :boot}}
    else
      {:bad, what} -> {:stop, {:bad, what}}
      {:error, reason} -> {:stop, {:unknown, reason}}
      {:refused, reason} -> {:stop, reason}
    end
  end

  defp fetch(opts, key, ok?) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> if ok?.(value), do: {:ok, value}, else: {:bad, key}
      :error -> {:bad, key}
    end
  end

  defp option(opts, key, default, ok?) do
    value = Keyword.get(opts, key, default)
    if ok?.(value), do: {:ok, value}, else: {:bad, key}
  end

  defp pos_int?(n), do: is_integer(n) and n > 0

  defp mark_age, do: Runs.max_wait() + Runs.max_timeout() + @mark_slack

  # Before any call: every open row is read from its host (`RunFollow.tla`'s `Recover`).
  @impl true
  def handle_continue(:boot, s) do
    Process.send_after(self(), :tick, s.interval)
    {:noreply, check_all(s)}
  end

  @impl true
  def handle_cast(:check, s), do: {:noreply, check_all(s)}

  @impl true
  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, s.interval)
    {:noreply, check_all(s)}
  end

  def handle_info({:checked, id, seen}, s) do
    {ref, busy} = Map.pop(s.busy, id)
    if ref, do: Process.demonitor(ref, [:flush])
    s = %{s | busy: busy}

    case Table.get(s.db, id) do
      %{state: state} = row when state in ~w(queued sent) ->
        {:noreply, if(attached?(s, id), do: extend(s, row, seen), else: seen(s, row, seen))}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:rerun, id, job, answer}, s) do
    s = drop_attached(s, id)

    case {Table.get(s.db, id), answer} do
      {%{state: "sent", job: ^job} = row, answer} -> {:noreply, rerun_answer(s, row, answer)}
      _ -> {:noreply, s}
    end
  end

  def handle_info({:waited, id, from}, s) do
    {:noreply, reply_waiter(s, id, from)}
  end

  # A stream told to end answers so (`Runs.Remote`); its detach, or its end, says it too.
  def handle_info({:caf_runs_canceled, _ref}, s), do: {:noreply, s}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, s) do
    case Enum.find(s.attached, fn {_id, {_pid, r, _kind}} -> r == ref end) do
      {id, _} ->
        {:noreply, %{s | attached: Map.delete(s.attached, id)}}

      nil ->
        busy = s.busy |> Enum.reject(fn {_id, r} -> r == ref end) |> Map.new()
        {:noreply, %{s | busy: busy}}
    end
  end

  @impl true
  def handle_call({:ask, run}, _from, s) do
    run = Map.merge(%{caller: nil, owner: nil}, run)
    row = Table.get(s.db, run.id)
    other = row != nil and run.caller != nil and row.caller != run.caller

    cond do
      row == nil ->
        asked(s, new_row(s, run))

      # Its id is free again: `Runs.Remote` read no job of it before it asked (`Expire`).
      other and row.state in @final ->
        asked(s, new_row(s, run))

      other and row.caller != nil ->
        {:reply, {:refused, :run_exists}, s}

      # The same wrapper again, or an open row from before F-879, which names none.
      true ->
        owner = if row.owner in [nil, "?"], do: run.owner || row.owner, else: row.owner
        new = %{row | caller: row.caller || run.caller, owner: owner}
        if new == row, do: {:reply, {:ok, row}, s}, else: asked(s, new)
    end
  end

  def handle_call({:job, id, job, spec}, _from, s) do
    spec = %{spec | opts: data(spec.opts)}

    case Table.get(s.db, id) do
      # `KeptCancel.tla`'s `NoStartOnceKept`.
      %{cancel: by} when is_binary(by) ->
        {:reply, {:refused, :canceled}, s}

      _ ->
        with_row(s, id, fn row ->
          %{row | job: job, spec: Table.spec_text(spec), unsent: 1}
        end)
    end
  end

  def handle_call({:sent, id, job, fence}, _from, s) do
    with_row(s, id, fn row ->
      row = %{row | state: "sent", job: job, fence: fence, missing_at: nil, unsent: nil}
      %{row | deadline_at: now() + bound(s, row.key)}
    end)
  end

  def handle_call({:ended, id, state, line}, _from, s) do
    case Table.get(s.db, id) do
      %{state: open} = row when open in ~w(queued sent) ->
        {:reply, :ok, finish(s, row, state, line)}

      _ ->
        {:reply, :ok, s}
    end
  end

  def handle_call({:attach, id, pid}, _from, s) do
    s = drop_attached(s, id)
    {:reply, :ok, %{s | attached: Map.put(s.attached, id, {pid, Process.monitor(pid), :stream})}}
  end

  def handle_call({:detach, id}, _from, s) do
    s = drop_attached(s, id)

    # A canceled run's stream ended: the rest of its cancel is worked off now, not at the tick.
    case Table.get(s.db, id) do
      %{state: state, cancel: by} = row when state in ~w(queued sent) and is_binary(by) ->
        {:reply, :ok, check_row(s, row)}

      _ ->
        {:reply, :ok, s}
    end
  end

  def handle_call({:cut, id, why}, _from, s), do: with_row(s, id, &%{&1 | cut: why})

  def handle_call({:cancel, id, by}, _from, s) do
    s = take_marks(s)
    row = Table.get(s.db, id)

    cond do
      row == nil and marked?(s, id, by) ->
        {:reply, {:ok, :marked}, s}

      row == nil ->
        {:reply, {:refused, {:no_run, id}}, s}

      not asker?(row, by) ->
        {:reply, {:refused, :not_yours}, s}

      row.state in @final ->
        {:reply, {:ok, :ended, row}, s}

      true ->
        {:reply, {:ok, :kept, row}, keep(s, row, if(by == :owner, do: "owner", else: "wrapper"))}
    end
  end

  def handle_call({:called, callers}, _from, s) do
    s = take_marks(s)

    runs =
      for %{caller: caller} = row <- Table.all(s.db), caller in callers do
        said =
          cond do
            row.cancel != nil -> :canceled
            row.state in @final -> :ended
            true -> :open
          end

        %{id: row.id, caller: caller, state: waits(row), data: row.data, said: said}
      end

    {:reply, {:ok, runs}, s}
  end

  def handle_call(:open_runs, _from, s) do
    open = for row <- Table.open_rows(s.db), do: Map.take(row, [:id, :caller, :owner, :agent])
    {:reply, {:ok, %{open: open}}, s}
  end

  def handle_call(:untold_runs, _from, s) do
    rows = for row <- Table.untold(s.db), do: Map.take(row, [:id, :caller, :owner, :agent])
    {:reply, {:ok, rows}, s}
  end

  def handle_call({:mark_cut, callers}, _from, s) do
    rows = for %{caller: caller, cut_at: nil} = row <- Table.all(s.db), caller in callers, do: row
    ended = for %{id: id, state: state} <- rows, state in @final, do: id
    unsent = for %{id: id, unsent: 1} <- rows, id not in ended, do: id

    cond do
      ended != [] -> {:reply, {:refused, {:ended, ended}}, s}
      unsent != [] -> {:reply, {:refused, {:queued, unsent}}, s}
      true -> {:reply, :ok, put_all(s, Enum.map(rows, &%{&1 | cut_at: now()}))}
    end
  end

  def handle_call(:owed, _from, s), do: {:reply, {:ok, Table.owed(s.db)}, s}

  def handle_call({:results, id, says}, _from, s) do
    case Table.get(s.db, id) do
      %{results: "owed"} = row -> {:reply, :ok, put(s, Map.merge(row, said(says)))}
      _none -> {:reply, {:refused, :not_owed}, s}
    end
  end

  def handle_call({:row, id}, _from, s) do
    case Table.get(s.db, id) do
      nil -> {:reply, {:refused, {:no_run, id}}, s}
      row -> {:reply, {:ok, row}, s}
    end
  end

  def handle_call({:wait, id, ms}, from, s) do
    case Table.get(s.db, id) do
      nil ->
        {:reply, {:refused, {:no_run, id}}, s}

      %{state: state} = row when state in @final ->
        {:reply, {:ok, row}, read_end(s, row)}

      _open ->
        timer = Process.send_after(self(), {:waited, id, from}, ms)
        waiters = Map.update(s.waiters, id, [{from, timer}], &[{from, timer} | &1])
        {:noreply, %{s | waiters: waiters}}
    end
  end

  # `ScriptCut.tla`'s owed results: written with the end of a run that was cut before, so a held wait
  # on the run never reads its end with nothing owed yet. A run with no data has no script that would
  # have written results.
  defp owe(%{owes: ms}, %{state: state, cut_at: at, data: data, results: nil} = row)
       when is_integer(ms) and state in @final and is_integer(at) and is_binary(data),
       do: %{row | results: "owed", results_by: now() + ms}

  defp owe(_s, row), do: row

  defp said({:unwritten, why}), do: %{results: "unwritten", results_why: why}
  defp said({:written, nil}), do: %{results: "written"}

  defp said({:written, text}) do
    cond do
      byte_size(text) > @text_max -> %{results: "written", results_why: "line_too_long"}
      # It goes into a message and into JSON later.
      not String.valid?(text) -> %{results: "written", results_why: "not_text"}
      text =~ ~r/[\r\n]/ -> %{results: "written", results_why: "line_break"}
      true -> %{results: "written", results_text: text}
    end
  end

  # A run whose job was lost keeps `sent` while it asks again, for the reads of that job.
  defp waits(%{state: "sent", unsent: 1}), do: "queued"
  defp waits(%{state: state}), do: state

  defp new_row(s, run) do
    first = Map.get(run, :first) || now()
    safe = if s.safe.(run.class, run.command), do: 1, else: 0
    row = Map.new(Table.columns(), &{&1, nil})
    row = Map.merge(row, Map.take(run, [:id, :agent, :key, :caller, :owner, :data]))
    within = max(bound(s, run.key), Map.get(run, :wait) || 0)
    row = Map.merge(row, %{first_at: first, deadline_at: first + within, safe: safe})
    Map.merge(row, %{state: "queued", reruns: 0, told: 0})
  end

  # The row is written, and then a mark its wrapper already made is taken, before the answer.
  defp asked(s, row) do
    s = s |> put(row) |> take_marks()
    {:reply, {:ok, Table.get(s.db, row.id)}, s}
  end

  defp asker?(_row, :owner), do: true
  defp asker?(row, {:caller, caller}), do: row.caller == caller
  defp asker?(row, {:agent, agent}), do: row.agent == agent

  # A directory that cannot be read is read again at the next tick.
  defp marks(%{cancels: nil}), do: []
  defp marks(s), do: with({:ok, names} <- File.ls(s.cancels), do: names, else: (_ -> []))

  defp marked?(s, id, {:caller, caller}),
    do: Enum.any?(marks(s), &(Runs.mark(&1) == {:ok, id, caller}))

  defp marked?(_s, _id, _by), do: false

  # `KeptCancel.tla`'s `TakeMark`: the row's write first, the removal after it.
  defp take_marks(s), do: Enum.reduce(marks(s), s, &take_mark(&2, &1))

  defp take_mark(s, name) do
    path = Path.join(s.cancels, name)

    with {:ok, id, caller} <- Runs.mark(name),
         %{caller: ^caller} = row <- Table.get(s.db, id) do
      s = keep(s, row, "wrapper")
      # One that stays is taken again at the next read, which changes nothing.
      _ = File.rm(path)
      s
    else
      _ ->
        prune(s, path)
        s
    end
  end

  # `Prune`: no ask of its wrapper can still be read.
  defp prune(s, path) do
    with {:ok, %{type: :regular, mtime: made}} <- File.lstat(path, time: :posix),
         true <- System.os_time(:second) - made > div(s.mark_age, 1000),
         do: File.rm(path)
  end

  # The cancel on an open row, once: its stream is told to end, and its jobs are canceled.
  defp keep(s, %{state: state, cancel: nil} = row, by) when state in ~w(queued sent) do
    row = %{row | cancel: by}
    s = put(s, row)

    with {pid, _ref, :stream} <- s.attached[row.id],
         do: send(pid, {:caf_runs_cancel, self(), make_ref()})

    check_row(s, row)
  end

  defp keep(s, _row, _by), do: s

  defp with_row(s, id, change) do
    case Table.get(s.db, id) do
      %{state: state} = row when state in ~w(queued sent) -> {:reply, :ok, put(s, change.(row))}
      %{} -> {:reply, :ok, s}
      nil -> {:reply, {:refused, {:no_run, id}}, s}
    end
  end

  defp attached?(s, id), do: is_map_key(s.attached, id)

  defp drop_attached(s, id) do
    case Map.pop(s.attached, id) do
      {{_pid, ref, _kind}, attached} ->
        Process.demonitor(ref, [:flush])
        %{s | attached: attached}

      {nil, _} ->
        s
    end
  end

  # The options a rerun may send again: data only (`job/4`).
  defp data(opts) when is_list(opts) do
    opts
    |> Keyword.delete(:lease_wait)
    |> Enum.reject(fn {_key, value} ->
      is_function(value) or is_pid(value) or is_port(value) or is_reference(value)
    end)
  end

  # Each open row nobody follows is read in a process of its own, so a slow host holds no call.
  # A row a stream follows is read only past its deadline, and then only its job's row: the
  # stream settles and fetches its job itself. An end its waiter was not told is told again
  # (`RunFollow.tla`'s weakly fair `Tell`). The marks come first, so no row is followed on
  # whose wrapper asked its cancel while the framework was down (F-879).
  defp check_all(s) do
    s = s |> take_marks() |> tell_untold()

    s.db
    |> Table.open_rows()
    |> Enum.reject(&(attached?(s, &1.id) and now() < &1.deadline_at and &1.cancel == nil))
    |> Enum.reduce(s, &check_row(&2, &1))
  end

  # Nothing for a row whose last read still goes on: the next tick reads it.
  defp check_row(s, row) when is_map_key(s.busy, row.id), do: s

  defp check_row(s, row) do
    {me, jobs, attached} = {self(), s.jobs, attached?(s, row.id)}

    read =
      cond do
        # F-879, `KeptCancel.tla`'s `Work`: asked again at each read until the row ends.
        row.cancel -> fn -> cancel_look(jobs, row, attached) end
        attached -> fn -> peek(jobs, row) end
        # F-715: each read of the kill asks the cancel again first, until the job reads
        # stopped: a cancel `Jobs` did not answer is asked at the next interval.
        row.kill_at && row.job -> fn -> kill_look(jobs, row) end
        true -> fn -> look(jobs, row) end
      end

    {_pid, ref} = spawn_monitor(fn -> send(me, {:checked, row.id, read.()}) end)
    %{s | busy: Map.put(s.busy, row.id, ref)}
  end

  # Every job of the run that may run: those under its id, and its row's own, since a rerun's is
  # not under the run's id in `Jobs`. What each cancel answers is not read: the read after it
  # decides, and the next one asks again.
  defp cancel_look(jobs, row, attached) do
    open =
      case Jobs.of_run(jobs, row.id) do
        rows when is_list(rows) -> for %{id: id, state: s} <- rows, s in @open_jobs, do: id
        _unknown -> []
      end

    (open ++ List.wrap(row.job)) |> Enum.uniq() |> Enum.each(&Jobs.cancel(jobs, &1))
    if attached, do: peek(jobs, row), else: look(jobs, row)
  end

  defp tell_untold(%{tell: nil} = s), do: s

  defp tell_untold(s) do
    s.db
    |> Table.untold()
    |> Enum.reduce(s, fn row, s ->
      if tell(s, row, Map.fetch!(@what, row.state), row.line) == :ok, do: told(s, row), else: s
    end)
  end

  # A run its stream follows, past its deadline: its job's row only, no settle and no fetch. So a
  # job may read `starting`, which says nothing yet: its start may never land (F-933,
  # `RunFollow.tla`'s `LostRan`).
  defp peek(_jobs, %{job: nil}), do: {:unknown, :no_job}

  defp peek(jobs, row) do
    case Jobs.row(jobs, row.job) do
      {:ok, %{state: "running"} = job} -> {:live, job}
      other -> {:unknown, other}
    end
  end

  # What the host says of the run (`RunFollow.tla`'s `Probe`): its end, a job live, no record
  # of any (with whether every job of the run reads none, the rerun's proof), or nothing known.
  defp look(jobs, row) do
    with rows when is_list(rows) <- Jobs.of_run(jobs, row.id) do
      case Jobs.result(jobs, row.id) do
        {:ok, %{state: state} = job} when state in ~w(exited timedout canceled) ->
          {:end, job, if(state == "canceled", do: nil, else: Jobs.fetch(jobs, job.id, []))}

        _none ->
          current(jobs, row, rows)
      end
    end
  end

  # Whatever the cancel answers, the read after it decides: an end, the job stopped or gone, or
  # nothing known.
  defp kill_look(jobs, row) do
    _asked_ended_or_unknown = Jobs.cancel(jobs, row.job)
    look(jobs, row)
  end

  # F-913, `LostJob.tla`'s `Adopt`: the run's job is the last one sent. The row may name a request
  # that was withdrawn, or cut with its stream, while an older job runs on. A rerun's job is not
  # under the run's id in `Jobs`, so only the row names it.
  defp current(jobs, row, rows) do
    sent = Enum.filter(rows, &sent?/1)

    case {row.state, newest(row.id, sent), newest(row.id, rows)} do
      {"queued", nil, _} ->
        :queued

      {_, job, newest} ->
        last = if row.reruns == 0 and job, do: job.id
        id = last || row.job || (newest && newest.id)
        settled = if id, do: Jobs.settle(jobs, id), else: {:refused, {:no_job, row.id}}
        read(jobs, row, rows, settled)
    end
  end

  defp read(_jobs, _row, _rows, {:ok, %{state: "running"} = job}), do: {:live, job}

  defp read(jobs, row, rows, {:ok, %{state: state}}) when state in @no_record or state == "asked",
    do: none(jobs, row, rows)

  defp read(jobs, row, rows, {:refused, {:no_job, _}}), do: none(jobs, row, rows)

  # The current job's end, read by the settle: the run's, unless a newer fence holds its run.
  defp read(jobs, _row, _rows, {:ok, %{state: state, stale: nil} = job})
       when state in ~w(exited timedout),
       do: {:end, job, Jobs.fetch(jobs, job.id, [])}

  # A job canceled (its wrapper's cancel, F-562, or a cut before it read started) is its run's
  # end: it never runs again, and its run is not run again.
  defp read(_jobs, _row, _rows, {:ok, %{state: "canceled"}}), do: :canceled

  defp read(_jobs, _row, _rows, other), do: {:unknown, other}

  # The host's proof that nothing of the run is live: every job of it reads no record once
  # settled now, so none may still start or run.
  defp none(jobs, row, rows) do
    proof =
      Enum.all?(rows, fn job ->
        job.state in @no_record or
          (job.state in @open_jobs and
             match?({:ok, %{state: s}} when s in @no_record, Jobs.settle(jobs, job.id)))
      end)

    next = rows |> Enum.map(&nth(row.id, &1.id)) |> Enum.max(fn -> 0 end)
    {:none, proof, "#{row.id}-#{next + 1}"}
  end

  # `began` says that the start was sent, whatever came of it.
  defp sent?(%{began: at}) when is_integer(at), do: true
  defp sent?(job), do: job.state not in ~w(asked interrupted refused)

  defp newest(_run, []), do: nil
  defp newest(run, rows), do: Enum.max_by(rows, &nth(run, &1.id))

  defp nth(run, run), do: 1

  defp nth(run, id) do
    case Integer.parse(String.replace_prefix(id, run <> "-", "")) do
      {n, ""} -> n
      _ -> 1
    end
  end

  # A run its stream follows is read only at its deadline, and only to move the deadline on.
  defp extend(s, row, {:live, _job} = live), do: seen(s, row, live)
  defp extend(s, _row, _seen), do: s

  # F-715, `RunFollow.tla`'s `Sweep`: a read with no answer decides nothing before the
  # deadline. At it the quiet starts, at the quiet's end the kill, and at the kill's end the run
  # ends unknown with the names a person needs to stop its job (`RunBoundHolds`).
  defp seen(s, row, {:unknown, why}) do
    now = now()

    cond do
      now < row.deadline_at -> s
      row.kill_at -> finish(s, row, "unknown", not_stopped(row, why))
      row.quiet_at -> put(s, %{row | kill_at: now, deadline_at: now + s.quiet})
      true -> put(s, %{row | quiet_at: now, deadline_at: now + s.quiet})
    end
  end

  # A job canceled during the kill was stopped by it; a recorded end is the run's end.
  defp seen(s, %{kill_at: at} = row, {:end, %{state: "canceled"}, _}) when is_integer(at),
    do: killed(s, row)

  # The row names the job that ended and its host, for the log of a cut run (`Runs.Results`).
  defp seen(s, row, {:end, job, fetch}) do
    row = %{row | job: job.id, host: Map.get(job, :host) || row.host}
    finish(s, row, "ended", end_line(row, job, fetch))
  end

  defp seen(s, %{kill_at: at} = row, :canceled) when is_integer(at), do: killed(s, row)
  defp seen(s, row, :canceled), do: canceled(s, row)

  defp seen(s, row, {:live, job}) do
    host = Map.get(job, :host) || row.host
    # F-874: while it was queued its deadline counted its wait; from its start only its bound.
    begun = row.state == "queued"
    row = %{row | state: "sent", job: job.id, fence: job.lease, missing_at: nil, host: host}
    # A request cut with its stream no longer waits, and its wrapper may still read this row.
    row = %{row | unsent: nil}
    now = now()

    cond do
      # The kill: a job still running when it ends is not stopped.
      row.kill_at && now >= row.deadline_at ->
        finish(s, row, "unknown", not_stopped(row, :running))

      row.kill_at ->
        put(s, row)

      # A job alive in the quiet, or past the deadline, moves the deadline on.
      begun || row.quiet_at || now >= row.deadline_at ->
        put(s, %{row | quiet_at: nil, deadline_at: now + bound(s, row.key)})

      true ->
        put(s, row)
    end
  end

  # F-879: canceled with nothing sent, and nothing will be (`job/4`).
  defp seen(s, %{cancel: by} = row, :queued) when is_binary(by), do: canceled(s, row)

  defp seen(s, row, :queued) do
    if now() >= row.deadline_at,
      do: finish(s, row, "refused", "refused deadline -"),
      else: s
  end

  defp seen(s, %{state: "queued"} = row, {:none, _proof, _next}), do: seen(s, row, :queued)

  # The kill: a sent job the host proves gone was stopped; one it cannot prove is not, at the
  # kill's end.
  defp seen(s, %{kill_at: at} = row, {:none, proof, _next}) when is_integer(at) do
    cond do
      proof -> killed(s, row)
      now() >= row.deadline_at -> finish(s, row, "unknown", not_stopped(row, :no_proof))
      true -> s
    end
  end

  # F-879: canceled, and the host proves that no job of it is live.
  defp seen(s, %{cancel: by} = row, {:none, true, _next}) when is_binary(by),
    do: canceled(s, row)

  defp seen(s, %{missing_at: nil} = row, {:none, _proof, _next}),
    do: put(s, %{row | missing_at: now()})

  defp seen(s, row, {:none, proof, next}) do
    again = row.safe == 1 and row.reruns == 0 and proof and is_binary(row.spec)

    cond do
      now() - row.missing_at < s.grace -> s
      again and row.cancel == nil -> rerun(s, row, next)
      true -> finish(s, row, "lost", "ended unknown lost")
    end
  end

  defp canceled(s, row), do: finish(s, row, "ended", "ended unknown canceled")

  # Run again once, under a new job id and so a new fence, the waiter told. The rerun has a
  # deadline and a lease wait of its own, the run's bound from now, and runs linked to this
  # process, so it never outlives the follow that reads its answer.
  defp rerun(s, row, job) do
    %{where: where, worktree: worktree, argv: argv, opts: opts} = spec(row.spec)
    wait = bound(s, row.key)
    # Its own run in `Jobs`: the lost job's row is that run's end there (F-371), and a grant
    # under it would be refused `run_ended`. This row names the job it follows.
    opts = opts |> Keyword.delete(:run) |> Keyword.put(:lease_wait, wait)
    {me, jobs, id} = {self(), s.jobs, row.id}

    pid =
      spawn_link(fn ->
        send(me, {:rerun, id, job, Jobs.run(jobs, job, where, worktree, argv, opts)})
      end)

    row = %{row | job: job, fence: nil, missing_at: nil, reruns: row.reruns + 1, state: "sent"}
    row = %{row | unsent: nil}
    row = %{row | quiet_at: nil, host: nil}
    row = %{row | deadline_at: now() + wait}
    s = put(s, row)
    tell(s, row, :rerun, "rerun #{job}")
    %{s | attached: Map.put(s.attached, id, {pid, Process.monitor(pid), :rerun})}
  end

  defp rerun_answer(s, row, {:ok, %{exit: code} = e}),
    do: finish(s, row, "ended", "ended exit #{code}#{fetched(e)}#{changed(e)}")

  defp rerun_answer(s, row, {:unknown, {:timeout, e}}),
    do: finish(s, row, "ended", "ended timeout#{timed(row)}#{fetched(e)}#{changed(e)}")

  defp rerun_answer(s, %{cancel: by} = row, {:refused, _why}) when is_binary(by),
    do: canceled(s, row)

  # Nothing ran: the one rerun is spent, so the run is lost.
  defp rerun_answer(s, row, {:refused, _why}), do: finish(s, row, "lost", "ended unknown lost")

  # An end not read yet: the host is read again at the next tick.
  defp rerun_answer(s, _row, _unknown), do: s

  defp spec(text), do: Table.spec(text)

  defp killed(s, row), do: finish(s, row, "ended", "ended killed no_answer")

  # The names a person needs to stop the job by hand: the job, the host it was last read on (or
  # the run's named host), and its lease's fence.
  defp not_stopped(row, why) do
    host = row.host || (is_binary(row.spec) && Map.get(spec(row.spec).where, :host)) || "-"

    "ended unknown not_stopped #{reason(why)} job #{row.job || "-"} host #{host} lease #{row.fence || "-"}"
  end

  defp end_line(_row, %{state: "exited", code: code} = job, fetch),
    do: "ended exit #{code}#{fetch_word(fetch)}#{Changed.words(Jobs.changed(job))}"

  defp end_line(row, %{state: "timedout"} = job, fetch),
    do: "ended timeout#{timed(row)}#{fetch_word(fetch)}#{Changed.words(Jobs.changed(job))}"

  defp end_line(_row, %{state: state}, _fetch), do: "ended unknown #{state}"

  # F-734: the job's run timeout in whole seconds, as its spec gave it to `Jobs.run/6`, so the
  # end line names the deadline the host ended it at; nothing for a row with no spec.
  defp timed(%{spec: spec}) when is_binary(spec) do
    case Keyword.get(spec(spec).opts, :timeout) do
      ms when is_integer(ms) -> " #{div(ms + 999, 1000)}"
      _ -> ""
    end
  end

  defp timed(_row), do: ""

  defp fetch_word({:ok, fetch}), do: fetched(%{fetch: fetch})
  defp fetch_word(_), do: " fetch not_fetched unknown"

  defp fetched(%{fetch: :done}), do: " fetch done"
  defp fetched(%{fetch: :none}), do: " fetch none"
  defp fetched(%{fetch: {:conflict, _}}), do: " fetch not_fetched conflict"
  defp fetched(_), do: " fetch not_fetched unknown"

  defp changed(e), do: Changed.words(Map.get(e, :changed, :not_compared))

  defp finish(s, row, state, line) do
    row = owe(s, %{row | state: state, line: line})
    s = put(s, row)
    # Its fetch is done or never comes: its copies are free once its jobs are (F-923).
    # A rerun is a run of its own there, by its job's id.
    if s.jobs, do: for(run <- Enum.uniq([row.id, row.job]), run, do: Jobs.release(s.jobs, run))
    s = if tell(s, row, Map.fetch!(@what, state), line) == :ok, do: told(s, row), else: s
    waiters = Map.get(s.waiters, row.id, [])

    Enum.each(waiters, fn {from, timer} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, {:ok, row})
    end)

    s = %{s | waiters: Map.delete(s.waiters, row.id)}
    if waiters == [], do: s, else: told(s, row)
  end

  defp reply_waiter(s, id, from) do
    {mine, rest} = s.waiters |> Map.get(id, []) |> Enum.split_with(fn {f, _} -> f == from end)

    if mine != [] do
      case Table.get(s.db, id) do
        nil -> GenServer.reply(from, {:refused, {:no_run, id}})
        row -> GenServer.reply(from, {:ok, row})
      end
    end

    %{s | waiters: Map.put(s.waiters, id, rest)}
  end

  defp read_end(s, %{told: 1}), do: s
  defp read_end(s, row), do: told(s, row)

  defp told(s, row) do
    case Table.get(s.db, row.id) do
      %{told: 0} = now -> put(s, %{now | told: 1})
      _ -> s
    end
  end

  defp reason({:unknown, why}), do: reason(why)
  defp reason(why), do: CodingAgentFramework.Runs.Plug.word(why)

  # The wait that the move holds tells a cut run's end, once its results are written.
  defp tell(_s, %{cut_at: at}, what, _line) when is_integer(at) and what != :rerun, do: :ok
  defp tell(%{tell: nil}, _row, _what, _line), do: :none

  defp tell(s, row, what, line) do
    s.tell.(%{run: row.id, agent: row.agent, what: what, line: line})
  rescue
    _ -> {:unknown, :raised}
  end

  # The run's kind's deadline from its first ask: its declared bound, twice its past times' 95th
  # percentile, or the floor, whichever is largest.
  defp bound(s, key) do
    declared = Map.get(s.bounds, key, 0)
    max(max(declared, 2 * p95(s.jobs, key)), s.floor)
  end

  defp p95(_jobs, nil), do: 0

  defp p95(jobs, key) do
    case Jobs.history(jobs, key) do
      [_ | _] = rows ->
        times = rows |> Enum.map(& &1.duration) |> Enum.sort()
        Enum.at(times, max(ceil(length(times) * 0.95) - 1, 0))

      _ ->
        0
    end
  end

  defp put(s, row) do
    :ok = Table.put(s.db, row)
    if s.notify, do: s.notify.(%{topic: "runs", ids: [row.id]})
    s
  end

  # The cue goes out after the commit, so who reads at the cue finds what was written.
  defp put_all(s, []), do: s

  defp put_all(s, rows) do
    :ok = Table.put_all(s.db, rows)
    if s.notify, do: s.notify.(%{topic: "runs", ids: Enum.map(rows, & &1.id)})
    s
  end

  defp now, do: System.os_time(:millisecond)
end
