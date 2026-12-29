defmodule CodingAgentFramework.Backgrounds do
  @moduledoc """
  The background commands of a host's sessions: who started each one, and what still runs
  (F-888, `model/tla/BackgroundOwner.tla`; `docs/design.md`, "A background command has an
  owner").

  Claude Code keeps the commands of a subagent that ends its turn normally: the subagent is
  **parked**, and wakes when one of them ends. In an interactive session nothing bounds that, so
  a forgotten command holds the session, and any move of it, for days. This part tells the
  session's agent in time. It ends no command by itself: only `stop/5` does, when one is asked.

  **The record.** One row per command (`Backgrounds.Table`), made from the `PostToolUse` row its
  call left in `Intake`, which names the subagent and the task. A process never makes a row, so
  the framework's own waiter hook, which runs under the session too, is never listed.

  **A command with no record** is one a `Stop` or `SubagentStop` lists, whose call's hook was not
  heard. Those lists also name commands that ended long ago, so its row stays only when a process
  has its output file. Its hook may still come, and then names its owner. Else, after `settle:`,
  the agent is told once, with `wake: false`, that it counts as the session's own.

  **A command left by its session's process.** That process is gone, as after a move or a crash,
  and the command still runs. It is the session's own from then on, and the agent is told once,
  the same way. Claude Code no longer knows it, so `TaskStop` does not end it: `stop/5` does.

  **What still runs.** A `Bash` command's process is found by its output file
  (`Backgrounds.Processes`), and from then on its pid and start time say whether it runs. A
  command with no known process (`unread` says why; a `Monitor` never has one) counts as
  running until a `Stop` or `SubagentStop` of its session no longer lists its task, or its
  session's process is gone.

  **A park.** A `SubagentStop` whose `agent_id` owns running commands parks them. Claude Code
  posts one for its internal forks too, which own none. The next tool call of that subagent
  ends the park. After `settle:` the agent is told of each command once, with `wake: false`, so
  it costs no turn; a command that ended by then is not told of. A command still parked after
  `parked_bound:` wakes the agent, once.

  **A command that runs on** is named `bound:` after its start, then again `bound:` after that
  notice, twice that after the next, four times and so on. Its agent is told with `wake: false`.
  From the second notice on, a delegate's parent is told too, as news (F-1033). The operator of a main
  session has the row: `named`, `named_at` and their cue. What came due while this part was down
  is named once. `keep/5` quiets these notices, and a park's waking one, until a time. A command
  whose process was looked for and not found is not named, since it may have ended.

  **A command whose run waits or goes on** (F-918) is not named. Each look asks `open_runs:` once
  for the runs of all `caf-run` clients it found, and the row keeps the answer (`run`, `run_at`).
  The bound counts from the look that first reads the run over. With no answer it starts again
  once, and a notice after it says that it is not known whether the run waits. Such a command is
  open work as before: only its notices change.

  **A stop** (`stop/5`, `model/tla/BackgroundStop.tla`) ends every process group of one command. It
  runs in a process of its own (`Backgrounds.Stop`), so its waits hold no other call. Its place is
  on the row, so a restart goes on from it.

  **A cut** (`cut/6`, `model/tla/ScriptCut.tla`) is a move's stop of a command that only waits. All
  of it is stopped where it stands before any of it ends (`Backgrounds.Cut`), so no script sees its
  client end and no run is canceled. It stands on the row and goes on after a restart the same way.

  It reads at start, at each cue of `intake`, when a notice is due, and each `interval:` while
  a command runs. Its places in `Intake`'s rows are stored, so a restart loses no row and tells
  nothing twice: a notice's key is the command's. A first start begins past the last row.

      iex> CodingAgentFramework.Backgrounds.reads().topics
      ["intake"]
      iex> CodingAgentFramework.Backgrounds.writes()
      ["backgrounds"]
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Backgrounds.{Cut, Cuts, Processes, Stop, Table, Tree}
  alias CodingAgentFramework.{Holder, Intake, Programs}
  alias CodingAgentFramework.Intake.Background
  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Store.{Queued, Skip}

  # Its names among the readers whose places `Intake` keeps, one per event it reads.
  @readers %{
    "PostToolUse" => "backgrounds",
    "Stop" => "backgrounds_stop",
    "SubagentStop" => "backgrounds_subagent_stop"
  }
  @settle 10_000
  @parked_bound 10 * 60_000
  @bound 60 * 60_000
  @longest_keep 24 * 60 * 60_000
  @why 500
  @interval 60_000
  @retry 30_000
  @keep 7 * 24 * 60 * 60_000
  @place_every 24 * 60 * 60_000
  @timeout 30_000
  # A stop's times, and how long its caller waits: more than all its rounds on a host that answers.
  @stop_grace 5_000
  @stop_pause 1_000
  @stop_poll 500
  @stop_rounds 3
  @stop_timeout 60_000
  # A cut's times: its wait until all of it stands still, and its look.
  @stop_still 10_000
  @stop_look 5_000
  # All of a `waiting/4`: one read of the host, and then the app's 5 s for each command, side by side.
  @waiting 10_000
  @cutting ~w(stilling cut)
  @stopping ~w(asked termed killed) ++ @cutting
  # A stop's list was built before it was posted, so it says nothing of a command that another
  # agent of the session started then. Its own agent's calls all came before it.
  @list_margin 5_000
  # `ps` gives a start in whole seconds, and may be one off. No call of a new process comes so soon.
  @start_margin 2_000
  # As long as `Intake` keeps a call's.
  @kept_command 500
  # A session lists its tools as it starts, so one from before a tool was added lacks it (F-918).
  @no_tool " If you do not have a tool named here, call `reload_tools` once."

  @doc """
  Starts the part. Options: `intake:` (the host's `Intake`, which stores its places),
  `intake_db:`, `db:` (the file of its own table), `agents:` (`Sessions.Agents`), `host:`,
  `programs:` and `holder:` (the host's), and `tell:`, a function of an agent's name, a text and
  `key:` and `wake:` that answers as `Mailbox.notify/4`.

  Optionally, in ms: `settle:` (#{@settle}: from a park to its quiet notice), `parked_bound:`
  (#{@parked_bound}: from a park to the notice that wakes), `bound:` (#{@bound}: from a command's
  start to the first time it is named), `interval:` (#{@interval}: between
  reads of the host while a command runs), `retry:` (#{@retry}: before an owed notice is told
  again, or a check that a busy store skipped runs again), `keep:` (#{@keep}: how long an ended command's row is kept) and
  `place_every:` (a day: between gives of its places). `notify:` is a function of one cue,
  `clock:` gives wall-clock ms, and `name:` is the process's, a `:via` name of the instance.

  For a stop, in ms: `stop_grace:` (#{@stop_grace}: from TERM to KILL), `stop_pause:`
  (#{@stop_pause}: between rounds of KILL) and `stop_poll:` (#{@stop_poll}: between its reads), and
  `stop_rounds:` (#{@stop_rounds}), the rounds of KILL. `caf_run:` is the path of the framework's
  `caf-run` file, without which no client is seen. `runs:` is a function of clients' callers,
  `"<pid> <start>"` each, that answers as `Runs.Follow.called/2`. `open_runs:` is one of the same
  callers that answers as `Runs.Open.callers/3`; without it no run is seen. For a cut, `mark:` is a
  function of the same callers that marks their runs as cut and answers as
  `Runs.Follow.mark_cut/2`; without it none is marked. `stop_still:` (#{@stop_still}) and `stop_look:`
  (#{@stop_look}) are its bounds in ms. `caf:` is the framework's own pid, this VM's by default on a
  local host. `cuts:` is the app's `{module, opts}` that says which commands only wait
  (`Backgrounds.Cuts`), nil by default.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  The background commands not known to have ended, oldest first: `agent`'s, or every agent's.
  Answers `{:ok, rows}`, `{:refused, :no_backgrounds}` or `{:unknown, reason}`.

  No rows does not mean that none runs: a command whose call's hook was not heard has no row until
  a `Stop` of its session lists it, and a `Monitor` of that kind has none at all.

  Each row has `agent`, `task` (what `TaskStop` takes), `kind`, `command`, `owner` (the
  subagent's `agent_id`, or nil for the session) and `owner_type`, `pid` or why it is `unread`,
  `started_at` and `parked_at`. `found` is `"call"`, or `"listed"` for a command known only from a
  `Stop`: its `owner` is not known, and `started_at` is when it was first listed. `left_at` is when
  its session's process was read gone while it ran on, or nil. No row says whether its command only
  waits: `waiting/4` reads that when asked. `looks_like` is `"wait"` when the text reads as a sleep or a
  waiting loop. It is for display only: nothing may be ended, or moved, because of it.

  `cancels_run` is true when the last look found a `caf-run` client below the command, so a stop
  of it ends that run too; nil when its process is not known. `stop` is where a stop of it is
  (`asked`, `termed` or `killed`), or a cut (`stilling` or `cut`), `"unknown"` when the last one left something running, or nil.

  `run` is what the last look read of the runs its clients asked for: `"open"`, `"unread"` (no
  answer), `"over"`, or nil while none was seen. `run_at` is when that last changed.

  `named` is how often it was named, 0 before the first, and `named_at` when last. At 2
  or more, a main session's command waits on the operator, whom no message reaches. `kept_until`,
  `kept_by` and `kept_why` are its last keep's, or nil.

      Backgrounds.running(backgrounds, "app-main")
      #=> {:ok, [%{agent: "app-main", task: "b12", kind: "bash", command: "mix test",
      #     owner: "a3f", owner_type: "general-purpose", pid: 4242, unread: nil,
      #     started_at: 1_795_251_600_000, parked_at: nil, looks_like: nil,
      #     cancels_run: false, stop: nil, found: "call", left_at: nil, named: 0,
      #     named_at: nil, kept_until: nil, kept_by: nil, kept_why: nil, run: nil, run_at: nil}]}
  """
  @spec running(GenServer.server(), String.t() | nil, keyword) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def running(backgrounds, agent \\ nil, opts \\ []),
    do: call(backgrounds, {:running, agent}, opts)

  @doc """
  Reads `Intake`'s new rows and the host now, and tells what is due. Answers `{:ok, %{read: n}}`,
  the rows it moved past.
  """
  @spec check(GenServer.server(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def check(backgrounds, opts \\ []), do: call(backgrounds, :check, opts)

  @doc """
  Keeps the background command `task` of `agent`'s session for `timeout:` ms, 24 h at most, `why:`
  in the caller's own words (at most #{@why} characters), for `by`. Until then no bound names it
  and no park of it wakes the agent. Bounds that pass meanwhile are named once after it. Nothing
  is ended by it, nor then. A second keep replaces the first. The caller checks that `by` may.

  Answers `{:ok, %{kept: task, until: ms}}`, `{:refused, {:bad, :timeout | :why}}`, `{:refused,
  :no_task}` when no such command is known to run, `{:refused, :no_backgrounds}` or
  `{:unknown, reason}`.

      Backgrounds.keep(backgrounds, "app-main", "b12", "app-main",
        timeout: 14_400_000, why: "the soak test runs until the evening")
      #=> {:ok, %{kept: "b12", until: 1_795_266_000_000}}
  """
  @spec keep(GenServer.server(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def keep(backgrounds, agent, task, by, ask) do
    {timeout, why} = {ask[:timeout], ask[:why]}

    cond do
      not (is_integer(timeout) and timeout in 1..@longest_keep) ->
        {:refused, {:bad, :timeout}}

      not (is_binary(why) and String.trim(why) != "" and String.length(why) <= @why) ->
        {:refused, {:bad, :why}}

      true ->
        call(backgrounds, {:keep, agent, task, by, timeout, why}, [])
    end
  end

  @doc """
  Ends the background command `task` of `agent`'s session, with every process of it, for `by`. The
  caller checks that `by` may. TERM goes to all of its process groups, and what still runs after 5
  s gets KILL, for at most three rounds. Each process is known by its pid and start time.

  | Answer | When |
  |---|---|
  | `{:ok, %{stopped: true, runs: runs, spared: spared}}` | It was signaled, and a read then found nothing of it |
  | `{:ok, %{gone: true}}` | Nothing of it ran; nothing was signaled |
  | `{:refused, :no_task}` | No such command is known to run |
  | `{:refused, {:no_pid, %{unread: why, works: :task_stop, by: agent}}}` | Its process is not known, as a `Monitor`'s never is. `TaskStop` by its agent ends it; `ask: true` sends the agent that ask |
  | `{:ok, %{asked: agent}}` | With `ask: true`, for such a command: the ask is stored and wakes the agent |
  | `{:refused, {:not_left, %{works: :task_stop, by: agent}}}` | With `left: true`, which an agent's own call has: its session still knows the command, so `TaskStop` ends it |
  | `{:refused, {:protected, spared}}` | The command's own process is a protected one; nothing was signaled |
  | `{:refused, {:stop, "stilling" \| "cut"}}` | A move cuts it now (`cut/6`), which a stop does not join |
  | `{:unknown, {:protected, spared}}` | It became a protected one after a signal, so it was not ended |
  | `{:unknown, {:left, processes}}` | They still run after the last KILL. `stop/5` may be asked again |
  | `{:unknown, reason}` | The host or the store did not answer, or `timeout:` (#{@stop_timeout} ms) passed. A stop under way goes on, and asking again joins it |

  `runs` has an entry for each `caf-run` client that ran below the command. `said` is `:canceled`
  only when the run's row holds the cancel, `:ended` when it had ended or ran on this host, below the
  command, and else `:not_known`. `id` is nil when no row names the client.

  **Never signaled**, nor what runs below them: an agent's own process, the framework, another
  recorded command, and a tmux or dtach server. `spared` names each one met: `pid`, `what` (`:agent`,
  `:caf`, `:command`, `:tmux` or `:dtach`), and a server's `socket` where `lsof` gives it.

  **`no_pid` never means that the command ended**: it may still run. On macOS a running command is
  `not_found` when its output file's path has a character that `lsof` escapes.

  **Not found**, so not ended: a process in a session of its own whose parent ended before a read
  saw it, as a daemon's. On macOS, which gives no session, that holds for one in a process group
  of its own. What the command asked of another service, such as a container, is not below it.

      Backgrounds.stop(backgrounds, "app-main", "b12", "operator")
      #=> {:ok, %{stopped: true, runs: [%{id: "run-7", said: :canceled}], spared: []}}
  """
  @spec stop(GenServer.server(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def stop(backgrounds, agent, task, by, opts \\ []) do
    request = {:stop, agent, task, by, Map.new(Keyword.take(opts, [:ask, :left]))}
    call(backgrounds, request, Keyword.put_new(opts, :timeout, @stop_timeout))
  end

  @doc """
  Ends the background command `task` of `agent`'s session for `by`, a move, where it stands: no
  process of it runs a trap or sees another one end, and its runs on other hosts go on. Each of its
  processes gets SIGSTOP. Once all are stopped, `look` is called with them (`Backgrounds.Cut.seen`),
  in a process of its own, and says whether the command still only waits: `:waits`, `{:works, why}`
  or `{:unknown, why}`. Then `mark:` marks its runs, and KILL ends it.

  | Answer | When |
  |---|---|
  | `{:ok, %{stopped: true, runs: runs, spared: []}}` | It was ended, as `stop/5` says it. A run that goes on is `:not_known` in `runs` |
  | `{:ok, %{gone: true}}` | Nothing of it ran |
  | `{:refused, {:works, why}}` | It goes on: every process that was stopped was sent a SIGCONT. `why` is the look's, or `{:not_stopped, processes}`, `{:stopped, processes}` when somebody else had stopped them, `{:protected, spared}`, `{:look, why}`, `{:ended, ids}` when a run it waited for had ended before the mark, `{:queued, ids}` when one waited for a host again, or why the host or the store did not answer |
  | `{:refused, {:stop, state}}` | A stop or a cut of it is on its row already |
  | `{:refused, :no_task}`, `{:refused, {:no_pid, works}}` | As `stop/5` |
  | `{:unknown, {:still, reason}}` | Some of it may stand still. Its row keeps that, and it is let go or ended at a later check, each `retry:` ms |
  | `{:unknown, {:left, processes}}` | They still run after the last KILL |
  | `{:unknown, reason}` | `timeout:` (#{@stop_timeout} ms) passed, or the part ended. The cut goes on |

      Backgrounds.cut(backgrounds, "app-main", "b12", "mover", fn _seen -> :waits end)
      #=> {:ok, %{stopped: true, runs: [%{id: "run-7", said: :not_known}], spared: []}}
  """
  @spec cut(GenServer.server(), String.t(), String.t(), String.t(), Cut.look(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def cut(backgrounds, agent, task, by, look, opts \\ []) when is_function(look, 1) do
    request = {:cut, agent, task, by, look}
    call(backgrounds, request, Keyword.put_new(opts, :timeout, @stop_timeout))
  end

  @doc """
  Which of the background commands `tasks` of `agent`'s session only wait, and for what, so a move
  may end them (`Backgrounds.Cuts` has the rules). Answers `{:ok, %{task => says}}`, `{:refused,
  :no_backgrounds}` or `{:unknown, reason}`:

  | `says` | When |
  |---|---|
  | `{:waits, on}` | It only waits for `on`, a map as `hold_wait` takes it |
  | `{:works, why}` | It is work: `:undeclared`, or `:declared` by the app; `:clients`, `{:run, state}` or `{:not_its_run, id}` when the framework's own check says no; `{:protected, spared}` |
  | `{:unknown, why}` | Not known, which holds a move as work does: `:no_task`, `{:no_pid, unread}`, `:ended`, or `{:cut, why}` when the app gave no answer |

  It reads the host once and asks the app of each command, all side by side, in the caller's process.
  `timeout:` (#{@waiting} ms) is for all of it, and a command with no answer by then is unknown.

  **The answer is old at once.** The command may take the end of its wait a moment later. So nothing
  is ended by it: `cut/6` stops the command first, and decides by its own look.

      Backgrounds.waiting(backgrounds, "app-main", ["b12", "b13"])
      #=> {:ok, %{"b12" => {:waits, %{"run" => "run-7"}}, "b13" => {:works, :undeclared}}}
  """
  @spec waiting(GenServer.server(), String.t(), [String.t()], keyword) ::
          {:ok, %{String.t() => Cuts.says()}} | {:refused, term} | {:unknown, term}
  def waiting(backgrounds, agent, tasks, opts \\ []) do
    ms = Keyword.get(opts, :timeout, @waiting)
    until = System.monotonic_time(:millisecond) + ms

    with {:ok, c, commands, none} <- call(backgrounds, {:waiting, agent, tasks}, timeout: ms),
         left = max(until - System.monotonic_time(:millisecond), 0),
         {:ok, says} <- if(commands == [], do: {:ok, %{}}, else: Cuts.waiting(c, commands, left)),
         do: {:ok, Map.merge(none, says)}
  end

  defp call(backgrounds, request, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    GenServer.call(backgrounds, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_backgrounds}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @timeout)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc "Asks for a read without waiting for it. Answers `:ok` at once."
  @spec cue(pid, map) :: :ok
  def cue(backgrounds, _cue \\ %{}) do
    send(backgrounds, :check)
    :ok
  end

  @doc "What it reads, for `Cues`: `Intake`'s rows."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(intake), cue: &cue/2}

  @doc "The topics of the cues it writes: `backgrounds`, with the ids of the rows that changed."
  @spec writes() :: [String.t()]
  def writes, do: ~w(backgrounds)

  @doc """
  `"wait"` when a command's text reads as a sleep or a waiting loop, else nil. For display only.

      iex> alias CodingAgentFramework.Backgrounds
      iex> for text <- ["exec </dev/null; sleep 60", "until test -f x; do sleep 1; done",
      ...>   "tail --pid=7 -f /dev/null", "mix test", nil], do: Backgrounds.looks_like(text)
      ["wait", "wait", "wait", nil, nil]
  """
  @spec looks_like(String.t() | nil) :: String.t() | nil
  def looks_like(command) when is_binary(command) do
    text = command |> String.trim() |> String.replace(~r/\Aexec\s*<\s*\/dev\/null\s*;\s*/, "")

    if text =~ ~r/\Asleep\s+\S+\z/ or text =~ ~r/\Auntil\s.*\bdo\b/s or
         text =~ ~r/\Atail\s(.*\s)?--pid[=\s]/s,
       do: "wait"
  end

  def looks_like(_none), do: nil

  # A stop's process is linked, so none outlives this part, and its crash is an answer.
  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, intake} <- IntakeTable.open(Keyword.fetch!(opts, :intake_db)),
         {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         {:ok, procs} <-
           Holder.Process.new(Keyword.fetch!(opts, :programs), Keyword.fetch!(opts, :holder)) do
      host = Keyword.fetch!(opts, :host)
      places = for {_, reader} <- @readers, p = IntakeTable.place(intake, host, reader), do: p

      s = %{
        intake: intake,
        db: db,
        procs: procs,
        host: host,
        owner: Keyword.fetch!(opts, :intake),
        agents: Keyword.fetch!(opts, :agents),
        tell: Keyword.fetch!(opts, :tell),
        settle: Keyword.get(opts, :settle, @settle),
        parked_bound: Keyword.get(opts, :parked_bound, @parked_bound),
        bound: Keyword.get(opts, :bound, @bound),
        interval: Keyword.get(opts, :interval, @interval),
        retry: Keyword.get(opts, :retry, @retry),
        keep: Keyword.get(opts, :keep, @keep),
        place_every: Keyword.get(opts, :place_every, @place_every),
        notify: Keyword.get(opts, :notify) || fn _cue -> :ok end,
        clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
        open_runs: Keyword.get(opts, :open_runs, &Map.new(&1, fn caller -> {caller, :over} end)),
        # The callers of each command's clients at this look, by its row's id, or `:unread`.
        callers: %{},
        past: if(places == [], do: IntakeTable.last_id(intake), else: Enum.min(places)),
        # The place `Intake` last stored, or nil before it took one.
        stored: nil,
        # Whether the host is to be read at this check, and the timer of the next look.
        look: true,
        timer: nil,
        # Each stop under way, by its row's id: its process and who waits for its answer.
        stops: %{}
      }

      {:ok, Map.merge(s, stop_opts(opts, procs)), {:continue, :read}}
    else
      {_, reason} -> {:stop, reason}
    end
  end

  defp stop_opts(opts, procs) do
    program = fn name ->
      case Programs.fetch(Keyword.fetch!(opts, :programs), name) do
        {:ok, path} -> path
        {:refused, _} -> nil
      end
    end

    own = if procs.holder.host.reach == :local, do: String.to_integer(System.pid())

    %{
      files: %{
        caf_run: Keyword.get(opts, :caf_run),
        tmux: program.(:tmux),
        lsof: program.(:lsof)
      },
      caf: Keyword.get(opts, :caf, own),
      cuts: Keyword.get(opts, :cuts),
      stop_with: %{
        runs: Keyword.get(opts, :runs, fn _callers -> {:unknown, :no_runs} end),
        grace: Keyword.get(opts, :stop_grace, @stop_grace),
        pause: Keyword.get(opts, :stop_pause, @stop_pause),
        poll: Keyword.get(opts, :stop_poll, @stop_poll),
        rounds: Keyword.get(opts, :stop_rounds, @stop_rounds),
        still: Keyword.get(opts, :stop_still, @stop_still),
        look_bound: Keyword.get(opts, :stop_look, @stop_look),
        mark: Keyword.get(opts, :mark, fn _callers -> :ok end)
      }
    }
  end

  # The place is given at once, after the start (F-739), so a prune before the first read keeps
  # every row past it.
  @impl true
  def handle_continue(:read, s) do
    send(self(), :check)
    Process.send_after(self(), :place, s.place_every)
    {:noreply, store(s)}
  end

  @impl true
  def handle_call({:running, agent}, _from, s) do
    Skip.call(s, fn ->
      rows = for row <- Table.open_rows(s.db, s.host), agent in [nil, row.agent], do: shown(row)
      {:reply, {:ok, rows}, s}
    end)
  end

  def handle_call(:check, _from, s) do
    Skip.call(s, fn ->
      {read, s} = check_now(%{s | look: true})
      {:reply, {:ok, %{read: read}}, s}
    end)
  end

  # Spec action Ask. The row says it before the host is read, so a restart goes on with it.
  def handle_call({:stop, agent, task, by, opts}, from, s) do
    Skip.call(s, fn ->
      row = open_row(s, agent, task)

      cond do
        row == nil ->
          {:reply, {:refused, :no_task}, s}

        opts[:left] == true and row.left_at == nil ->
          {:reply, {:refused, {:not_left, %{works: :task_stop, by: row.agent}}}, s}

        row.stop in @cutting ->
          {:reply, {:refused, {:stop, row.stop}}, s}

        is_map_key(s.stops, row.id) ->
          {:noreply, update_in(s.stops[row.id].from, &[from | &1])}

        row.pid == nil and opts[:ask] == true ->
          {:reply, ask_agent(s, row, by), s}

        row.pid == nil ->
          {:reply, no_pid(row), s}

        true ->
          fields = [stop: "asked", stop_by: by, stop_at: s.clock.(), stop_round: 0]
          s = write(s, row, fields)
          {:noreply, start_stop(s, Map.merge(row, Map.new(fields)), [from])}
      end
    end)
  end

  # `ScriptCut.tla`'s Ask. On the row first: a restart lets go what this one stopped.
  def handle_call({:cut, agent, task, by, look}, from, s) do
    Skip.call(s, fn ->
      case open_row(s, agent, task) do
        nil ->
          {:reply, {:refused, :no_task}, s}

        %{stop: stop} when stop != nil ->
          {:reply, {:refused, {:stop, stop}}, s}

        %{pid: nil} = row ->
          {:reply, no_pid(row), s}

        row ->
          fields = [stop: "stilling", stop_by: by, stop_at: s.clock.(), stop_round: 0]
          fields = [{:stop_found, nil} | fields]
          s = write(s, row, fields)
          {:noreply, start_stop(s, Map.merge(row, Map.new(fields)), [from], look)}
      end
    end)
  end

  # What the read needs. The caller reads, so neither the host nor the app holds this part.
  def handle_call({:waiting, agent, tasks}, _from, s) do
    Skip.call(s, fn ->
      guards = guards(s, Table.open_rows(s.db, s.host))

      {commands, none} =
        for task <- tasks, reduce: {[], %{}} do
          {commands, none} ->
            case open_row(s, agent, task) do
              nil ->
                {commands, Map.put(none, task, {:unknown, :no_task})}

              %{pid: nil} = row ->
                {commands, Map.put(none, task, {:unknown, {:no_pid, row.unread}})}

              row ->
                command = Map.take(row, [:task, :tool_use_id, :boot])
                more = %{known: known(row), guards: others(guards, row)}
                {[Map.merge(command, more) | commands], none}
            end
        end

      c = %{procs: s.procs, files: s.files, runs: s.stop_with.runs, cuts: s.cuts}
      {:reply, {:ok, c, commands, none}, s}
    end)
  end

  # Spec action Keep.
  def handle_call({:keep, agent, task, by, timeout, why}, _from, s) do
    Skip.call(s, fn ->
      case open_row(s, agent, task) do
        nil ->
          {:reply, {:refused, :no_task}, s}

        row ->
          until = s.clock.() + timeout
          s = write(s, row, kept_until: until, kept_by: by, kept_why: why)
          {:reply, {:ok, %{kept: task, until: until}}, s}
      end
    end)
  end

  # A stop's process asks these two: this part alone writes and reads its rows.
  def handle_call({:stop_store, id, fields}, _from, s),
    do: Skip.call(s, fn -> {:reply, :ok, write(s, %{id: id}, fields)} end)

  def handle_call(:stop_guards, _from, s),
    do: Skip.call(s, fn -> {:reply, {:ok, guards(s, Table.open_rows(s.db, s.host))}, s} end)

  @impl true
  def handle_info(:check, s) do
    Queued.take(:check)
    {:noreply, checked(s)}
  end

  def handle_info(:look, s), do: {:noreply, checked(%{s | look: true, timer: nil})}

  def handle_info(:place, s) do
    Process.send_after(self(), :place, s.place_every)
    {:noreply, Skip.tick(__MODULE__, %{s | stored: nil}, &store/1)}
  end

  def handle_info({ref, answer}, s) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, answered(s, ref, answer)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, s),
    do: {:noreply, answered(s, ref, {:unknown, {:exit, reason}})}

  # A stop's process says its end above. A closed port says one here too.
  def handle_info({:EXIT, _from, _reason}, s), do: {:noreply, s}

  defp open_row(s, agent, task) do
    rows = Table.open_rows(s.db, s.host)
    List.last(for %{agent: ^agent, task: ^task} = row <- rows, do: row)
  end

  defp no_pid(row),
    do: {:refused, {:no_pid, %{unread: row.unread, works: :task_stop, by: row.agent}}}

  defp start_stop(s, row, from, look \\ nil) do
    part = self()
    [command | stored] = known(row)
    {_, clients} = Stop.stored(row.stop_found)

    c =
      Map.merge(s.stop_with, %{
        procs: s.procs,
        files: s.files,
        command: command,
        boot: row.boot,
        stored: stored,
        clients: clients,
        spared: [],
        look: look,
        stop: row.stop,
        round: row.stop_round,
        store: &call(part, {:stop_store, row.id, &1}, []),
        guards: fn ->
          with {:ok, guards} <- call(part, :stop_guards, []), do: {:ok, others(guards, row)}
        end
      })

    cut = row.stop in @cutting
    task = Task.async(fn -> if cut, do: Cut.run(c), else: Stop.run(c) end)
    put_in(s.stops[row.id], %{ref: task.ref, from: from, cut: cut})
  end

  # A row that a busy store did not let it write goes on at a later check (`resume/1`), which reads
  # the host once more and says the same.
  defp answered(s, ref, answer) do
    case Enum.find(s.stops, fn {_id, stop} -> stop.ref == ref end) do
      nil ->
        s

      {id, %{from: from, cut: cut}} ->
        fields =
          case answer do
            {:ok, %{gone: true}} -> [stop: "gone"] ++ ended(s)
            {:ok, _} -> [stop: "stopped"] ++ ended(s)
            {:refused, _} -> [stop: nil, stop_found: nil]
            {:unknown, {:left, _}} -> [stop: "unknown"]
            # Some of it may stand still, so its row stays and `resume/1` goes on with it.
            {:unknown, _} when cut -> []
            {:unknown, _} -> [stop: "unknown"]
          end

        s = if fields == [], do: s, else: Skip.tick(__MODULE__, s, &write(&1, %{id: id}, fields))
        Enum.each(from, &GenServer.reply(&1, answer))
        s = %{s | stops: Map.delete(s.stops, id)}
        if fields == [], do: next_look(%{s | look: true}, s.retry), else: s
    end
  end

  # Spec action Recover: a stop on its row that no process runs.
  defp resume(s) do
    for %{stop: stop} = row when stop in @stopping <- Table.open_rows(s.db, s.host),
        not is_map_key(s.stops, row.id),
        reduce: s,
        do: (s -> start_stop(s, row, []))
  end

  defp ask_agent(s, row, by) do
    text =
      "#{by} asks you to end background command #{row.task} (`#{line(row.command)}`). The " <>
        "framework cannot: its process is not known (#{row.unread}). Call `TaskStop #{row.task}`."

    with {:ok, _} <- s.tell.(row.agent, text, key: key(row) <> ":stop", wake: true),
         do: {:ok, %{asked: row.agent}}
  end

  # The command itself, first, then what a stop of it stored.
  defp known(row) do
    {stored, _clients} = Stop.stored(row.stop_found)
    [%{pid: row.pid, start: row.proc_start} | stored]
  end

  # What no stop signals. Each has a pid and a start time from its own record, but for this VM.
  defp guards(s, open) do
    caf = if s.caf, do: [%{pid: s.caf, what: :caf}], else: []

    agents =
      for %{pid: pid, proc_start: start, name: name} <- Agents.processes(s.agents),
          do: %{pid: pid, start: Holder.Process.normal(start), what: :agent, agent: name}

    commands =
      for %{pid: pid} = row when is_integer(pid) <- open,
          do: %{pid: pid, start: row.proc_start, what: :command, agent: row.agent, task: row.task}

    caf ++ agents ++ commands
  end

  defp others(guards, row), do: Enum.reject(guards, &(&1.what == :command and &1.pid == row.pid))

  # A check a busy store skipped gives the state from before, so its rows are read again.
  defp checked(s) do
    s = Skip.tick(__MODULE__, s, &elem(check_now(&1), 1))
    if Skip.count(s).streak > 0, do: next_look(%{s | look: true}, s.retry), else: s
  end

  defp check_now(s) do
    rows =
      @readers
      |> Map.keys()
      |> Enum.flat_map(&IntakeTable.events(s.intake, s.host, &1, s.past))
      |> Enum.sort_by(& &1.id)

    s = Enum.reduce(rows, s, &%{take(&2, &1, decode(&1.data)) | past: &1.id})
    s = resume(s)
    s = if s.look, do: look(s), else: s
    {length(rows), store(s)}
  end

  # Spec actions Start and Learn: a tool call of a subagent says that it works again.
  defp take(s, %{event: "PostToolUse"} = event, data) do
    s = if data["agent_id"], do: park(s, event, data["agent_id"], nil), else: s

    case data["background"] do
      %{"task" => task} = started when is_binary(task) -> heard(s, event, data, started)
      _none -> s
    end
  end

  # What a stop does not list has ended. What it lists may have ended too, so a known process
  # is judged by its pid alone (`look/1`). A left command is in no list of the new process.
  defp take(s, event, data) do
    s =
      case data["background_tasks"] do
        tasks when is_list(tasks) ->
          listed = for %{"id" => id} <- tasks, do: id
          # Whose turn ended: nil is the session's own agent, as in a row's `owner`.
          stopped = if event.event == "SubagentStop", do: data["agent_id"] || :unsaid

          s =
            for %{pid: nil, left_at: nil} = row <- rows(s, event),
                row.task not in listed,
                reduce: s do
              s when row.owner == stopped -> write(s, row, ended(s))
              s when row.started_at + @list_margin < event.written_at -> write(s, row, ended(s))
              s -> s
            end

          listed(s, event, data, tasks)

        _unsaid ->
          s
      end

    if event.event == "SubagentStop" and is_binary(data["agent_id"]),
      do: park(s, event, data["agent_id"], event.written_at),
      else: s
  end

  # Nil ends the park of the subagent's commands.
  defp park(s, event, owner, at) do
    for %{owner: ^owner} = row <- rows(s, event), row.parked_at != at, reduce: s do
      s -> %{write(s, row, parked_at: at) | look: true}
    end
  end

  # Spec action Record: the call names the owner, also of a command that a `Stop` listed first.
  defp heard(s, event, data, started) do
    kind = if started["kind"] == "monitor", do: "monitor", else: "bash"

    fields = %{
      task: started["task"],
      owner: data["agent_id"],
      owner_type: started["agent_type"],
      tool_use_id: data["tool_use_id"],
      kind: kind,
      command: started["command"],
      output: started["output"],
      unread: unread(kind, started["output"]),
      found: "call"
    }

    case Enum.find(session_rows(s, event), &(&1.task == started["task"])) do
      nil -> add(s, event, fields)
      %{found: "listed"} = row -> %{write(s, row, named(row, fields)) | look: true}
      _heard -> s
    end
  end

  # A left command stays the session's: its subagent went with that process. One whose process no
  # look found is open again, as any command that was just started.
  defp named(row, fields) do
    fields = if row.left_at, do: Map.drop(fields, [:owner, :owner_type]), else: fields

    if row.pid,
      do: fields |> Map.drop([:output, :unread]) |> Map.to_list(),
      else: fields |> Map.put(:ended_at, nil) |> Map.to_list()
  end

  # Spec action Adopt, for a command with no record. The list also names commands that ended long
  # ago, so `judge/4` closes the row of one that no process is found for. One whose output file is
  # not known could never be found, so it gets no row.
  defp listed(s, event, data, tasks) do
    shells = for %{"id" => id, "type" => "shell"} = t <- tasks, is_binary(id), do: {id, t}
    known = if shells == [], do: [], else: Enum.map(session_rows(s, event), & &1.task)

    for {id, shell} <- shells,
        id not in known,
        output = Background.beside(data, id),
        reduce: s do
      s ->
        text = shell["command"]
        command = if is_binary(text), do: String.slice(text, 0, @kept_command)
        fields = %{task: id, kind: "bash", command: command, output: output, found: "listed"}
        add(s, event, Map.put(fields, :unread, unread("bash", output)))
    end
  end

  defp session_rows(s, event), do: Table.session_rows(s.db, s.host, event.session_id)

  defp add(s, event, fields) do
    case List.last(Agents.in_sessions(s.agents, [event.session_id])) do
      # No agent of this instance runs that session, so no one here owns the command.
      nil ->
        s

      agent ->
        row = %{
          host: s.host,
          agent: agent.name,
          session: event.session_id,
          session_pid: agent.pid,
          session_start: agent.proc_start,
          started_at: event.written_at
        }

        fields = Map.merge(row, fields)
        fields = if earlier?(event, agent), do: Map.merge(fields, left_now(s)), else: fields
        id = Table.add(s.db, fields)
        if id, do: s.notify.(%{topic: "backgrounds", ids: [id]})
        %{s | look: true}
    end
  end

  # Whether an earlier process of the session posted the hook, which was read only after the
  # agent's process was replaced.
  defp earlier?(event, %{proc_start: start}) when is_binary(start) do
    case Processes.started_ms(start) do
      nil -> false
      at -> event.written_at + @start_margin < at
    end
  end

  defp earlier?(_event, _agent), do: false

  # The command is the session's own now: its subagent went with that process.
  defp left_now(s),
    do: %{left_at: s.clock.(), owner: nil, owner_type: nil, parked_at: nil, own_told: nil}

  defp unread("monitor", _output), do: "monitor"
  defp unread("bash", nil), do: "no_output"
  defp unread("bash", _output), do: "not_read"

  defp rows(s, event),
    do: Enum.filter(Table.open_rows(s.db, s.host), &(&1.session == event.session_id))

  # Reads the host for the open commands, then tells what is due, and sets the next look.
  defp look(s) do
    Table.prune(s.db, s.host, s.clock.() - s.keep)

    case Table.open_rows(s.db, s.host) do
      [] ->
        next_look(%{s | look: false}, nil)

      open ->
        s = %{s | callers: %{}} |> processes(open) |> runs()
        s = Enum.reduce(Table.open_rows(s.db, s.host), s, &(&2 |> tell(&1) |> name(&1)))
        due = s.db |> Table.open_rows(s.host) |> Enum.flat_map(&(due(s, &1) ++ next_bound(s, &1)))
        next_look(%{s | look: false}, Enum.min([s.interval | due]))
    end
  end

  # A read that failed changes no row: a command is not ended because the host did not answer.
  defp processes(s, open) do
    outputs = for %{pid: nil, kind: "bash", output: "/" <> _ = file} <- open, uniq: true, do: file

    case Processes.read(s.procs, outputs, s.files) do
      {:ok, read} ->
        guards = guards(s, open)
        Enum.reduce(open, s, &judge(&2, &1, read, guards))

      {:unknown, reason} ->
        Logger.warning("Backgrounds could not read #{s.host}'s processes: #{inspect(reason)}")
        %{s | callers: for(%{cancels_run: 1} = row <- open, into: %{}, do: {row.id, :unread})}
    end
  end

  # Spec action Pass, its read: one ask for all the clients of this look, and none without a client.
  defp runs(s) do
    asked = for {_id, callers} when is_list(callers) <- s.callers, caller <- callers, do: caller
    read = if asked == [], do: %{}, else: s.open_runs.(Enum.uniq(asked))

    for row <- Table.open_rows(s.db, s.host),
        run = run(row.run, answer(s.callers[row.id], read)),
        run != row.run,
        reduce: s do
      s -> write(s, row, run: run, run_at: s.clock.())
    end
  end

  defp answer(nil, _read), do: :over
  defp answer(:unread, _read), do: :unread

  defp answer(callers, read) do
    answers = Enum.map(callers, &Map.get(read, &1, :unread))
    Enum.find([:open, :unread], :over, &(&1 in answers))
  end

  # `BackgroundOwner.tla`'s `RowAfter`. One read over stays so through a read with no answer, so
  # reads that fail now and then put no notice off for ever.
  defp run(_was, :open), do: "open"
  defp run("over", :unread), do: "over"
  defp run(_was, :unread), do: "unread"
  defp run(nil, :over), do: nil
  defp run(_was, :over), do: "over"

  # A stop under way says itself when its command has ended. One that left something running keeps
  # the row open until that has ended too.
  defp judge(s, %{pid: pid} = row, read, guards) when is_integer(pid) do
    tree = Tree.find(read, known(row), row.boot, others(guards, row))
    cancels = if tree.clients == [], do: 0, else: 1
    callers = for client <- tree.clients, do: "#{client.pid} #{client.start}"
    s = if callers == [], do: s, else: put_in(s.callers[row.id], callers)

    runs =
      if row.stop == "unknown",
        do: tree.found != [],
        else: Processes.runs?(read, pid, row.proc_start)

    changed = if cancels != row.cancels_run, do: [cancels_run: cancels], else: []
    changed = changed ++ left(s, row, read)

    cond do
      is_map_key(s.stops, row.id) -> s
      not runs -> write(s, row, ended(s))
      changed != [] -> write(s, row, changed)
      true -> s
    end
  end

  defp judge(s, row, read, guards) do
    case Map.get(read.leaders, row.output) do
      {:ok, held} ->
        fields = [pid: held.pid, proc_start: held.start, unread: nil, boot: Processes.boot(read)]
        judge(write(s, row, fields), Map.merge(row, Map.new(fields)), read, guards)

      {:none, "not_found"} when row.found == "listed" ->
        write(s, row, ended(s))

      why ->
        session_gone(s, row, read, why)
    end
  end

  # Spec action Adopt, for a command that runs on with its session's process gone.
  defp left(s, row, read) do
    if row.left_at == nil and gone?(row, read), do: Map.to_list(left_now(s)), else: []
  end

  # The process of a row with `left_at` was gone then, whichever one the row names.
  defp gone?(%{left_at: at}, _read) when is_integer(at), do: true

  defp gone?(%{session_pid: pid, session_start: start}, read),
    do: is_integer(pid) and is_binary(start) and not Processes.runs?(read, pid, start)

  # With no process of its own to read, a command counts as ended with its session's process.
  defp session_gone(s, row, read, why) do
    cond do
      gone?(row, read) ->
        write(s, row, ended(s))

      match?({:none, _}, why) and elem(why, 1) != row.unread ->
        write(s, row, unread: elem(why, 1))

      true ->
        s
    end
  end

  # Spec actions WakeFor and NotePark. A command first seen past the bound is told of once,
  # with the waking notice.
  defp tell(s, %{parked_at: at} = row) when is_integer(at) do
    now = s.clock.()

    cond do
      is_nil(row.woke) and at + s.parked_bound <= now and not kept?(row, now) ->
        text =
          parked(row, now) <>
            " It still runs #{minutes(now - at)} after the subagent ended its turn."

        told(s, row, text, [key: key(row) <> ":late", wake: true], woke: now, noted: now)

      is_nil(row.noted) and at + s.settle <= now ->
        told(s, row, parked(row, now), [key: key(row), wake: false], noted: now)

      true ->
        s
    end
  end

  # Spec action Adopt. The time counts from the row, so a restart does not start it again.
  defp tell(s, %{own_told: nil} = row) do
    now = s.clock.()
    at = own_since(row)
    key = key(row) <> if(row.left_at, do: ":left", else: ":own")

    if at && at + s.settle <= now,
      do: told(s, row, own(row, now), [key: key, wake: false], own_told: now),
      else: s
  end

  defp tell(s, _row), do: s

  # Since when a command counts as the session's own with no call that says so, or nil. With no
  # known process, it may have ended, so no one is told of it.
  defp own_since(%{left_at: at, pid: pid}) when is_integer(at) and is_integer(pid), do: at
  defp own_since(%{found: "listed", pid: pid} = row) when is_integer(pid), do: row.started_at
  defp own_since(_row), do: nil

  # Spec action Name. The row is marked once both notices are stored, so one owed is told again
  # with its key, which stores no second one of the other.
  defp name(s, row) do
    now = s.clock.()
    n = (row.named || 0) + 1
    key = "#{key(row)}:bound:#{n}"

    if nameable?(row) and name_at(s, row) <= now and not kept?(row, now) and
         sent?(s, row, row.agent, long(row, now), key: key, wake: false) and
         (n == 1 or parent_told?(s, row, now, key)),
       do: write(s, row, named: n, named_at: now),
       else: s
  end

  # A main session has no parent: the operator reads the row.
  defp parent_told?(s, row, now, key) do
    case Agents.get(s.agents, row.agent) do
      %{kind: "delegate", parent: parent} when is_binary(parent) ->
        text =
          "Background command #{row.task} (`#{line(row.command)}`) of your delegate #{row.agent} " <>
            "has run for #{minutes(now - row.started_at)}, as read at #{time(now)} UTC. If nothing " <>
            "needs it, `stop_background` with agent `#{row.agent}` and task `#{row.task}` ends it." <>
            run_said(row) <> @no_tool

        sent?(s, row, parent, text, key: key <> ":parent", wake: :news)

      _main ->
        true
    end
  end

  # A `Monitor` never has a known process. Any other command without one may have ended. One whose
  # run was last read open is not named.
  defp nameable?(row),
    do: row.run != "open" and (is_integer(row.pid) or row.kind == "monitor")

  defp kept?(row, now), do: is_integer(row.kept_until) and row.kept_until > now

  # When `row` is named next: `bound` after its start or its run's end, and after the last notice
  # `bound`, twice that, four times and so on (`BackgroundOwner.tla`'s `Due`).
  defp name_at(s, row) do
    from = (row.run_at || row.started_at) + s.bound

    if row.named_at,
      do: max(from, row.named_at + s.bound * Integer.pow(2, row.named - 1)),
      else: from
  end

  defp told(s, row, text, opts, fields),
    do: if(sent?(s, row, row.agent, text, opts), do: write(s, row, fields), else: s)

  # False when it is owed: it is told at a later look, under the same key.
  defp sent?(s, row, to, text, opts) do
    case s.tell.(to, text, opts) do
      {:ok, _} ->
        true

      {:refused, :no_mailbox} ->
        false

      {:unknown, _} ->
        false

      {:refused, reason} ->
        Logger.warning("Backgrounds could not tell #{to} of #{row.task}: #{inspect(reason)}")
        true
    end
  end

  defp key(row), do: "background:#{row.session}:#{row.task}"

  defp parked(row, now) do
    type = if row.owner_type, do: " (#{row.owner_type})", else: ""

    "Subagent #{row.owner}#{type} is parked, waiting on background command #{row.task} " <>
      "(#{process(row)}, `#{line(row.command)}`), started #{minutes(now - row.started_at)} ago, " <>
      "as read at #{time(now)} UTC. The subagent wakes when the command ends. Until then the " <>
      "command holds a move of this session. `TaskStop #{row.task}` ends it. If it only waits for " <>
      "a run, a job or a process, `hold_wait` waits in its place and holds no move."
  end

  defp own(row, now) do
    runs = "Background command #{row.task} (pid #{row.pid}, `#{line(row.command)}`) still runs, "

    if row.left_at,
      do:
        runs <>
          "as read at #{time(now)} UTC. The process your session had when it started is gone. The " <>
          "command counts as your own now, and holds no move. `TaskStop` does not know it. If " <>
          "nothing needs it, #{ends(row)}#{@no_tool}",
      else:
        runs <>
          "as read at #{time(now)} UTC. The framework did not hear its start, so it does not know " <>
          "which agent of your session started it. It counts as your own, and holds a move of this " <>
          "session until it ends. #{ends(row)}"
  end

  defp long(row, now) do
    "Background command #{row.task} (#{process(row)}, `#{line(row.command)}`) has run for " <>
      "#{minutes(now - row.started_at)}, as read at #{time(now)} UTC. If you need it, " <>
      "`keep_background` with task `#{row.task}`, a time and why stops these notices until then. " <>
      "If nothing needs it, #{ends(row)}" <> run_said(row) <> @no_tool
  end

  defp run_said(%{run: "over"} = row), do: " Its run was read over at #{time(row.run_at)} UTC."

  defp run_said(%{run: "unread"} = row) do
    " It asked for a run. Whether that waits or goes on is not known: no read of it was answered " <>
      "since #{time(row.run_at)} UTC."
  end

  defp run_said(_none), do: ""

  defp process(%{pid: nil} = row), do: "its process is not known: #{row.unread}"
  defp process(row), do: "pid #{row.pid}"

  defp ends(%{left_at: nil} = row), do: "`TaskStop #{row.task}` ends it."

  defp ends(row),
    do: "`stop_background` with agent `#{row.agent}` and task `#{row.task}` ends it."

  defp line(nil), do: "no command text"
  defp line(command), do: command |> String.split() |> Enum.join(" ") |> String.slice(0, 120)

  defp minutes(ms) when ms < 60_000, do: "under 1 min"
  defp minutes(ms), do: "#{div(ms, 60_000)} min"

  defp time(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M")

  # When the next notice of `row` is due, in ms. One due already was not taken: it is owed.
  defp due(s, %{parked_at: at} = row) when is_integer(at) do
    now = s.clock.()
    ats = [{row.noted, at + s.settle}, {row.woke, max(at + s.parked_bound, row.kept_until || 0)}]
    for {nil, due} <- ats, do: if(due <= now, do: s.retry, else: due - now)
  end

  defp due(s, %{own_told: nil} = row) do
    now = s.clock.()

    case own_since(row) do
      nil -> []
      at -> [if(at + s.settle <= now, do: s.retry, else: at + s.settle - now)]
    end
  end

  defp due(_s, _row), do: []

  # When `row` is named next, in ms. One due already was not taken: it is owed.
  defp next_bound(s, row) do
    now = s.clock.()
    at = max(name_at(s, row), row.kept_until || 0)
    if nameable?(row), do: [if(at <= now, do: s.retry, else: at - now)], else: []
  end

  defp next_look(s, ms) do
    if s.timer, do: Process.cancel_timer(s.timer)
    %{s | timer: if(ms, do: Process.send_after(self(), :look, ms))}
  end

  defp ended(s), do: [ended_at: s.clock.()]

  defp write(s, row, fields) do
    Table.update(s.db, row.id, fields)
    s.notify.(%{topic: "backgrounds", ids: [row.id]})
    s
  end

  defp shown(row) do
    row
    |> Map.take(
      ~w(agent task kind command owner owner_type pid unread started_at parked_at stop left_at
         named_at kept_until kept_by kept_why run run_at)a
    )
    |> Map.merge(%{looks_like: looks_like(row.command), found: row.found || "call"})
    |> Map.put(:named, row.named || 0)
    |> Map.put(:cancels_run, row.cancels_run && row.cancels_run == 1)
  end

  defp decode(data) when is_binary(data) do
    case JSON.decode(data) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp decode(_data), do: %{}

  # A place goes to `Intake` only after every row before it is taken. One it did not take stays
  # unstored and is given at the next read.
  defp store(%{past: past, stored: past} = s), do: s

  defp store(s) do
    stored =
      Enum.all?(@readers, fn {event, reader} ->
        match?({:ok, _}, Intake.place(s.owner, reader, event, s.past))
      end)

    if stored, do: %{s | stored: s.past}, else: s
  end
end
