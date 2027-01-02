defmodule CodingAgentFramework.Sessions do
  @moduledoc """
  One host's session lifecycle: starts, resumes and stops Claude Code sessions, each held by
  dtach with a viewer pane, and keeps a row for each in `CodingAgentFramework.Sessions.Table`,
  which it alone writes. A session runs in the directory it is given, or in a worktree of a
  project that its start checks, adds and sets up.

  The caller's supervision tree starts one `Sessions` per host, with no name, and gives it the
  host's `Programs`, its dtach directory, its tmux server, the host's `Registry` (one over every
  account) and the SQLite path:

      {:ok, sessions} = Sessions.start_link(programs: programs, dir: "/srv/caf/dtach",
        tmux: tmux, registry: registry, db: "/srv/caf/caf.db")
      {:ok, account} = Accounts.ready(accounts, "work")
      Sessions.start(sessions, "main", account,
        role: :parent, cwd: "/src/app", claude: claude, model: "opus", env: env,
        tool_timeout: 3_600_000)
      #=> {:ok, %{name: "main", pid: 4242, session_id: "…"}}

  A host that runs delegates also gives it its `Stream` and the framework home (`stream:`,
  `home:`).

  **A start** (`docs/design.md`, "The delegate protocol") writes its row first, as `starting`,
  with the socket name and the session's name, which are one name. Then it holds
  `ClaudeCLI.session/3`'s argv and environment through `Holder.Process.hold/4`, which writes the
  held program's record (its pid and start time) before it execs it, in the given directory,
  and opens a viewer pane (`dtach -a`, as `viewer_argv/3` answers) on the tmux server, tagged
  with the session as it opens: one row short, then grown, since Claude Code does not redraw
  for a viewer that attaches at its own size. A viewer that fails leaves the session running;
  its row's `viewer` says why. The start is confirmed when the account's `Registry` reads a
  session file with the session's name (`--name`) whose pid lives, and the socket is live. The
  pid comes from that file, since dtach does not report it. **A resume** is the same with
  `--resume <id>`.

  **One memory per checkout** (F-155). With `home:`, before each start or resume the account's
  memory of the cwd is linked to the home's one folder of it (`Sessions.Memory.link/3`), so a
  session on any account, a move's resume included, reads and writes the same memory; a start
  whose link is refused (both folders hold files, say) is refused `{:memory, reason}`.

  **The release.** An interactive start records, on its row (`release`), the Claude Code release
  its program is: what `<claude> --version` prints first, as in `2.1.322 (Claude Code)`, read
  before the row is written (F-113's new-4). `Screen` reads the session's screen as that
  release draws it, and the `Inlet` refuses a typed write to a session whose release is nil (not
  read) or has no reading. A headless session's is not read: nothing reads its screen. A read
  that fails (past its 5 s bound, a non-zero exit, a line that names no release) leaves the
  release nil, and with `inlet:` the start reads it again at each check while it waits, one
  read at a time in a task (F-410, `Dialog.tla`'s ReadRelease), since its pane, and so a
  startup dialog on it, is read only by the release. One still not read at the deadline makes
  the row `unknown`, reason `release`, never `orphan`: its pane may show a dialog no one read.
  A read that answers after that is still written on the row, so the next read of its pane
  finds the dialog. The row keeps the launch's `claude` path (F-424), so a release still nil
  after the call, a running row's or an unknown one's, even after a restart of `Sessions`, is
  read again at its settle, and a running row's on each look interval too (F-426), one read per
  name at a time in a task.

  **An interactive start's prompt** (`prompt:`, F-137: `Mailbox`'s `launch` transport) is
  written to `<dtach dir>/<name>.prompt`, and the hold runs `ClaudeCLI.prompted/5`, which reads
  it into the last argument, after `--`, and removes it; a prompt over `ClaudeCLI.prompt_max/1`
  bytes for the host's operating system (`Programs.os/1`) is refused, as is any prompt on a host
  whose limit is not known. Claude Code runs it as the session's first turn; `Mailbox` sends a
  longer first row as a pointer to its file.

  **A startup dialog** (F-140, `model/tla/Dialog.tla`). Before its first turn an interactive
  session may show the folder trust dialog, then the external imports dialog, or a numbered
  menu no rule names (an onboarding menu on a new account, say: kind `:start_menu`, F-203,
  which the callback is never asked, so a person answers it; several one after another, each
  its own read, F-206), or a dialog for each directory of `--add-dir` no trust mark covers
  (kind `:add_dir`, F-1097, each its own read too); none sends a hook event, and no
  session file exists while one is shown. With `inlet:`, an interactive
  start reads its pane (`Inlet.look/4`) at each check while it has no session file. A startup
  dialog makes the row `dialog`, with the dialog (`Sessions.Dialog`), and a cue. The trust
  and imports dialogs of a folder the operator's rule names (F-286, F-313), a worktree the
  start made or a main session's checkout the app configured (`trusted: :checkout`, the row's
  `trust`), are pressed by the framework itself, "Yes, I trust this folder" and "Yes, allow
  external imports", before any callback: each an act in `Acts` by actor `framework`, with the
  rule and the folder in its detail, checked as any press, and the start goes on to its
  confirm. Any other folder's trust and imports dialogs, a start's menu, and an added
  directory in any folder, are the app's or a person's. The app's `dialog:` callback is asked once per kind: `{:answer, label}` presses that option, and
  `:ask`, the default, leaves it to a person: the start answers `{:unknown, {:dialog, kind}}`
  at once, and the row waits, through the start's deadline and a restart, until
  `answer_dialog/5` presses an option. Each press is an act in `Acts` (F-144), marked on the
  row before it goes, checked by the `Inlet` (`Inlet.choose/5`) in a task whose answer comes
  back as a message, and never made twice: a press a restart cut is `cut`, and only a person's
  clear (`clear_dialog/4`) lets it be made once more. A person gives up a start on a dialog by
  `stop/3`, and the operator ends a main session waiting on one by `end_main/3` (F-231): the
  trust dialog's exit option is pressed, as a person's answer is, else (any other dialog, an
  added directory among them) SIGTERM goes to its held
  program's record. While a row waits, its pane is read
  every `look:` ms and at each cue: the next dialog becomes the row's, and once the session
  file names the process the row is `running`, as a start's confirm makes it. A start whose
  process exits on a dialog ("No, exit") is `stopped`.

  **A menu on a running screen** (F-198, `model/tla/Menu.tla`). Claude Code may draw a numbered
  menu no rule names over a running session (`Screen`'s kind `:menu`), with no hook event. With
  `inlet:`, each `running` interactive row's pane is read every `look:` ms, in a task, one read
  per name at a time: a menu read becomes the row's `menu` (`Sessions.Menu`), with a cue, and a
  screen with no menu takes it away, so `Prompts` shows it as a `dialog` prompt while the
  screen shows it. Nothing answers it but a person (`answer_menu/5`): no default, no deadline.
  The answer is an act in `Acts`, marked `pressing` before its press goes, and the `Inlet`'s
  press is checked and read back: the marker on the label before Enter, or Escape for `esc`. A
  press sent or unknown is never made again; a restart makes a `pressing` one `unknown`.

  **A compaction** (F-884, `model/tla/Compaction.tla`). The same read of the pane keeps the row's
  `compacting` (`Sessions.Compaction`), so no pane is read more: written with a cue when the
  spinner of a compaction comes or goes. A look that failed makes a running one unknown, never
  ended, and so does a restart.

  **A screen nobody can read** (F-1095, `model/tla/Inlet.tla`'s LookUnread). When two such reads in
  a row find the screen unrecognized while the session file waits at a dialog with no card, the
  row's `unreadable` prompt opens, with no message typed (`Sessions.Unread`). It is the prompt
  that `unreadable/3` opens for `Mailbox`, so an agent has one. It closes at a look that reads the
  screen, or that finds the file no longer waiting.

  **A delegate** (role `:delegate`) runs headless ("Headless delegates"): after its row, which
  keeps the session id the framework chose, `Stream.follow/5` makes its directory and FIFO under
  `<home>/streams/<session id>/`, then `ClaudeCLI.headless/2`'s argv is held inside
  `ClaudeCLI.wrapper/4` on the FIFO the follow answered, `Stream.held/3` tells `Stream` the
  process was held, and its viewer is a pane running `tail -F` of its event log (the
  renderer is a later unit; `-F` waits for a log the wrapper has not opened yet; again
  `viewer_argv/3`'s answer). Its start is confirmed when `Stream` has read a `system`/`init`
  naming the session id while the socket is live and the held program's record names a
  process that runs with its pid and start time. The record is written before the program
  starts, so the init comes after it. A resume
  follows the same log again, from the offset `Stream` saved. `prompt:` is not read. Claude
  Code 2.1.322 writes the init only after it read its first line (F-152), so a delegate's
  launch carries that line, `first: %{uuid, text}` (the row `Mailbox` marked for this start),
  and the start writes it through `Stream` right after the hold, before it waits for the init;
  a write refused is not made again, and the start waits for its deadline. A delegate whose
  start is never confirmed is stopped by `stop/3` as a start on a dialog is: SIGTERM to its
  held program's record; the start then answers `{:refused, :stopped}` once the process is
  gone and its socket dead, and the row is `refused`, reason `stopped`.

  **A worktree** (`docs/design.md`, "The worktree"; `Start.tla`'s `Checked`, `Added`,
  `SetupStarts` and `SetupEnds`): a launch with `worktree: %{project: project, branch: branch}`
  runs at `<home>/worktrees/<project>/<name>`, which its row keeps as `cwd`. A start whose path
  another row that has not ended holds is refused before its row is written. After the row, a
  task linked to `Sessions` reads `git worktree list` and `git status` (`Sessions.Worktree`),
  adds the tree when the path is free, reads the list again (it, not the add's exit status,
  says what the add did), and runs the project's setup in it, each command through `Shell` with
  the host's reaper, so `Sessions`' death ends them. Then the start holds and waits as above.
  The row's deadline covers the setup's. git runs with an empty environment, the setup with the
  project's. A row that ends, refused as interrupted after a restart too, keeps its worktree, and
  its `worktree` says `kept` until its main releases it (`release_worktree/3`, F-640). A start
  of the name after its own `ended` row takes that tree as it is; a branch listed at another
  path refuses the start `{:worktree, {:branch_in, path}}`.

  **A stop** (`docs/design.md`, "Ending a session"; `Start.tla`'s `StopAsked`) of an interactive
  session reads the account's `Registry` and sends SIGTERM to the process the row names, by its
  pid and start time (`Holder.Process.signal/4`), only once the session file of that process
  says `status: "idle"`; any other status is refused as `{:not_idle, status}`, a move's before its
  row says `stopping` (F-1086). Claude Code then
  keeps its transcript, fires `SessionEnd` with reason `other`, and exits 143 (F-114). A process
  already gone is sent nothing. Then the stop waits until that process is gone, judged by
  `{pid, procStart}` (`Holder.Process.liveness/3`), never by name, and its socket is dead, so a
  resume after the answer is never refused `{:live, name}`. The idle read waits, in the same
  step, until no `Mailbox` row to the session is `sending` (`open_to:`). A delegate's stop
  writes `end_session` through `Stream` instead, once no `Mailbox` row to it is open, and its
  turn is `Stream`'s row's, not the caller's: `Stream` refuses the end while a turn runs or a
  message has not gone in. An interactive session's start puts `Intake`'s waiter hook into its
  launch overlay (`waiter:`).

  Each call answers `{:ok, …}`, `{:refused, reason}` or `{:unknown, reason}` within its
  `:timeout` (30 s by default, plus the hold's and the viewer's own bounds). Nothing is retried:
  a start that is not confirmed in time answers `{:unknown, :no_session_file}` (a delegate's,
  `{:unknown, :no_first_event}`), and its row says `unknown` with that reason. A hold that answers unknown still waits for the file. A stop whose
  process is alive at its deadline answers `{:unknown, {:no_exit, sent}}` and leaves the row
  `stopping` with reason `no_exit`: `Recoveries` ends that process by its pid and start time
  (`ends_owed/2`). A person's end whose caller was told `{:unknown, :deadline}`, and whose late
  write a restart lost, gets reason `end_cut` at the next settle, for `Recoveries` too, when its
  session reads idle (F-951). A delegate's whose `end_session` was written gets `no_exit` then.
  One whose process is gone while its socket is still live answers
  `{:unknown, {:socket_live, sent}}`, and the row, reason `socket_live`, waits for the next
  settle. `sent` is what the end's TERM or `end_session` answered.

  On a host whose `scope` is `:systemd_user`, a stop then ends what the session left in its scope
  before it answers (F-1016, `model/tla/Scope.tla`), in a task
  (`Holder.Process.empty_scope/3`), so other calls are answered meanwhile. One whose scope is not
  gone at its deadline answers `{:unknown, {:left, left}}`, with the unit, how many processes are
  in it, up to five pids and a text (`says`). The row stays `stopping` with reason `left`. A
  settle tries again after 5 s, then after twice the gap before, up to a minute. Only an empty
  scope ends the tries: a process no signal ends keeps the row `stopping`, in sight. On any
  other host nothing is read.
  `Sessions` itself never kills: its one signal is the stop's TERM. The row keeps the start's or stop's deadline in wall-clock time
  (the `clock:` option), so a restart does not move it. A start may wait in `Sessions`' mailbox
  after its caller gave up; one taken past the caller's deadline it carries
  (`:caller_deadline`) answers `{:refused, :caller_gone}` and makes nothing (F-166).

  **Rows with no call under way** are settled as `model/tla/Start.tla` does, when `Sessions`
  starts, at a starting row's deadline, and at each `Registry`, `Stream` or `TmuxSampler` cue
  that `cue/2` hands it. A socket ends apart from its process: dtach removes it a moment after
  the process exits, and a dtach killed hard leaves it stale while the process may run on.
  "Confirmed" is a delegate's first event and recorded pid, as above; "unheld" is a dead socket
  while the session file (a delegate's recorded pid) names a live process:

  - `starting` (left by a restart): `running` when confirmed; past its deadline, `orphan` for a
    live socket whose pane was read with no startup dialog on it (with the held program's
    record; a pane not read, or not recognized, is `unknown`) or an unheld process (reason
    `unheld`, with
    the file's pid and start time, or a delegate's record), and `refused{interrupted}` for a
    dead socket otherwise;
  - `unknown`: `running` when confirmed, `orphan` when unheld, `stopped` when its socket is
    dead otherwise;
  - a headless row whose process runs without the hooks or MCP servers its launch passed
    (`Sessions.StartCheck`, F-893) is never confirmed `running`: it is an `orphan` with reason
    `{:hooks_off, release}` or `{:servers_missing, names}`, which stays once it is `stopped`, and
    its start or resume is refused with that reason;
  - `stopping`: `stopped` when its process is gone by pid and start time, its socket is dead
    and its scope is empty; when it lives, `running` after a restart, but a late stop
    (`no_exit`) and a cut end (`end_cut`) stay for `Recoveries`, and a cut end is `running` again once a turn is
    read;
  - `running` (its process exited by itself, a crash or a kill): `stopped` with reason
    `exited` once its process is gone by pid and start time and its socket is dead, so its
    name can be resumed. A pid another program took counts as gone;
  - `orphan` (F-118): `stopped` with reason `ended` the same way, once `Recoveries` ended its
    process or it exited, so its name is free again.

  A read that fails decides nothing; the row waits for the next read. A settle of a `running`
  row that decides nothing for that reason (the `ps` or the socket read failed, or the socket
  lives although the process is gone) says so in one `Logger.debug` line naming the row and
  what it saw, so a row that stays `running` shows why. A name whose row is
  `unknown`, `orphan`, `starting` or `stopping` is refused to a new start: its process may live.

  **The agent row** (`docs/design.md`, "The parts"): each row is one agent of the tree, of kind
  `main` or `delegate` (a launch's `kind:`, by default `:delegate` for role `:delegate` and
  `:main` otherwise), with its `parent:` (a delegate's main session, which it must name; a main
  session names none) and its `project:` (a worktree's, or the launch's). A resume keeps the
  row's. `Mains` names each project's main sessions (`declare/4`), each written `declared`
  when it has no row. A delegate that is done for good is `ended` (`ended/3`, which
  `Delegates` asks once its report went in). Other parts read the rows only through
  `CodingAgentFramework.Sessions.Agents`: the tree, and what each status means.

  After each write it calls `notify` with `%{topic: "sessions:<host>", ids: [id]}`, a cue that
  names rows, never their data; the `Tracker` reads the rows by `Sessions.Table.meta/0`.
  """

  use GenServer

  alias CodingAgentFramework.Store.{Queued, Skip}

  require Logger

  alias CodingAgentFramework.{ClaudeCLI, Holder, Programs, Registry, Shell, Stream, Tmux}
  alias CodingAgentFramework.{Accounts, Acts, ClaudeCLI.Options, Inlet, Intake, Store}
  alias CodingAgentFramework.Transcripts

  alias CodingAgentFramework.Sessions.{
    Agents,
    Calls,
    Dialog,
    Limit,
    Memory,
    Menu,
    Share,
    StartCheck
  }

  alias CodingAgentFramework.Sessions.Table
  alias CodingAgentFramework.Sessions.{Compaction, Tree, Turn, Unread, Worktree}

  @timeout 30_000
  # The statuses of a row no process of which lives.
  @free Table.free()
  # Each short git command of a worktree. The add has bounds of its own (`Tree.bound/1`).
  @git 10_000
  # The fetch of the remote trunk before a new branch's add, which reaches over the network.
  @fetch 60_000
  # The physical path of the worktrees' root, made first; `$2` is mkdir.
  @root ~S("$2" -p -- "$1" && cd -- "$1" && pwd -P)
  # A read of a row, which waits only for a start's own steps ahead of it in the queue.
  @read 5_000
  # The hold's, the follow's and the viewer's own bounds, past the confirmation's.
  @slack 30_000
  # Each call to Stream, within a call of Sessions.
  @stream 5_000
  # `claude --version` at an interactive start.
  @version 5_000
  # One `lsof` that lists every process's working directory: the tidy pass's read on macOS.
  @lsof 30_000
  # F-809: how long a tidy pass put off waits before it tries again, by default.
  @tidy_retry 60_000
  # F-953: the gap before the first repeat of the cue of an end owed, and the longest one.
  @end_cue {30_000, 600_000}
  # How long a stop's scope is not empty before it is told (`stops_left/2`): past the 90 s that
  # systemd gives a scope started with no stop bound.
  @left_told 120_000
  # F-964: the gap before a row past its deadline is read again, and the longest one.
  @wake {5_000, 60_000}
  # F-1097: how often a trust mark refused for the lock another writer holds is tried again, and
  # the ms before each. Claude Code holds the lock for one read and one write of its file.
  @mark_again {4, 250}
  # F-1016: the stop bound of an agent's scope. systemd kills what ignores its TERM that long. It
  # is below the 15 s a settle gives `systemctl stop` (`Holder.Process.settle_scope/3`).
  @scope_stop 10_000
  # The held program starts in the session's directory; `$0` is the directory.
  @cd ~S(cd -- "$0" && exec "$@")
  # The actor of an answer the app's `dialog:` callback gives, in `Acts`.
  @app "app"
  # The actor of the trust dialog's press the operator's rule makes (F-286), and the rules.
  @framework "framework"
  @rules ~w(worktree checkout)
  # What every delegate's settings say unless the account's file or its own options do (F-200).
  @delegate_settings %{"includeGitInstructions" => false}

  # Each role's `--permission-mode` (F-227): pinned, not the account's own default, so a run
  # reads the same whatever the account was set to. As 2.1.322 ran before: a main and an
  # interactive delegate in `auto` (the classifier decides), a headless delegate in `manual`
  # (its requests reach the inbox). The `permission_modes:` option replaces any of them.
  @permission_modes %{main: "auto", interactive: "auto", headless: "manual"}

  @doc """
  The `--permission-mode` of a `role`, with the ones an app's config gives over the defaults.

      iex> CodingAgentFramework.Sessions.permission_mode(:headless, %{})
      "manual"
      iex> CodingAgentFramework.Sessions.permission_mode(:headless, %{headless: "auto"})
      "auto"
  """
  @spec permission_mode(:main | :interactive | :headless, map) :: String.t()
  def permission_mode(role, given), do: Map.merge(@permission_modes, given)[role]

  @type outcome(ok) :: {:ok, ok} | {:refused, term} | {:unknown, term}

  @doc """
  Starts a `Sessions` and adopts or ends the rows a previous one left `starting`. Options:
  `programs:` (naming dtach, sh, env, rm, ps, kill, sleep and tail), `dir:` (the dtach directory),
  `tmux:` (the host's tmux server, for the viewers), `registry:` (the host's `Registry`), `db:`, and optionally `stream:`
  and `home:` (the host's `Stream` and the framework home, for delegates and worktrees),
  `reaper:` (the host's `Shell.Reaper`, for worktrees; `programs:` then names git and mkdir),
  `inlet:` (the host's `Inlet`, which reads an interactive start's pane and presses an answer
  to its startup dialog; `programs:` names cat for an interactive start's prompt), `press:`
  (required with `inlet:`: the `timeout:` each of this process's presses passes the `Inlet`,
  `Inlet.press_timeout/1` of `Inlet.press_bound_at/2` of the `Inlet`'s own `see:` and its tmux
  server's bound, as the tree computes it for every caller of a press, F-828b; with an `Inlet`
  and no `press:` the start stops `{:bad, :press}`), `intake:` (the host's `Intake`, told which call
  a press refused, `Intake.refused_by_press/5`; none by default, and then no call is marked), `dialog:`
  (the app's callback for a startup dialog, `fn kind, options -> {:answer, label} | :ask end`,
  by default `Sessions.Dialog.ask/2`: ask a person), `look:` (ms between reads of a pane that
  waits on a person, and of each running interactive row's for a menu, default 5 000),
  `end_cue:` (`{first, most}`, the ms before the first repeat of the cue of an end owed, and the
  longest gap, to which it doubles; default 30 000 and 600 000, F-953),
  `permission_modes:` (each role's `--permission-mode`, `%{main:, interactive:, headless:}`,
  over the default `auto`, `auto`, `manual`, F-227),
  `nice:` (each kind's CPU niceness, `%{main: n, delegate: n}`, 0 to 19: an agent's program
  starts at it, under `Holder.Process.hold/4`'s `nice:`, so its pid is the one recorded and
  everything it runs inherits it; a kind left out runs at what the host's launcher runs at,
  F-312; `programs:` then names nice),
  `notify:`, `size:`
  (the viewer's `{columns, rows}`, default `{200, 50}`), `poll:` (ms between reads while a call
  waits, default 200), `clock:` (a function answering wall-clock ms, for the deadlines), and,
  `on_hosts:` (what agents on other hosts need of a start here, F-891; default nil, none. `here:`, `fn db, name -> :ok |
  {:refused, reason} end`, marks a name as one of this host in the transaction that writes the row of a start or a
  resume, or the fields of a move; it refuses one that an agent on another host has. `tell:` gets the name once that
  is stored, and `:all` as this process starts, since the last one may have died between the two),
  `acts:` (the instance's `Acts`: each start and
  resume is a row there, actor `sessions:<host>`, written before the agent row and settled by
  the call's answer, `Acts.answered/4`; a start whose row cannot be written is refused
  `{:acts, answer}`), `uses:` (what uses a worktree besides its agent, for the sweep:
  `sweep/3`), `copies:` (a swept tree's copies on the hosts, `sweep/3`), `heavy:`,
  `projects:`, `tidy:`, `tidy_cap:` and `tidy_retry:` (the tidy pass, `tidy/2`: `tidy: :ends`
  runs a pass, not dry, at each sweep asked, after the queue; `:asked`, the default, only when
  called; `tidy_cap:` the trees one pass reads, default 20; and `tidy_retry:` the ms a pass put
  off by a held heavy lease or a busy store waits, default 60 000, F-809), `wake:` (`{first,
  most}`: the ms before a start or a stop past its deadline is read again when a read of it got no
  answer, doubled up to `most`, default `{5_000, 60_000}`, F-964), `mark_again:` (`{times, ms}`:
  how often a start tries a trust mark again that another writer's lock refused, and the ms
  before each, default `{4, 250}`, F-1097; the start's `timeout:` counts on meanwhile, and the
  other callers are answered), `launch_env:` (`fn name, project ->
  [{variable, value}] end`: the variables an agent's start or resume adds to its environment
  after the launch's own, `project` the agent row's or nil; none by default, F-705), `ran_on:`
  (`fn name, session_id -> [account] end`: the accounts a conversation was on by what the app
  stored, asked at the start for each live row that kept none, F-1066), and,
  where the app runs `Mailbox` and `Intake`:

  - `open_to:`, `fn name, :open | :sending -> {:ok, ids} end`, the ids of the `Mailbox` rows to
    `name` that are open, or only `sending`, as `Mailbox.open_to/3` answers them; a stop reads
    it (`stop/3`);
  - `logged_out:`, `fn account, :expired | :logged_out, session_id -> :ok | refusal end`,
    as `Logins.lost/4` answers with the session as its `session:` (F-857): called once a look
    reads a running row's screen logged out (F-563, `Login.tla`'s Read), from the look's
    task. The row records the line (`Agents.logged_out/1`) once it answered `:ok`, and is not
    asked again until a look reads anything else;
  - `pane_login:`, `fn account, session_id -> answer end`, as `Logins.pane_login/4` answers:
    called from the look's task once a look reads that a person's `/login` in the row's pane
    succeeded (the screen's `login: :success`, F-857, `Login.tla`'s PaneRead), once for that
    line. An unknown answer does not count, so the next look calls again. A look that reads
    the screen without the line lets a new line call again;
  - `waiter:`, `%{port: port, secret_file: path}`, `Intake`'s port and the path of its secret's
    file (`Intake.secret/1`), which the hook's command reads when it runs: an interactive
    session's start puts the waiter hook (`Intake.waiter_hook/5`, with the host's sh and curl)
    into its launch overlay, beside the account's hooks, so `Mailbox` delivers to it
    ("Delivery into a main session"). `programs:` then names curl.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The bound of a call that waits on one press (`answer_dialog/5`, `answer_menu/5`,
  `press_limit/3`, and a stop's exit press), from the `timeout:` the press goes with
  (`Inlet.press_timeout/1` of `Inlet.press_bound_at/2`, F-249): that timeout, and a margin of
  5 000 for this process's calls ahead of it and its reply (F-245). Each caller holds the
  `timeout:` as `press:`, the tree's, and asks this process nothing first (F-828, F-828b).
  Pure.

      iex> CodingAgentFramework.Sessions.press_wait(88_560)
      93560
  """
  @spec press_wait(pos_integer) :: pos_integer
  def press_wait(press) when is_integer(press) and press > 0, do: press + @read

  # F-828: a call that waits on a press, under the press bound its caller holds (`press:`, the
  # tree's, `Inlet.press_timeout/1` of `Inlet.press_bound_at/2`), never asked of this process
  # first: a busy `Sessions` would make that ask the call that times out. The call waits the
  # time this process has to take it (`timeout:`, default 5 000) and the press (`press_wait/1`).
  # It carries the caller's deadline, so a press taken past it presses nothing.
  defp press_request(sessions, message, opts) do
    case Keyword.get(opts, :press) do
      press when is_integer(press) and press > 0 ->
        take = Keyword.get(opts, :timeout, @read)
        call(sessions, {:press, opts[:caller_deadline], message}, take + press_wait(press))

      _ ->
        {:refused, {:bad, :press}}
    end
  end

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `sessions:<host>`, and `owed:<host>` while a row owes an end
  (`ends_owed/2`).
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(sessions:* owed:*)

  @doc """
  Starts session `name` on `account` (from `Accounts.ready/2`). `launch` holds `role:` and
  `cwd:` (an absolute path) or `worktree:` (`%{project: project, branch: branch}`, with the
  project as `Sessions.Worktree.project/1` reads it; `cwd:` is then not read); the agent row's
  `kind:`, `parent:` and `project:` (the module doc's "The agent row"; a delegate with no parent
  is refused `{:missing, :parent}`, a main session with one `{:bad, :parent}`); and
  `ClaudeCLI.session/3`'s `claude:`, `model:`, `effort:`, `env:`, `tool_timeout:`, `prompt:` and
  `mcp:` (the agent's own MCP config), and `options:`, kept on the row with the model and the
  effort (`--effort`, a main session's and a delegate's alike, nil for none, F-346), each of
  which a resume that names none takes again and one that names another writes anew
  (`Delegates` also keeps a delegate's effort and names it at each resume); the row's effort is
  the launch's (`effort_source` `launch`) until the session's status line reads one, which it
  then follows (`status_line`, F-347; see `cue/2`); a
  delegate's settings overlay, written at every
  start, has `includeGitInstructions: false` under its own settings, which a main session's does
  not (F-200); and `meta:`, a map of the app's own keys kept on the row (refused `{:bad, :meta}`
  otherwise, `Table.meta_text/1`), which any start that names none keeps from the row (F-154);
  and a main session's `title:` (`ClaudeCLI.title/1`, refused `{:bad, :title}` before any row,
  and on a delegate), its display title in `--name` and `--remote-control` in place of `name`,
  kept on the row, and which any start or resume that names none keeps from the row, as
  `meta:`. The name stays the agent's address. The start is confirmed by the session file of the
  process the hold's record names, whatever name Claude Code gave it (F-427b); with none, one
  with the launch's name only when its process is the record's child and no other row's, never
  the file of a session that holds the name; with no record read yet, none. At each `Registry`
  cue the row takes that file's `name` and `nameSource` (`session_name`, `name_source`), and a
  main session's title follows the name while `ClaudeCLI.title/1` takes it, so a resume launches
  under the name Claude Code showed. A main session's `trusted: :checkout` says its `cwd:` is the checkout
  the app configured for it (F-286, the module doc's "A startup dialog"), kept on the row as
  `trust`, which a start or resume in the same folder that names none keeps; any other value,
  or one on a delegate or a worktree's start, is refused `{:bad, :trusted}` before any row. A
  start in a worktree is trusted by that rule with no word from its caller.

  `order:` is a key, a string of the caller's, unique for each start it asks for (F-891,
  `StartLink.tla`'s rule 2). It is written on the row with the start, and a start whose key the
  row has is refused `{:order_made, key}`, whatever became of that start. So a caller that lost
  the answer may call again with the same key, and at most one process is made. Any other value
  is refused `{:bad, :order}`. A start that names none leaves the row with none.

  `branch:` beside `cwd:` names the branch of a worktree that another part made there. The row keeps
  it, and nothing here makes, keeps or removes that tree. With `worktree:` it is not read.

  `size:` is the viewer's `{columns, rows}` for this start alone, in place of this `Sessions`' own
  (F-891: the order of a start on a node carries it). Any other value is refused `{:bad, :size}`.

  Options:
  `:timeout`, to which a worktree's start adds its setup's deadline and its git commands'
  bounds (`start_wait/2` is the whole); and `:caller_deadline`, wall-clock ms on this
  `Sessions`' `clock:`, the last moment the caller takes the start to be in time. A start `Sessions` takes from its mailbox at or
  past it answers `{:refused, :caller_gone}` and starts nothing: no act, no row, no process
  (`Delegate.tla`'s `Called`, F-166). A caller that gives up on a start and then reads the
  absence of its row as "never reached `Sessions`" passes it, earlier than that reading.
  With none, a start is taken whenever it comes.

  A busy store (F-469, F-790) gives two answers, and they mean different things.
  `{:unknown, :store_busy}` means the start wrote no row and made no process, and the caller
  may call again; its act in `Acts` is settled `failed`, reason `store_busy`. `{:unknown, :deadline}` means the start wrote its row and the deadline came
  while a later write was owed: a process may run. The row stays `starting` until a settle
  decides it, so a caller reads the row and never calls again (F-818, `StartQueue.tla`'s
  late Take).

  An interactive start's pane is read by its release (`claude --version`, the module doc's
  "The release"). A start whose release read failed reads it again at each check while it
  waits, and offers a startup dialog once it is read (F-410); one whose release is still not
  read at its deadline answers `{:unknown, {:release, why}}`, `why` the last read's failure
  (`{:timeout, ms}`, `{:exit, status}`, `:unreadable`, …), and its row is `unknown` with
  reason `release`, in place of `{:unknown, :no_session_file}`. A read of the pane that fails
  is not a screen with no dialog (F-424): a start whose pane read at its deadline fails (its
  viewer did not open or is gone, or the `Inlet` did not answer) answers `{:unknown, {:viewer,
  why}}`, `why` that read's failure (`:no_pane`, `{:timeout, ms}`, …), and its row is
  `unknown` with reason `viewer`, never `orphan`: a later read of its pane finds its dialog.
  Nor is a screen `Screen` does not recognize (F-426), as a startup dialog a new release draws
  differently: a start whose pane shows one at its deadline answers `{:unknown, {:screen,
  {:unrecognized, release}}}`, and its row is `unknown` with reason `screen`, never `orphan`.
  Only a read that recognized a screen with no dialog leaves `{:unknown, :no_session_file}`.
  The row keeps the launch's `claude:` path, so a release still nil once the call answered is
  read again at a settle of the row, running or unknown, and a running row's on each look
  interval (`look:`) too, with no cue.

      Sessions.start(sessions, "main", account, launch)
      #=> {:unknown, {:dialog, :trust}}
      #=> {:unknown, {:release, {:exit, 1}}}
      #=> {:unknown, {:viewer, :no_pane}}
      #=> {:unknown, {:screen, {:unrecognized, "2.1.322"}}}

      Sessions.start(sessions, "reviewer", account,
        role: :delegate, parent: "app-main", worktree: %{project: project, branch: "unit/review"},
        claude: claude)
      #=> {:ok, %{name: "reviewer", pid: 4243, session_id: "…"}}
      #=> {:refused, {:worktree, :dirty}}
      Sessions.start(sessions, "reviewer", account, launch, caller_deadline: deadline)
      #=> {:refused, :caller_gone}
  """
  @spec start(GenServer.server(), String.t(), struct, keyword, keyword) :: outcome(map)
  def start(sessions, name, account, launch, opts \\ []),
    do: request(sessions, {:start, name, account, launch, nil, opts[:caller_deadline]}, opts)

  @doc """
  As `start/5`, resuming Claude Code's session `session_id` (`--resume`). A resume in a
  worktree takes the name's worktree as it is, changes and all, refuses one that is not there,
  and runs the setup. Refused `{:missing, :session_id}` when `session_id` is not a string: a
  resume with none would be a new start under the name (F-692).
  As with a start, `{:unknown, :store_busy}` means no row was written, and `{:unknown,
  :deadline}` that the row was written and is settled later.
  """
  @spec resume(GenServer.server(), String.t(), struct, String.t(), keyword, keyword) ::
          outcome(map)
  def resume(sessions, name, account, session_id, launch, opts \\ [])

  def resume(sessions, name, account, session_id, launch, opts) when is_binary(session_id),
    do:
      request(sessions, {:start, name, account, launch, session_id, opts[:caller_deadline]}, opts)

  def resume(_sessions, _name, _account, _session_id, _launch, _opts),
    do: {:refused, {:missing, :session_id}}

  @doc """
  Ends running session `name` and waits for its process to exit. A row on a startup dialog
  (F-144) has no session file to read idle from: its dialog's exit option, the trust dialog's
  `No, exit`, is pressed as a person's answer is, an act in `Acts` by `"person"`, checked by
  the `Inlet` (F-231, `Dialog.tla`'s EndPress); a dialog with no exit option, one whose answer
  is marked, or a press that did not end the process, gets SIGTERM to its held program's
  record. It is `stopped` once its process is gone. Its row is `stopping` first,
  so `Mailbox` marks no row to it from then on. An interactive session gets SIGTERM once its
  session file says `idle` and, read in the same step through `open_to:`, no `Mailbox` row to it
  is `sending`: a row marked before the stop is waited for until the stop's deadline, then
  refused as `{:sending, ids}` (F-122's new-1). Another status is refused as
  `{:not_idle, status}`. A delegate gets `end_session` through `Stream` only when no row to it
  is open (`{:refused, {:open, ids}}`), since the end cuts a turn and drops what has not gone
  in; its caller, `Delegates`, checks its report delivered before it asks. `Stream` then refuses
  the end while its row's turn runs (`:turn_running`) or a message is under way or found
  undelivered. A refusal puts the row back to `running`. Options: `:timeout`, and `for: :move`
  (`Mover`'s): a delegate is then ended as an interactive session is, by SIGTERM to its process
  by pid and start time once `Stream`'s fold reads its turn ended (`Sessions.Turn.stream/1`) and
  no row to it is `sending`, since a move keeps what is still `queued` for the next process
  (an `end_session` would end those rows); a turn that runs is refused `{:not_idle, turn}`.
  A move's stop of an interactive session at a usage limit (its row's `usage_limit`, F-191)
  reads its screen through the `Inlet` when its file does not read idle: Claude Code's own wait
  or its menu is a `limited` turn, ended for the move alone, and the SIGTERM ends the wait.
  `force: true` (F-170, `Delivery.tla`'s ForcedEnd; the operator's, through `Mains` or a fix)
  stops it as usual but for the rows to it: an interactive session gets SIGTERM once its file
  reads idle whatever row to it is `sending`, and a delegate gets `end_session` whatever row
  to it is open, so a session that never settles its row can still be ended. Its caller then
  settles each row left `sending` (`Mailbox.ended_while_sending/3`).
  Forced, an interactive session whose file says `waiting` is ended too (F-1092, `StopClaim.tla`'s
  DialogIsForced): it stands at a dialog, which a person may never answer, and which the framework
  may not read. No key is pressed and the dialog gets no answer. It cuts the open turn, and any
  tool, subagent or background command beside the dialog: the file says `waiting` with one and
  without, so it is never claimed that none ran. The answer is `{:ok, {:stopped, %{session_file:
  "waiting", waiting_for: what, cut: text}}}`, `waiting_for` the file's own word (`"permission
  prompt"`, `"dialog open"`) or nil. It says what the file said when it was read, just before the
  SIGTERM: a turn that an answer let go on in between is cut. `busy` and `shell` are refused.
  A delegate's start never confirmed, headless or interactive, its row `starting` or `unknown`
  with no dialog on its pane (F-152, F-841; `Dialog.tla`'s EndHeld): its held program's record
  is read by the row's own socket within this call. Read, its process gets SIGTERM by pid and
  start time, or nothing when it is gone, and the row is `refused`, reason `stopped`, once the
  process is gone and its socket dead. Unread, nothing is signaled, the name is not held, and
  the stop is refused `{:unread, why}`: a start still in its worktree or setup holds no record
  yet (`why` is `{:not_held, kind}`), or the holder did not answer. Stop it again once its
  hold is there. A second stop while one is under way is refused `:stopping`.
  A stop that meets a busy store at its first write answers `{:unknown, :store_busy}`, with
  nothing written. One whose deadline comes while a write is owed answers `{:unknown,
  :deadline}`: its row was written `stopping`, or a key was pressed or a signal sent, and the
  row is decided once the store is free, by a settle or the stop's late write (F-818). A
  restart in between loses that write. The settle then takes the row back to `running`. It
  leaves it `stopping` for `end_main/3`, with reason `end_cut`, and for a delegate whose
  `end_session` was written, with reason `no_exit` (F-951).

  `for: :refresh` is a handover's stop of a main session (F-788, `Move.tla`'s RefreshRead). It
  reads once and never waits: a person may be at the session, so a stop that is not safe now is
  refused at once and the row runs on. It is safe when the session file reads `idle` (no turn,
  no background command), no `Mailbox` row to it is `sending`, and its screen, read last
  through the `Inlet`, shows an ended turn with an empty input box. Each other reading is its
  refusal: `{:not_idle, status}`, `{:sending, ids}`, `{:box, box}` for a draft, `{:not_idle,
  screen_state}`, `{:unread, reason}` (`{:unread, :no_inlet}` with no `Inlet`), or `{:not_main,
  kind}` for a delegate. `force:` does not apply to it.

  `for: :now` ends a delegate whatever it does (F-891, `StreamLink.tla`'s Kills): SIGTERM to its
  process by pid and start time, with no read of its turn and no wait for a row to it. It cuts a
  running turn, whose report is then lost, so only an end that a person or a give-up forces asks
  for it. Its caller first takes back what has not gone in (`Stream.take_back/4`). A session
  that is no delegate is refused `{:not_delegate, role}`. One whose row says that no process of
  it lives answers `{:ok, :stopped}`, so a caller that asks again gets the same answer.

  `caller_deadline:` (F-827, `Move.tla`'s LateStopRead) is wall-clock ms on this `Sessions`'
  `clock:`, the last moment the caller takes the stop to be in time. A stop `Sessions` takes
  from its mailbox at or past it answers `{:refused, :caller_gone}` and writes nothing, so a
  stop its caller gave up on never ends the session later. One taken before it ends its own
  wait by it too, whatever `:timeout` and `within:` allow. The `Mover` passes it, since it
  gives up a move whose stop answered unknown while the row still runs.

  `run:` (F-952, `StopClaim.tla`'s EndsItsOwn) names the one process the stop is for, by its
  row's `started_at`, which each start and resume writes anew. A stop taken when the row is
  another run's answers `{:refused, {:other_run, started_at}}` and writes nothing, so a stop that
  comes late, or beside another one, never ends the process the agent was resumed as.

  `press:` (required, F-828b) is the exit press's `timeout:`, the tree's, as `answer_dialog/5`
  takes it: the call waits `stop_bound/2` of the stop's steps and its `press_wait/1`, and asks
  this process nothing first, so a busy `Sessions` never makes a first call time out. A stop
  with no `press:` is refused `{:bad, :press}`, with nothing written.

      Sessions.stop(sessions, "main", press: 71_040)
      #=> {:ok, :stopped}
      #=> {:refused, {:not_idle, "busy"}}
      #=> {:refused, {:unread, {:unknown, :no_reading}}}
  """
  @spec stop(GenServer.server(), String.t(), keyword) :: outcome(:stopped | {:stopped, map})
  def stop(sessions, name, opts \\ []),
    do:
      stop_request(
        sessions,
        {:stop, name, Keyword.get(opts, :for, :end), force(opts), opts[:caller_deadline],
         opts[:run]},
        opts
      )

  @doc """
  Ends main session `name` for good (F-143, `Team.tla`'s `MainEnds`): `Mains.end_main/3`'s
  call, the operator's act alone. Refused `{:delegates, names}` while any delegate of it has not
  ended, so none is left with no parent; checked in the same step that moves the row, and a
  delegate's start under an ended main session is refused `{:parent_ended, name}`. A running
  session is stopped first, as `stop/3` stops it (SIGTERM once idle, `{:not_idle, status}`
  otherwise), and its row is then `ended`; a row on a startup dialog is stopped as `stop/3`
  stops one (its exit option, actor `"operator"`, or SIGTERM; F-231) and then `ended`; a row
  with no process (declared, stopped, refused) is `ended` at once. An ended main session never
  starts again (`{:ended, name}`), and what it
  owns ends with it (`Sessions.Agents.ended?/1`). Answers `{:ok, :ended}` (also for a row
  already ended); refused `:no_session`, `{:not_main, kind}`, `{:moving, phase}`, `{:not_free,
  status}`, or a stop's refusal; or the stop's unknown, which leaves the row `stopping` as
  `stop/3` does: a later call ends it once it is free. Options: `press:` (required, as
  `stop/3` takes it), `:timeout`, and `force: true`, whose stop does not wait for the rows to it
  (`stop/3`, F-170), and ends a session at a dialog too, answered `{:ok, {:ended, at}}` with
  `stop/3`'s map (F-1092).

      Sessions.end_main(sessions, "app-epic", press: 71_040)
      #=> {:ok, :ended}
      #=> {:refused, {:delegates, ["app-epic-api"]}}
  """
  @spec end_main(GenServer.server(), String.t(), keyword) :: outcome(:ended | {:ended, map})
  def end_main(sessions, name, opts \\ []),
    do: stop_request(sessions, {:end_main, name, force(opts)}, opts)

  defp force(opts), do: Keyword.get(opts, :force, false) == true

  @doc """
  Answers the startup dialog agent `name`'s start waits on (its row `dialog`) by the option
  labeled `label`: a person's answer, from the app's view or the operator's tool. `kind` is the
  dialog's (`:trust`, `:imports`, `:start_menu` or `:add_dir`, or its name), so an answer meant for one
  dialog never presses another. The answer is an act in `Acts` (with `acts:`), actor `by:` (the person, by
  default `"person"`; the operator's tool names the operator) and state the row's start, the
  dialog and its mark, so each is answered once. It is marked on the row, then the `Inlet`'s
  checked press goes (`Inlet.choose/5`) in a task, so `Sessions` answers other calls meanwhile;
  the start then goes on as before. A start may show several menus (F-206) or added
  directories (F-1097): each is its own
  read (`Sessions.Dialog.seen/3`), answered and pressed once, and `at:` names the read an answer
  is for (its prompt's), so an answer to one menu never presses the next.

  Answers `{:ok, :sent}` once the dialog has left the pane. Refused, with nothing pressed:
  `:no_session`, `{:not_on_dialog, status}`, `{:bad, :kind}`, `{:shown, kind}` (the row shows
  another dialog, or none), `{:read, at}` (the row's menu is another read), `{:no_option,
  label}`, `{:answered, mark}` (an answer to that
  dialog was already marked: never pressed twice, but for a cut one a person cleared,
  `clear_dialog/4`), `:no_inlet`, `{:acts, answer}`, or the `Inlet`'s refusal. Unknown: the
  `Inlet`'s, once a key may have gone; that answer is never pressed again. `{:unknown,
  :store_busy}` pressed nothing, and the person may answer again. Options: `by:`,
  `at:` (a start's menu's or added directory's read; nil for the one shown), and the press's call options (F-828):
  `press:` (required: the press bound the tree gives each caller, as `Sessions`' `Inlet`
  answers it, else `{:refused, {:bad, :press}}`), `caller_deadline:` (wall-clock ms on this
  `Sessions`' `clock:`; an answer taken at or past it is refused `:caller_gone`, nothing claimed
  or pressed, `Dialog.tla`'s Take) and `timeout:` (ms this process has to take it, default
  5 000; the call waits that and the press).

      Sessions.answer_dialog(sessions, "app-main", :trust, "Yes, I trust this folder",
        press: 71_040)
      #=> {:ok, :sent}
      #=> {:refused, {:answered, "sent"}}
  """
  @spec answer_dialog(GenServer.server(), String.t(), atom | String.t(), String.t(), keyword) ::
          outcome(:sent)
  def answer_dialog(sessions, name, kind, label, opts \\ []) do
    by = Keyword.get(opts, :by, "person")

    case Dialog.kind(kind) do
      nil -> {:refused, {:bad, :kind}}
      kind -> press_request(sessions, {:answer_dialog, name, kind, label, by, opts[:at]}, opts)
    end
  end

  @doc """
  Answers the numbered menu agent `name`'s running screen shows (F-198, `Sessions.Menu`,
  `model/tla/Menu.tla`), the one its pane's read at `at` found (the row's `menu`, `at` its
  key), by `choice`: one of its options' labels, or `"esc"`. Only a person answers it: the menu
  has no default and no deadline. The answer is an act in `Acts` (with `acts:`), actor `by:`
  (default `"person"`), state the row's start and `at`, so it is answered once; it is marked
  `pressing` on the row, then the `Inlet`'s checked press goes in a task (`Inlet.choose/5` with
  `{:menu, title, detail, options, count}`): the pane must show that menu, the keys move the
  marker, and only with the marker read back on the label does Enter go; `"esc"` is Escape. Sent or
  unknown stays marked, so it is never pressed twice; a refusal takes the mark back and frees the act's
  claim, so the menu may be answered again (F-664). An unknown whose press never sent Enter or
  Escape (the marker never read back on the label) may be answered again (F-681,
  `Sessions.Menu.again/2`): the pane, read now, must show that very menu, its title, detail,
  options and count, with the marker on its first option; its act's state names the unknown act it
  follows (`after`), so each try is claimed once. An unknown after Enter or Escape, or one a
  restart cut, is never answered again.

  Equal calls one after another draw equal menus (F-1011). An equal call posted since the card's
  read (`Sessions.Calls`) says that the menu is another one: the press is refused
  `:another_menu`, its card leaves the row at once, and the pane is read again, so a card of the
  menu that stands comes. So is a press of a menu taller than its pane, once another call may be the
  menu's (F-1014, `Sessions.Menu.still/4`). When those posts could not be read it is refused
  `{:unread_calls, reason}`, and the card stays. So does the card of a menu whose box holds a
  person's text: the press is refused `:text_in_box` until the person sends or clears it (F-1025).

  A call of the session may have no row yet, though its menu stands (F-1031). Then no key goes and
  the card stays: refused `:store_busy` while the row is still to be written, so the answer may be
  given again in a second, or `:call_not_stored` when it never will be, so a person answers at the
  terminal until that call has ended.

  Answers `{:ok, :sent}` once the menu has left the pane. Refused, with nothing pressed:
  `:no_session`, `{:not_running, status}`, `:settled` (the row shows no menu now, or another
  one), `{:answered, mark}`, `{:no_option, choice}`, `:no_inlet`, `{:acts, answer}`, for an
  answer again `{:shown, screen}`, `{:moved, label}` or `{:unread, answer}`, or the `Inlet`'s
  refusal. Unknown: the `Inlet`'s, once a key may have gone, or `:store_busy`, with nothing
  pressed. Options: `by:`, and the press's
  call options as `answer_dialog/5` takes them (`press:`, required; `caller_deadline:`;
  `timeout:`; F-828, `Menu.tla`'s Take).

      Sessions.answer_menu(sessions, "app-main", 1_795_254_036_000, "Not now", by: "sam",
        press: 71_040)
      #=> {:ok, :sent}
      #=> {:refused, {:answered, "sent"}}
  """
  @spec answer_menu(GenServer.server(), String.t(), integer, String.t(), keyword) ::
          outcome(:sent)
  def answer_menu(sessions, name, at, choice, opts \\ []) do
    by = Keyword.get(opts, :by, "person")
    press_request(sessions, {:answer_menu, name, at, choice, by}, opts)
  end

  @doc """
  Opens agent `name`'s unreadable prompt (F-503c, `Inlet.tla`'s Open): `Mailbox` asks it when
  a typed write's one redraw left the screen unrecognized. Written on the row's `unreadable`
  field, `%{"at", "start"}`, only while the row is `running`; a field already open for this
  start is kept, so a pane has at most one. One that a look opened (F-1095) is the write's from
  then on: it no longer closes when the session file stops waiting. The prompt closes when this
  process's look reads the screen recognized, when the row stops running, or when a way out is
  picked (`answer_unreadable/5`).

  Answers `{:ok, :opened}` or `{:ok, :open}` (one was open already); refused `:no_session` or
  `{:not_running, status}`. Option `:timeout`.

      Sessions.unreadable(sessions, "app-unit")
      #=> {:ok, :opened}
  """
  @spec unreadable(GenServer.server(), String.t(), keyword) ::
          {:ok, :opened | :open} | {:refused, term} | {:unknown, term}
  def unreadable(sessions, name, opts \\ []),
    do: call(sessions, {:unreadable, name}, Keyword.get(opts, :timeout, @read))

  @doc """
  The names of the MCP servers agent `name`'s launch was given (F-781c): the `mcpServers` keys
  of each file its last start or resume named (`ClaudeCLI.mcp_configs/2`), its account's
  `mcp.json` and, when it has one, its own file with `caf` in it. Sorted, each once. Names
  only: a config holds secrets, so no value of one leaves this function, in an answer or an
  error.

  The files are read now, so they may have changed since the launch, and the session runs with
  what they held then. Servers from the project's own `.mcp.json` are not among them: the
  launch's `--strict-mcp-config` leaves them out of the session too.

  Answers `{:ok, [name]}`; refused `{:no_agent, name}`; unknown `:not_recorded` for an agent
  last started before its launch's files were kept (never the account's servers alone, a list
  without `caf` that would look complete), and `{:unread, path}` for a file that does not read
  as a config. Option `:timeout`.

      Sessions.mcp_servers(sessions, "app-main")
      #=> {:ok, ["caf", "docs"]}
  """
  @spec mcp_servers(GenServer.server(), String.t(), keyword) ::
          {:ok, [String.t()]} | {:refused, term} | {:unknown, term}
  def mcp_servers(sessions, name, opts \\ []) do
    with {:ok, paths} <- call(sessions, {:mcp_configs, name}, Keyword.get(opts, :timeout, @read)),
         {:ok, names} <- server_names(paths, []),
         do: {:ok, names |> Enum.uniq() |> Enum.sort()}
  end

  # Only the keys are taken: a file's text and its values stay in this function.
  defp server_names([], names), do: {:ok, names}

  defp server_names([path | rest], names) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"mcpServers" => %{} = servers}} <- JSON.decode(text) do
      server_names(rest, names ++ Map.keys(servers))
    else
      _ -> {:unknown, {:unread, path}}
    end
  end

  @doc """
  Takes way out `way`, `:redraw` or `:interrupt`, of agent `name`'s unreadable prompt opened at
  `at` (F-503c, `Inlet.tla`'s Way): `Inlet.mend/4` in the caller's process, then the field
  written by its answer. A recognized screen (`{:ok, :readable}` or `{:ok, :mended}`) closes
  the prompt. A redraw that leaves the screen unrecognized opens a new prompt in its place,
  since its key began a new spell; an interrupt that does closes it, and the next typed write
  sends its own redraw key. When the session still waits at that dialog, two more looks open it
  again (F-1095). Any other answer leaves the prompt open.

  Answers the `Inlet`'s answer; refused before any key `:no_session`, `{:not_running, status}`,
  `:settled` (no prompt opened at `at` is open now) or `:no_inlet`. Option `:timeout` (ms, the
  `Inlet` call's, 15 000 by default).

      Sessions.answer_unreadable(sessions, "app-unit", 1_795_254_036_000, :redraw)
      #=> {:ok, :mended}
  """
  @spec answer_unreadable(GenServer.server(), String.t(), integer, :redraw | :interrupt, keyword) ::
          {:ok, :readable | :mended} | {:refused, term} | {:unknown, term}
  def answer_unreadable(sessions, name, at, way, opts \\ [])
      when way in [:redraw, :interrupt] do
    timeout = Keyword.get(opts, :timeout, 15_000)

    with {:ok, inlet, release} <- call(sessions, {:unreadable_way, name, at}, @read) do
      answer = Inlet.mend(inlet, name, way, release: release, timeout: timeout)
      call(sessions, {:unreadable_took, name, at, way, answer}, @read)
      answer
    end
  end

  @doc """
  A person clears agent `name`'s answer to startup dialog `kind` whose press a restart cut
  (its mark `cut`, F-144, `Dialog.tla`'s Clear), once they have seen the pane still show that
  dialog with its first option selected: no key of the press moved the selection or landed.
  The pane is read again here, and the clear refused unless it shows so. The answer is then
  `cleared` and may be given once more, by `answer_dialog/5`, checked as any press; a press of
  it cut again is `unknown`, never cleared again. The cut press's row in `Acts` is cleared too.

  Answers `{:ok, :cleared}`; refused `:no_session`, `{:not_on_dialog, status}`, `{:bad,
  :kind}`, `:no_answer`, `{:not_cut, mark}`, `{:moved, selected}`, `{:shown, what}`, `:no_inlet`
  or `{:unread, why}`. Option: `:timeout` (ms, default 10 000: the pane read takes up to 5 000).

      Sessions.clear_dialog(sessions, "app-main", :trust)
      #=> {:ok, :cleared}
      #=> {:refused, {:not_cut, "unknown"}}
  """
  @spec clear_dialog(GenServer.server(), String.t(), atom | String.t(), keyword) ::
          outcome(:cleared)
  def clear_dialog(sessions, name, kind, opts \\ []) do
    case Dialog.kind(kind) do
      nil -> {:refused, {:bad, :kind}}
      kind -> call(sessions, {:clear_dialog, name, kind}, Keyword.get(opts, :timeout, 2 * @read))
    end
  end

  @doc """
  Begins a move of running agent `name` (`Mover`'s, F-133): its row takes the move's phase,
  `draining`, with `move` (`%{to: account, act: id, deadline: ms}`) and `move_from` its account,
  in one write, so no two moves of one agent begin. Refused `{:moving, phase}` while one is under
  way, `{:not_running, status}`, `{:same_account, to}`, or `:no_session`. Answers `{:ok, row}`.
  Option: `:timeout` (ms, default 5 000).

  A refresh (F-788) adds `program: %{old: ..., new: ...}` to `move`: it begins at `stopping`
  with no drain, from a running process only, and `move_program` holds the programs. Its `to`
  is the agent's own account, or another one for a handover's switch.

  A begin taken at or past `deadline` (wall-clock ms on this `Sessions`' `clock:`) answers
  `{:refused, :caller_gone}` and writes nothing, as a late start does (F-788). A begin taken
  just before it may still wait on a busy store, so a read of the table past the deadline is
  not final; `move_act/3`, a call `Sessions` takes after that begin, is.
  """
  @spec begin_move(GenServer.server(), String.t(), map, keyword) :: outcome(map)
  def begin_move(sessions, name, %{to: _, act: _, deadline: _} = move, opts \\ []),
    do: call(sessions, {:begin_move, name, move}, Keyword.get(opts, :timeout, @read))

  @doc """
  The act of agent `name`'s move now, or nil with none (F-788), read in `Sessions`' own turn:
  a begin it took before this call has written its move, and one after it, past its deadline,
  is refused. The `Mover`'s sweep reads it so before it settles an act as not begun. Refused
  `:no_session`. Option: `:timeout` (ms, default 5 000).

      Sessions.move_act(sessions, "app-main")
      #=> {:ok, 42}
  """
  @spec move_act(GenServer.server(), String.t(), keyword) :: outcome(integer | nil)
  def move_act(sessions, name, opts \\ []),
    do: call(sessions, {:move_act, name}, Keyword.get(opts, :timeout, @read))

  @doc """
  Sets the phase of agent `name`'s move under way (`"draining"`, `"stopping"`, `"copying"`,
  `"resuming"`, and a refresh's `"verifying"` and `"returning"`), with `fields` (`to:`, `act:`,
  `deadline:`, the resume's own: F-211; `waits:`, a map of what the drain waits on, F-690;
  `program:`, a refresh's map, F-788), or ends it with `nil`, which clears every move
  field. `Mover` is its one caller. Refused `:no_move` for a row with no move under way, or `:no_session`.

  An end with `left: %{account: a, session_id: id}` (F-692) is a move that ended with no process:
  a free row is written `stopped` on account `a` with session id `id`, its reason cleared, so a
  resume takes it up there. A row not free is only cleared.

      Sessions.move_phase(sessions, "app-main", nil, left: %{account: "work", session_id: "s1"})
      #=> {:ok, :ok}
  """
  @spec move_phase(GenServer.server(), String.t(), String.t() | nil, keyword, keyword) ::
          outcome(:ok)
  def move_phase(sessions, name, phase, fields \\ [], opts \\ []),
    do: call(sessions, {:move_phase, name, phase, fields}, Keyword.get(opts, :timeout, @read))

  @doc """
  Declares main session `name` of `project` (`Mains`' call, F-141): a row of kind `main` with
  no parent, `declared`, when the host has no row of that name, so the tree holds it before it
  has a process and it can start its first delegate. A row it has keeps its status and takes
  the project when it has none. Answers `{:ok, row}`, `{:refused, {:bad, :name}}` for a name
  that cannot be a session's, or `{:refused, {:not_main, kind}}` for another kind's name.
  Option: `:timeout` (ms, default 5 000).

      Sessions.declare(sessions, "app-main", "app")
      #=> {:ok, %{name: "app-main", kind: "main", status: "declared", ...}}
  """
  @spec declare(GenServer.server(), String.t(), String.t(), keyword) :: outcome(map)
  def declare(sessions, name, project, opts \\ []),
    do: call(sessions, {:declare, name, project}, Keyword.get(opts, :timeout, @read))

  @doc """
  Writes main session `name`, a conversation `bin/caf-import` copied in (F-156; `Mains`' call
  at its start, from the import's manifest): a row of kind `main` with no parent, `stopped`
  with reason `imported`, on `entry`'s `account`, `project` and `session_id`, in `cwd` (its
  project's checkout), with `meta` (a map, or nil), so a resume (`Mains.resume_main/3`) takes
  the conversation up. Taken only by a name with no row, or a main session declared for that
  project and never started. Answers `{:ok, row}`; `{:ok, :already}` when the row already
  holds that session; refused `{:bad, field}`, `{:bad, :meta}`, or `{:exists, status}` for a
  name another agent holds. Option: `:timeout` (ms, default 5 000).

      Sessions.import_main(sessions, "app-epic", %{project: "app", account: "work",
        session_id: "6f1c…", cwd: "/srv/caf/checkouts/app", meta: %{"epic" => 7}})
      #=> {:ok, %{name: "app-epic", status: "stopped", reason: "imported", ...}}
  """
  @spec import_main(GenServer.server(), String.t(), map, keyword) :: outcome(map | :already)
  def import_main(sessions, name, entry, opts \\ []),
    do: call(sessions, {:import_main, name, entry}, Keyword.get(opts, :timeout, @read))

  @doc """
  Sets the embedding app's own metadata on agent `name`'s row (F-154), in place of what it
  had: the app's call, never an agent's (no tool reaches it). Answers `{:ok, row}`, `{:refused,
  :no_session}` for a name with no row, or `{:refused, {:bad, :meta}}` (`Table.meta_text/1`).
  Option: `:timeout` (ms, default 5 000).

      Sessions.put_meta(sessions, "app-fix", %{"ticket" => 41})
      #=> {:ok, %{name: "app-fix", meta: ~s({"ticket":41}), ...}}
  """
  @spec put_meta(GenServer.server(), String.t(), map, keyword) :: outcome(map)
  def put_meta(sessions, name, meta, opts \\ []),
    do: call(sessions, {:put_meta, name, meta}, Keyword.get(opts, :timeout, @read))

  @doc """
  Whether a process of agent `name`'s row ran (F-891, `StartLink.tla`'s RanUnsaid): the record that
  a held program writes first is as new as the row. A start that was refused after its process ran
  may have changed the worktree, so its refusal says so. For sessions of this machine only.
  Answers `{:ok, boolean}`, `{:refused, :no_session}`, or `{:unknown, reason}` when the record can't
  be read. Option: `:timeout` (ms, default 5 000).

      Sessions.ran(sessions, "app-fix")
      #=> {:ok, true}
  """
  @spec ran(GenServer.server(), String.t(), keyword) :: outcome(boolean)
  def ran(sessions, name, opts \\ []),
    do: call(sessions, {:ran, name}, Keyword.get(opts, :timeout, @read))

  @doc """
  Writes an operator's switch of running agent `name`'s model or effort on its row, once
  `Mailbox` read it back from the session's status line (F-356, `Reload.tla`'s `Confirm`):
  `{:model, word}` writes the operator's word to `model`, so a resume launches at it, and
  `{:model, word, id}` also the reading's `model.id` that confirmed it to `model_id` (F-357), so
  a reader sees the resolved id beside the word (a start or resume clears it: nil until a switch
  confirms one); `{:effort, level}` writes `effort` with `effort_source` `"status_line"`, as the status line's
  own fold does (`cue/2`). Written in one step of this process, the row's one writer, and only
  while the row is `running` with process `pid`, the one the switch typed into. Answers
  `{:ok, row}`; refused `:no_session`, `{:not_running, status}`, `:replaced` (another process
  runs now) or `{:bad, :model | :effort}`. Option: `:timeout` (ms, default 5 000).

      Sessions.switched(sessions, "app-main", 4242, {:effort, "high"})
      #=> {:ok, %{name: "app-main", effort: "high", effort_source: "status_line", ...}}
  """
  @spec switched(
          GenServer.server(),
          String.t(),
          integer,
          {:model | :effort, String.t()} | {:model, String.t(), String.t()},
          keyword
        ) :: outcome(map)
  def switched(sessions, name, pid, change, opts \\ []),
    do: call(sessions, {:switched, name, pid, change}, Keyword.get(opts, :timeout, @read))

  @doc """
  Says on agent `name`'s row that the framework asks its session a side question (F-1105,
  `model/tla/Aside.tla`'s Mark), or with `nil` that no panel of it is open any more (Clear). While it
  says so, every reader of the session file takes the open panel for what was behind it
  (`Sessions.Turn.behind/3`), and not for a dialog.

  The caller writes it before the panel's first key, and clears it once the panel is closed. Its
  `turn:` check of the open reads that the row still has the same `started_at`: over a later start
  the field counts for nothing, and the panel would read as a dialog. `mark`:

  - `question:`, the question, which tells the panel from a person's (`Inlet.side_open/4`);
  - `status:`, what the session file says now, `"idle"` or `"shell"`;
  - `for:`, ms: the time until the open is over, and the `Inlet`'s `hold:` after it. Then the field
    counts no more, whatever became of its caller. A dialog of a person's that opens after the
    panel closed may stay hidden until then, so it is kept short.

  It counts for this start of the agent only. Answers `{:ok, row}`; refused `:no_session`,
  `{:not_running, status}`, `:replaced` (another process than `pid` runs), `:headless`, `:moving`,
  `:ending`, `{:aside, question}` while another question's counts, or `{:bad, field}`. `nil` is
  refused only `:no_session` and `:replaced`. Option: `:timeout` (ms, default 5 000).

      mark = %{question: "Say only OK.", status: "idle", for: 75_000}
      {:ok, _row} = Sessions.aside(sessions, "app-main", 4242, mark)
      #=> {:ok, %{name: "app-main", aside: ~s({"at":1795254036000,...}), ...}}
      Sessions.aside(sessions, "app-main", 4242, nil)
      #=> {:ok, %{name: "app-main", aside: nil, ...}}
  """
  @spec aside(GenServer.server(), String.t(), integer, map | nil, keyword) :: outcome(map)
  def aside(sessions, name, pid, mark, opts \\ []),
    do: call(sessions, {:aside, name, pid, mark}, Keyword.get(opts, :timeout, @read))

  @doc """
  Writes the usage limit agent `name`'s last turn ended at, or its remedy's phase, on its row
  (`Sessions.Table`'s `usage_limit`, F-185): `limit` a map with `"until"` (the reset, Unix
  seconds) and the remedy's own keys (`Sessions.Limit`), a map without `"until"` (the counts a
  row keeps once its limit cleared), or nil. The limit's healer is its caller
  (`CodingAgentFramework.Limits`; `model/tla/Limit.tla`'s `Read`, `Continued` and each phase);
  the row is announced, so `Mailbox` reads its turn again. Option `from:` is the step the
  caller read (nil for no limit): the write is refused `{:moved, step}` when the row's step is
  another now, so a person's answer (`answer_limit/5`) taken meanwhile is never overwritten.
  Answers `{:ok, row}`, `{:refused, :no_session}` or `{:refused, {:bad, :limit}}`. Option:
  `:timeout` (ms, default 5 000).

      Sessions.put_limit(sessions, "app-fix", %{"until" => 1_795_254_036, "step" => "look"})
      #=> {:ok, %{name: "app-fix", usage_limit: ~s({"step":"look","until":1795254036}), ...}}
  """
  @spec put_limit(GenServer.server(), String.t(), map | nil, keyword) :: outcome(map)
  def put_limit(sessions, name, limit, opts \\ []) do
    from = if Keyword.has_key?(opts, :from), do: {:from, opts[:from]}, else: :any
    call(sessions, {:put_limit, name, limit, from}, Keyword.get(opts, :timeout, @read))
  end

  @doc """
  A person's answer, as `by`, of the usage limit prompt `kind` (`"limit"` or `"usage_credits"`)
  agent `name`'s row shows (`Sessions.Limit.answer/4`; `Limit.tla`'s `AnswerLimit` and
  `AnswerCredits`), checked and written in one step of this process, the row's one writer: one
  answer gets in. `Prompts` hands it on. Answers `{:ok, row}`; refused `:no_session`,
  `:settled` (the row shows no such prompt now), or `{:bad, :choice}`.

      Sessions.answer_limit(sessions, "app-main", "limit", "go_on", "sam")
      #=> {:ok, %{name: "app-main", ...}}
  """
  @spec answer_limit(GenServer.server(), String.t(), String.t(), term, String.t(), keyword) ::
          outcome(map)
  def answer_limit(sessions, name, kind, choice, by, opts \\ []),
    do:
      call(sessions, {:answer_limit, name, kind, choice, by}, Keyword.get(opts, :timeout, @read))

  @doc """
  Writes main session `name`'s share prompt for `account` (`Sessions.Share`, F-1089): `entry`, or
  nil to remove it, in place of `from`, the entry its healer (`CodingAgentFramework.Limits`) read.
  A person's answer taken meanwhile wins: the write is then refused `:moved`. Answers `{:ok, row}`,
  or refused `:no_session`.
  """
  @spec put_share(GenServer.server(), String.t(), String.t(), map | nil, map | nil, keyword) ::
          outcome(map)
  def put_share(sessions, name, account, entry, from, opts \\ []),
    do:
      call(sessions, {:put_share, name, account, entry, from}, Keyword.get(opts, :timeout, @read))

  @doc """
  A person's answer, as `by`, of main session `name`'s share prompt for the crossing `{account,
  until}` (`Share.tla`'s AnswerMove and AnswerStay): `"move"` or `"stay"`, checked and written in
  one step of this process, so one answer gets in. Answers `{:ok, row}`; refused `:no_session`,
  `:settled` (the row shows no such prompt now), or `{:bad, :choice}`.

      Sessions.answer_share(sessions, "app-main", {"work", 1_800_000_000}, "stay", "sam")
      #=> {:ok, %{name: "app-main", ...}}
  """
  @spec answer_share(
          GenServer.server(),
          String.t(),
          {String.t(), integer},
          term,
          String.t(),
          keyword
        ) :: outcome(map)
  def answer_share(sessions, name, crossing, choice, by, opts \\ []),
    do:
      call(
        sessions,
        {:answer_share, name, crossing, choice, by},
        Keyword.get(opts, :timeout, @read)
      )

  @doc """
  Presses the option `label` of the usage limit menu agent `name`'s screen shows: the `Inlet`'s
  checked press (`Inlet.choose/5`, kind `:usage_limit_menu`, as a startup dialog's), in a task,
  so other calls go on meanwhile; its answer is this call's. The caller decided the press and
  wrote its claim (`CodingAgentFramework.Limits`). Only for a `running` interactive row that is
  `limited` with its step `press`. Answers the `Inlet`'s `{:ok, :sent}` (the menu left),
  `{:refused, reason}` (no key went) or `{:unknown, reason}` (a key may have gone: never
  pressed again); refused here `:no_session`, `{:not_running, status}`, `:headless`,
  `{:step, step}`, `{:no_option, label}` (the row's options read no such label) or `:no_inlet`.
  Options: the press's call options as `answer_dialog/5` takes them (`press:`, required;
  `caller_deadline:`; `timeout:`; F-828).
  """
  @spec press_limit(GenServer.server(), String.t(), String.t(), keyword) :: outcome(:sent)
  def press_limit(sessions, name, label, opts \\ []),
    do: press_request(sessions, {:press_limit, name, label}, opts)

  @doc """
  Delegate `name` is done for good: its report went in and no process of it may live. Its row
  becomes `ended`, so it frees its parent's cap and what it owns ends with it; it keeps its
  place in the tree, so what it kept goes to its parent.
  `Delegates` asks it. Answers `{:ok, :ended}` (also for a row already `ended`), `{:refused,
  :no_session}`, `{:refused, :main}` for a main session, whose end is `end_main/3`, `{:refused,
  {:moving, phase}}` while a move resumes it, or `{:refused, {:not_free, status}}` while its
  process may live. Option: `:timeout` (ms, default 5 000).

      Sessions.ended(sessions, "app-unit-review")
      #=> {:ok, :ended}
  """
  @spec ended(GenServer.server(), String.t(), keyword) :: outcome(:ended)
  def ended(sessions, name, opts \\ []),
    do: call(sessions, {:ended, name}, Keyword.get(opts, :timeout, @read))

  @doc """
  The release of agent `name`'s worktree by its main (F-640, `Start.tla`'s Release). An agent
  that ended keeps its worktree and its branch, whatever ended it (the walk, its main, a lost
  process, a restart that cut its start), and its row's `worktree` says `kept`. Only this
  release lets the sweep take the tree: it sets the row's `released_at` and asks for the
  tree's sweep (`sweep/3`), which removes it once every row at its path is released, it is
  clean, and nothing uses it. A tree the sweep keeps is tried again by the next release or
  sweep. Answers `{:ok, :released}`, `{:ok, :already}` for a row released before (its sweep
  asked again), `{:refused, :no_session}`, or `{:refused, {:not_ended, status}}` while the agent
  has not ended. A sweep that cannot be asked (`:no_uses`, `:no_acts`) leaves the release
  written. Option: `:timeout`.

      Sessions.release_worktree(sessions, "app-fix")
      #=> {:ok, :released}
  """
  @spec release_worktree(GenServer.server(), String.t(), keyword) ::
          outcome(:released | :already)
  def release_worktree(sessions, name, opts \\ []),
    do: call(sessions, {:release, name}, Keyword.get(opts, :timeout, @read))

  @doc """
  Asks for the sweep of the worktrees of `names`, or of every row (`:all`), whose agent ended
  for good and whose main released its tree (F-311, F-640, `Start.tla`'s SweepBegins and
  SweepRemoves). `Ends` asks it at the tree's start and at each agent's end, after that agent's
  services ended, and `release_worktree/3` at the release. The sweeps run one at a time, in a
  task. A name's turn is taken in this process: its row ended
  (`Sessions.Agents.ended?/1`), its `cwd` is the worktree the framework made for it, every row
  at that path ended and released, and no call of the name is under way. The path is then
  taken, so a start or resume there is refused `{:worktree, :removing}` until the sweep ends.
  Any other name is dropped, and a path outside the worktrees is never read.

  The sweep reads `git worktree list`; a path not listed is left with no act. Otherwise it is
  an act in `Acts` first (actor `framework`, act `remove_worktree`, detail: the path, the branch,
  the head, why), then the checks: listed on the row's branch, `git status` clean, and nothing
  in use by the app's `uses:` (`fn %{project, name, path} -> {:ok, [what]} end`: live jobs,
  services and copies). Then `git worktree remove` without `--force`, and the list read again,
  no prune: removed when the path is gone from it. The branch stays. A tree kept settles its
  act `failed` with the refusal, its state freed, so the tree's next start tries it again.

  The act's state is `<path>@<head>`. Once an act of that state ended without freeing it (a
  restart cut it, git did not answer, or it removed a tree since made again at that head), the
  next attempt is keyed after the newest one, `<path>@<head>~<id>` (F-324). A tree read gone
  after a cut act records that act `verified`, once. The sweep's claims name this process as
  their `healer:`, so its restart closes the ones it cut.

  Once the tree is gone, removed now or absent already (not listed, nothing at the path), each
  copy of it that the app's `copies:` lists is removed, as an act of its own (F-323, actor
  `framework`, act `remove_copy`, detail: the host, the copy's path there and the worktree).
  `copies:` is `fn %{project, name, path} -> {:ok, [%{host, name, path, remove}]} end`, `name`
  the copy's own (the row's when left out; its act's state names it), `remove` a function of
  no arguments that answers the removal (`Copies.Held.of_worktree/4`). The act
  settles by that answer: `verified`, `failed` when the host refused (the copy stays), or
  `unknown` when it did not answer. Each sweep is a new attempt, so the next one tries a copy
  left. Without `copies:` the copies are not touched.

  Answers `{:ok, count}`, the names it queued; `{:refused, :no_uses}` without `uses:`,
  `{:refused, :no_acts}` without `acts:`, or the worktrees' or git's refusal. Option:
  `:timeout`.

      Sessions.sweep(sessions, ["app-fix"])
      #=> {:ok, 1}
  """
  @spec sweep(GenServer.server(), :all | [String.t()], keyword) :: outcome(non_neg_integer)
  def sweep(sessions, names, opts \\ []) when names == :all or is_list(names),
    do: call(sessions, {:sweep, names}, Keyword.get(opts, :timeout, @read))

  @doc """
  One bounded tidy pass over the framework's worktrees (F-689, `Worktree.tla`): a tree is
  removed, with no release by its main, once nothing in it can be lost. Options:

    * `scope:`: `:ended` (default), the trees of rows that ended for good; or `:all`, every
      folder `<root>/<project>/<name>` under the worktrees root, a row long gone or none; or
      `{:names, names}` (F-696), the trees the framework made for these agents' rows, whatever
      their state, read with the same checks and not moving the cursor.
    * `dry:`: true (default) reads and answers, and removes nothing; false queues each tree
      found removable for the sweep and records the pass as an act (actor `framework`, act
      `tidy_worktrees`, target `worktrees`, detail: what it queued and kept, and why).
    * `cap:`: the trees read in this pass, by path, after the last tree the previous pass read
      (default the start's `tidy_cap:`, 20).
    * `timeout:`: the call's bound (default 600 000).

  The pass first asks the start's `heavy:` (`fn -> :ok | {:refused, why} end`), and is refused
  with its answer while a heavy run holds its lease. It then reads, with no lock, each tree:
  rows at the path that have not ended keep it (`{:live, status}`), and so does a call of the
  name under way (`:starting`) or a sweep of it (`:sweeping`). Otherwise the project by the
  start's `projects:` (`fn project -> {:ok, %{repo, trunk, remote}} end`), `git worktree list`
  (on a branch, not the checkout itself), `git status` clean (`:dirty`, or
  `:dirty_interrupted_start` when the newest row at the path is a start a restart cut), no
  job, service or copy (`uses:`) and no process whose working directory is in it, and its head
  saved: `:landed` (`Worktree.landed?/2`: merging it into trunk changes nothing, which covers
  a squash merge) or `:pushed` (a remote branch of its name contains it). Else `:unpushed`.

  A tree queued is the sweep's (`sweep/3`): its path is taken in this process only while no
  row at it is live and no call of its name is under way, and the sweep reads every check
  again before `git worktree remove`, so work made since the pass is never removed. Its act's
  detail names the ignored files the removal deletes. The branch is never deleted.

  Answers `{:ok, [%{path, name, verdict}]}`, `verdict` `{:remove, how}` (dry), `{:queued,
  how}`, or `{:keep, why}`; `{:refused, :no_heavy}`, `:no_projects`, `:no_uses`, `:no_acts`,
  `{:tidy, :running}`, the `heavy:` refusal; `{:unknown, {:cwds, why}}` when the processes'
  working directories cannot be read. They are read from `/proc` on Linux and with `lsof` on
  macOS, which `programs:` then names; on any other host, or without `lsof` on macOS, nothing is
  read and nothing is removed.

      Sessions.tidy(sessions, scope: :all, dry: true, cap: 1000)
      #=> {:ok, [%{path: "/srv/caf/worktrees/app/app-fix", name: "app-fix",
      #           verdict: {:remove, :landed}}, ...]}
  """
  @spec tidy(GenServer.server(), keyword) :: outcome([map])
  def tidy(sessions, opts \\ []) do
    scope = Keyword.get(opts, :scope, :ended)
    dry = Keyword.get(opts, :dry, true)
    cap = Keyword.get(opts, :cap)

    with true <- scope in [:ended, :all] or names?(scope) or {:refused, {:bad, :scope}},
         true <- is_boolean(dry) or {:refused, {:bad, :dry}},
         true <- cap == nil or (is_integer(cap) and cap > 0) or {:refused, {:bad, :cap}},
         do: call(sessions, {:tidy, scope, dry, cap}, Keyword.get(opts, :timeout, 600_000))
  end

  defp names?({:names, names}), do: is_list(names) and Enum.all?(names, &is_binary/1)
  defp names?(_scope), do: false

  @doc """
  A migration step (F-129): the parent and project of each delegate that an earlier build kept
  only in `Delegates`' table, which `Delegates` hands over once, before it drops them. Each
  entry is `%{name, parent, project, ended}`; a delegate row of that name with no parent takes
  them, and with `ended: true` is `ended` when no process of it may live. Answers `{:ok,
  count}`, the rows that took something. Option: `:timeout`.
  """
  @spec adopt_tree(GenServer.server(), [map], keyword) :: outcome(non_neg_integer)
  def adopt_tree(sessions, entries, opts \\ []),
    do: call(sessions, {:adopt_tree, entries}, Keyword.get(opts, :timeout, @read))

  @doc """
  Hands `Sessions` a `Registry`'s cue (`%{topic: "registry:<host>:<account>", ids: ids}`): the
  rows of that account with no call under way are read again from the `Registry`'s rows. Each
  of them that runs interactive also takes its session's newest status line effort there
  (`line_effort`, F-347), when it names a level of `ClaudeCLI.efforts/0` other than the row's:
  the row's `effort`, with `effort_source` `status_line`. `Cues` hands it the topics `reads/0` declares. A `Stream`'s cue
  (`stream:<host>`) does the same for the host's delegates, and a `TmuxSampler`'s
  (`tmux:<host>:<server>`, sent when its rows change, as when a held socket goes away) for every
  row of the host, so a settle that met a socket dtach had not removed yet is taken again. Cues
  queued together are answered by one settle for each scope they name (F-795). Answers
  `:ok` at once; what it settles shows in the rows and their cues.

      Sessions.cue(sessions, %{topic: "registry:laptop:work", ids: [3]})
      #=> :ok
      Sessions.cue(sessions, %{topic: "tmux:laptop:caf", ids: [7]})
      #=> :ok
  """
  @spec cue(GenServer.server(), map) :: :ok
  def cue(sessions, %{topic: topic}), do: GenServer.cast(sessions, {:cue, topic})

  @doc "What `Sessions` reads, for `Cues`: the registries', the streams' and the samplers' cues."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(registry stream tmux), cue: &cue/2}

  @doc """
  The command of the viewer of session `name`, from its row: `dtach -a` of its socket
  (`Holder.viewer_argv/2`) for an interactive session, and `tail -F` of its event log for a
  headless delegate. `start` opens a viewer with this command, and `Recoveries` reopens a lost
  one with it, so the two never differ. Answers `{:ok, argv}`, `{:refused, :no_session}` when the
  host has no row of that name, or the refusal of the row's own command. A read: nothing is
  opened. Option: `:timeout` (ms, default 5 000).

      Sessions.viewer_argv(sessions, "main")
      #=> {:ok, ["/usr/bin/dtach", "-a", "/srv/caf/dtach/main.sock", "-E", "-z", "-r", "winch"]}
      Sessions.viewer_argv(sessions, "reviewer")
      #=> {:ok, ["/usr/bin/tail", "-F", "/srv/caf/home/streams/6f1c…/events.jsonl"]}
      Sessions.viewer_argv(sessions, "nobody")
      #=> {:refused, :no_session}
  """
  @spec viewer_argv(GenServer.server(), String.t(), keyword) :: outcome([String.t()])
  def viewer_argv(sessions, name, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @read)
    call(sessions, {:viewer_argv, name}, timeout)
  end

  @doc """
  What a stop waits at most, derived (F-248): its own steps, `steps`, plus the exit press's
  `press_wait/1` when it meets a dialog. No caller of a stop names a number shorter than this.

      iex> CodingAgentFramework.Sessions.stop_bound(30_000, 76_040)
      106_040
  """
  @spec stop_bound(pos_integer, pos_integer) :: pos_integer
  def stop_bound(steps, press_wait) when steps > 0 and press_wait > 0, do: steps + press_wait

  # A stop's call (F-248): `:timeout` is the stop's own steps (default 30 s); a row on a dialog
  # adds its exit press's wait, from the caller's `press:` (F-828b: asked of this process
  # first, a busy `Sessions` made that ask the call that timed out), and the server adds its
  # own `press:`, the same tree's, to the row's deadline. `:within` (ms from the call's arrival,
  # on this `Sessions`' `clock:`) is a caller's own deadline, which wins: a press it cuts answers
  # `{:unknown, {:cut, :end_press}}`. The call waits the derived bound and the slack, so the
  # caller never exits on the stop.
  defp stop_request(sessions, request, opts) do
    case Keyword.get(opts, :press) do
      press when is_integer(press) and press > 0 ->
        steps = Keyword.get(opts, :timeout, @timeout)
        message = Tuple.insert_at(request, tuple_size(request), Keyword.get(opts, :within))
        call(sessions, {message, steps}, stop_bound(steps, press_wait(press)) + @slack)

      _ ->
        {:refused, {:bad, :press}}
    end
  end

  defp request(sessions, request, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    tree = with {:start, _, _, launch, _, _} <- request, do: launch[:worktree], else: (_ -> nil)
    call(sessions, {request, timeout}, start_wait(timeout, tree))
  end

  @doc """
  The longest a start or a resume with `timeout:` `timeout` may take to answer, in ms, with the
  launch's `worktree:` or nil. `start/5` waits so long, and whoever waits on a start or keeps a
  deadline for one counts from this (F-901), so none gives up before the start may answer.

      iex> CodingAgentFramework.Sessions.start_wait(30_000, nil)
      60_000
  """
  @spec start_wait(pos_integer, map | nil) :: pos_integer
  def start_wait(timeout, worktree), do: timeout + budget(worktree) + @slack

  # A worktree start's time before its hold: its setup's deadline and its git commands' bounds.
  defp budget(%{project: %{setup_timeout: t}}) when is_integer(t) and t > 0,
    do: t + Tree.bound(@fetch)

  defp budget(_), do: 0

  defp call(sessions, message, wait) do
    GenServer.call(sessions, message, wait)
  catch
    :exit, {:noproc, _} -> {:refused, :no_sessions}
    :exit, {:timeout, _} -> {:unknown, {:timeout, wait}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    %Programs{host: host} = programs = Keyword.fetch!(opts, :programs)
    {first, most} = Keyword.get(opts, :end_cue, @end_cue)

    with {:ok, holder} <- Holder.new(programs, Keyword.fetch!(opts, :dir)),
         {:ok, procs} <- Holder.Process.new(programs, holder),
         {:ok, ps} <- Programs.take(programs, [:env, :ps, :tail]),
         {:ok, waiter} <- waiter(programs, Keyword.get(opts, :waiter)),
         {:ok, press} <- press_option(Keyword.get(opts, :inlet), Keyword.get(opts, :press)),
         {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)) do
      state = %{
        host: host,
        holder: holder,
        procs: procs,
        ps: ps,
        db: db,
        db_path: Keyword.fetch!(opts, :db),
        tmux: Keyword.fetch!(opts, :tmux),
        registry: Keyword.get(opts, :registry),
        stream: Keyword.get(opts, :stream),
        home: Keyword.get(opts, :home),
        notify: Keyword.get(opts, :notify, fn _ -> :ok end),
        size: Keyword.get(opts, :size, {200, 50}),
        poll: Keyword.get(opts, :poll, 200),
        permission_modes: Map.merge(@permission_modes, Keyword.get(opts, :permission_modes, %{})),
        nice: Keyword.get(opts, :nice, %{}),
        refused_models: Keyword.get(opts, :refused_models, []),
        replaced_models: Keyword.get(opts, :replaced_models, %{}),
        clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
        reaper: Keyword.get(opts, :reaper),
        open_to: Keyword.get(opts, :open_to),
        logged_out: Keyword.get(opts, :logged_out),
        pane_login: Keyword.get(opts, :pane_login),
        # The rows, by name, whose pane's success line has run its `pane_login:` (F-857).
        pane_logins: MapSet.new(),
        acts: Keyword.get(opts, :acts),
        waiter: waiter,
        git: Programs.fetch(programs, :git),
        # What a tree is taken back with (F-901).
        tools: Programs.take(programs, [:mv, :mkdir, :rm, :sleep]),
        cat: Programs.fetch(programs, :cat),
        prompt_max: ClaudeCLI.prompt_max(Programs.os(programs)),
        inlet: Keyword.get(opts, :inlet),
        intake: Keyword.get(opts, :intake),
        dialog: Keyword.get(opts, :dialog, &Dialog.ask/2),
        # The `timeout:` each press passes the `Inlet`, the tree's (F-828b). Nil with no `Inlet`.
        press: press,
        look: Keyword.get(opts, :look, 5_000),
        looking: false,
        # F-953: the repeat of the cue of the ends owed, and the cut ends last read as not idle.
        end_cue: %{first: first, most: most, gap: nil, ref: nil, timer: nil, held: []},
        # What cues named and a busy store kept from its settle (F-795).
        cued: [],
        # F-790: the messages whose work met the busy store, oldest first, and the one sent again.
        owed: [],
        repaying: nil,
        peeking: %{},
        emptying: %{},
        # name -> what the last try found in the scope of a stop (`stops_left/2`).
        lefts: %{},
        # name -> the ref of the read again of a release a row with no call has nil (F-424).
        rereading: %{},
        # name -> the ref of the read of a running row's pane for a menu under way (F-198).
        menus: %{},
        # By name, `{start, ms}`: the first look in a row that found a wait it can't read (F-1095).
        unread: %{},
        # why the file of owed calls could not be read, so that it is logged once (F-1031)
        owed_unread: nil,
        worktrees: root(host, holder.sh, programs, Keyword.get(opts, :home)),
        # F-311: what uses a worktree besides its agent, and the sweeps asked and under way.
        uses: Keyword.get(opts, :uses),
        launch_env: Keyword.get(opts, :launch_env),
        ran_on: Keyword.get(opts, :ran_on),
        on_hosts:
          Keyword.get(opts, :on_hosts) || %{here: fn _, _ -> :ok end, tell: fn _ -> :ok end},
        # F-323: the copies of a swept tree on the hosts.
        copies: Keyword.get(opts, :copies),
        sweeps: %{queue: [], at: nil},
        # F-689: the tidy pass's reads, when it runs, its cap, the pass under way and where the
        # last one stopped.
        heavy: Keyword.get(opts, :heavy),
        projects: Keyword.get(opts, :projects),
        # F-809, `TidyOwed.tla`: the ends counted and the last one a finished pass served (a
        # pass is owed while `ends > done`), the one timer of a pass put off, and since when.
        tidy: %{
          at: Keyword.get(opts, :tidy, :asked),
          cap: Keyword.get(opts, :tidy_cap, 20),
          retry: Keyword.get(opts, :tidy_retry) || @tidy_retry,
          running: nil,
          after: nil,
          ends: 0,
          done: 0,
          timer: nil,
          since: nil
        },
        wake: %{gaps: Keyword.get(opts, :wake, @wake), rows: %{}, timer: nil},
        mark_again: Keyword.get(opts, :mark_again, @mark_again),
        cwds: cwd_read(programs),
        pending: %{}
      }

      {:ok, state, {:continue, :adopt}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  # F-828b: the press bound comes from the tree, which computes it for every caller of a press
  # from the `Inlet`'s own options. Asked of the `Inlet` as this process started, a slow `Inlet`
  # stopped `Sessions`.
  defp press_option(nil, _press), do: {:ok, nil}

  defp press_option(_inlet, press) when is_integer(press) and press > 0,
    do: {:ok, [timeout: press]}

  defp press_option(_inlet, _press), do: {:refused, {:bad, :press}}

  # The rows a previous life left are read after the start (F-739, "A start waits on nothing"),
  # before any message is read.
  @impl true
  def handle_continue(:adopt, state) do
    state.on_hosts.tell.(:all)
    adopt(state)
  end

  defp adopt(state) do
    # `ActsCut.tla`'s Read (F-949): the newest id, before this life's first claim. A read waits
    # for no write lock. With no answer there is no bound, so no cut is safe here, and the claims
    # stay open until the framework's next start.
    state =
      case if(state.acts, do: Acts.newest(state.acts), else: {:ok, 0}) do
        {:ok, upto} ->
          owing(state, {:cut, upto}, &cut(&1, upto))

        other ->
          uncut(state, other)
      end

    state = state |> owing(:adopt, &adopted/1) |> owing(:unmarked, &unmarked/1)
    {:noreply, owing(state, :ran_on, &fill_ran_on/1)}
  end

  # F-1066: a row of an earlier build kept no accounts, and a conversation moved before then must
  # not stop at Claude Code's question. A row that no store names another account for stays NULL.
  defp fill_ran_on(%{ran_on: nil} = state), do: state

  defp fill_ran_on(state) do
    for %{ran_on: nil, session_id: id, account: account} = row when is_binary(id) <-
          Table.live(state.db, state.host.name),
        is_binary(account),
        [_ | _] = others <- [state.ran_on.(row.name, id) -- [account]],
        do: write(state, row, ran_on: JSON.encode!(others ++ [account]))

    state
  end

  # A start this process's last life claimed and never answered: its call ended with it. An
  # unknown owes the cut: taken late, or twice, it takes no claim of this life.
  defp cut(%{acts: nil} = state, _upto), do: state

  defp cut(state, upto) do
    case Acts.interrupt(state.acts, actor(state), upto: upto) do
      {:ok, _} -> state
      {:unknown, _} -> busy!({:unknown, :store_busy})
      refused -> uncut(state, refused)
    end
  end

  defp uncut(state, answer) do
    Logger.warning("sessions: the last life's claims stay open: #{inspect(answer)}")
    state
  end

  defp adopted(state) do
    # A press marked before this process's last life ended may have gone: cut, never pressed
    # again unless a person clears it, and its row in `Acts` settled unknown, for that clear.
    for row <- Table.with_status(state.db, state.host.name, "dialog"),
        answers = Dialog.after_restart(row) do
      for {_, %{mark: "pressing", act: act}} <- Dialog.answers(row),
          state.acts,
          do: Acts.settle(state.acts, act, :unknown, reason: :cut, acted: true)

      write(state, row, answers: answers)
    end

    # A menu's press marked before then may have gone too: unknown, never pressed again
    # (Menu.tla's Recover), for a person at the viewer.
    for row <- Table.with_status(state.db, state.host.name, "running"),
        field = Menu.after_restart(Agents.menu(row)) do
      if state.acts && field["act"],
        do: Acts.settle(state.acts, field["act"], :unknown, reason: :cut, acted: true)

      write(state, row, menu: Store.text(field))
    end

    # A compaction read before then may have ended since: unknown, until a look reads the pane
    # (Compaction.tla's Up).
    for row <- Table.with_status(state.db, state.host.name, "running"),
        field = Compaction.after_restart(Compaction.field(row)),
        do: write(state, row, compacting: Store.text(field))

    state = wake_later(state, settle(state, :all, true))

    # The ends that the last life left owed.
    send(self(), :end_owed)
    look_later(state)
  end

  # F-795: on a busy host cues come faster than a settle ends, and each queued cue ran a settle
  # of its own while starts and stops waited behind them all. A settle reads every row afresh,
  # so one settle for what the queued cues name answers them all, as in `Delegates` (F-261).
  # A cue that meets a busy store is skipped (F-469). What it names stays in `cued`, since the
  # cues that would have settled it again were taken with it: the next cue settles it.
  @impl true
  def handle_cast({:cue, topic}, state) do
    named = [topic] |> queued_cues() |> Enum.flat_map(&cued(state, &1))
    scopes = Enum.uniq(state.cued ++ named)
    all? = :all in scopes
    # `:all` first: its settle covers every other scope's.
    {first, rest} = Enum.split_with(scopes, &(&1 == :all))

    state =
      Skip.tick(__MODULE__, %{state | cued: first ++ rest}, fn state ->
        {_, state} = Skip.steps(__MODULE__, state, state.cued, &settle_cued(&1, &2, all?))
        state
      end)

    # A row the settle made running has its pane read for a menu on the interval.
    {:noreply, if(scopes == [], do: state, else: look_later(state))}
  end

  # A call that meets a busy store answers `{:unknown, :store_busy}` (F-469). A start's own
  # first write is its row: the files it wrote before stay, and its claim is settled
  # (`written/4`); once its process is held, a busy write no longer ends the call
  # (`hold_and_view/3`).
  @impl true
  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  # F-829 (`Move.tla`'s Written and NotStarting): the row is read before the caller's deadline,
  # so a late call to a row that starts answers `{:exists, "starting"}`, and its caller waits on
  # that start; a late call to a free row still answers `caller_gone`. The deadline is checked
  # again by the claim and inside the row's own write, so a start whose steps outlast its caller
  # writes no row.
  defp handle_request({{:start, name, account, launch, resume, by}, timeout}, from, state) do
    with :ok <- not_made(state, name, launch[:order]),
         :ok <- free(state, name),
         :ok <- in_time(state, name, by),
         launch = model(state, name, resume, launch),
         # Every start and resume comes here, the row's own model included (F-915). The parts
         # before it refused a replaced name that was given, so one here was stored (F-1054).
         {launch, replaced} = newest(state, name, resume, launch),
         :ok <- ClaudeCLI.allowed(launch[:model], state.refused_models, state.replaced_models),
         launch = title(state, name, launch),
         {:ok, place} <- place(state, name, launch),
         # Read before the row is written over: what the name's last row left at the path.
         how = start_kind(state, name, place, resume),
         {:ok, role} <- Keyword.fetch(launch, :role) |> required(:role),
         {:ok, agent} <- agent(state, name, role, launch, place, resume),
         {:ok, trust} <- trust(state, name, launch, place, agent),
         {:ok, launch} <- launch_env(state, name, agent.project, launch),
         ran_on = ran_on(state, name, resume, account),
         launch = other_account(launch, ran_on, account),
         {:ok, size} <- size(Keyword.get(launch, :size, state.size)),
         {:ok, way} <- way(state, role, account, name, place.cwd, resume, launch),
         :ok <- memory(state, account, place.cwd),
         :ok <- side_panel(way, account, name),
         due = due_trusted(state, way, account, name),
         deadline = state.clock.() + timeout + budget(place.tree),
         row = new_row(state, name, account, role, place, resume, way, deadline, launch),
         row = Map.merge(row, agent),
         row = Map.merge(row, %{trust: trust, ran_on: JSON.encode!(ran_on)}),
         release = release(state, role, launch),
         row = Map.put(row, :release, release_of(release)),
         # The program's path, so a release not read is read again after the call (F-424).
         row = Map.put(row, :claude, if(role == :parent, do: launch[:claude])),
         # The files the launch names, so its servers can be read later (F-781c).
         {:ok, mcp} <- ClaudeCLI.mcp_configs(account, launch),
         row = Map.put(row, :mcp, JSON.encode!(mcp)),
         row = Map.put(row, :expects, expects(way, mcp)),
         {:ok, viewer} <- viewer_command(state, row),
         {:ok, act} <- claim(state, name, resume, replaced, by),
         {:ok, id} <- written(state, row, act, by) do
      # RowWritten: the row first, as starting, with the start's wall-clock deadline.
      row = Map.put(row, :id, id)
      announce(state, row)
      state.on_hosts.tell.(name)

      pending = %{
        kind: :start,
        from: from,
        row: row,
        deadline: deadline,
        way: way,
        viewer: viewer,
        size: size,
        act: act,
        # The release's read (F-410): read again at each check while it is unknown.
        release: release,
        claude: launch[:claude],
        releasing: nil
      }

      # What is left before the hold runs in a task, since other calls go on meanwhile: the
      # tree's Checked, Added and setup, which may take minutes, and the due mark's next tries
      # (F-1097). The task is linked, so Sessions' death ends it, and the reaper its commands'
      # groups.
      # An interactive start's tree is marked trusted on its account before the hold (F-255): a
      # headless one meets no trust dialog.
      steps =
        case place.tree do
          nil ->
            fn -> {nil, :ok} end

          tree ->
            run = runner(state)
            trust = if Map.has_key?(way, :stream), do: nil, else: account
            fn -> prepare(run, tree, place.cwd, how, trust) end
        end

      if place.tree == nil and due == :ok do
        {:noreply, hold_and_view(state, name, pending)}
      else
        task = Task.async(fn -> with {_, :ok} = made <- steps.(), do: due_again(due, made) end)

        {:noreply,
         put_in(state.pending[name], %{pending | kind: :tree} |> Map.put(:task, task.ref))}
      end
    else
      {:late, state} -> {:reply, {:refused, :caller_gone}, state}
      {:no_row, refused, state} -> {:reply, refused, state}
      {:busy, state} -> {:reply, {:unknown, :store_busy}, state}
      failed -> {:reply, failed, state}
    end
  end

  # F-828 (`Dialog.tla`'s and `Menu.tla`'s Take): a press read past its caller's deadline is
  # refused before anything is claimed, marked or pressed; the person may answer again at once.
  defp handle_request({:press, by, request}, from, state) do
    case in_time(state, elem(request, 1), by) do
      :ok -> handle_request(request, from, state)
      refused -> {:reply, refused, state}
    end
  end

  defp handle_request({:sweep, names}, _from, state) do
    with true <- state.uses != nil or {:refused, :no_uses},
         true <- state.acts != nil or {:refused, :no_acts},
         {:ok, _root} <- state.worktrees,
         {:ok, _git} <- state.git do
      names =
        if names == :all,
          do: Table.ended_names(state.db, state.host.name),
          else: Enum.uniq(names)

      new = names -- [state.sweeps.at[:name] | state.sweeps.queue]
      state = clear_aside(put_in(state.sweeps.queue, state.sweeps.queue ++ new))

      # F-689: with `tidy: :ends`, a pass after the queue. F-809: the end is counted, and owed
      # until a pass that started after it has answered (`TidyOwed.tla`'s Ends).
      state = if state.tidy.at == :ends, do: tidy_end(state), else: state

      {:reply, {:ok, length(new)}, state}
    else
      refused -> {:reply, refused, state}
    end
  end

  # The press goes in a task: its answer replies to the caller once it comes back.
  defp handle_request({:answer_dialog, name, kind, label, by, at}, from, state) do
    with %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
         "dialog" <- row.status,
         :ok <- Dialog.check(row, kind, label, at),
         :ok <- press(state, row, kind, label, by, from) do
      {:noreply, state}
    else
      status when is_binary(status) -> {:reply, {:refused, {:not_on_dialog, status}}, state}
      refused -> {:reply, refused, state}
    end
  end

  # Menu.tla's Take: checked against the row's menu, its act claimed, marked pressing, then the
  # press in a task, whose answer replies to the caller once it comes back. An answer again
  # (F-681, Again) reads the pane first and claims a key that names the unknown answer.
  defp handle_request({:answer_menu, name, at, choice, by}, from, state) do
    with %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
         true <- Agents.running?(row) or {:refused, {:not_running, row.status}},
         field = Agents.menu(row),
         {:ok, prior} <- menu_try(state, row, field, at, choice),
         true <- state.inlet != nil or {:refused, :no_inlet},
         {:ok, act} <- menu_act(state, by, row, at, prior) do
      fields = %{"label" => choice, "by" => by, "act" => act}
      fields = if prior, do: Map.put(fields, "after", prior), else: fields
      write(state, row, menu: Store.text(Menu.mark(field, "pressing", fields)))
      {inlet, release, press} = {state.inlet, row.release, state.press}
      key = if choice == "esc", do: :esc, else: choice
      {menu, another} = pressed(state, row, field, choice)

      Task.async(fn ->
        answer =
          try do
            inlet
            |> Inlet.choose(name, menu, key, [release: release, another: another] ++ press)
            |> not_stored()
          catch
            how, _ -> {:unknown, {how, :press}}
          end

        {:menu_pressed, %{name: name, at: at, act: act, from: from}, answer}
      end)

      # A read of the pane under way began before the mark: its answer is not taken.
      {:noreply, %{state | menus: Map.delete(state.menus, name)}}
    else
      refused -> {:reply, refused, state}
    end
  end

  # Dialog.tla's Clear: a press a restart cut, cleared by a person once the pane, read now,
  # still shows that dialog with its first option selected, so no key of it moved or landed.
  defp handle_request({:clear_dialog, name, kind}, _from, state) do
    reply =
      with %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
           "dialog" <- row.status,
           {:ok, answers} <- Dialog.clear(row, kind),
           :ok <- unmoved(state, row, kind) do
        write(state, row, answers: answers)
        act = answers[kind][:act]
        if act && state.acts, do: Acts.clear(state.acts, [act])
        {:ok, :cleared}
      else
        status when is_binary(status) -> {:refused, {:not_on_dialog, status}}
        refused -> refused
      end

    {:reply, reply, state}
  end

  defp handle_request(:ends_owed, _from, state) do
    rows = Enum.reject(owing_ends(state), &Map.has_key?(state.pending, &1.name))
    {owed, held} = Enum.split_with(rows, &(&1.reason != "end_cut" or idle?(state, &1)))

    owed =
      for row <- owed do
        %{
          name: row.name,
          socket: row.socket,
          status: row.status,
          record: %{pid: row.pid, start: row.proc_start}
        }
      end

    {:reply, {:ok, owed}, put_in(state.end_cue.held, Enum.map(held, & &1.name))}
  end

  defp handle_request(:stops_left, _from, state) do
    told = state.clock.() - @left_told

    left =
      for %{reason: "left", deadline: since} = row when since <= told <-
            Table.with_status(state.db, state.host.name, "stopping") do
        unread = %{unit: Holder.unit(state.holder, row.socket), count: nil, pids: []}
        says = state.lefts[row.name] || Holder.Process.left_text(unread)
        %{name: row.name, socket: row.socket, parent: row.parent, since: since, says: says}
      end

    {:reply, {:ok, left}, state}
  end

  defp handle_request({:declare, name, project}, _from, state) do
    reply =
      with true <- (Worktree.name?(name) and is_binary(project)) or {:refused, {:bad, :name}},
           row = Table.get(state.db, state.host.name, name),
           true <- row == nil or row.kind == "main" or {:refused, {:not_main, row.kind}} do
        id = Table.declare(state.db, state.host.name, name, project)
        state.notify.(%{topic: topic(state), ids: [id]})
        {:ok, Table.get(state.db, state.host.name, name)}
      end

    {:reply, reply, state}
  end

  defp handle_request({:import_main, name, entry}, _from, state) do
    reply =
      with :ok <- imported_entry(name, entry),
           {:ok, meta} <- if(entry[:meta], do: Table.meta_text(entry.meta), else: {:ok, nil}) do
        row = Table.get(state.db, state.host.name, name)

        cond do
          row != nil and row.kind == "main" and row.session_id == entry.session_id ->
            {:ok, :already}

          row == nil or (Agents.declared?(row) and row.project in [nil, entry.project]) ->
            fields = Map.take(entry, [:project, :account, :session_id, :cwd])
            id = Table.imported(state.db, state.host.name, name, Map.put(fields, :meta, meta))
            state.notify.(%{topic: topic(state), ids: [id]})
            {:ok, Table.get(state.db, state.host.name, name)}

          true ->
            {:refused, {:exists, row.status}}
        end
      end

    {:reply, reply, state}
  end

  defp handle_request({:put_meta, name, meta}, _from, state) do
    reply =
      with {:ok, text} <- Table.meta_text(meta),
           %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session} do
        Table.update(state.db, row.id, meta: text)
        announce(state, row)
        {:ok, Table.get(state.db, state.host.name, name)}
      end

    {:reply, reply, state}
  end

  defp handle_request({:ran, name}, _from, state) do
    reply =
      with %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session} do
        case File.stat(Holder.Process.record_path(state.procs, row.socket), time: :posix) do
          # A file's time is in whole seconds, so one of the row's own second counts.
          {:ok, %{mtime: at}} -> {:ok, (at + 1) * 1000 > row.started_at}
          {:error, :enoent} -> {:ok, false}
          {:error, reason} -> {:unknown, {:record, reason}}
        end
      end

    {:reply, reply, state}
  end

  # The row's files are read in the caller: this process reads no file for a read.
  defp handle_request({:mcp_configs, name}, _from, state) do
    reply =
      case Table.get(state.db, state.host.name, name) do
        nil -> {:refused, {:no_agent, name}}
        %{mcp: nil} -> {:unknown, :not_recorded}
        %{mcp: text} -> JSON.decode(text)
      end

    {:reply, reply, state}
  end

  defp handle_request({:unreadable, name}, _from, state) do
    reply =
      with {:ok, row} <- running_row(state, name) do
        case Agents.unreadable(row) do
          nil ->
            field = %{"at" => state.clock.(), "start" => row.started_at}
            write(state, row, unreadable: JSON.encode!(field))
            {:ok, :opened}

          # A look's prompt is the write's from here on (F-1095): its redraw key is spent, so the
          # prompt may not close while the screen still reads unrecognized.
          %{"by" => _look} = field ->
            write(state, row, unreadable: field |> Map.delete("by") |> JSON.encode!())
            {:ok, :open}

          _field ->
            {:ok, :open}
        end
      end

    {:reply, reply, state}
  end

  defp handle_request({:unreadable_way, name, at}, _from, state) do
    reply =
      with {:ok, row} <- running_row(state, name),
           %{"at" => ^at} <- Agents.unreadable(row) || {:refused, :settled},
           true <- state.inlet != nil or {:refused, :no_inlet} do
        {:ok, state.inlet, row.release}
      else
        %{} -> {:refused, :settled}
        refused -> refused
      end

    {:reply, reply, state}
  end

  # The way's answer on the field, only while the prompt it answered is still the open one.
  defp handle_request({:unreadable_took, name, at, way, answer}, _from, state) do
    with {:ok, row} <- running_row(state, name),
         %{"at" => ^at} = field <- Agents.unreadable(row) do
      case {way, answer} do
        {_way, {:ok, _}} ->
          write(state, row, unreadable: nil)

        # A new prompt, so a new id: its `at` is later than the old one's, the clock even if
        # it has not moved since. Its key is spent, so it is no look's (F-1095).
        {:redraw, {:unknown, {:screen, :unrecognized}}} ->
          field = %{Map.delete(field, "by") | "at" => max(state.clock.(), at + 1)}
          write(state, row, unreadable: JSON.encode!(field))

        # The key may have gone, and the `Inlet` counts it as spent.
        {:redraw, {:unknown, {:key, _}}} ->
          write(state, row, unreadable: field |> Map.delete("by") |> JSON.encode!())

        {:interrupt, {:unknown, {:screen, :unrecognized}}} ->
          write(state, row, unreadable: nil)

        _kept ->
          :ok
      end
    end

    # An interrupt that left the dialog standing: two looks from now open the prompt again.
    {:reply, :ok, %{state | unread: Map.delete(state.unread, name)}}
  end

  defp handle_request({:switched, name, pid, change}, _from, state) do
    reply =
      with {:ok, fields} <- switch_fields(change),
           %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
           :ok <-
             if(row.status == "running", do: :ok, else: {:refused, {:not_running, row.status}}),
           :ok <- if(row.pid == pid, do: :ok, else: {:refused, :replaced}) do
        write(state, row, fields)
        {:ok, Table.get(state.db, state.host.name, name)}
      end

    {:reply, reply, state}
  end

  defp handle_request({:aside, name, pid, mark}, _from, state) do
    now = state.clock.()

    reply =
      with %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
           :ok <- if(row.pid == pid, do: :ok, else: {:refused, :replaced}),
           {:ok, text} <- aside_text(row, mark, now) do
        write(state, row, aside: text)
        {:ok, Table.get(state.db, state.host.name, name)}
      end

    {:reply, reply, state}
  end

  defp handle_request({:put_limit, name, limit, from}, _from, state) do
    reply =
      with {:ok, text} <- limit_text(limit),
           %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
           :ok <- limit_from(row, from) do
        Table.update(state.db, row.id, usage_limit: text)
        announce(state, row)
        {:ok, Table.get(state.db, state.host.name, name)}
      end

    {:reply, reply, state}
  end

  defp handle_request({:answer_limit, name, kind, choice, by}, _from, state) do
    reply =
      with true <- (is_binary(by) and by != "") or {:refused, {:bad, :by}},
           %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
           {:ok, limit} <- Limit.answer(Agents.limit(row), kind, choice, by),
           {:ok, text} <- limit_text(limit) do
        Table.update(state.db, row.id, usage_limit: text)
        announce(state, row)
        {:ok, Table.get(state.db, state.host.name, name)}
      end

    {:reply, reply, state}
  end

  defp handle_request({:put_share, name, account, entry, from}, _from, state) do
    reply =
      with %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
           true <- Share.of(row)[account] == from || {:refused, :moved},
           do: write_share(state, row, account, entry)

    {:reply, reply, state}
  end

  defp handle_request({:answer_share, name, {account, _} = crossing, choice, by}, _from, state) do
    reply =
      with true <- (is_binary(by) and by != "") or {:refused, {:bad, :by}},
           %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
           {:ok, entry} <- Share.answer(row, crossing, choice, by),
           do: write_share(state, row, account, entry)

    {:reply, reply, state}
  end

  # The press goes in a task, as a dialog's: its answer replies to the caller once it is back.
  defp handle_request({:press_limit, name, label}, from, state) do
    with %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
         true <- Agents.running?(row) or {:refused, {:not_running, row.status}},
         false <- Agents.headless?(row) and {:refused, :headless},
         limit = Agents.limit(row),
         "press" <- Limit.step(limit) || {:refused, {:step, nil}},
         true <- label in (limit["options"] || []) or {:refused, {:no_option, label}},
         true <- state.inlet != nil or {:refused, :no_inlet} do
      {inlet, release, press} = {state.inlet, row.release, state.press}

      Task.async(fn ->
        answer =
          try do
            Inlet.choose(inlet, name, :usage_limit_menu, label, [release: release] ++ press)
          catch
            how, _ -> {:unknown, {how, :press}}
          end

        {:limit_pressed, from, answer}
      end)

      {:noreply, state}
    else
      step when is_binary(step) -> {:reply, {:refused, {:step, step}}, state}
      refused -> {:reply, refused, state}
    end
  end

  defp handle_request({:ended, name}, _from, state) do
    reply =
      case Table.get(state.db, state.host.name, name) do
        nil ->
          {:refused, :no_session}

        %{kind: "main"} ->
          {:refused, :main}

        %{status: "ended"} ->
          {:ok, :ended}

        # A move resumes it: its process may live again.
        %{move: phase} when is_binary(phase) ->
          {:refused, {:moving, phase}}

        row ->
          if Agents.free?(row) and not Map.has_key?(state.pending, name) do
            write(state, row, status: "ended", worktree: kept(row))
            {:ok, :ended}
          else
            {:refused, {:not_free, row.status}}
          end
      end

    {:reply, reply, state}
  end

  defp handle_request({:tidy, scope, dry, cap}, from, state) do
    case start_tidy(state, scope, dry, cap || state.tidy.cap, from) do
      {:ok, state} -> {:noreply, state}
      refused -> {:reply, refused, state}
    end
  end

  defp handle_request({:release, name}, from, state) do
    with %{} = row <- Table.get(state.db, state.host.name, name) || {:refused, :no_session},
         true <- Agents.ended?(row) or {:refused, {:not_ended, row.status}} do
      answer = if row.released_at, do: :already, else: :released
      if answer == :released, do: write(state, row, released_at: System.os_time(:millisecond))
      {:reply, _asked, state} = handle_request({:sweep, [name]}, from, state)
      {:reply, {:ok, answer}, state}
    else
      refused -> {:reply, refused, state}
    end
  end

  defp handle_request({:adopt_tree, entries}, _from, state) do
    taken =
      for %{name: name, parent: parent} = e <- entries,
          is_binary(parent),
          %{kind: "delegate", parent: nil} = row <- [Table.get(state.db, state.host.name, name)] do
        ended = if e[:ended] && Agents.free?(row), do: [status: "ended"], else: []
        write(state, row, [parent: parent, project: e[:project]] ++ ended)
      end

    {:reply, {:ok, length(taken)}, state}
  end

  defp handle_request({:viewer_argv, name}, _from, state) do
    reply =
      case Table.get(state.db, state.host.name, name) do
        nil -> {:refused, :no_session}
        row -> viewer_command(state, row)
      end

    {:reply, reply, state}
  end

  # F-788: a begin past its deadline writes nothing (`Move.tla`'s BeginLands), so the Mover's
  # sweep, reading the row after it, knows the begin never lands.
  defp handle_request({:begin_move, name, move}, _from, state) do
    past = state.clock.() >= move.deadline

    reply =
      case past || Table.get(state.db, state.host.name, name) do
        true ->
          {:refused, :caller_gone}

        nil ->
          {:refused, :no_session}

        %{move: phase} when is_binary(phase) ->
          {:refused, {:moving, phase}}

        %{account: account} when account == move.to and not is_map_key(move, :program) ->
          {:refused, {:same_account, move.to}}

        %{status: "running", pid: pid} = row when is_integer(pid) ->
          if Map.has_key?(state.pending, name) do
            {:refused, {:not_running, "calling"}}
          else
            write_move(state, row, move)
          end

        # A limited agent whose process is gone (F-191, `Move.tla`'s LimitMove): no drain and
        # no stop, the move goes on from the copy.
        row when not is_map_key(state.pending, name) and not is_map_key(move, :program) ->
          if Agents.free?(row) and Agents.limit(row) != nil,
            do: write_move(state, row, move),
            else: {:refused, {:not_running, row.status}}

        row ->
          {:refused, {:not_running, row.status}}
      end

    {:reply, reply, state}
  end

  defp handle_request({:move_act, name}, _from, state) do
    reply =
      case Table.get(state.db, state.host.name, name) do
        nil -> {:refused, :no_session}
        row -> {:ok, row.move_act}
      end

    {:reply, reply, state}
  end

  defp handle_request({:move_phase, name, phase, fields}, _from, state) do
    reply =
      case Table.get(state.db, state.host.name, name) do
        nil ->
          {:refused, :no_session}

        %{move: nil} ->
          {:refused, :no_move}

        row when is_nil(phase) ->
          clear = [move: nil, move_from: nil, move_to: nil, move_act: nil, move_deadline: nil]
          clear = clear ++ [move_waits: nil, move_program: nil]
          write(state, row, clear ++ left(row, fields[:left]))
          {:ok, :ok}

        row when phase in ~w(draining stopping copying resuming verifying returning) ->
          extra = for {k, v} <- fields, k in [:to, :act, :deadline], do: {:"move_#{k}", v}
          # F-690: what the drain waits on, and F-788 a refresh's programs, as JSON.
          extra = extra ++ for {:waits, w} <- fields, do: {:move_waits, w && JSON.encode!(w)}
          extra = extra ++ for {:program, p} <- fields, do: {:move_program, JSON.encode!(p)}
          write(state, row, [move: phase] ++ extra)
          {:ok, :ok}

        _row ->
          {:refused, {:bad, :phase}}
      end

    {:reply, reply, state}
  end

  # Team.tla's MainEnds: the delegates checked and the row moved in one step of this process,
  # so no delegate starts under it after the check (`agent/6` refuses an ended parent).
  defp handle_request({{:end_main, name, force, within}, timeout}, from, state) do
    row = Table.get(state.db, state.host.name, name)

    case row && end_check(state, row) do
      nil ->
        {:reply, {:refused, :no_session}, state}

      :ended ->
        {:reply, {:ok, :ended}, state}

      :free ->
        write(state, row, status: "ended", reason: nil)
        {:reply, {:ok, :ended}, state}

      :running ->
        handle_call({{:stop, name, :end_main, force, nil, nil, within}, timeout}, from, state)

      refused ->
        {:reply, refused, state}
    end
  end

  # F-827 (`Move.tla`'s LateStopRead): a stop read past its caller's deadline writes nothing,
  # and one read before it waits no longer than it, so no SIGTERM goes after the caller gave up.
  # F-952: nor does one write anything whose run is not the row's.
  defp handle_request({{:stop, name, how, force, by, run, within}, timeout}, from, state) do
    with :ok <- in_time(state, name, by),
         :ok <- same_run(state, name, run) do
      take_stop({{:stop, name, how, force, within}, timeout}, by, from, state)
    else
      refused -> {:reply, refused, state}
    end
  end

  defp same_run(_state, _name, nil), do: :ok

  defp same_run(state, name, run) do
    case Table.get(state.db, state.host.name, name) do
      %{started_at: other} when other != run -> {:refused, {:other_run, other}}
      _ -> :ok
    end
  end

  defp take_stop({{:stop, name, how, force, within}, timeout}, by, from, state) do
    now = state.clock.()
    cap = Enum.min(Enum.reject([within && now + within, by], &is_nil/1), fn -> nil end)
    steps_end = now + timeout
    deadline = if cap, do: min(cap, steps_end), else: steps_end

    case Table.get(state.db, state.host.name, name) do
      %{kind: kind} when how == :refresh and kind != "main" ->
        {:reply, {:refused, {:not_main, kind}}, state}

      %{role: role} when how == :now and role != "delegate" ->
        {:reply, {:refused, {:not_delegate, role}}, state}

      %{status: status, pid: pid} = row
      when is_integer(pid) and
             (status == "running" or
                (how == :end_main and status == "stopping" and row.reason == "end_cut")) ->
        # StopAsked, with the stop's own deadline in the row: from here `Mailbox` marks no row
        # to the session, so a row it marked before is the only one the idle read waits for.
        # A main session's end is kept on the row (F-143's new-4), so the settle ends it after
        # a stop that answered unknown.
        case held_move(state, row, how) do
          {:not_idle, _} = busy ->
            {:reply, {:refused, busy}, state}

          _ask ->
            ending = if how == :end_main, do: [end_asked: state.clock.()], else: []
            write(state, row, [status: "stopping", reason: nil, deadline: deadline] ++ ending)
            pending = %{kind: :ask, from: from, row: row, deadline: deadline, how: how}
            # The first read has a message of its own, so a busy store that it meets is owed, not
            # answered `store_busy` with the row written `stopping` (F-953).
            send(self(), {:check, name})
            {:noreply, put_in(state.pending[name], Map.put(pending, :force, force))}
        end

      # Dialog.tla's AskEnd and EndPress (F-231): a row on a dialog has no session file to read
      # idle from. Its dialog's exit option is pressed, as a person's answer, checked; a dialog
      # with none, or whose answer is marked, gets SIGTERM to its held program's record (Stop,
      # EndTerm). The row waits until its process is gone; then it is stopped, as "No, exit"
      # leaves it, or ended for a main session's end.
      %{status: "dialog"} = row
      when how in [:end, :end_main] and not is_map_key(state.pending, name) ->
        # F-248: the exit press has its own bound, past the stop's steps; a caller's `cap` wins.
        allowed = steps_end + press_allowance(state)
        deadline = if cap, do: min(cap, allowed), else: allowed
        pending = %{kind: :stop, from: from, row: row, deadline: deadline, how: how}

        with {:ok, _process, record} <- held_record(state, row),
             {:ok, label} <- Dialog.exit_option(row),
             :ok <- press(state, row, :trust, label, ender(how), nil, true) do
          row = %{row | pid: record.pid, proc_start: record.start}

          if cap && cap < allowed,
            do: Process.send_after(self(), {:press_cut, name, deadline}, max(cap - now, 0))

          {:noreply, put_in(state.pending[name], %{pending | kind: :end_press, row: row})}
        else
          # An exit answer already claimed (`{:acts, _}`: its free is owed, F-792), or one `Acts`
          # is too busy to claim, is one a press cannot take now, as a marked one: SIGTERM, never
          # a refused end (EndEnds).
          {got, why}
          when {got, why} == {:unknown, :store_busy} or
                 (got == :refused and elem(why, 0) in [:no_exit, :answered, :acts]) ->
            case term_dialog(state, name, pending) do
              {:ok, state} -> {:noreply, state}
              unread -> {:reply, {:refused, unread}, state}
            end

          {:refused, _} = refused ->
            {:reply, refused, state}

          unread ->
            {:reply, {:refused, unread}, state}
        end

      # F-152: a delegate's start never confirmed (its init never came) has no turn to read
      # idle from either: its held program's record takes the SIGTERM, and the start is
      # refused once its process is gone. F-841: an interactive delegate's too (role
      # `parent`), whose pane shows no dialog `Dialog` takes (Dialog.tla's EndHeld).
      %{status: status, kind: "delegate"} = row
      when status in ~w(starting unknown) and how in [:end, :now] ->
        stop_unconfirmed(state, name, row, from, deadline)

      nil ->
        {:reply, {:refused, :no_session}, state}

      # What it asked for is so. Its caller may ask again after a restart.
      %{status: status} when how == :now and status in @free ->
        {:reply, {:ok, :stopped}, state}

      row ->
        {:reply, {:refused, {:not_running, row.status}}, state}
    end
  end

  # The start's own call, when under way and past its hold, waits for the exit and answers
  # refused; with no call under way (after a restart, or an unknown answer), the stop waits for
  # it and writes the row refused. A start still in its worktree or setup holds nothing yet.
  # The record is read and the stop answered here, in this call, before the name is put in
  # `pending`: a refused stop holds the name for no step, so the start's `{:check, name}` and
  # the settle run between any two stops, and stops asked again and again never keep a start
  # from its confirm. Dialog.tla takes the ask and the read as one step for that reason
  # (AskEnd, GoesOn); a read moved into a task would need the model split again (F-841).
  defp stop_unconfirmed(state, name, row, from, deadline) do
    pending = state.pending[name]

    with :ok <- stoppable(pending),
         {:ok, %{process: process, record: %{pid: _} = record}} <- held(state, row) do
      sent =
        if process == :live,
          do: Holder.Process.signal(state.procs, record, "TERM"),
          else: {:ok, :gone}

      row = Map.merge(row, %{pid: record.pid, proc_start: record.start})
      stop = %{from: from, sent: sent, deadline: deadline, record: record}
      send(self(), {:check, name})

      pending =
        if pending,
          do: Map.put(pending, :stop, stop),
          else: %{kind: :stop, from: from, row: row, deadline: deadline, how: :unconfirmed}

      {:noreply, put_in(state.pending[name], Map.put(pending, :sent, sent))}
    else
      {:refused, _} = refused -> {:reply, refused, state}
      other -> {:reply, {:refused, {:unread, other}}, state}
    end
  end

  # What this process's own press waits, from its `press:`; with no `Inlet` no press goes.
  defp press_allowance(%{press: [timeout: timeout]}), do: press_wait(timeout)
  defp press_allowance(_state), do: @read

  defp stoppable(nil), do: :ok
  defp stoppable(%{kind: :start, stop: _}), do: {:refused, :stopping}
  defp stoppable(%{kind: :start}), do: :ok
  # Another call of the start holds the name (its worktree or setup task): no record to read
  # yet, so the stop is refused `unread`, as an end Dialog.tla's EndHeld refuses.
  defp stoppable(%{kind: kind}), do: {:not_held, kind}

  # What a main session's end may do with its row: nothing more, write it ended, or stop it
  # first; refused while a delegate of it has not ended, a move or a call is under way, or a
  # process of it may live but does not run.
  defp end_check(state, row) do
    live =
      for %{kind: "delegate"} = d <- Table.children(state.db, state.host.name, row.name),
          not Agents.ended?(d),
          do: d.name

    cond do
      row.kind != "main" -> {:refused, {:not_main, row.kind}}
      row.status == "ended" -> :ended
      live != [] -> {:refused, {:delegates, Enum.sort(live)}}
      is_binary(row.move) -> {:refused, {:moving, row.move}}
      Map.has_key?(state.pending, row.name) -> {:refused, {:not_free, "calling"}}
      Agents.free?(row) -> :free
      row.status == "running" and is_integer(row.pid) -> :running
      # A cut end asked again begins anew (F-951, `Start.tla`'s StopBegins).
      row.status == "stopping" and row.reason == "end_cut" -> :running
      # A start that waits on its dialog is ended as a stop of it ends it (F-231).
      row.status == "dialog" -> :running
      true -> {:refused, {:not_free, row.status}}
    end
  end

  # The move's phase written on the row, with its accounts, its act and its deadline.
  # A refresh (F-788) has no drain: its stop is one read. Its programs go in the same write.
  defp write_move(state, row, move) do
    program = move[:program] && JSON.encode!(move.program)
    phase = if program, do: "stopping", else: "draining"
    fields = [move: phase, move_from: row.account, move_to: move.to, move_program: program]
    fields = fields ++ [move_act: move.act, move_deadline: move.deadline]

    # An ended agent freed its name, so another host may have it by now (F-891). One transaction: between two, a
    # host could take the name before the row says that it moves.
    begin = fn ->
      with :ok <- state.on_hosts.here.(state.db, row.name),
           do: Table.update(state.db, row.id, fields)
    end

    case Store.transaction(state.db, begin) do
      {:refused, _} = refused ->
        refused

      _written ->
        announce(state, row)
        state.on_hosts.tell.(row.name)
        {:ok, Table.get(state.db, state.host.name, row.name)}
    end
  end

  # The end asked, or waited for: a row `Mailbox` still has `sending` to an interactive session
  # holds the SIGTERM until it settles or the stop's deadline passes (F-122's new-1). A refusal
  # sends nothing and puts the row back to running.
  defp ask(state, name, %{row: row} = pending) do
    case ask_end(state, row, pending.how, Map.get(pending, :force, false)) do
      # A refresh's read is made once (`Move.tla`'s RefreshRead): a row sending refuses it now.
      {:refused, {:sending, _}} = refused when pending.how != :refresh ->
        state = put_in(state.pending[name], pending)

        wait(state, name, pending, fn ->
          write(state, row, status: "running", end_asked: nil)
          refused
        end)

      {:refused, _} = refused ->
        write(state, row, status: "running", end_asked: nil)
        done(state, name, pending, refused)

      {:at_dialog, waiting_for, sent} ->
        sent(state, name, Map.put(pending, :dialog, at_dialog(waiting_for)), sent)

      sent ->
        sent(state, name, pending, sent)
    end
  end

  # An unknown end may have gone out: the exit is waited for, and never sent again.
  defp sent(state, name, pending, sent) do
    send(self(), {:check, name})
    put_in(state.pending[name], Map.merge(pending, %{kind: :stop, sent: sent}))
  end

  # What a forced end at a dialog says (F-1092): only what the file said when it was read. It
  # does not tell whether anything ran beside the dialog, nor does any later read.
  defp at_dialog(waiting_for) do
    %{
      session_file: "waiting",
      waiting_for: waiting_for,
      cut: "the open turn, and any tool, subagent or background command beside the dialog"
    }
  end

  # A delegate's `end_session` line through Stream, once no row to it is open in `Mailbox`:
  # `Delegates` checked its report delivered before it asked.
  defp ask_end(state, %{role: "delegate"} = row, :end, force) do
    with :ok <- unless_forced(force, fn -> open(state, row.name, :open) end) do
      if state.stream,
        do: Stream.end_session(state.stream, row.session_id, timeout: @stream),
        else: {:refused, :no_stream}
    end
  end

  # A move's end of a delegate (`Move.tla`'s IdleRead and Term): SIGTERM by its record, once
  # Stream's fold, read now, says its turn ended and no row to it is `sending`. Its `queued` rows
  # stay for the process the move resumes; an `end_session` would have them settled ended.
  defp ask_end(state, %{role: "delegate"} = row, :move, _force) do
    with {:ok, fold} <- read_now(state, row) |> unread(),
         :ended <- Turn.stream(fold),
         :ok <- open(state, row.name, :sending) do
      Holder.Process.signal(state.procs, %{pid: row.pid, start: row.proc_start}, "TERM")
    else
      :gone -> {:ok, :gone}
      turn when is_atom(turn) -> {:refused, {:not_idle, turn}}
      refused -> refused
    end
  end

  # An end that waits for nothing (`StreamLink.tla`'s Kills). Its caller settles the rows to it.
  defp ask_end(state, %{role: "delegate"} = row, :now, _force),
    do: Holder.Process.signal(state.procs, %{pid: row.pid, start: row.proc_start}, "TERM")

  # A handover's refresh (F-788, `Move.tla`'s RefreshRead): one read, in the move's order, then
  # the input box last, since a person may be typing into it. Its SIGTERM follows the box's
  # read at once; a key typed between the two is the gap the model names (`late`).
  defp ask_end(state, row, :refresh, _force) do
    with {:idle, record} <- end_reading(state, row),
         :ok <- open(state, row.name, :sending),
         :ok <- box_empty(state, row) do
      Holder.Process.signal(state.procs, record, "TERM")
    else
      :gone -> {:ok, :gone}
      {:not_idle, _} = busy -> {:refused, busy}
      {:unread, _} = unread -> {:refused, unread}
      {:refused, _} = refused -> refused
    end
  end

  # StopAsked: SIGTERM by the row's pid and start time, once the session file of that process
  # reads idle and, in the same step, no `Mailbox` row to it is `sending`. A refusal sends
  # nothing; a process already gone is sent nothing and settles. The operator's forced end takes
  # `waiting` too (F-1092, `StopClaim.tla`'s DialogIsForced): no answer may ever come there.
  defp ask_end(state, row, how, force) do
    at_dialog? = force and how in [:end, :end_main]

    case limited_reading(state, row, how, end_reading(state, row, at_dialog?)) do
      {:idle, record} ->
        with :ok <- unless_forced(force, fn -> open(state, row.name, :sending) end),
             do: Holder.Process.signal(state.procs, record, "TERM")

      {:at_dialog, waiting_for, record} ->
        case Holder.Process.signal(state.procs, record, "TERM") do
          {:ok, :gone} -> {:ok, :gone}
          sent -> {:at_dialog, waiting_for, sent}
        end

      :gone ->
        {:ok, :gone}

      {:not_idle, _} = busy ->
        {:refused, busy}

      {:unread, _} = unread ->
        {:refused, unread}
    end
  end

  # A move's end of an interactive session at a usage limit (F-191, `Move.tla`'s IdleRead of a
  # limited turn): Claude Code's own wait and its menu are a `limited` turn, which only the move
  # takes as ended. What the session file says during them was never measured, so the screen
  # is read in its place, through the `Inlet`; the SIGTERM ends the wait (F-181). Any other
  # screen, or one not read, leaves the file's reading as it was.
  defp limited_reading(state, row, :move, {busy, _} = reading)
       when busy in [:not_idle, :unread] do
    with %{} <- Agents.limit(row),
         true <- state.inlet != nil,
         {:ok, screen} <- Inlet.look(state.inlet, row.name, row.release, timeout: @read),
         true <- limit_screen?(screen) do
      {:idle, %{pid: row.pid, start: row.proc_start}}
    else
      _ -> reading
    end
  end

  defp limited_reading(_state, _row, _how, reading), do: reading

  # F-1086 (`Move.tla`'s StopAskedAgain): `Mover` asks a held move's stop at each reader's cue, any
  # agent's. One that reads a turn, a dialog or a command still running is refused before its row
  # says `stopping`, so the row is written only for a stop that may go on. Any doubt asks the stop.
  defp held_move(state, %{role: "delegate"} = row, :move) do
    with {:ok, fold} <- read_now(state, row),
         turn when is_atom(turn) and turn not in [:ended, :gone] <- Turn.stream(fold),
         do: {:not_idle, turn}
  end

  defp held_move(state, row, :move),
    do: limited_reading(state, row, :move, end_reading(state, row))

  defp held_move(_state, _row, _how), do: nil

  # The input box, read on the screen through the `Inlet`: a draft, or a screen that is not an
  # ended turn, refuses a refresh's stop; a screen not read refuses it too.
  defp box_empty(%{inlet: nil}, _row), do: {:refused, {:unread, :no_inlet}}

  defp box_empty(state, row) do
    case Inlet.look(state.inlet, row.name, row.release, timeout: @read) do
      {:ok, %{state: :idle, box: :empty}} -> :ok
      {:ok, %{state: :idle, box: box}} -> {:refused, {:box, box}}
      {:ok, %{state: screen}} -> {:refused, {:not_idle, screen}}
      other -> {:refused, {:unread, {:screen, other}}}
    end
  end

  defp limit_screen?(%{state: :usage_limit_wait}), do: true
  defp limit_screen?(%{state: :dialog, kind: :usage_limit_menu}), do: true
  defp limit_screen?(_screen), do: false

  # F-829: the row, unless the caller's deadline passed while the start's steps ran. A late
  # start's claim is settled `failed`, reason `caller_gone`, before the caller is answered; one
  # that meets the busy store is owed (`answer_act/3`), never left `claimed`. Every step before
  # the row that leaves something behind is made again by the next start (the F-829 build note).
  # F-828b: a row's write that meets the busy store rolled back, so the start made nothing, and
  # its claim is settled `failed`, reason `store_busy`, by the same owed settle; left `claimed`,
  # it stayed open until a restart cut it. The caller reads `store_busy` and may call again.
  defp written(state, row, act, by) do
    case Table.starting(state.db, row, by, state.clock, state.on_hosts.here) do
      {:ok, id} ->
        {:ok, id}

      {:refused, :caller_gone} = gone ->
        Logger.debug("a start of #{row.name} past its caller's deadline at its row: not written")
        {:late, if(act, do: answer_act(state, act, gone), else: state)}

      {:refused, _} = refused ->
        {:no_row, refused, if(act, do: answer_act(state, act, refused), else: state)}
    end
  rescue
    Store.Busy ->
      Logger.debug("a start of #{row.name} met the busy store at its row: not written")
      {:busy, if(act, do: answer_act(state, act, {:refused, :store_busy}), else: state)}
  end

  # A start's or a resume's row in `Acts`, written before the agent row, with no state to claim:
  # each call is an act of its own. A row that cannot be written starts nothing. A claim `Acts`
  # reads past the caller's deadline writes nothing (F-828), and the start answers `caller_gone`.
  defp claim(%{acts: nil}, _name, _resume, _replaced, _by), do: {:ok, nil}

  defp claim(state, name, resume, replaced, by) do
    act = if(resume, do: :resume, else: :start)
    opts = [caller_deadline: by] ++ if(replaced, do: [detail: replaced], else: [])

    case Acts.claim(state.acts, actor(state), name, nil, act, opts) do
      {:refused, :caller_gone} = gone -> gone
      answer -> claim_answer(answer)
    end
  end

  # What `Acts` answers a claim (F-949): one that met its busy store made nothing, so the call
  # answers that word, and its caller may ask again.
  defp claim_answer({:ok, id}), do: {:ok, id}
  defp claim_answer({:unknown, :store_busy} = busy), do: busy
  defp claim_answer(other), do: {:refused, {:acts, other}}

  defp actor(state), do: "sessions:" <> state.host.name

  defp unread({:ok, _} = ok), do: ok
  defp unread(other), do: {:refused, {:unread, other}}

  # A forced stop (F-170) waits for no row to the session: its caller settles them after.
  defp unless_forced(true, _check), do: :ok
  defp unless_forced(false, check), do: check.()

  # The embedding app's read of `Mailbox` (`open_to:`): the ids of the rows to `name` that are
  # open (`queued` or `sending`), or only `sending`. With no `open_to:` the app runs no
  # `Mailbox`, and nothing is delivered to wait for.
  defp open(%{open_to: nil}, _name, _which), do: :ok

  defp open(state, name, which) do
    case state.open_to.(name, which) do
      {:ok, []} -> :ok
      {:ok, ids} when which == :sending -> {:refused, {:sending, ids}}
      {:ok, ids} -> {:refused, {:open, ids}}
      other -> {:refused, {:unread, {:mailbox, other}}}
    end
  end

  # The row's `aside` (`Aside.tla`'s Mark). No question is asked under a move, a stop or an end.
  defp aside_text(_row, nil, _now), do: {:ok, nil}

  defp aside_text(row, %{question: question, status: status, for: ms}, now) do
    cond do
      not (is_binary(question) and String.valid?(question)) -> {:refused, {:bad, :question}}
      status not in ["idle", "shell"] -> {:refused, {:bad, :status}}
      not (is_integer(ms) and ms > 0) -> {:refused, {:bad, :for}}
      row.status != "running" -> {:refused, {:not_running, row.status}}
      Agents.headless?(row) -> {:refused, :headless}
      Agents.moving?(row) -> {:refused, :moving}
      row.end_asked != nil -> {:refused, :ending}
      other = Agents.aside(row, now) -> {:refused, {:aside, other["question"]}}
      true -> {:ok, aside_json(row, question, status, now, now + ms)}
    end
  end

  defp aside_text(_row, _mark, _now), do: {:refused, {:bad, :mark}}

  defp aside_json(row, question, status, at, until) do
    JSON.encode!(%{
      "start" => row.started_at,
      "question" => question,
      "status" => status,
      "at" => at,
      "until" => until
    })
  end

  # What a stop reads before its SIGTERM, for an end whose own stop is over (F-951).
  defp idle?(state, row) do
    match?({:idle, _}, end_reading(state, row)) and open(state, row.name, :sending) == :ok
  end

  # With `at_dialog?`, a file that says `waiting` is read as that, with its `waitingFor`.
  defp end_reading(state, row, at_dialog? \\ false) do
    record = %{pid: row.pid, start: row.proc_start}

    with {:ok, registry} <- registry(state),
         {:ok, _} <- Registry.read(registry),
         {:ok, %{rows: files}} <- Registry.rows(registry, row.account) do
      case Turn.behind(row, Turn.file(row, files), state.clock.()) do
        %{alive: :live, status: "idle"} ->
          {:idle, record}

        %{alive: :live, status: "waiting", extra: extra} when at_dialog? ->
          {:at_dialog, extra["waitingFor"], record}

        %{alive: :live, status: status} ->
          {:not_idle, status}

        _ ->
          gone_or_not_idle(state, row)
      end
    else
      :error -> {:unread, :no_registry}
      other -> {:unread, other}
    end
  end

  # No live file names the process: it is gone, or runs with no file to read idle from.
  defp gone_or_not_idle(state, row) do
    case liveness(state, row) do
      gone when gone in [:gone, :replaced] -> :gone
      :live -> {:not_idle, nil}
      other -> {:unread, {:liveness, other}}
    end
  end

  @doc """
  The processes this host's rows owe an end that `Sessions` does not send: an `orphan` row's,
  a stop's whose deadline passed with its process alive (`stopping` with reason `no_exit`), and
  a cut end's (reason `end_cut`, F-951) while its session reads idle and no row to it is
  `sending`, both read in this call. Each has a pid and start time. `Recoveries` ends each by that record (`Start.tla`'s
  `Kill`). Answers `{:ok, [%{name: name, socket: socket, status: status, record: %{pid: pid,
  start: start}}]}`. A read; nothing is sent. Option: `:timeout` (ms, default 5 000).

  A row that comes to owe an end is cued on `owed:<host>` (F-953, `Start.tla`'s CueRepeats). The
  cue is sent again after 30 s, then after twice the gap before, up to 10 minutes, for as long as
  a row owes an end (`end_cue:`). The gap starts anew with each row that comes to owe one, a cut
  end that turned idle again included, and at a start of `Sessions`.

      Sessions.ends_owed(sessions)
      #=> {:ok, [%{name: "reviewer", socket: "reviewer", status: "orphan",
      #=>          record: %{pid: 4243, start: "Tue Nov 17 09:00:00 2026"}}]}
  """
  @spec ends_owed(GenServer.server(), keyword) :: outcome([map])
  def ends_owed(sessions, opts \\ []),
    do: call(sessions, :ends_owed, Keyword.get(opts, :timeout, @read))

  @doc """
  The stops of this host whose scope is not empty for 2 minutes or more (`stopping` with reason
  `left`, F-1016). `since` is when the stop was first found so (wall-clock ms), one value for one
  stop, also after a restart. `parent` is a delegate's, else nil. `says` is what the last try found.
  `Sessions` goes on trying; `Recoveries` tells of it. Each try of such a row is cued on
  `owed:<host>`. A read; nothing is sent. Option: `:timeout` (ms, default 5 000).

      Sessions.stops_left(sessions)
      #=> {:ok, [%{name: "app-main", socket: "app-main", parent: nil, since: 1797078600000,
      #=>          says: "The session's program ended, but …"}]}
  """
  @spec stops_left(GenServer.server(), keyword) :: outcome([map])
  def stops_left(sessions, opts \\ []),
    do: call(sessions, :stops_left, Keyword.get(opts, :timeout, @read))

  @impl true
  # F-248: a caller's own deadline cut an exit press that was still under way. The press may
  # have gone; the row stays `stopping`, and a later stop or the settle finds the truth.
  def handle_info({:press_cut, name, deadline}, state) do
    case state.pending[name] do
      %{kind: :end_press, deadline: ^deadline} = pending ->
        {:noreply, done(state, name, pending, {:unknown, {:cut, :end_press}})}

      _ ->
        {:noreply, state}
    end
  end

  # F-953 (`Start.tla`'s Cues): a row came to owe an end, or this process started. One cue for
  # every such message queued.
  def handle_info(:end_owed = message, state) do
    Queued.take(message)
    {:noreply, owing(state, message, &cue_ends(&1, &1.end_cue.first))}
  end

  # CueRepeats: a cue may be lost, and the look it brings may fail.
  def handle_info({:end_owed, ref} = message, %{end_cue: %{ref: ref}} = state) do
    again = fn %{end_cue: cue} = state -> cue_ends(state, min(cue.gap * 2, cue.most)) end
    {:noreply, owing(state, message, again)}
  end

  def handle_info({:end_owed, _stopped}, state), do: {:noreply, state}

  # F-790: each message below whose work meets the busy store is owed (`owing/3`): the look
  # sends it again, and a caller is answered at its deadline though it is still owed.
  def handle_info({:check, name} = message, state) do
    check = fn state ->
      case state.pending[name] do
        nil -> state
        pending -> check(state, name, pending)
      end
    end

    {:noreply, owing(state, message, check)}
  end

  # A hold's refusal, kept in its pending start (`told/5`): the row is written, then the caller
  # is told.
  def handle_info({:told, name} = message, state) do
    told = fn state ->
      case state.pending[name] do
        %{told: {fields, answer}, row: row} = pending ->
          write(state, row, fields)
          done(state, name, pending, answer)

        _ ->
          state
      end
    end

    {:noreply, owing(state, message, told)}
  end

  def handle_info({:cut, upto} = message, state),
    do: {:noreply, owing(state, message, &cut(&1, upto))}

  def handle_info(:adopt = message, state), do: {:noreply, owing(state, message, &adopted/1)}
  def handle_info(:unmarked = message, state), do: {:noreply, owing(state, message, &unmarked/1)}

  # A start's answer `Acts` could not write for its busy store (`done/4`): owed again, in its
  # turn, while `Acts` answers its own busy store.
  def handle_info({:act_answer, act, answer} = message, state) do
    answered = fn state ->
      busy!(Acts.answered(state.acts, act, answer))
      state
    end

    {:noreply, owing(state, message, answered)}
  end

  # A take's claim whose mark met the busy store (`write_mark/4`, F-792): freed as a refusal's,
  # since nothing was pressed. Owed, in its turn, while `Acts` answers its own busy store; one
  # adopt freed first is refused `{:not_open, _}`, which is dropped.
  def handle_info({:act_free, act} = message, state) do
    free = fn state ->
      busy!(free_act(state.acts, act))
      state
    end

    {:noreply, owing(state, message, free)}
  end

  # A press's mark and its act's answer, after its caller was told (`pressed/3`, F-792).
  def handle_info({:press_marked, press, answer} = message, state),
    do: {:noreply, owing(state, message, &marked(&1, press, answer))}

  # A stop's late write, owed when its deadline passed with the store busy (`overdue/1`). Made
  # only while the row is still that stop: stopping, by the same process, with no call under way.
  def handle_info({:stop_late, name, pid, start} = message, state) do
    late = fn state ->
      case Table.get(state.db, state.host.name, name) do
        %{status: "stopping", pid: ^pid, proc_start: ^start} = row
        when not is_map_key(state.pending, name) ->
          gone? = liveness(state, row) in [:gone, :replaced]
          write(state, row, reason: if(gone?, do: "socket_live", else: "no_exit"))
          state

        _ ->
          state
      end
    end

    {:noreply, owing(state, message, late)}
  end

  # A wake at the deadline of a call whose message is owed (`owing/3`).
  def handle_info(:overdue, state), do: {:noreply, state |> overdue() |> look_later()}

  def handle_info(:deadline = message, state) do
    settle = &wake_later(&1, settle(&1, :all, true))

    {:noreply, state |> owing(message, settle) |> look_later()}
  end

  # The rows that wait on a person: each pane read again, and each row settled. A running row
  # whose release was never read reads it again here too (F-426), so a quiet one needs no cue.
  # A look that meets a busy store is skipped (F-469), and the next one is armed as usual.
  # F-790: first, each call past its deadline whose message is owed is answered; last, the
  # oldest owed message is sent again.
  def handle_info(:look, state) do
    state = Skip.tick(__MODULE__, overdue(%{state | looking: false}), &look/1)
    {:noreply, state |> repay() |> look_later()}
  end

  # A running row's pane, read for a menu (F-198): it is the row's only while the row is still
  # that start, running, with no call under way for its name, and this read is the one asked
  # last (an answer's press drops the one before it). Its write may meet the busy store, and
  # then it is owed (F-824).
  def handle_info(
        {ref, {:menu_looked, name, started, answer, marked, ran, wait}} = message,
        state
      )
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    state = pane_ran(state, name, answer, ran)
    {:noreply, owing(state, message, &menu_seen(&1, ref, name, started, answer, marked, wait))}
  end

  # A menu's press answered, from its task (Menu.tla's Pressed): sent or unknown stays marked,
  # a refusal, which pressed nothing, takes the mark back and frees the act's claim with it;
  # then the pane is read again. A card refused because another call's menu stands leaves the row
  # at once, so nobody presses it in vain again (F-1011).
  def handle_info({ref, {:menu_pressed, press, answer}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    mark =
      case answer do
        {:ok, :sent} -> "sent"
        {:refused, _} -> nil
        _unknown -> "unknown"
      end

    # An unknown whose Enter never went keeps that, so it may be answered again (F-681).
    keys = Menu.keys(answer)
    fields = if keys, do: %{"keys" => keys}, else: %{}

    with %{} = row <- Table.get(state.db, state.host.name, press.name),
         %{"mark" => "pressing", "at" => at} = field when at == press.at <- Agents.menu(row) do
      menu =
        if answer == {:refused, :another_menu},
          do: Menu.gone(field),
          else: Menu.mark(field, mark, fields)

      write(state, row, menu: menu && Store.text(menu))
      if mark == "sent", do: mark_refused(state, row, menu)
    end

    if press.act, do: settle_menu(state.acts, press.act, answer)
    GenServer.reply(press.from, answer)
    {:noreply, read_menus(state)}
  end

  # What came of a refused call's mark: one that is lost costs a press at most.
  def handle_info({ref, {:refused_marked, _answer}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, state}
  end

  # A dialog's press answered, from its task.
  def handle_info({ref, {:pressed, press, answer}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, pressed(state, press, answer)}
  end

  # A usage limit menu's press answered, from its task: the caller's answer.
  def handle_info({ref, {:limit_pressed, from, answer}}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    GenServer.reply(from, answer)
    {:noreply, state}
  end

  # A look asked by a settle (`peek/2`) of an unknown row, or by a dialog's press answered
  # (F-792): one look per name at a time, in a task linked to this process, so a pane read (up
  # to `@read` ms) never holds the other calls. A row a call is under way for is its call's.
  def handle_info({:peek, name} = message, state),
    do: {:noreply, owing(state, message, &peek_task(&1, name))}

  # That look answered: it is the row's only while the row is still the same start, unknown or
  # on a dialog, with no press and no call under way for its name.
  def handle_info({ref, {:looked, name, started, answer}} = message, state)
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, owing(state, message, &looked_at(&1, name, started, answer))}
  end

  # A start's release read again (`reread/3`, F-410), or a settled row's (F-424).
  def handle_info({ref, {:release, name, started, answer}} = message, state)
      when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    state =
      if state.rereading[name] == ref,
        do: %{state | rereading: Map.delete(state.rereading, name)},
        else: state

    released = &released(&1, ref, name, started, answer)
    {:noreply, state |> owing(message, released) |> look_later()}
  end

  # A settle's read again of a running or unknown row's nil release (F-424): one read per name
  # at a time, none while a call is under way for it, by the path the row keeps.
  def handle_info({:reread, name} = message, state),
    do: {:noreply, owing(state, message, &reread_task(&1, name))}

  # A sweep ended (F-311): its path is given back, and the next name's turn is taken. Its
  # outcome is its act's.
  def handle_info({ref, {:swept, answer}}, %{sweeps: %{at: %{ref: ref} = at}} = state) do
    # F-901: a deletion that failed goes on at the next start or sweep.
    if at.name == nil and answer != :ok,
      do: Logger.warning("Sessions: #{at.path} is not deleted: #{inspect(answer)}")

    Process.demonitor(ref, [:flush])
    {:noreply, next_sweep(put_in(state.sweeps.at, nil))}
  end

  # A tidy pass ended (F-689): each tree it found removable is queued for the sweep, which
  # takes its path and reads it again; the caller, if any, is answered.
  def handle_info({tag, {:tidied, answer, queue}}, %{tidy: %{running: %{tag: tag}}} = state) do
    Process.demonitor(state.tidy.running.monitor, [:flush])
    queued = [state.sweeps.at[:path] | for({:tidy, %{path: p}} <- state.sweeps.queue, do: p)]
    new = Enum.reject(queue, fn {:tidy, %{path: p}} -> p in queued end)
    state = next_sweep(put_in(state.sweeps.queue, state.sweeps.queue ++ new))
    {:noreply, tidied(state, answer)}
  end

  # F-809: the pass died with no answer (`TidyOwed.tla`'s Fails): a failure of another kind.
  def handle_info(
        {:DOWN, monitor, :process, _, why},
        %{tidy: %{running: %{monitor: monitor}}} = s
      ),
      do: {:noreply, tidied(s, {:unknown, {:crashed, Exception.format_exit(why)}})}

  # F-809: the timer of a pass put off (`TidyOwed.tla`'s Fire). One that fires while a pass runs
  # is dropped: that pass's answer decides.
  def handle_info({:tidy_owed, ref}, %{tidy: %{timer: ref}} = state) do
    state = put_in(state.tidy.timer, nil)
    run? = state.tidy.running == nil and tidy_owes?(state)
    {:noreply, if(run?, do: tidy_owed(state), else: state)}
  end

  def handle_info({:tidy_owed, _old}, state), do: {:noreply, state}

  # What a stopped session left in its scope was ended, or not (`empty_task/2`, F-1016).
  def handle_info({ref, {:emptied, row, answer}} = message, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, owing(state, message, &emptied(&1, ref, row, answer))}
  end

  # A settle found a stopping row whose process is gone: its scope is emptied in a task, one per
  # name at a time, and none while a call is under way for it.
  def handle_info({:empty, name} = message, state) do
    empty = fn state ->
      row = Table.get(state.db, state.host.name, name)

      if match?(%{status: "stopping"}, row) and not is_map_key(state.pending, name) and
           not is_map_key(state.emptying, name),
         do: %{state | emptying: Map.put(state.emptying, name, empty_task(state, row))},
         else: state
    end

    {:noreply, owing(state, message, empty)}
  end

  # A worktree's task answered: the start goes on to the hold, or is refused with nothing held.
  def handle_info({ref, prepared} = message, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, owing(state, message, &prepared(&1, ref, prepared))}
  end

  # The tree's answer comes once: its write is first, so an owed answer repeats nothing.
  defp prepared(state, ref, prepared) do
    case Enum.find(state.pending, fn {_, pending} -> pending[:task] == ref end) do
      nil ->
        state

      {name, pending} ->
        pending = Map.delete(pending, :task)

        case prepared do
          {how, :ok} ->
            # No tree was made for a start that only tried its due mark again (F-1097).
            if how, do: write(state, pending.row, worktree: how)
            hold_and_view(clear_aside(state), name, %{pending | kind: :start})

          {how, {_, reason}} ->
            write(state, pending.row, status: "refused", reason: reason, worktree: how)
            done(clear_aside(state), name, pending, {:refused, reason})
        end
    end
  end

  # Held: held, or unknown (a process may have started), and the start waits for the file
  # either way; ViewerOpened then leaves the call waiting. Only a refusal ends it here.
  defp hold_and_view(state, name, %{row: row} = pending) do
    case settled_hold(state, pending, name, row.cwd) do
      {:refused, reason} = refused ->
        told(state, name, pending, [status: "refused", reason: reason], refused)

      # Nothing was held: the scope's read or its stop did not answer clearly (F-695).
      {:unknown, reason} = unknown ->
        told(state, name, pending, [status: "refused", reason: {:scope_unknown, reason}], unknown)

      :held ->
        written = write_first(state, pending.way)
        viewer = open_viewer(state, name, pending.viewer, pending.size)

        # The process runs now: a busy store skips only the viewer's write, and the start
        # goes on to its check, so the held process is never left without its pending start.
        state =
          case Skip.write(__MODULE__, state, fn -> write(state, row, viewer: viewer) end) do
            {:ok, _} -> state
            {:busy, state} -> state
          end

        send(self(), {:check, name})
        put_in(state.pending[name], Map.put(pending, :first, written))
    end
  end

  # F-790: the hold acted outside this process, so its refusal is written in a message of its
  # own, `{:told, name}`: owed, it is written later, and the hold is never tried twice.
  defp told(state, name, pending, fields, answer) do
    send(self(), {:told, name})
    put_in(state.pending[name], Map.merge(pending, %{kind: :told, told: {fields, answer}}))
  end

  # A headless process writes its system/init only after it read its first line (Claude Code
  # 2.1.322; F-152), so the line goes in right after the hold, before the start waits for the
  # init: through `Stream`, under the uuid `Mailbox` marked it by, and settled by its replay.
  # Written once: a refusal leaves the start to its deadline, and `Mailbox` makes the row due
  # again by its fold.
  defp write_first(state, %{first: %{uuid: uuid, text: text}, session_id: id}) do
    case Stream.write(state.stream, id, {:message, uuid, text}, timeout: @stream) do
      {:ok, _} = ok ->
        ok

      other ->
        Logger.debug("sessions: the first line to #{id} was not written: #{inspect(other)}")
        other
    end
  end

  defp write_first(_state, _way), do: nil

  # A stop's scope is being emptied: the task's answer moves it on (`emptied/4`).
  defp check(state, _name, %{task: _}), do: state

  # A start a stop was asked of (F-152) is never confirmed: once its process is gone by its
  # record, its socket is dead and its scope is empty, the row is refused, the start answers so
  # and the stop is done. Past the deadline the stop answers as a late one, and the start as it
  # would.
  defp check(state, name, %{kind: :start, stop: stop, row: row} = pending) do
    held = Map.merge(row, %{pid: stop.record.pid, proc_start: stop.record.start})

    if liveness(state, held) in [:gone, :replaced] and dead?(state, row) do
      empty(state, name, pending)
    else
      # `late/3`'s writes before the stop's reply (F-790).
      wait(state, name, pending, fn ->
        answer = late(state, row, pending)
        GenServer.reply(stop.from, {:unknown, {:no_exit, stop.sent}})
        answer
      end)
    end
  end

  # StartDecided: running when the file names the live process. With no file yet, an
  # interactive start's pane is read: a startup dialog the app's callback leaves to a person
  # answers the call at once, and the row waits (Dialog.tla's Read and Callback). Past the
  # deadline, a dialog on the pane, read in the same step, keeps the row waiting (Deadline);
  # anything else is unknown. A pane is read by the row's release, so while that is not known
  # it is read again, in a task (ReadRelease, F-410).
  defp check(state, name, %{kind: :start, row: row} = pending) do
    case confirm(state, row, true) do
      {:ok, file} ->
        answer =
          with :ok <- running(state, row, file),
               do: {:ok, %{name: name, pid: file.pid, session_id: file.session_id}}

        state |> done(name, pending, answer) |> look_later()

      _ ->
        case look_at(state, row) do
          {:ask, kind} ->
            state |> done(name, pending, {:unknown, {:dialog, kind}}) |> look_later()

          # At the deadline, `late/3`'s writes come before any read again's task (F-790).
          _ ->
            if state.clock.() >= pending.deadline do
              done(state, name, pending, late(state, row, pending))
            else
              Process.send_after(self(), {:check, name}, state.poll)
              reread(state, name, pending)
            end
        end
    end
  end

  # StopSettled within the call: stopped once the process is gone and its socket is dead, as
  # dtach removes it a moment after the exit, so a resume after the answer is not refused
  # `{:live, name}`. StopTimedOut leaves the row stopping: late (no_exit) for Recoveries when
  # the process lives; with it gone and the socket not read as dead, for the next settle.
  defp check(state, name, %{kind: :stop, row: row} = pending) do
    gone? = liveness(state, row) in [:gone, :replaced]

    if gone? and dead?(state, row) do
      empty(state, name, pending)
    else
      wait(state, name, pending, fn ->
        why = if gone?, do: :socket_live, else: :no_exit
        write(state, row, reason: Atom.to_string(why))
        {:unknown, {why, pending.sent}}
      end)
    end
  end

  defp check(state, name, %{kind: :ask} = pending), do: ask(state, name, pending)

  # An end's exit press under way: its answer moves the end on (`end_pressed/3`), not a check.
  defp check(state, _name, %{kind: :end_press}), do: state

  # The program is gone and its socket dead: the stop is done once its scope is empty too
  # (`Scope.tla`'s ToldIsWhole, F-1016). A host with no scopes has nothing to read.
  defp empty(%{procs: %{holder: %{host: %{scope: :none}}}} = state, name, pending),
    do: over(state, name, pending)

  defp empty(state, name, pending) do
    task = empty_task(state, pending.row)
    put_in(state.pending[name], Map.put(pending, :task, task))
  end

  # In a task, since systemd may take 10 s to end a process that ignores TERM.
  defp empty_task(%{procs: procs}, row) do
    Task.async(fn -> {:emptied, row, Holder.Process.empty_scope(procs, row.socket)} end).ref
  end

  defp emptied(state, ref, row, answer) do
    with {:ok, [_ | _] = procs} <- answer do
      pids = Enum.map_join(procs, ", ", & &1.pid)
      Logger.info("sessions: #{row.name} left processes in its scope, now ended: #{pids}")
    end

    # Read again by who tells of it, once this message is done. A start's own row has no reason.
    if row[:reason] == "left",
      do: state.notify.(%{topic: "owed:#{state.host.name}", ids: [row.id]})

    lefts =
      case answer do
        {:ok, _} -> Map.delete(state.lefts, row.name)
        {:unknown, {:left, left}} -> Map.put(state.lefts, row.name, left.says)
      end

    state = %{state | lefts: lefts}

    case state.pending[row.name] do
      %{task: ^ref} = pending ->
        pending = Map.delete(pending, :task)
        emptied_call(put_in(state.pending[row.name], pending), row.name, pending, answer)

      _ ->
        emptied_row(state, ref, row, answer)
    end
  end

  defp emptied_call(state, name, pending, {:ok, _}), do: over(state, name, pending)

  # dtach may still be ending in the scope, or a stop of the unit is under way: read again until
  # the deadline. Then the row stays stopping, and the settle goes on (EndUnknown).
  defp emptied_call(state, name, pending, {:unknown, {:left, _}} = left) do
    wait(state, name, pending, fn ->
      %{pid: pid, start: start} = pending[:stop][:record] || ran(pending.row)
      ended = if pending[:how] == :end_main, do: [end_asked: state.clock.()], else: []
      fields = [status: "stopping", reason: "left", deadline: pending.deadline]
      write(state, pending.row, fields ++ [pid: pid, proc_start: start] ++ ended)
      send(self(), :deadline)
      if stop = pending[:stop], do: GenServer.reply(stop.from, left)
      left
    end)
  end

  defp ran(row), do: %{pid: row.pid, start: row.proc_start}

  # A settle's own: the row's only while it is still that stop, with no call under way.
  defp emptied_row(state, ref, %{name: name, pid: pid, proc_start: start}, answer) do
    now = Table.get(state.db, state.host.name, name)

    if match?(%{status: "stopping", pid: ^pid, proc_start: ^start}, now) and
         not is_map_key(state.pending, name) do
      case answer do
        {:ok, _} ->
          stop_over(state, now)

        _left when now.reason != "left" ->
          # From now on, also when a restart found it long after its deadline.
          write(state, now, reason: "left", deadline: max(now.deadline || 0, state.clock.()))
          send(self(), :deadline)

        _left ->
          :ok
      end
    end

    if state.emptying[name] == ref,
      do: %{state | emptying: Map.delete(state.emptying, name)},
      else: state
  end

  # A stop's call is done: the row's last status, then the answer.
  defp over(state, name, %{kind: :start, stop: stop, row: row} = pending) do
    write(state, row, status: "refused", reason: "stopped")
    GenServer.reply(stop.from, {:ok, :stopped})
    done(state, name, pending, {:refused, :stopped})
  end

  defp over(state, name, %{how: :end_main, row: row} = pending) do
    write(state, row, status: "ended", reason: nil, end_asked: nil)
    done(state, name, pending, {:ok, over_said(:ended, pending)})
  end

  # A delegate's start never confirmed: refused, as its own call would have answered.
  defp over(state, name, %{how: :unconfirmed, row: row} = pending) do
    write(state, row, status: "refused", reason: "stopped")
    done(state, name, pending, {:ok, :stopped})
  end

  defp over(state, name, %{row: row} = pending) do
    write(state, row, status: "stopped")
    done(state, name, pending, {:ok, over_said(:stopped, pending)})
  end

  defp over_said(word, %{dialog: dialog}), do: {word, dialog}
  defp over_said(word, _pending), do: word

  # A stop with no call under way is done: `ended` when it was a person's end.
  defp stop_over(state, %{end_asked: nil, reason: "left"} = row),
    do: write(state, row, status: "stopped", reason: nil)

  defp stop_over(state, %{end_asked: nil} = row), do: write(state, row, status: "stopped")

  defp stop_over(state, row),
    do: write(state, row, status: "ended", reason: nil, end_asked: nil)

  # The start's deadline with no session file: a row on a dialog waits on a person. One whose
  # pane was never read for want of a release is unknown, reason `release`, and the answer
  # names the last read's failure (Dialog.tla's Deadline, F-410). One whose pane read, in the
  # same step, failed is unknown, reason `viewer`, and the answer names that failure (F-424):
  # a failed read is not a screen with no dialog. One whose pane shows a screen `Screen` does
  # not recognize is unknown, reason `screen` (F-426): it may be a dialog drawn differently.
  defp late(state, row, pending) do
    looked = look_at(state, row)

    case {Table.get(state.db, row.host, row.name), unread(state, row, pending), looked} do
      {%{status: "dialog"} = now, _, _} ->
        {:unknown, {:dialog, Dialog.shown(now).kind}}

      {_, {:unknown, why}, _} ->
        write(state, row, status: "unknown", reason: "release")
        {:unknown, {:release, why}}

      {_, :read, {:unread, why}} ->
        write(state, row, status: "unknown", reason: "viewer")
        {:unknown, {:viewer, why}}

      {_, :read, {:unrecognized, _} = why} ->
        write(state, row, status: "unknown", reason: "screen")
        {:unknown, {:screen, why}}

      _ ->
        # The process is gone, so this is ReRead in the same step (`Start.tla`): stopped.
        if stopped_for_account?(state, row) do
          Logger.warning(
            "sessions: #{row.name} failed to start: #{StartCheck.text(:other_account)}"
          )

          write(state, row, status: "stopped", reason: "other_account")
          {:refused, :other_account}
        else
          why = unconfirmed(row)
          write(state, row, status: "unknown", reason: why)
          {:unknown, why}
        end
    end
  end

  # F-1066: a headless process that is gone with no init, and said that another account began its
  # conversation. Claude Code's docs do not say on which stream, so both are read.
  defp stopped_for_account?(state, %{role: "delegate"} = row) do
    with {:dead, _} <- confirm(state, row, true),
         {:ok, fold} <- followed(state, row, false) do
      dir = Stream.dir(state.home, row.session_id)
      fold.other_account or StartCheck.other_account?(last_bytes(Path.join(dir, "stderr.log")))
    else
      _ -> false
    end
  end

  defp stopped_for_account?(_state, _row), do: false

  defp last_bytes(path) do
    with {:ok, %{size: size}} <- File.stat(path),
         from = max(size - 8_192, 0),
         {:ok, {:ok, bytes}} <- File.open(path, [:read, :binary], &:file.pread(&1, from, 8_192)) do
      bytes
    else
      _ -> ""
    end
  end

  # Why an interactive row's pane is not read (F-410): `{:unknown, why}` while the start's
  # release is not known, with an `Inlet` to read it by; else `:read`. A row with no call under
  # way (`nil`) keeps no read's failure: its release is nil.
  defp unread(%{inlet: nil}, _row, _pending), do: :read

  defp unread(_state, %{role: "parent", release: nil}, %{release: {:unknown, _} = unknown}),
    do: unknown

  defp unread(_state, %{role: "parent", release: nil}, nil), do: {:unknown, :no_release}

  defp unread(_state, _row, _pending), do: :read

  # ReadRelease (F-410): the release of a start whose read failed, read again in a task, one at
  # a time, so a slow `claude --version` (up to `@version` ms) never holds the other calls. Its
  # answer is `released/4`'s.
  defp reread(state, name, %{releasing: nil, row: row} = pending) do
    case unread(state, row, pending) do
      {:unknown, _} ->
        started = (Table.get(state.db, row.host, name) || %{})[:started_at]
        task = release_task(state.host, pending.claude, name, started)
        put_in(state.pending[name], %{pending | releasing: task.ref})

      :read ->
        state
    end
  end

  defp reread(state, _name, _pending), do: state

  # `claude --version` read in a task, answered to this process as `{:release, …}`.
  defp release_task(host, claude, name, started) do
    Task.async(fn ->
      answer =
        try do
          read_release(host, claude)
        catch
          how, _ -> {:unknown, {how, :release}}
        end

      {:release, name, started, answer}
    end)
  end

  defp peek_task(state, name) do
    row = Table.get(state.db, state.host.name, name)

    if Map.has_key?(state.peeking, name) or Map.has_key?(state.pending, name) or
         not match?(%{status: status, role: "parent"} when status in ["unknown", "dialog"], row) do
      state
    else
      {inlet, release, started} = {state.inlet, row.release, row.started_at}

      task =
        Task.async(fn ->
          answer =
            try do
              Inlet.look(inlet, name, release, timeout: @read)
            catch
              how, _ -> {:unknown, {how, :look}}
            end

          {:looked, name, started, answer}
        end)

      look_later(%{state | peeking: Map.put(state.peeking, name, task.ref)})
    end
  end

  # The name stays `peeking` until this runs whole, so an owed look stays the latest one.
  defp looked_at(state, name, started, answer) do
    case Table.get(state.db, state.host.name, name) do
      %{status: status, started_at: ^started} = row when status in ["unknown", "dialog"] ->
        unless Map.has_key?(state.pending, name) or Dialog.pressing?(row),
          do: shown(state, row, answer)

      _ ->
        :ok
    end

    look_later(%{state | peeking: Map.delete(state.peeking, name)})
  end

  defp reread_task(state, name) do
    row = Table.get(state.db, state.host.name, name)

    if Map.has_key?(state.rereading, name) or Map.has_key?(state.pending, name) or
         not rereadable?(state, row) do
      state
    else
      task = release_task(state.host, row.claude, name, row.started_at)
      %{state | rereading: Map.put(state.rereading, name, task.ref)}
    end
  end

  # A row with no call under way whose release a settle reads again (F-424): an interactive one,
  # running or unknown, with a nil release, the path it launched, and an `Inlet` to read its pane
  # by the release.
  defp rereadable?(%{inlet: nil}, _row), do: false

  defp rereadable?(_state, %{role: "parent", release: nil, claude: "/" <> _, status: status}),
    do: status in ["running", "unknown"]

  defp rereadable?(_state, _row), do: false

  defp reread_later(state, row) do
    if rereadable?(state, row), do: send(self(), {:reread, row.name})
    :ok
  end

  # A release read again: the start's, while its call waits, on the row and the call's copy of
  # it, so the next check reads the pane by it; a failure is the one the deadline names. Once
  # the call answered, a release read is still the row's while it is the same start, unknown
  # or starting, with no call under way, so the next settle's read of its pane finds its
  # dialog (F-151); and a running row's (F-424), so its typed writes go and its menus are read.
  defp released(state, ref, name, started, answer) do
    case {state.pending[name], answer} do
      {%{releasing: ^ref} = pending, {:ok, release}} ->
        write(state, pending.row, release: release)

        pending = %{
          pending
          | release: answer,
            releasing: nil,
            row: %{pending.row | release: release}
        }

        put_in(state.pending[name], pending)

      {%{releasing: ^ref} = pending, _unknown} ->
        put_in(state.pending[name], %{pending | release: answer, releasing: nil})

      {nil, {:ok, release}} ->
        case Table.get(state.db, state.host.name, name) do
          %{status: status, started_at: ^started, release: nil} = row
          when status in ["starting", "unknown", "running"] ->
            write(state, row, release: release)

          _ ->
            :ok
        end

        state

      _ ->
        state
    end
  end

  # Reads an interactive start's pane (Dialog.tla's Read): a startup dialog becomes the row's,
  # with a cue, and the app's callback is asked once for its kind. Answers `{:ask, kind}` when
  # the dialog waits on a person, `:pressed` when an answer to it went or was tried, `:none` for
  # a screen with no startup dialog, or `{:unread, why}` for a read that failed (F-424): the
  # viewer did not open or is gone, the `Inlet` refused (`:no_release`) or did not answer. A
  # screen `Screen` does not recognize, as a dialog a new release draws differently, is
  # neither: `{:unrecognized, release}` (F-426). With no `Inlet`, or for a headless row, the
  # pane is never read and the answer is `:none`, as before.
  defp look_at(%{inlet: nil}, _row), do: :none
  defp look_at(_state, %{role: role}) when role != "parent", do: :none

  defp look_at(state, row) do
    # A row whose press is under way is read once its answer comes back (`pressed/3`): the
    # Inlet is busy with that press, and a read now would hold this process until it is done.
    # The row as written now: a caller's copy (a start's) may predate the mark.
    if Dialog.pressing?(Table.get(state.db, row.host, row.name) || row),
      do: :pressed,
      else: shown(state, row, Inlet.look(state.inlet, row.name, row.release, timeout: @read))
  end

  # What a read of the row's pane showed: a startup dialog becomes the row's, as `look_at/2`
  # says; anything else, or a failed read, decides nothing, and a failed read says so.
  defp shown(state, row, look) do
    with {:ok, screen} <- look,
         true <- Dialog.startup?(screen),
         :ok <- before_file(state, row, screen) do
      now = Table.get(state.db, row.host, row.name) || row
      shown = Dialog.seen(now, screen, state.clock.())
      fields = [status: "dialog", reason: nil, dialog: shown]

      # The rule's press is marked with the dialog in one write, so no reader of the row sees
      # that dialog wait on a person (F-286).
      if ruled?(now, shown) do
        decide_by_rule(state, Map.merge(now, Map.new(fields)), fields)
      else
        if now.status != "dialog" or Dialog.shown(now) != shown, do: write(state, now, fields)
        decide(state, Table.get(state.db, row.host, row.name), shown)
      end
    else
      {:unknown, {:unrecognized, _} = unrecognized} -> unrecognized
      {failed, why} when failed in [:refused, :unknown] -> {:unread, why}
      _ -> :none
    end
  end

  # A menu is a start's only while no session file names the process, read again after the
  # pane: a session may write its file and draw a menu between the start's read of the file
  # and its read of the pane, and that menu is a running session's (F-203). An onboarding
  # screen is read so too (F-499), so the rule presses it only for a start. The trust and
  # imports dialogs are never drawn with a file.
  defp before_file(state, row, %{kind: kind}) when kind in [:menu, :theme, :security_notes] do
    case confirm(state, row, true) do
      {:live, :no_session_file} -> :ok
      _ -> :file
    end
  end

  defp before_file(_state, _row, _screen), do: :ok

  # An unknown row's pane is read in a task (`{:peek, name}`), never in this process: at each
  # settle and each look, so a slow pane read cannot starve the calls.
  defp peek(%{inlet: nil}, _row), do: :none
  defp peek(_state, %{role: role}) when role != "parent", do: :none
  defp peek(_state, row), do: send(self(), {:peek, row.name})

  # The app's callback, for a dialog no answer has been marked for: an answer it gives is
  # pressed, as a person's is; anything else leaves the dialog to a person. A start's menu has
  # no default, so it is always a person's (F-203).
  defp decide(state, row, %{kind: kind, options: options}) do
    cond do
      Dialog.answers(row)[kind] -> :pressed
      kind == :start_menu -> {:ask, kind}
      true -> decide_by_app(state, row, kind, options)
    end
  end

  # The operator's rule (F-286, and the imports dialog by F-313): a trust or imports dialog no
  # answer has been marked for, on a row whose folder the rule names; and a new account's
  # onboarding screen no answer has been marked for, in any folder (F-499).
  defp ruled?(row, %{kind: kind}) when kind in [:trust, :imports],
    do: row.trust in @rules and Dialog.answers(row)[kind] == nil

  defp ruled?(row, %{kind: kind}) when kind in [:theme, :security_notes],
    do: Dialog.answers(row)[kind] == nil

  defp ruled?(_row, _shown), do: false

  # The framework presses it, the act's detail the rule and the folder (its state names the
  # kind), marked with the dialog's own `fields`. A dialog with no trusting or allowing option,
  # or a press refused before its mark, leaves it to a person: the dialog is written then, as
  # any.
  defp decide_by_rule(state, row, fields) do
    kind = Dialog.shown(row).kind
    named = if kind in Dialog.first_run_kinds(), do: "first_run", else: row.trust
    rule = %{detail: %{why: "operator_rule", rule: named, folder: row.cwd}, fields: fields}

    option =
      case kind do
        :trust -> &Dialog.trust_option/1
        :imports -> &Dialog.imports_option/1
        _first_run -> &Dialog.first_run_option/1
      end

    with {:ok, label} <- option.(row),
         :ok <- press(state, row, kind, label, @framework, nil, false, rule) do
      :pressed
    else
      _ ->
        write(state, row, fields)
        decide(state, Table.get(state.db, row.host, row.name), row.dialog)
    end
  end

  defp decide_by_app(state, row, kind, options) do
    with {:answer, label} <- state.dialog.(kind, options),
         :ok <- Dialog.check(row, kind, label),
         :ok <- press(state, row, kind, label, @app, nil) do
      :pressed
    else
      _ -> {:ask, kind}
    end
  end

  # Dialog.tla's Take and Press: the answer's row in `Acts` (F-144: actor `by`, a person, the
  # app, or the framework by the operator's rule; state the row's start, the dialog, a start's
  # menu's read and the mark it is taken from, so each is answered once; the rule's `detail` on
  # it), then the answer marked pressing on the row, with the rule's `fields`, then the Inlet's
  # checked press in a task
  # linked to this process, so other calls go on meanwhile (F-144) and a restart ends it. Its
  # answer comes back as a message (`pressed/3`). `from` is the caller to answer, or nil.
  # `ending` marks an end's exit press (F-231): its answer goes on with the end (`end_pressed/3`).
  defp press(state, row, kind, label, by, from, ending \\ false, rule \\ %{})

  defp press(%{inlet: nil}, _row, _kind, _label, _by, _from, _ending, _rule),
    do: {:refused, :no_inlet}

  defp press(state, row, kind, label, by, from, ending, rule) do
    with {:ok, act} <- answer_act(state, by, row.name, taken(row, kind), rule[:detail]) do
      answers = Dialog.mark(row, kind, label, "pressing", act: act)
      write_mark(state, row, Map.get(rule, :fields, []) ++ [answers: answers], act)
      {inlet, press} = {state.inlet, state.press}
      {name, release, as} = {row.name, row.release, Dialog.press_kind(row, kind)}

      Task.async(fn ->
        answer =
          try do
            Inlet.choose(inlet, name, as, label, [release: release] ++ press)
          catch
            how, _ -> {:unknown, {how, :press}}
          end

        press = %{name: name, kind: kind, label: label, act: act, from: from, ending: ending}
        {:pressed, press, answer}
      end)

      :ok
    end
  end

  # The state a dialog's answer is claimed on: the row's start, the kind, and its mark now, so
  # a cut press a person cleared takes a new claim. Each menu of one start is its own read, and
  # its own claim (F-206).
  defp taken(row, kind) do
    taken = %{start: row.started_at, dialog: kind, mark: Dialog.from_mark(row, kind)}
    if Dialog.by_read?(kind), do: Map.put(taken, :read, Dialog.shown(row).at), else: taken
  end

  # Dialog.tla's TakeUnmarked (F-792). The claim and its mark are written in one handler, so no
  # other message runs between them. A mark that meets the busy store pressed nothing: its claim
  # is freed as a refusal's (`{:act_free, act}`, FreeOwed), and the busy store is raised on, for
  # `Skip.call`'s unknown or `owe/4`, whose rerun claims again.
  defp write_mark(state, row, fields, act) do
    write(state, row, fields)
  rescue
    busy in Store.Busy ->
      if act, do: send(self(), {:act_free, act})
      reraise busy, __STACKTRACE__
  end

  defp free_act(acts, act), do: Acts.settle(acts, act, :failed, reason: :store_busy, free: true)

  # Dialog.tla's Adopt (F-792). A take's claim whose free a restart lost stays `claimed`, and
  # its state is the next answer's, which it would refuse for good. So each row's open claim on
  # the state its dialog's next answer takes is freed when no mark names its act, by id: a press
  # goes only after its mark, in the claim's own handler, so that claim never pressed and cannot.
  # A claim this life's own busy take left is freed here too; its owed free is then refused
  # `{:not_open, _}`. A busy read frees nothing and is owed; a free run again is refused so.
  defp unmarked(%{acts: nil} = state), do: state

  defp unmarked(state) do
    for status <- ~w(starting dialog unknown),
        row <- Table.with_status(state.db, state.host.name, status),
        %{kind: kind} <- [Dialog.shown(row)],
        act <- claimed(state, row.name, taken(row, kind)),
        act != Dialog.answers(row)[kind][:act] do
      busy!(free_act(state.acts, act))
    end

    state
  end

  defp claimed(state, name, taken) do
    filter = [target: name, act: "answer_startup", state: Store.text(taken), status: "claimed"]

    case busy!(Acts.rows(state.acts, filter)) do
      {:ok, rows} -> Enum.map(rows, & &1.id)
      _ -> []
    end
  end

  # `Acts` answers its own busy store `{:unknown, :store_busy}`: raised, so the message is owed.
  defp busy!({:unknown, :store_busy}), do: raise(Store.Busy, waited: Store.busy_bound())
  defp busy!(answer), do: answer

  # A menu's answer is an act in `Acts`, as a dialog's: actor the person, state the row's start
  # and the read that found the menu, so it is answered once.
  # Menu.tla's OpenIsFree (F-664): a refused press sent no key, and its mark is taken back, so
  # its claim is freed too (`Acts.settle/5`'s `free:`, F-231). Kept, it refused every later
  # answer of the menu, open in the inbox, as already claimed. Sent or unknown keeps it.
  defp settle_menu(acts, act, {:refused, why}),
    do: Acts.settle(acts, act, :failed, reason: why, free: true)

  defp settle_menu(acts, act, answer), do: Acts.answered(acts, act, answer)

  # Menu.tla's MarkRefused (F-1011): a press read as sent refused the one call its card could be of.
  # A task tells `Intake`, so a slow one holds neither this process nor the press's caller.
  defp mark_refused(%{intake: nil}, _row, _field), do: :ok

  defp mark_refused(state, row, field) do
    with {place, call} <- Menu.refused(field) do
      {intake, path, {_, account, id} = session} =
        {state.intake, state.db_path, calls_of(state, row)}

      Task.async(fn ->
        answer =
          try do
            with {:ok, one} <- Calls.refused(path, session, place, call),
                 do: Intake.refused_by_press(intake, account, id, one)
          catch
            how, _ -> {:unknown, {how, :refused_by_press}}
          end

        {:refused_marked, answer}
      end)
    end
  end

  # F-1031: a press refused as the row of one of the session's calls is owed, or never written.
  defp not_stored({:refused, {:unread_calls, :call_not_stored}}), do: {:refused, :call_not_stored}
  defp not_stored({:refused, {:unread_calls, :store_busy}}), do: {:refused, :store_busy}
  defp not_stored({:refused, {:unread_calls, {:owed_calls, _}}}), do: {:refused, :store_busy}
  defp not_stored(answer), do: answer

  # Nil for a first answer; for an answer again, what the field had of the unknown answer it
  # follows, which a refusal of the press puts back (`Menu.mark/3`).
  defp menu_try(state, row, field, at, choice) do
    case Menu.check(field, at, choice) do
      :ok ->
        {:ok, nil}

      :again ->
        with true <- state.inlet != nil or {:refused, :no_inlet},
             {:ok, screen} <- menu_screen(state, row),
             {:ok, _act} <- Menu.again(field, screen),
             do: {:ok, Map.take(field, ~w(label by act keys))}

      refused ->
        refused
    end
  end

  # The menu as `Inlet.choose/5` names it, and what tells it from another call's. The `Inlet` asks
  # right after it read the pane: then what is owed, then the table (F-1031).
  defp pressed(state, row, %{"cut" => _} = field, choice) do
    {path, session, over} = {state.db_path, calls_of(state, row), Menu.over(field)}

    another = fn step, screen ->
      with :ok <- Calls.stored(path, session),
           {:ok, fit} <- Calls.fit(path, session, part(screen), over),
           do: Menu.still(field, choice, step, fit)
    end

    {{:cut_menu, field["title"], field["detail"], field["options"]}, another}
  end

  defp pressed(state, row, field, _choice) do
    {path, place, session} = {state.db_path, Menu.place(field), calls_of(state, row)}

    another = fn ->
      with :ok <- Calls.stored(path, session), do: Calls.another(path, session, place)
    end

    {{:menu, field["title"], field["detail"], field["options"], field["count"]}, another}
  end

  # A menu shown whole, as a larger pane shows it after the Enter, names no part: any call may fit.
  defp part(%{kind: :cut_menu} = screen), do: %{rows: screen.detail, question: screen.title}
  defp part(_menu), do: %{rows: [], question: ""}

  defp menu_screen(state, row) do
    case Inlet.look(state.inlet, row.name, row.release, timeout: @read) do
      {:ok, screen} -> {:ok, screen}
      other -> {:refused, {:unread, other}}
    end
  end

  defp menu_act(%{acts: nil}, _by, _row, _at, _prior), do: {:ok, nil}

  defp menu_act(state, by, row, at, prior) do
    taken = %{start: row.started_at, menu: at}
    taken = if prior, do: Map.put(taken, :after, prior["act"]), else: taken

    claim_answer(Acts.claim(state.acts, by, row.name, taken, :answer_menu))
  end

  defp answer_act(%{acts: nil}, _by, _name, _taken, _detail), do: {:ok, nil}

  defp answer_act(state, by, name, taken, detail) do
    opts = if detail, do: [detail: detail], else: []

    claim_answer(Acts.claim(state.acts, by, name, taken, :answer_startup, opts))
  end

  # The press's answer is a fact once its task ends, so its caller is told first (F-792). The
  # mark and the act's answer are a message of their own, owed while the store is busy: the row
  # reads `pressing` meanwhile, so nothing presses it again, and a restart cuts it.
  defp pressed(state, press, answer) do
    if press.from, do: GenServer.reply(press.from, answer)
    owing(state, {:press_marked, press, answer}, &marked(&1, press, answer))
  end

  # Dialog.tla's Pressed: sent or unknown stays marked, and only a refusal, which pressed
  # nothing, takes the mark back. An end's press goes on to its end, which waits for the mark
  # (EndDone). Else the next screen, a dialog or the start going on, is read now, in a task.
  defp marked(state, %{name: name, kind: kind, label: label} = press, answer) do
    mark =
      case answer do
        {:ok, :sent} -> "sent"
        {:refused, _} -> nil
        _unknown -> "unknown"
      end

    row = Table.get(state.db, state.host.name, name)
    if row, do: write(state, row, answers: Dialog.mark(row, kind, label, mark))
    state = if press.act, do: answer_act(state, press.act, answer), else: state

    if press[:ending] do
      end_pressed(state, name, answer)
    else
      if row, do: send(self(), {:peek, name})
      look_later(state)
    end
  end

  # Dialog.tla's EndAfterPress (F-231): an end's exit press answered. Sent, the process exits
  # on its own, and the end waits for it as a stop does; anything else pressed nothing, or may
  # not have, so the held program's record gets SIGTERM (EndTerm). The pane is not read for a
  # next dialog: nothing of this start is answered any more.
  defp end_pressed(state, name, answer) do
    case Map.pop(state.pending, name) do
      {%{kind: :end_press} = pending, rest} ->
        state = %{state | pending: rest}
        pending = %{pending | kind: :stop}

        case answer do
          {:ok, :sent} ->
            send(self(), {:check, name})
            put_in(state.pending[name], Map.put(pending, :sent, {:ok, :exit}))

          _ ->
            case term_dialog(state, name, pending) do
              {:ok, state} -> state
              unread -> done(state, name, pending, {:unknown, unread})
            end
        end

      _ ->
        state
    end
  end

  # Dialog.tla's EndTerm, and a person's Stop: SIGTERM to the held program's record, by its pid
  # and start time, unless that process is gone; then the stop waits for it (`check/3`).
  defp term_dialog(state, name, pending) do
    with {:ok, process, record} <- held_record(state, pending.row) do
      sent =
        if process == :live,
          do: Holder.Process.signal(state.procs, record, "TERM"),
          else: {:ok, :gone}

      row = %{pending.row | pid: record.pid, proc_start: record.start}
      send(self(), {:check, name})
      {:ok, put_in(state.pending[name], Map.merge(pending, %{row: row, sent: sent}))}
    end
  end

  defp held_record(state, row) do
    case held(state, row) do
      {:ok, %{process: process, record: %{pid: _} = record}} -> {:ok, process, record}
      other -> {:unread, other}
    end
  end

  # Who presses an end's exit option, in `Acts`: the operator, whose act a main session's end
  # is alone, or the person who stopped the row.
  defp ender(:end_main), do: "operator"
  defp ender(_how), do: "person"

  # The pane shows `kind` with its first option selected, as the dialog is drawn before a key.
  defp unmoved(%{inlet: nil}, _row, _kind), do: {:refused, :no_inlet}

  defp unmoved(state, row, kind) do
    case Inlet.look(state.inlet, row.name, row.release, timeout: @read) do
      {:ok, %{state: :dialog, kind: ^kind, options: [first | _], selected: first}} -> :ok
      {:ok, %{state: :dialog, kind: ^kind, selected: selected}} -> {:refused, {:moved, selected}}
      {:ok, screen} -> {:refused, {:shown, Map.get(screen, :kind, screen.state)}}
      other -> {:refused, {:unread, other}}
    end
  end

  # A menu read stays its name's (`state.menus`) until its write is made, so an owed read is
  # still the latest when sent again, and no newer read starts meanwhile. A mark drops it,
  # and a call under way when it is sent again drops it, as at its first run.
  defp menu_seen(state, ref, name, started, answer, marked, wait) do
    if state.menus[name] == ref do
      state =
        if Map.has_key?(state.pending, name),
          do: state,
          else: menu_write(state, name, started, answer, marked, wait)

      owed_unread(%{state | menus: Map.delete(state.menus, name)}, answer)
    else
      state
    end
  end

  # F-1031: no card opens or changes while the file can't be read, so a person must hear of it.
  defp owed_unread(state, {:ok, %{calls: {:unread, {:owed_calls, reason}}}}) do
    if state.owed_unread != reason,
      do: Logger.error("Sessions can't read the calls whose rows are owed: #{inspect(reason)}")

    %{state | owed_unread: reason}
  end

  defp owed_unread(state, {:ok, %{calls: %{}}}), do: %{state | owed_unread: nil}
  defp owed_unread(state, _answer), do: state

  # Answers the state with what the next look needs of this one (`unread/5`).
  defp menu_write(state, name, started, answer, marked, wait) do
    with %{status: "running", started_at: ^started} = row <-
           Table.get(state.db, state.host.name, name) do
      now = state.clock.()
      # F-884 (`Compaction.tla`'s Apply): a look that failed says something of a compaction alone.
      compacting =
        seen_field(:compacting, Compaction.seen(Compaction.field(row), answer, started, now))

      {unread, first} = unread(state, row, answer, wait, now)
      fields = compacting ++ screen_fields(row, answer, marked, now) ++ unread
      if fields != [], do: write(state, row, fields)

      if first,
        do: put_in(state.unread[name], {started, first}),
        else: %{state | unread: Map.delete(state.unread, name)}
    else
      _ -> state
    end
  end

  # F-1095 (`Inlet.tla`'s LookUnread): what a look at an unrecognized screen writes on the row's
  # `unreadable` field, and when the first such look in a row was asked. A look that failed reads
  # no screen, so it changes neither.
  defp unread(state, row, {:unknown, {:unrecognized, _}}, {asked, waits}, now) do
    {act, first} = Unread.seen(row, first_unread(state, row), waits, asked, state.look)

    case act do
      :open ->
        field = %{"at" => now, "start" => row.started_at, "by" => "look"}
        {[unreadable: Store.text(field)], first}

      :close ->
        {[unreadable: nil], first}

      :keep ->
        {[], first}
    end
  end

  defp unread(_state, _row, {:ok, _screen}, _wait, _now), do: {[], nil}
  defp unread(state, row, _failed, _wait, _now), do: {[], first_unread(state, row)}

  defp first_unread(state, %{name: name, started_at: started}) do
    case state.unread[name] do
      {^started, first} -> first
      _ -> nil
    end
  end

  defp screen_fields(row, {:ok, screen}, marked, now) do
    menu = seen_field(:menu, Menu.seen(Agents.menu(row), screen, row.started_at, now))

    # F-503c (`Inlet.tla`'s Look): a recognized read closes the unreadable prompt.
    readable = if Agents.unreadable(row), do: [unreadable: nil], else: []
    menu ++ readable ++ lost_field(row, screen, marked, now)
  end

  defp screen_fields(_row, _failed, _marked, _now), do: []

  defp seen_field(column, {:write, field}), do: [{column, field && Store.text(field)}]
  defp seen_field(_column, :same), do: []

  # Each running interactive row's pane, read for a menu in a task (Menu.tla's Read), one read
  # per name at a time, none while a call or a menu's press is under way for it.
  defp read_menus(%{inlet: nil} = state), do: state

  defp read_menus(state) do
    for row <- settling(state, :all, "running"),
        menu_row?(row),
        not Map.has_key?(state.menus, row.name),
        not match?(%{"mark" => "pressing"}, Agents.menu(row)),
        reduce: state do
      state ->
        {inlet, name, release, started} = {state.inlet, row.name, row.release, row.started_at}
        lost = {state.logged_out, row.account, row.session_id, Agents.logged_out(row)}
        ran = MapSet.member?(state.pane_logins, name)
        pane = {state.pane_login, row.account, row.session_id, ran}
        field = Agents.menu(row)
        calls = {state.db_path, calls_of(state, row), Menu.place(field), Menu.over(field)}
        {registry, asked} = {state.registry, System.monotonic_time(:millisecond)}

        task =
          Task.async(fn ->
            pane_read = fn ->
              try do
                Inlet.look(inlet, name, release, timeout: @read, cut: true)
              catch
                how, _ -> {:unknown, {how, :look}}
              end
            end

            answer = look(pane_read, calls)

            {:menu_looked, name, started, answer, mark_lost(lost, answer),
             pane_login(pane, answer), {asked, waits(registry, row, answer, calls)}}
          end)

        %{state | menus: Map.put(state.menus, name, task.ref)}
    end
  end

  # Whether the session waits at a dialog with no card (F-1095), read only once its screen read
  # unrecognized: the `Registry`'s stored rows and then `Intake`'s, no file or program of the
  # session's host. Nil when a read failed.
  defp waits(registry, row, {:unknown, {:unrecognized, _}}, {path, session, _place, _over})
       when registry != nil do
    with {:ok, %{rows: files}} <- Registry.rows(registry, row.account),
         true <- Unread.waits(row, files),
         {:ok, held?} <- Calls.held?(path, session) do
      not held?
    else
      false -> false
      _unread -> nil
    end
  end

  defp waits(_registry, _row, _answer, _calls), do: nil

  # Whose calls a row's are, as `Calls` names them.
  defp calls_of(state, row), do: {state.host.name, row.account, row.session_id}

  # F-1011 (Menu.tla's Look, Pane and Read): the pane, with the calls posted read before it and
  # again after it. A call posted between the two that would count against the card may be the
  # menu's own, so nothing of that read is kept: the calls and the pane are read once more, at
  # once (Twice). What that read finds counts, also when it meets such a call too.
  defp look(pane, calls) do
    {answer, met?} = look_once(pane, calls)
    if met?, do: pane |> look_once(calls) |> elem(0), else: answer
  end

  # The pane's answer, and whether such a call was posted during the read. A menu's screen carries
  # its place among the calls, and whether one posted since the row's menu was read says that it is
  # another (`Menu.seen/4`).
  defp look_once(pane, {path, session, place, over}) do
    from = Calls.last(path)

    with {:ok, %{state: :dialog, kind: :menu} = screen} <- pane.() do
      with {:ok, from} <- from,
           :ok <- Calls.stored(path, session),
           {:ok, read} <- Calls.last(path),
           {:ok, another?} <- Calls.another(path, session, place, from),
           {:ok, met?} <- Calls.another(path, session, {from, read}, read) do
        {{:ok, Map.put(screen, :calls, %{place: {from, read}, another: another?})}, met?}
      else
        unread -> {{:ok, Map.put(screen, :calls, unread)}, false}
      end
    else
      # Its calls alone say whose menu it is, so no call posted meanwhile makes the read be made
      # again (F-1014).
      {:ok, %{kind: :cut_menu} = screen} ->
        calls =
          with {:ok, from} <- from,
               :ok <- Calls.stored(path, session),
               {:ok, read} <- Calls.last(path),
               {:ok, fit} <- Calls.fit(path, session, part(screen), over, {from, read}),
               do: %{place: {from, read}, fit: fit}

        {{:ok, Map.put(screen, :calls, calls)}, false}

      answer ->
        {answer, false}
    end
  end

  # F-563 (`Login.tla`'s Read): the account marked from the look's task, so a slow mark never
  # holds this process, and only for a line the row has not recorded. With no `logged_out:`
  # there is nothing to mark, and the row records the line alone.
  defp mark_lost({fun, account, session, nil}, {:ok, %{state: :logged_out, reason: reason}}) do
    if fun do
      try do
        fun.(account, reason, session)
      catch
        how, _ -> {:unknown, {how, :logged_out}}
      end
    else
      :ok
    end
  end

  defp mark_lost(_lost, _answer), do: nil

  # F-857 (`Login.tla`'s PaneRead): a person's `/login` in the pane succeeded, so `pane_login:`
  # runs from the look's task, once for the line. Nil when nothing ran.
  defp pane_login({fun, account, session, false}, {:ok, %{login: :success}})
       when is_function(fun, 2) do
    try do
      fun.(account, session)
    catch
      how, _ -> {:unknown, {how, :pane_login}}
    end
  end

  defp pane_login(_pane, _answer), do: nil

  # The line ran once any answer but an unknown one came. A look that reads the screen without
  # it lets a new line run again (`Login.tla`'s Type); a failed look reads nothing.
  defp pane_ran(state, name, answer, ran) do
    case answer do
      {:ok, %{login: :success}} ->
        if match?({:unknown, _}, ran) or ran == nil,
          do: state,
          else: %{state | pane_logins: MapSet.put(state.pane_logins, name)}

      {:ok, _screen} ->
        %{state | pane_logins: MapSet.delete(state.pane_logins, name)}

      _failed ->
        state
    end
  end

  # The row's record of the line (`Login.tla`'s Read and Clear): written once its mark answered
  # `:ok`, kept while the screen reads logged out, and cleared once a look reads anything else.
  defp lost_field(row, %{state: :logged_out, reason: reason}, :ok, now) do
    field = %{"at" => now, "start" => row.started_at, "reason" => Atom.to_string(reason)}
    [logged_out: Store.text(field)]
  end

  defp lost_field(_row, %{state: :logged_out}, _marked, _now), do: []

  defp lost_field(row, _screen, _marked, _now),
    do: if(Agents.logged_out(row), do: [logged_out: nil], else: [])

  # A row whose screen may show a menu: an interactive one, with a release to read it by.
  defp menu_row?(%{role: "parent", release: release}) when is_binary(release), do: true
  defp menu_row?(_row), do: false

  # One read of the waiting rows' panes `look` ms from now, while any row waits on a person or
  # runs interactive, its pane read for a menu, or its release read again (F-426).
  # A look's work: each row that waits on a person settled, each running one read again.
  defp look(state) do
    for row <- settling(state, :all, "dialog"), do: settle_row(state, row, false)

    for row <- settling(state, :all, "unknown"),
        row.role == "parent",
        do: settle_row(state, row, false)

    for row <- settling(state, :all, "running"), do: reread_later(state, row)

    read_menus(state)
  end

  # The topics of the cues queued so far, `topics` first: taken out of the queue, oldest first.
  defp queued_cues(topics) do
    receive do
      {:"$gen_cast", {:cue, topic}} -> queued_cues([topic | topics])
    after
      0 -> topics |> Enum.reverse() |> Enum.uniq()
    end
  end

  # The rows a cue names, as `settling/3` takes them; none for a cue of another host. A `tmux`
  # cue is the sampler's: a held socket went away or went stale, among other changes of its rows.
  defp cued(%{host: %{name: host}}, topic) do
    case String.split(topic, ":", parts: 3) do
      ["registry", ^host, account] -> [{:account, account}]
      ["stream", ^host] -> [:delegates]
      ["tmux", ^host, _server] -> [:all]
      _ -> []
    end
  end

  defp settle_cued(scope, state, all?) do
    if scope == :all or not all?, do: settle(state, scope, false)
    with {:account, account} <- scope, do: take_lines(state, account)
    %{state | cued: List.delete(state.cued, scope)}
  end

  defp look_later(%{looking: true} = state), do: state

  # Runs after acts outside the process, so a busy store's reads arm the look as rows would
  # (F-790). An owed message arms it too: the look sends it again.
  defp look_later(state) do
    {rows?, state} =
      case Skip.write(__MODULE__, state, fn -> looked?(state) end) do
        {:ok, rows?} -> {rows?, state}
        {:busy, state} -> {true, state}
      end

    if rows? or Skip.owed(state) != [] do
      Process.send_after(self(), :look, state.look)
      %{state | looking: true}
    else
      state
    end
  end

  defp looked?(state) do
    unknown =
      Enum.filter(Table.with_status(state.db, state.host.name, "unknown"), &(&1.role == "parent"))

    menus =
      if state.inlet,
        do:
          Enum.filter(
            Table.with_status(state.db, state.host.name, "running"),
            &(menu_row?(&1) or rereadable?(state, &1))
          ),
        else: []

    Table.with_status(state.db, state.host.name, "dialog") != [] or unknown != [] or menus != []
  end

  # F-790: `Skip.owe/4` for this part. A message newly owed that a call waits on wakes the part
  # at that call's deadline, nearer than the look may be.
  defp owing(state, message, work) do
    was = Skip.owed(state)
    state = Skip.owe(__MODULE__, state, message, work)

    if message not in was and message in Skip.owed(state) do
      for {name, pending} <- state.pending,
          owner?(message, name, pending),
          do: Process.send_after(self(), :overdue, max(pending.deadline - state.clock.(), 0))
    end

    if Skip.owed(state) != [], do: look_later(state), else: state
  end

  # The messages a call waits on: its checks, its kept refusal and its tree's answer.
  defp owner?({:check, name}, name, _pending), do: true
  defp owner?({:told, name}, name, _pending), do: true
  defp owner?({ref, _}, _name, %{task: ref}), do: true
  defp owner?(_message, _name, _pending), do: false

  # F-790: each call past its deadline with a message owed is answered, and its messages are
  # dropped, wherever they stand. A start's row is left starting, for the `:deadline` settle; a
  # stop's late write stays owed, read again first. Every such call acted before it was pending:
  # a start or resume wrote its row, a stop wrote its row `stopping`, pressed a key or sent a
  # signal. So its answer is `{:unknown, :deadline}`, never `store_busy` (F-818, `StartQueue.tla`'s
  # late Take): a caller that read `store_busy` as nothing made would start the name again, and
  # `free/2` would refuse that call for the row this one wrote, while its process runs.
  defp overdue(state) do
    now = state.clock.()

    Enum.reduce(state.pending, state, fn {name, pending}, state ->
      mine = &owner?(&1, name, pending)

      if now >= pending.deadline and Enum.any?(Skip.owed(state), mine) do
        state
        |> Skip.forget(mine)
        |> left(name, pending)
        |> done(name, pending, {:unknown, :deadline})
      else
        state
      end
    end)
  end

  defp left(state, name, %{kind: :stop, row: row}),
    do: %{state | owed: state.owed ++ [{:stop_late, name, row.pid, row.proc_start}]}

  defp left(state, _name, %{kind: kind} = pending) when kind in [:start, :tree, :told] do
    if stop = pending[:stop], do: GenServer.reply(stop.from, {:unknown, :deadline})
    send(self(), :deadline)
    state
  end

  defp left(state, _name, _pending), do: state

  # The oldest owed message, sent again unless this look met the busy store (F-790).
  defp repay(state), do: if(Skip.count(state).streak == 0, do: Skip.repay(state), else: state)

  defp unconfirmed(%{role: "delegate"}), do: :no_first_event
  defp unconfirmed(_row), do: :no_session_file

  defp wait(state, name, pending, late) do
    if state.clock.() >= pending.deadline do
      done(state, name, pending, late.())
    else
      Process.send_after(self(), {:check, name}, state.poll)
      state
    end
  end

  defp done(state, name, pending, answer) do
    state = if pending[:act], do: answer_act(state, pending.act, answer), else: state
    GenServer.reply(pending.from, answer)
    %{state | pending: Map.delete(state.pending, name)}
  end

  # F-790: an answer `Acts` could not write for its busy store is owed, with no deadline. A
  # second answer to an act the first one settled is refused `{:not_open, _}`.
  defp answer_act(state, act, answer) do
    case Acts.answered(state.acts, act, answer) do
      {:unknown, :store_busy} ->
        look_later(%{state | owed: state.owed ++ [{:act_answer, act, answer}]})

      _ ->
        state
    end
  end

  # Settles each row of `which` (`:all`, `{:account, name}` or `:delegates`) with no call under
  # way. `read?` reads the Registry or Stream first; on a reader's cue its rows are fresh.
  # Answers the starts and stops it left undecided, each with why, for `wake_later/2`.
  defp settle(state, which, read?) do
    waits =
      for status <- ~w(starting dialog unknown stopping orphan),
          row <- settling(state, which, status),
          {:waits, why} <- [settle_row(state, row, read?)],
          do: {row, why}

    settle_running(state, settling(state, which, "running"))
    waits
  end

  # Start.tla's WakeAgain (F-964): the one timer for the starts and stops with no call under way
  # that a settle left undecided. No cue may name such a row again. It fires at the first of
  # their deadlines, and for a row past its own, after a gap that doubles. Each row keeps its own
  # gap, so a slow one delays no other. With no such row there is no timer.
  defp wake_later(%{wake: wake} = state, waits) do
    if wake.timer, do: Process.cancel_timer(wake.timer)
    now = System.monotonic_time(:millisecond)

    rows =
      for {row, why} <- waits, into: %{} do
        key = {row.name, row.deadline}
        {key, next_wake(state, row, why, wake.rows[key], now)}
      end

    at = rows |> Enum.map(fn {_, next} -> next.at end) |> Enum.min(fn -> nil end)
    timer = at && Process.send_after(self(), :deadline, max(at - now, 0))
    %{state | wake: %{wake | rows: rows, timer: timer}}
  end

  defp next_wake(state, row, :early, _last, now),
    do: %{why: :early, gap: nil, at: now + max((row.deadline || 0) - state.clock.(), 0)}

  # Read between two of its wakes, by another row's: its own stays.
  defp next_wake(_state, _row, why, %{why: why, at: at} = last, now) when at > now, do: last

  defp next_wake(%{wake: %{gaps: {_, most}}}, _row, why, %{why: why, gap: gap}, now) do
    gap = min(gap * 2, most)
    %{why: why, gap: gap, at: now + gap}
  end

  # The first such read since one that answered: said once.
  defp next_wake(%{wake: %{gaps: {first, most}}}, row, why, _other, now) do
    Logger.warning("#{row.name} is #{row.status} past its deadline: #{undecided_text(row, why)}")
    gap = if why == :socket_live, do: most, else: first
    %{why: why, gap: gap, at: now + gap}
  end

  defp undecided_text(_row, :unread), do: "a read of it got no answer, so it is read again"

  defp undecided_text(row, :socket_live),
    do: "its process is gone, but its socket #{row.socket} still answers, so it is read again"

  defp undecided_text(row, :left),
    do:
      "its process is gone, but its scope #{row.socket} is not empty, so the stop of what is in it " <>
        "is tried again"

  # Why a settle left a start or a stop undecided; before its deadline, that it is early.
  defp waits(state, row, why),
    do: {:waits, if(state.clock.() >= (row.deadline || 0), do: why, else: :early)}

  defp settling(state, which, status) do
    for row <- Table.with_status(state.db, state.host.name, status),
        which in [:all, {:account, row.account}] or (which == :delegates and delegate?(row)),
        not Map.has_key?(state.pending, row.name),
        do: row
  end

  defp delegate?(row), do: row.role == "delegate"

  defp write_share(state, row, account, entry) do
    Table.update(state.db, row.id, share_ask: Share.put(row, account, entry))
    announce(state, row)
    {:ok, Table.get(state.db, state.host.name, row.name)}
  end

  defp limit_text(nil), do: {:ok, nil}

  defp limit_text(%{"until" => until} = limit) when is_integer(until) and not is_struct(limit),
    do: {:ok, Store.text(limit)}

  # Only the counts a row keeps once its limit cleared (`Sessions.Limit.cleared/1`).
  defp limit_text(%{} = kept) when not is_struct(kept) and map_size(kept) > 0 do
    if Enum.all?(kept, fn {k, v} -> k in ["goes", "noted"] and is_integer(v) end),
      do: {:ok, Store.text(kept)},
      else: {:refused, {:bad, :limit}}
  end

  defp limit_text(_), do: {:refused, {:bad, :limit}}

  defp limit_from(_row, :any), do: :ok

  defp limit_from(row, {:from, step}) do
    case Limit.step(Agents.limit(row)) do
      ^step -> :ok
      other -> {:refused, {:moved, other}}
    end
  end

  # Adopt: a starting row waits for its deadline before it is given up, and a failed read
  # decides nothing.
  defp settle_row(state, %{status: "starting"} = row, read?) do
    past? = state.clock.() >= (row.deadline || 0)

    case confirm(state, row, read?) do
      {:ok, file} ->
        running(state, row, file)

      # A pane on a startup dialog waits on a person, never an orphan (Dialog.tla's Deadline);
      # nor does a pane not read, for want of a release (F-410) or by a read that failed
      # (F-424), nor one whose screen `Screen` does not recognize (F-426), which may show one:
      # unknown, with that reason. Only a screen read with no dialog makes an orphan.
      {:live, why} when past? ->
        case look_at(state, row) do
          :none ->
            orphan_held(state, row, why)

          {:unread, _} ->
            reason = if unread(state, row, nil) == :read, do: "viewer", else: "release"
            write(state, row, status: "unknown", reason: reason)

          {:unrecognized, _} ->
            write(state, row, status: "unknown", reason: "screen")

          _dialog ->
            :ok
        end

      {:unheld, file} when past? ->
        orphan(state, row, file)

      # Its tree is kept, as at any end (F-640): only its main's release lets the sweep take it.
      {:dead, _} when past? ->
        why = if stopped_for_account?(state, row), do: "other_account", else: "interrupted"
        write(state, row, status: "refused", reason: why, worktree: kept(row))

      _unknown_or_early ->
        waits(state, row, :unread)
    end
  end

  # A row on a startup dialog: running once its file names its live process, as a start's
  # confirm makes it; stopped once its socket is dead with no such file ("No, exit"); else its
  # pane is read again, and the next dialog becomes the row's.
  defp settle_row(state, %{status: "dialog"} = row, read?) do
    case confirm(state, row, read?) do
      {:ok, file} -> running(state, row, file)
      {:unheld, file} -> orphan(state, row, file)
      {:dead, _} -> write(state, row, status: "stopped")
      _ -> look_at(state, row)
    end
  end

  # ReRead: an unknown row is running once its file names its live process, an orphan while
  # that process runs on a dead socket, and stopped once its socket is dead with no such file.
  # Else its pane is read, in a task (`peek/2`, F-153): a start that met a screen `Screen` does
  # not read (Claude Code's first run on a new account, say) went unknown, and the startup
  # dialog after it becomes the row's (F-151). A nil release is read again first (F-424).
  defp settle_row(state, %{status: "unknown"} = row, read?) do
    case confirm(state, row, read?) do
      {:ok, file} ->
        running(state, row, file)

      {:unheld, file} ->
        orphan(state, row, file)

      {:dead, _} ->
        write(state, row, status: "stopped")

      _ ->
        reread_later(state, row)
        peek(state, row)
    end
  end

  # StopSettled with no stop under way: stopped once its process is gone by pid and start time,
  # its socket is dead and its scope is empty, or ended when it was a main session's end
  # (Team.tla's EndSettled); running while it lives, unless the stop was late (no_exit). A stop
  # a restart cut goes back
  # to running, and with it the end asked: whether its SIGTERM went is not known. But a person's
  # end past its deadline stays theirs (OwedEnd, F-951): when its session reads idle, the row is
  # a cut end (end_cut) for `Recoveries`. A turn read in it since takes it back to running; a
  # file missing or not read does not, since the process may be ending.
  # A headless session whose `end_session` was written takes no turn and no second end, so its
  # stop is late at its deadline, whoever asked; `Stream` not read decides nothing (Written).
  defp settle_row(state, %{status: "stopping"} = row, _read?) do
    case liveness(state, row) do
      gone when gone in [:gone, :replaced] ->
        socket = Holder.state(state.holder, row.socket)

        cond do
          dead?(socket) ->
            settle_emptied(state, row)

          row.reason not in [nil, "left"] ->
            :ok

          true ->
            waits(state, row, if(match?({:ok, _}, socket), do: :socket_live, else: :unread))
        end

      :live when row.reason == "end_cut" ->
        case end_reading(state, row) do
          {:not_idle, turn} when is_binary(turn) -> run_again(state, row, turn)
          _idle_or_unread -> idle_again(state, row)
        end

      :live when row.reason != "no_exit" ->
        past? = state.clock.() >= (row.deadline || 0)

        case end_written(state, row) do
          {:ok, true} when past? -> write(state, row, reason: "no_exit")
          {:ok, false} when past? -> cut_stop(state, row)
          {:ok, false} -> run_again(state, row, :cut)
          _not_yet_or_unread -> waits(state, row, :unread)
        end

      _unread when row.reason in [nil, "left"] ->
        waits(state, row, :unread)

      _late_or_unread ->
        :ok
    end
  end

  # An orphan whose process exited or Recoveries ended: stopped (reason ended) once that
  # process is gone by its pid and start time and its socket is dead, so its name is free. One
  # with no pid is judged by the held program's record alone. A start that failed for its hooks
  # or servers keeps that reason (F-893, `Start.tla`'s OffStays).
  defp settle_row(state, %{status: "orphan", pid: pid} = row, _read?) when is_integer(pid) do
    if liveness(state, row) in [:gone, :replaced] and dead?(state, row),
      do: write(state, row, status: "stopped", reason: ended_reason(row))
  end

  defp settle_row(state, %{status: "orphan"} = row, _read?) do
    case held(state, row) do
      {:ok, reading} ->
        if Holder.Process.dead?(reading),
          do: write(state, row, status: "stopped", reason: ended_reason(row))

      _ ->
        :ok
    end
  end

  # The scope of a stop that has no call under way is emptied before the row is over (F-1016,
  # SettleStop). One found not empty is tried again when its wake is due (`wake_later/2`), not
  # at each cue.
  defp settle_emptied(%{procs: %{holder: %{host: %{scope: :none}}}} = state, row),
    do: stop_over(state, row)

  defp settle_emptied(state, %{reason: "left"} = row) do
    now = System.monotonic_time(:millisecond)

    with %{why: :left, at: at} when at <= now <- state.wake.rows[{row.name, row.deadline}],
         do: send(self(), {:empty, row.name})

    {:waits, :left}
  end

  defp settle_emptied(_state, row), do: send(self(), {:empty, row.name})

  # The last cue or look read this cut end as not idle, so it named no end. No row changes when
  # it turns idle.
  defp idle_again(state, row) do
    if row.name in state.end_cue.held and idle?(state, row), do: send(self(), :end_owed)
    :ok
  end

  # A stop past its deadline whose late write a restart lost, no `end_session` of it written.
  defp cut_stop(state, row) do
    if row.end_asked && idle?(state, row),
      do: write(state, row, reason: "end_cut"),
      else: run_again(state, row, :cut)
  end

  # Whether `Stream` marked an `end_session` of the running process: in the store, before the
  # line is written, so no restart loses it. `not_followed` is a no: `Stream` answers from its
  # stored rows, which it loads before its first answer and no code deletes. So the session was
  # never followed, and no `end_session` was written (F-964).
  defp end_written(%{stream: stream} = state, %{role: "delegate"} = row) when stream != nil do
    case followed(state, row, false) do
      {:ok, fold} -> {:ok, fold[:ending] == true}
      {:unknown, :not_followed} -> {:ok, false}
      other -> other
    end
  end

  defp end_written(_state, _row), do: {:ok, false}

  # The log is what tells a person that a main session they asked to end still runs (F-951).
  defp run_again(state, row, why) do
    if row.end_asked,
      do: Logger.warning("the end of #{row.name} did not happen (#{why}): it runs on")

    write(state, row, status: "running", reason: nil, end_asked: nil)
  end

  defp ended_reason(row), do: StartCheck.failure(row.reason) || "ended"

  # RunningSettled: a running row whose process exited by itself is stopped, with reason
  # exited, once that process is gone by pid and start time and its socket is read as dead; a
  # pid another program took counts as gone. One ps for every row, and a socket read only for
  # a row whose process is gone. A read that fails, or a socket dtach has not removed yet,
  # decides nothing: the sampler's cue when the socket goes reads again. A row it decides
  # nothing for, because a read failed or the socket lives, is said once in a debug line, so a
  # test (or a person) reads why a row stayed running.
  defp settle_running(state, rows) do
    {rows, unnamed} = Enum.split_with(rows, &(is_integer(&1.pid) and is_binary(&1.proc_start)))
    Enum.each(unnamed, &undecided(&1, "the row has no pid and start time"))
    alive = alive(state, rows)

    for row <- rows do
      case alive[{row.pid, row.proc_start}] do
        gone when gone in [:gone, :replaced] ->
          socket = Holder.state(state.holder, row.socket)

          if dead?(socket),
            do: write(state, row, status: "stopped", reason: "exited"),
            else: undecided(row, "process #{gone}, socket #{inspect(socket)}")

        # A live interactive row whose release was never read reads it again (F-424).
        :live ->
          reread_later(state, row)

        other ->
          undecided(row, "process #{inspect(other)}")
      end
    end

    :ok
  end

  # What Claude Code says of each running interactive row of `account` with no call under way,
  # read from its own session's file, the `Registry` row of its live process with its session
  # id: the status line's effort, when it names a level the framework knows (F-347), and the
  # session's name (F-427b). Only a change is written. A row with no reading keeps what its
  # launch wrote.
  defp take_lines(%{registry: nil}, _account), do: :ok

  defp take_lines(state, account) do
    rows = Enum.filter(settling(state, {:account, account}, "running"), &(&1.role == "parent"))

    with [_ | _] <- rows,
         {:ok, %{rows: files}} <- Registry.rows(state.registry, account) do
      for row <- rows,
          file = Enum.find(files, &(&1.session_id == row.session_id and &1.pid == row.pid)),
          file && file.alive == :live,
          fields = line_fields(row, file) ++ name_fields(row, file),
          fields != [],
          do: write(state, row, fields)
    end

    :ok
  end

  defp line_fields(row, file) do
    effort = file.line_effort

    if effort in ClaudeCLI.efforts() and
         {row.effort, row.effort_source} != {effort, "status_line"},
       do: [effort: effort, effort_source: "status_line"],
       else: []
  end

  # The session's name as its file has it: the launch's `--name`, another when a live session
  # held that one, or a person's `/rename`. A main session's title follows it, so a resume
  # launches under it, while `ClaudeCLI.title/1` takes it (200 characters, as Claude Code caps a
  # name, and no leading hyphen); a delegate has no title (`ClaudeCLI` refuses one).
  defp name_fields(_row, %{name: nil}), do: []

  defp name_fields(row, %{name: name} = file) do
    named =
      if {row[:session_name], row[:name_source]} != {name, file.name_source},
        do: [session_name: name, name_source: file.name_source],
        else: []

    titled =
      if row.kind == "main" and row[:title] != name and match?({:ok, _}, ClaudeCLI.title(name)),
        do: [title: name],
        else: []

    named ++ titled
  end

  # A confirmed switch's fields (F-356): the operator's word for the model; the level, from the
  # status line, for the effort.
  defp switch_fields({:model, model}) do
    if ClaudeCLI.model?(model),
      do: {:ok, model: model, model_id: nil},
      else: {:refused, {:bad, :model}}
  end

  defp switch_fields({:model, model, id}) when is_binary(id) do
    with {:ok, fields} <- switch_fields({:model, model}),
         do: {:ok, Keyword.put(fields, :model_id, id)}
  end

  defp switch_fields({:effort, level}) do
    if level in ClaudeCLI.efforts(),
      do: {:ok, effort: level, effort_source: "status_line"},
      else: {:refused, {:bad, :effort}}
  end

  defp switch_fields(_change), do: {:refused, {:bad, :model}}

  defp undecided(row, why),
    do: Logger.debug("sessions: settle of running #{row.name} decided nothing: #{why}")

  # A socket read as dead: absent, or stale once dtach was killed. A read that fails is not.
  defp dead?(state, row), do: dead?(Holder.state(state.holder, row.socket))
  defp dead?({:ok, dead}) when dead in [:absent, :stale], do: true
  defp dead?(_), do: false

  # A live socket past its start's deadline: an orphan with the held program's record, for
  # Recoveries. A record that is not read leaves the row with no pid: nothing ends it by one.
  defp orphan_held(state, row, why) do
    case held(state, row) do
      {:ok, %{process: :live, record: record}} ->
        write(state, row,
          status: "orphan",
          reason: why,
          pid: record.pid,
          proc_start: record.start
        )

      _ ->
        write(state, row, status: "orphan", reason: why)
    end
  end

  # A process that runs on a dead socket, with the pid and start time of the file (or a
  # delegate's record) that names it, for Recoveries.
  defp orphan(state, row, file),
    do:
      write(state, row,
        status: "orphan",
        reason: "unheld",
        pid: file.pid,
        proc_start: file.proc_start
      )

  # Confirms a delegate: its socket is live and its record names a process that runs with its
  # pid and start time, and Stream has read the init naming its session id. The record is
  # written before claude starts, and a hold removes an earlier hold's first, so it is this
  # process's. A dead socket while that process runs on is `{:unheld, record}`: its dtach was
  # killed hard. A process gone after its init (F-187's new-4: a first turn at a usage limit
  # exits at once) is confirmed by that init all the same: a running row that exited, which
  # the settle takes as any exit.
  defp confirm(state, %{role: "delegate"} = row, read?) do
    case held(state, row) do
      {:ok, %{socket: :live, process: :live, record: record}} ->
        case inited(state, row, read?) do
          {:ok, fold} -> {:ok, file_of(row, record, fold)}
          :no -> {:live, :no_first_event}
          unknown -> unknown
        end

      {:ok, %{record: %{} = record, process: :gone} = reading} ->
        case inited(state, row, read?) do
          {:ok, fold} -> {:ok, file_of(row, record, fold)}
          :no -> no_init(reading)
          unknown -> unknown
        end

      {:ok, %{socket: :live}} ->
        {:live, :no_first_event}

      {:ok, %{socket: dead, process: :live, record: record}} when dead in [:absent, :stale] ->
        {:unheld, file_of(row, record)}

      {:ok, %{socket: dead} = reading} when dead in [:absent, :stale] ->
        if Holder.Process.dead?(reading), do: {:dead, dead}, else: {:unknown, {:held, reading}}

      {:ok, reading} ->
        {:unknown, {:held, reading}}

      other ->
        other
    end
  end

  # Confirms: the session file of this hold's live process (`own_files/4`), while its socket is
  # live. Never a file by its name alone (F-427b, `Start.tla`'s `RecordFindsFile` and
  # `ConfirmedIsOwn`): Claude Code gives the session another name than `--name` when a live
  # session holds that one, and that session's file carries the name. A dead socket while the
  # file names a live process is `{:unheld, file}`: its dtach was killed hard and the process
  # runs on. `{:dead, _}` only for a dead socket with no such file; any read that fails is
  # `{:unknown, _}`.
  defp confirm(state, row, read?) do
    with {:ok, socket} <- Holder.state(state.holder, row.socket),
         {:ok, reading} <- held(state, row),
         {:ok, registry} <- registry(state),
         {:ok, _} <- if(read?, do: Registry.read(registry), else: {:ok, :cued}),
         {:ok, %{rows: files}} <- Registry.rows(registry, row.account),
         {:ok, named} <- own_files(state, row, reading, files) do
      file = Enum.find(named, &(&1.alive == :live))

      cond do
        file && socket == :live -> {:ok, file}
        file -> {:unheld, file}
        Enum.any?(named, &(&1.alive == :unknown)) -> {:unknown, :liveness}
        socket == :live -> {:live, :no_session_file}
        true -> {:dead, socket}
      end
    else
      :error -> {:unknown, :no_registry}
      :unread -> {:unknown, :unread}
      {_, reason} -> {:unknown, reason}
    end
  end

  # Whether Stream has read the init naming the row's session id: its fold, `:no`, or unknown.
  defp inited(state, row, read?) do
    case followed(state, row, read?) do
      {:ok, %{session_id: id} = fold} when id == row.session_id -> {:ok, fold}
      {:ok, _} -> :no
      :unread -> {:unknown, :unread}
      {_, reason} -> {:unknown, reason}
    end
  end

  # A process gone with no init read: what its socket says, as before the init counted.
  defp no_init(%{socket: :live}), do: {:live, :no_first_event}

  defp no_init(%{socket: dead} = reading) when dead in [:absent, :stale],
    do: if(Holder.Process.dead?(reading), do: {:dead, dead}, else: {:unknown, {:held, reading}})

  defp no_init(reading), do: {:unknown, {:held, reading}}

  # The files of this hold's process: the one whose pid the hold's record names. The wrapper
  # writes the record before it runs the program, and a hold removes the last one's first, so
  # the record is this hold's. With no such file, one that carries the launch's name, but only
  # when its process is the record's child and no other row's: a program that runs Claude Code
  # as a child, not by exec, leaves the record naming itself. A file by its name alone may be
  # the session that holds the name, or an earlier process of this agent left unheld. With no
  # record read yet, none: the start is not confirmed yet.
  defp own_files(state, row, %{record: %{pid: pid}}, files) do
    case Enum.filter(files, &(&1.pid == pid)) do
      [] -> children(state, row, pid, files)
      own -> {:ok, own}
    end
  end

  defp own_files(_state, _row, _no_record_yet, _files), do: {:ok, []}

  defp children(state, row, pid, files) do
    named = Enum.filter(files, &(&1.name == (row[:title] || row.name)))
    others = Table.pids_beside(state.db, state.host.name, row.id, Enum.map(named, & &1.pid))
    named = Enum.reject(named, &(&1.pid in others))
    opts = [env: state.ps.env, ps: state.ps.ps, timeout: 5_000]

    with {:ok, parents} <- Holder.Process.parents(state.host, Enum.map(named, & &1.pid), opts),
         do: {:ok, Enum.filter(named, &(parents[&1.pid] == pid))}
  end

  defp file_of(row, record),
    do: %{pid: record.pid, proc_start: record.start, session_id: row.session_id}

  # ... with what its first init says of the hooks and servers the launch passed (F-893).
  defp file_of(row, record, fold),
    do: Map.put(file_of(row, record), :check, StartCheck.read(row.expects, fold))

  defp registry(%{registry: nil}), do: :error
  defp registry(%{registry: registry}), do: {:ok, registry}

  # A pid that `ps` lists with another start time was reused: the held process exited.
  defp liveness(state, row), do: alive(state, [row])[{row.pid, row.proc_start}]

  defp alive(state, rows) do
    opts = [env: state.ps.env, ps: state.ps.ps, timeout: 5_000]
    Holder.Process.liveness(state.host, Enum.map(rows, &{&1.pid, &1.proc_start}), opts)
  end

  # F-893 (`Start.tla`'s StartDecided, Adopt and ReRead): a headless process that runs without
  # the hooks or servers it was given is never running. Its row is an orphan with that reason, for
  # Recoveries to end by its record, and the start is refused with it.
  defp running(state, row, file) do
    fields = [pid: file.pid, session_id: file.session_id, proc_start: file.proc_start]

    case file[:check] do
      {:failed, why} ->
        Logger.warning("sessions: #{row.name} failed to start: #{StartCheck.text(why)}")
        write(state, row, [status: "orphan", reason: why] ++ fields)
        {:refused, why}

      {:unchecked, release, missing} ->
        if missing, do: warn_unchecked(row, release, missing)
        expects = unchecked(row.expects, release, missing)
        write(state, row, [status: "running", reason: nil, expects: expects] ++ fields)
        :ok

      _ ->
        write(state, row, [status: "running", reason: nil] ++ fields)
        :ok
    end
  end

  # A release with no recording of its start lines ends nothing: the row says what was read.
  defp unchecked(expects, release, missing) do
    said = %{
      "unchecked" => release || "unknown",
      "missing" => missing && StartCheck.text(missing)
    }

    expects |> JSON.decode!() |> Map.merge(said) |> JSON.encode!()
  end

  defp warn_unchecked(row, release, missing) do
    Logger.warning(
      "sessions: #{row.name} runs, though its first init reads as a failed start " <>
        "(#{StartCheck.text(missing)}): release #{release || "unknown"} has no recording"
    )
  end

  # Called (`Delegate.tla`, F-166): a start taken from the mailbox past its caller's deadline
  # writes nothing, since that caller may already read the absence of its row as "never
  # reached Sessions" and refuse it; a process started now would run under that refusal.
  defp in_time(_state, _name, nil), do: :ok

  defp in_time(state, name, by) when is_integer(by) do
    late = state.clock.() - by

    if late < 0 do
      :ok
    else
      Logger.debug("a call for #{name} taken #{late} ms past its caller's deadline: not made")
      {:refused, :caller_gone}
    end
  end

  defp in_time(_state, _name, _by), do: {:refused, {:bad, :caller_deadline}}

  # F-891 (`StartLink.tla`, rule 2). Read before `free/2`, so the answer names the order while its
  # start still runs too. The row's write comes in the same call, so no second start is between.
  defp not_made(_state, _name, nil), do: :ok

  defp not_made(state, name, order) when is_binary(order) and order != "" do
    case Table.get(state.db, state.host.name, name) do
      %{start_order: ^order} -> {:refused, {:order_made, order}}
      _ -> :ok
    end
  end

  defp not_made(_state, _name, _order), do: {:refused, {:bad, :order}}

  defp free(state, name) do
    case Table.get(state.db, state.host.name, name) do
      nil ->
        :ok

      # A main session's end is for good (F-143): its name never runs again.
      %{kind: "main", status: "ended"} ->
        {:refused, {:ended, name}}

      %{status: status} = row ->
        if Agents.free?(row), do: :ok, else: {:refused, {:exists, status}}
    end
  end

  # The agent row's kind, parent and project, checked before the row: a resume keeps the row's
  # unless the launch names them, and any start keeps a project the row has (a declared main),
  # and the app's metadata the row has unless the launch names its own (F-154).
  defp agent(state, name, role, launch, place, resume) do
    row = Table.get(state.db, state.host.name, name)

    with {:ok, meta} <- launched_meta(launch, row),
         {:ok, agent} <- tree_place(state, row, role, launch, place, resume),
         do: {:ok, Map.put(agent, :meta, meta)}
  end

  # F-705: the app's variables for this agent go after the launch's tools' variables, where
  # `ClaudeCLI` checks each: none may be a name the launch sets itself.
  defp launch_env(%{launch_env: nil}, _name, _project, launch), do: {:ok, launch}

  defp launch_env(state, name, project, launch) do
    case {state.launch_env.(name, project), launch[:env]} do
      {[], _env} ->
        {:ok, launch}

      {[_ | _] = vars, %{} = env} ->
        {:ok, Keyword.put(launch, :env, Map.update(env, :tools, vars, &(&1 ++ vars)))}

      {vars, _env} ->
        {:refused, {:bad, {:launch_env, vars}}}
    end
  end

  # F-1066: the accounts the conversation was launched on, this launch's included. Read before
  # the row is written over.
  defp ran_on(_state, _name, nil, account), do: [account.name]

  defp ran_on(state, name, resume, account) do
    row = Table.get(state.db, state.host.name, name)
    Enum.uniq(Table.ran_on(row, resume) ++ [account.name])
  end

  # F-1066: Claude Code asks before it goes on with a conversation that another account began,
  # and `-p` stops. The operator's rule: off where the framework moved the conversation, and
  # nowhere else. So it is a variable of this launch alone, in no settings file.
  @no_question {"CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG", "1"}

  defp other_account(launch, ran_on, account) do
    case {ran_on -- [account.name], launch[:env]} do
      {[_ | _], %{} = env} ->
        Keyword.put(
          launch,
          :env,
          Map.update(env, :tools, [@no_question], &(&1 ++ [@no_question]))
        )

      # A launch with no environment is refused by `ClaudeCLI`.
      _ ->
        launch
    end
  end

  # The operator's rule for the start's folder (F-286): a worktree this start makes or reuses,
  # or a main session's checkout its caller names as the app's configured one. A start that
  # names none keeps the row's checkout only in the row's own folder.
  defp trust(state, name, launch, place, agent) do
    row = Table.get(state.db, state.host.name, name)

    case {Keyword.fetch(launch, :trusted), place.tree, agent.kind} do
      {:error, nil, "main"}
      when row != nil and row.trust == "checkout" and row.cwd == place.cwd ->
        {:ok, "checkout"}

      {:error, nil, _} ->
        {:ok, nil}

      {:error, _tree, _} ->
        {:ok, "worktree"}

      {{:ok, :checkout}, nil, "main"} ->
        {:ok, "checkout"}

      _ ->
        {:refused, {:bad, :trusted}}
    end
  end

  defp launched_meta(launch, row) do
    case Keyword.fetch(launch, :meta) do
      {:ok, meta} -> Table.meta_text(meta)
      :error -> {:ok, row && row.meta}
    end
  end

  defp tree_place(state, row, role, launch, place, resume) do
    kind = kind(row, role, launch, resume)
    parent = Keyword.get(launch, :parent, resume && row && row.parent)
    tree_project = place.tree && place.tree.project.name
    project = launch[:project] || tree_project || (row && row.project)

    case {kind, parent} do
      # Checked in the step that writes the row, as `end_main/3` checks the delegates: a
      # delegate never starts under a main session that ended.
      {:delegate, p} when is_binary(p) and p != "" ->
        if Agents.ended?(Table.get(state.db, state.host.name, p)),
          do: {:refused, {:parent_ended, p}},
          else: {:ok, %{kind: "delegate", parent: p, project: project}}

      {:delegate, _} ->
        {:refused, {:missing, :parent}}

      {:main, nil} ->
        {:ok, %{kind: "main", parent: nil, project: project}}

      {:main, _} ->
        {:refused, {:bad, :parent}}

      _ ->
        {:refused, {:bad, :kind}}
    end
  end

  # An imported conversation's entry: each field a session's, as a start would check it.
  defp imported_entry(name, %{} = e) do
    cond do
      not Worktree.name?(name) ->
        {:refused, {:bad, :name}}

      not (is_binary(e[:project]) and e.project != "") ->
        {:refused, {:bad, :project}}

      not (is_binary(e[:account]) and e.account != "") ->
        {:refused, {:bad, :account}}

      not (is_binary(e[:session_id]) and e.session_id =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/) ->
        {:refused, {:bad, :session_id}}

      not match?("/" <> _, e[:cwd]) ->
        {:refused, {:bad, :cwd}}

      true ->
        :ok
    end
  end

  defp imported_entry(_name, _entry), do: {:refused, {:bad, :entry}}

  defp kind_of(%{kind: "main"}), do: :main
  defp kind_of(%{kind: "delegate"}), do: :delegate
  defp kind_of(_), do: nil

  defp default_kind(:delegate), do: :delegate
  defp default_kind(_role), do: :main

  # The kind a start is of: the launch's, or on a resume the row's, or its role's default.
  defp kind(row, role, launch, resume),
    do: launch[:kind] || (resume && kind_of(row)) || default_kind(role)

  # Where a start runs: the directory it is given, or its worktree's path, which RowWritten
  # first checks no other row that has not ended holds.
  defp place(state, name, launch) do
    case Keyword.fetch(launch, :worktree) do
      :error ->
        branch = launch[:branch]

        with {:ok, cwd} <- cwd(launch),
             :ok <- if(branch, do: Worktree.branch(branch), else: :ok),
             do: {:ok, %{cwd: cwd, tree: nil, branch: branch}}

      {:ok, %{project: project, branch: branch}} ->
        with {:ok, project} <- Worktree.project(project),
             :ok <- Worktree.branch(branch),
             true <- Worktree.name?(name) or {:refused, {:bad, :name}},
             {:ok, root} <- state.worktrees,
             {:ok, _} <- state.git,
             {:ok, _} <- state.tools,
             true <- state.reaper != nil or {:refused, :no_reaper},
             path = Worktree.path(root, project, name),
             true <- state.sweeps.at[:path] != path or {:refused, {:worktree, :removing}},
             [] <- Table.holding(state.db, state.host.name, path, name) do
          tree = %{project: project, branch: branch, root: root}
          {:ok, %{cwd: path, tree: tree, branch: branch}}
        else
          [_ | _] = rows -> {:refused, {:held, Enum.map(rows, & &1.name)}}
          failed -> failed
        end

      {:ok, _} ->
        {:refused, {:bad, :worktree}}
    end
  end

  defp cwd(launch) do
    case Keyword.get(launch, :cwd) do
      "/" <> _ = cwd -> {:ok, cwd}
      nil -> {:refused, {:missing, :cwd}}
      _ -> {:refused, {:bad, :cwd}}
    end
  end

  # F-692: a move that ended with no process leaves its row resumable, never `refused` with its
  # session id empty, as a refused resume's row write left it.
  defp left(row, %{account: account, session_id: id}) when is_binary(account) and is_binary(id) do
    if Agents.free?(row),
      do: [status: "stopped", reason: nil, account: account, session_id: id],
      else: []
  end

  defp left(_row, _left), do: []

  defp required(:error, key), do: {:refused, {:missing, key}}
  defp required(ok, _key), do: ok

  # The release an interactive start launches, `{:ok, release}`, or `{:unknown, why}` when the
  # read failed (F-410): the row's release is nil then, and its check reads it again. A
  # headless start's is not read (`:none`).
  defp release(state, :parent, launch), do: read_release(state.host, launch[:claude])
  defp release(_state, _role, _launch), do: :none

  @doc """
  The release the program at `claude`, an absolute path, prints first for `--version` on
  `host` (`2.1.322 (Claude Code)` reads `{:ok, "2.1.322"}`), within 5 s; or `{:unknown, why}`
  for a path that is not absolute, a run that failed (a file that is gone, say) or exited
  non-zero, or output with no release. A refresh's way back reads its old path by it (F-788).
  """
  @spec read_release(term, String.t() | nil) :: {:ok, String.t()} | {:unknown, term}
  def read_release(host, "/" <> _ = claude) do
    case Shell.run(host, claude, ["--version"], timeout: @version) do
      {:ok, %{status: 0, output: out}} ->
        case Regex.run(~r/\A(\d+\.\d+\.\d+) /, out) do
          [_, release] -> {:ok, release}
          nil -> {:unknown, :unreadable}
        end

      {:ok, %{status: status}} ->
        {:unknown, {:exit, status}}

      {_refused_or_unknown, why} ->
        {:unknown, why}
    end
  end

  def read_release(_host, _claude), do: {:unknown, :no_claude}

  defp release_of({:ok, release}), do: release
  defp release_of(_unknown_or_none), do: nil

  defp cli(role, account, name, resume, launch, own) do
    keys =
      [:claude, :model, :effort, :permission_mode, :env, :tool_timeout, :prompt, :mcp] ++
        [:kind, :title]

    opts = Keyword.take(launch, keys)
    opts = opts ++ [name: name] ++ own
    opts = if resume, do: opts ++ [resume: resume], else: opts
    ClaudeCLI.session(role, account, opts)
  end

  # The model a start launches: the launch's, or on a resume that names none, its row's (F-133's
  # new-3), so a resume another part makes needs not know it. The effort is kept the same way
  # (F-346): a main session's resume by `Mains` or a move names none, and runs at its start's.
  defp model(state, name, resume, launch) do
    row = if resume != nil, do: Table.get(state.db, state.host.name, name)

    for key <- [:model, :effort], reduce: launch do
      launch ->
        case {launch[key], row} do
          {nil, %{^key => kept}} when is_binary(kept) -> Keyword.put(launch, key, kept)
          _ -> launch
        end
    end
  end

  # A replaced model launches as the new one, and the act's detail names both (F-1054). A resume
  # whose row runs the new one already changes nothing: its caller kept the old name.
  defp newest(state, name, resume, launch) do
    old = launch[:model]

    case ClaudeCLI.newest(old, state.replaced_models) do
      ^old ->
        {launch, nil}

      new ->
        kept = if resume != nil, do: Table.get(state.db, state.host.name, name)
        same? = match?(%{model: ^new}, kept)
        {Keyword.put(launch, :model, new), if(not same?, do: %{model: %{from: old, to: new}})}
    end
  end

  # The agent's own options, before its row: the launch's, or on a resume that names none, its
  # row's. A start refused after the overlay's write leaves the file for the next to rewrite.
  # A main session (title nil) keeps its row's title unless the launch names its own: any
  # start or resume of it, as its metadata, so a recovery's resume launches under it too.
  defp title(state, name, launch) do
    case {Keyword.has_key?(launch, :title), Table.get(state.db, state.host.name, name)} do
      {false, %{title: title}} when is_binary(title) -> Keyword.put(launch, :title, title)
      _ -> launch
    end
  end

  # An interactive session's waiter hook goes into its overlay beside the agent's own settings;
  # the row keeps only the agent's own options, so a resume adds the hook again.
  #
  # A delegate's (headless or interactive, whatever its role) always has an overlay, with
  # `includeGitInstructions: false` under the account's file and its own settings (F-200): Claude
  # Code reads the setting as `?? true`, so a main session, which has none, keeps the git
  # instructions, and an app that wants a delegate's back sets it true in the delegate's options.
  # The overlay is over the kind's file, so no delegate, interactive or not, has Remote Control.
  #
  # A main session has one too, with or without settings of its own (F-895): the account's file
  # may change between the row's write and the process's read, this one does not. `live` is what
  # it holds of the declared settings, for the row.
  defp own(state, role, account, name, resume, launch, hooks \\ nil) do
    row = Table.get(state.db, state.host.name, name)
    kept = resume && not Keyword.has_key?(launch, :options) && row
    given = if kept, do: stored_options(kept), else: Options.check(launch[:options])
    delegate? = kind(row, role, launch, resume) == :delegate

    with {:ok, options} <- given,
         s = with_hooks(options[:settings], hooks) || %{},
         defaults = if(delegate?, do: @delegate_settings, else: %{}),
         base = if(delegate?, do: :delegate, else: :parent),
         {:ok, file, live} <- Accounts.overlay(account, base, name, s, defaults),
         do: {:ok, options, [options: options, settings: file], live}
  end

  @doc """
  Rebuilds the own settings file of every agent in `agents` that has not ended, as its launch
  builds it now (`own/7`): the account's file of its kind, a delegate's defaults under it, its
  own launch options' settings over it with an interactive session's waiter hook in place of
  their `hooks`, then the framework's entries (`Accounts.refresh_overlay/5`, F-447). `waiter`
  is the `waiter:` option `start_link/1` takes, or nil, and `programs` gives the hook's sh and
  curl. An agent with no file is left so. The embedding app calls it at its tree's start,
  after `Accounts.prepare/3`, so the agent's session reads this build's rules at its next start
  or resume. No agent stops a start: one whose account the config no longer names, whose
  options or files cannot be read, or whose file cannot be written is skipped and logged.

      Sessions.rebuild_settings(agents, accounts, programs, %{port: 4000, secret_file: "/h/s"})
      #=> {:ok, %{rebuilt: ["app-main"], skipped: [{"old-main", {:unknown_account, "gone"}}]}}
  """
  @spec rebuild_settings(Agents.t(), Accounts.t(), Programs.t() | nil, map | nil) ::
          {:ok, %{rebuilt: [String.t()], skipped: [{String.t(), term}]}}
  def rebuild_settings(agents, accounts, programs, waiter) do
    {rebuilt, skipped} =
      agents
      |> Agents.live()
      |> Enum.reject(&is_nil(&1.account))
      |> Enum.reduce({[], []}, fn row, {rebuilt, skipped} ->
        case rebuild(accounts, programs, waiter, row) do
          {:ok, :absent} ->
            {rebuilt, skipped}

          {:ok, _path} ->
            {[row.name | rebuilt], skipped}

          {_outcome, reason} ->
            Logger.warning("caf sessions: #{row.name}'s settings not rebuilt: #{inspect(reason)}")
            {rebuilt, [{row.name, reason} | skipped]}
        end
      end)

    {:ok, %{rebuilt: Enum.reverse(rebuilt), skipped: Enum.reverse(skipped)}}
  end

  defp stored_options(row) do
    if Options.names_days?(row.options) do
      Logger.warning(
        "caf sessions: #{row.name}'s stored options name cleanupPeriodDays, which only " <>
          "the config may set; it is left out"
      )
    end

    Options.decode(row.options)
  end

  defp rebuild(accounts, programs, waiter, row) do
    delegate? = (kind_of(row) || default_kind(role_atom(row.role))) == :delegate

    with {:ok, account} <- Accounts.ready(accounts, row.account),
         {:ok, options} <- stored_options(row),
         {:ok, hooks} <- rebuild_hooks(programs, waiter, row, account) do
      {base, defaults} = if delegate?, do: {:delegate, @delegate_settings}, else: {:parent, %{}}
      settings = with_hooks(options[:settings], hooks) || %{}
      Accounts.refresh_overlay(account, base, row.name, settings, defaults)
    end
  end

  @doc """
  Removes the own settings files no session can run on any more (F-895), in every account of
  `accounts`; answers their paths. The embedding app calls it at its tree's start, beside
  `rebuild_settings/4`, before any part can start an agent. These go:

    * one of an agent that ended for good (`Agents.ended?/1`): a main session or a delegate that
      ended, or a delegate whose start was refused;
    * one of a name with no row on any host, such as a renamed main session's old one;
    * a running agent's in an account that is not its row's, left there by a move.

  Every other stays: an agent's that may run or may be resumed, and any whose move is under way.
  A finished delegate that can still be resumed is `stopped`, not
  ended. Each start and resume writes the file anew (`own/7`), so none needs an old one.

  The rows are read before the first removal, so a read that fails raises and removes nothing.
  A store with no row at all removes nothing either: a lost store looks the same.

      Sessions.remove_settings(agents, accounts)
      #=> {:ok, ["/srv/caf/accounts/work/claude/framework/agents/app-old.settings.json"]}
  """
  @spec remove_settings(Agents.t(), Accounts.t()) :: {:ok, [String.t()]}
  def remove_settings(agents, accounts) do
    case agents |> Agents.seats() |> Enum.group_by(& &1.name) do
      none when none == %{} ->
        {:ok, []}

      rows ->
        gone? = fn account, name ->
          rows |> Map.get(name, []) |> Enum.all?(&left?(&1, account))
        end

        {:ok, Accounts.remove_overlays(accounts, gone?)}
    end
  end

  # Whether the row's agent has left its own file in `account` for good.
  defp left?(row, account) do
    cond do
      Agents.moving?(row) -> false
      Agents.ended?(row) -> true
      true -> row.status == "running" and is_binary(row.account) and row.account != account
    end
  end

  # A headless delegate's launch has no waiter hook; an interactive session's has one.
  defp rebuild_hooks(programs, waiter, row, account) do
    with false <- Agents.headless?(row),
         {:ok, w} when w != nil <- waiter(programs, waiter) do
      waiter_hooks(%{waiter: w}, account)
    else
      true -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      failed -> failed
    end
  end

  defp role_atom("delegate"), do: :delegate
  defp role_atom(_role), do: :parent

  defp with_hooks(settings, nil), do: settings
  defp with_hooks(settings, hooks), do: Map.put(settings || %{}, "hooks", hooks)

  defp waiter(_programs, nil), do: {:ok, nil}

  defp waiter(programs, %{port: port, secret_file: file}) do
    with {:ok, paths} <- Programs.take(programs, [:sh, :curl]),
         do: {:ok, %{port: port, secret_file: file, paths: paths}}
  end

  defp waiter(_programs, other), do: {:refused, {:bad, {:waiter, other}}}

  defp waiter_hooks(%{waiter: nil}, _account), do: {:ok, nil}

  defp waiter_hooks(%{waiter: w}, account),
    do: Intake.waiter_hook(w.port, account.name, w.secret_file, w.paths)

  # What a start holds, checked before its row is written: an interactive session's own
  # command, or a headless delegate's with the session id the framework chose ("Headless
  # delegates"), which a resume keeps.
  defp way(state, :delegate, account, name, cwd, resume, launch) do
    id = resume || Stream.uuid()
    start = if resume, do: [resume: id], else: [session_id: id]
    keys = [:claude, :model, :effort, :permission_mode, :env, :tool_timeout, :mcp]
    launch = Keyword.put_new(launch, :permission_mode, state.permission_modes.headless)

    # The id names the delegate's directory, so a resume's is a plain id, never a path.
    with {:ok, stream} <- if(state.stream && state.home, do: {:ok, state.stream}, else: :error),
         true <- id =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/ or {:refused, {:bad, :session_id}},
         {:ok, options, own, live} <- own(state, :delegate, account, name, resume, launch),
         {:ok, own} <- due(state, name, own),
         {:ok, cli} <- ClaudeCLI.headless(account, Keyword.take(launch, keys) ++ start ++ own),
         {:ok, transcript} <- Transcripts.path(account.config_dir, cwd, id),
         {:ok, first} <- first(launch[:first]) do
      way = %{stream: stream, session_id: id, cli: cli, transcript: transcript, options: options}
      {:ok, Map.merge(way, %{first: first, kind: :delegate, live: live})}
    else
      :error -> {:refused, :no_stream}
      refused -> refused
    end
  end

  # An interactive session's first prompt (Delivery's launch transport) is not in its argv: the
  # hold's wrapper reads it from a file into the last argument (`ClaudeCLI.prompted/5`).
  defp way(state, role, account, name, _cwd, resume, launch) do
    row = Table.get(state.db, state.host.name, name)
    kind = kind(row, role, launch, resume)
    who = if kind == :delegate, do: :interactive, else: :main
    launch = Keyword.put_new(launch, :permission_mode, state.permission_modes[who])
    launch = Keyword.put(launch, :kind, kind)

    with {:ok, prompt} <- prompt(state, launch[:prompt]),
         {:ok, hooks} <- waiter_hooks(state, account),
         {:ok, options, own, live} <- own(state, role, account, name, resume, launch, hooks),
         {:ok, own} <- due(state, name, own),
         {:ok, cli} <- cli(role, account, name, resume, Keyword.delete(launch, :prompt), own),
         do: {:ok, %{cli: cli, options: options, prompt: prompt, kind: kind, live: live}}
  end

  # A delegate's first line (F-152): the row `Mailbox` marked for this start, by its uuid.
  defp first(nil), do: {:ok, nil}

  defp first(%{uuid: uuid, text: text} = first) when is_binary(uuid) and is_binary(text),
    do: {:ok, first}

  defp first(_first), do: {:refused, {:bad, :first}}

  # F-682: Claude Code 2.1.322 keeps its diff side panel open across starts as the account's
  # `.claude.json` says, and the panel changes the screen the reader places. So each interactive
  # start and resume closes it first; a headless one draws no screen. The start goes on when
  # the write is not made, as it does after a trust mark not written, and says so in the log.
  defp side_panel(%{stream: _}, _account, _name), do: :ok

  defp side_panel(_way, account, name) do
    case Accounts.side_panel_off(account) do
      {:ok, _} ->
        :ok

      other ->
        Logger.debug("sessions: the side panel of #{name} was not closed: #{inspect(other)}")
    end
  end

  # F-749: Claude Code 2.1.354 asks about each `--add-dir` directory no trust mark covers
  # ("Adding a new directory:") before the first turn, and a Yes holds for that session only.
  # So each interactive start and resume marks the session's due directory, as a worktree is
  # marked. The start goes on when the mark is not written, and the log says so; the dialog is
  # then on the screen, and a person's (`Dialog.tla`).
  # F-1097: the first try is made here, and one that met the lock held answers the tries left,
  # for the start's task (`due_again/2`), so no other call waits on them.
  defp due_trusted(%{home: nil}, _way, _account, _name), do: :ok
  defp due_trusted(_state, %{stream: _}, _account, _name), do: :ok

  defp due_trusted(state, _way, account, name) do
    {root, dir} = {Path.join(state.home, "due"), due_dir(state.home, name)}
    mark = fn -> Accounts.trust(account, root, dir) end

    case mark.() do
      {:refused, :locked} -> {:again, state.mark_again, mark, dir}
      answer -> told_mark(answer, dir)
    end
  end

  defp due_again(:ok, made), do: made

  defp due_again({:again, again, mark, dir}, made) do
    {:refused, :locked} |> mark_again(again, mark) |> told_mark(dir)
    made
  end

  # `Trust.tla`'s CAgain and CLock: a mark refused for a held lock is tried anew, whole, a fixed
  # number of times with a fixed wait before each. No try waits on the lock or goes without it.
  defp mark_again({:refused, :locked}, {times, wait}, mark) when times > 0 do
    Process.sleep(wait)
    mark_again(mark.(), {times - 1, wait}, mark)
  end

  defp mark_again(answer, _again, _mark), do: answer

  # A mark not written leaves its dialog to an answer, so the log says why (F-1097).
  defp told_mark({:ok, _}, _dir), do: :ok

  defp told_mark(other, dir) do
    Logger.warning("sessions: the directory #{dir} was not marked trusted: #{inspect(other)}")
  end

  # The account's memory of the cwd links to the home's one folder of it, before every start
  # or resume, so a session on any account, and a move, keeps one memory (F-155).
  defp memory(%{home: nil}, _account, _cwd), do: :ok

  defp memory(state, account, cwd) do
    case Memory.link(state.home, account.config_dir, cwd) do
      :ok -> :ok
      {:refused, why} -> {:refused, {:memory, why}}
    end
  end

  # The session's due directory, granted by `--add-dir` at every start, so reading a long row
  # that a line points to never asks permission (F-142, F-1026). The agent row keeps
  # only its own options; this one is added again at each start.
  defp due(%{home: nil}, _name, own), do: {:ok, own}

  defp due(state, name, own) do
    dir = due_dir(state.home, name)

    case Worktree.name?(name) && File.mkdir_p(dir) do
      false ->
        {:refused, {:bad, :name}}

      :ok ->
        options = Map.update(own[:options] || %{}, :add_dirs, [dir], &(&1 ++ [dir]))
        {:ok, Keyword.put(own, :options, options)}

      {:error, why} ->
        {:refused, {:due_dir, why}}
    end
  end

  @doc """
  The directory of agent `name`'s due texts under the framework home: `Mailbox` writes a row too
  long for its transport there, and each start of the agent may read it (`--add-dir`).

      iex> CodingAgentFramework.Sessions.due_dir("/srv/caf/home", "app-main")
      "/srv/caf/home/due/app-main"
  """
  @spec due_dir(Path.t(), String.t()) :: Path.t()
  def due_dir(home, name), do: Path.join([home, "due", name])

  defp prompt(_state, nil), do: {:ok, nil}

  defp prompt(state, prompt) when is_binary(prompt) and prompt != "" do
    cond do
      not match?({:ok, _}, state.prompt_max) -> state.prompt_max
      byte_size(prompt) > elem(state.prompt_max, 1) -> {:refused, {:too_long, :prompt}}
      not String.valid?(prompt) -> {:refused, {:bad, :prompt}}
      not match?({:ok, _}, state.cat) -> {:refused, {:no_program, :cat}}
      true -> {:ok, prompt}
    end
  end

  defp prompt(_state, _prompt), do: {:refused, {:bad, :prompt}}

  # What a headless start's first init should show (F-893), read from the files its argv names
  # before anything runs, since a file may change later. Only names are kept, never a value. A
  # file that does not read leaves nothing to expect; the start itself does not depend on it.
  # `ClaudeCLI.headless/2` always writes `--settings` and its file, or refuses the launch.
  defp expects(%{stream: _, cli: %{argv: argv}}, mcp) do
    [_, settings | _] = Enum.drop_while(argv, &(&1 != "--settings"))

    with {:ok, names} <- server_names(mcp, []),
         {:ok, text} <- File.read(settings),
         {:ok, %{} = settings} <- JSON.decode(text) do
      servers = names |> Enum.uniq() |> Enum.sort()
      JSON.encode!(%{start_hook: start_hook?(settings), servers: servers})
    else
      _ -> nil
    end
  end

  defp expects(_way, _mcp), do: nil

  # A group with a matcher runs only for some sources (`compact`, `resume`), so it says nothing
  # of this start. The framework's own group has none (`Intake.start_hook/4`).
  defp start_hook?(%{"hooks" => %{"SessionStart" => groups}}) when is_list(groups) do
    Enum.any?(groups, fn
      %{"hooks" => [_ | _]} = group -> group["matcher"] in [nil, "", "*"]
      _ -> false
    end)
  end

  defp start_hook?(_settings), do: false

  # The start's row before it has an id.
  defp new_row(state, name, account, role, place, resume, way, deadline, launch) do
    %{
      host: state.host.name,
      name: name,
      socket: name,
      account: account.name,
      role: Atom.to_string(role),
      cwd: place.cwd,
      resume: resume,
      deadline: deadline,
      session_id: way[:session_id],
      options: Options.encode(way.options),
      launch_settings: JSON.encode!(way.live),
      model: launch[:model],
      effort: launch[:effort],
      effort_source: if(launch[:effort], do: "launch"),
      title: launch[:title],
      start_order: launch[:order],
      repo: place.tree && place.tree.project.repo,
      branch: place.branch
    }
  end

  # What a worktree's commands run with, handed to its task.
  defp runner(state) do
    {:ok, git} = state.git
    tools = with {:ok, tools} <- state.tools, do: tools

    %{
      tools: tools,
      host: state.host,
      env: state.ps.env,
      git: git,
      sh: state.holder.sh,
      reaper: state.reaper,
      cwds: state.cwds,
      mark_again: state.mark_again
    }
  end

  # Checked, Added and the setup (SetupStarts, SetupEnds), then the trust mark on `account` once
  # the setup passed (`Trust.tla`). Runs in the start's task. Answers what the start did with
  # the tree (nil before it had one) and the setup's outcome. A mark not written leaves the
  # trust dialog to a press; the row's `worktree` says which.
  # First what an earlier start of the name left half made is taken back (F-901).
  defp prepare(run, %{project: project, branch: branch} = tree, path, kind, account) do
    made = %{path: path, branch: branch, aside: Tree.aside(tree.root)}

    with :ok <- Tree.recover(run, project, made),
         {:ok, list} <- git(run, project, :list),
         listed = Worktree.listed(list, path),
         {:ok, status} <- status(run, project, listed, branch, path),
         how when how in [:add, :reuse] <- Worktree.decide(listed, status, branch, kind),
         :ok <- Worktree.branch_free(list, path, branch),
         {:ok, _} <- if(how == :add, do: add(run, project, made), else: {:ok, :there}) do
      how = if how == :add, do: "added", else: "reused"

      case setup(run, project, path) do
        :ok when account != nil -> {how <> "; " <> trusted(run, account, tree.root, path), :ok}
        set_up -> {how, set_up}
      end
    else
      failed -> {nil, failed}
    end
  end

  defp trusted(run, account, root, path) do
    mark = fn -> Accounts.trust(account, root, path) end
    answer = mark_again(mark.(), run.mark_again, mark)
    told_mark(answer, path)

    case answer do
      {:ok, :trusted} -> "trusted"
      {:ok, :already} -> "trusted already"
      {:refused, reason} -> "not trusted: " <> Store.text(reason)
      {:unknown, reason} -> "trust unknown: " <> Store.text(reason)
    end
  end

  # `git status` only of a tree listed on the branch: nothing else is reused or removed.
  defp status(run, project, {:branch, branch}, branch, path),
    do: git(run, project, {:status, path})

  defp status(_run, _project, _listed, _branch, _path), do: {:ok, nil}

  # The path is free, or the start is refused with nothing made: an empty directory there is
  # someone's too. `Tree.add/4` makes the tree whole or takes it back (F-901, `StartTree.tla`).
  defp add(run, project, %{path: path, branch: branch} = tree) do
    with {:ok, :absent} <- absent(run, path),
         {:ok, exists?} <- branch?(run, project, branch),
         :ok <- fetch(run, project, exists?),
         :ok <- Tree.add(run, project, tree, exists?) do
      {:ok, :added}
    else
      {:ok, :unlisted} -> {:refused, {:worktree, {:taken, path}}}
      failed -> failed
    end
  end

  # A new branch starts from the remote trunk as fetched now, never from the local trunk branch,
  # which nothing moves (F-510, `Start.tla`'s BaseFresh). A failed fetch refuses the start with
  # git's reason; an existing branch is checked out as it is, and `remote: nil` is the app's
  # explicit choice of the local trunk. The fetch runs with the project's environment, which holds
  # the credential helper's config (F-551, `Worktree.env_args/2`).
  defp fetch(_run, _project, true), do: :ok
  defp fetch(_run, %{remote: nil}, false), do: :ok

  defp fetch(run, project, false) do
    with {:ok, _} <- git(run, project, :fetch, @fetch), do: :ok
  end

  defp branch?(run, project, branch) do
    case shell(run, ["-i", run.git | Worktree.git(project, {:branch?, branch})], @git) do
      {:ok, %{status: 0}} -> {:ok, true}
      {:ok, %{status: 1}} -> {:ok, false}
      {:ok, %{status: status, output: out}} -> {:refused, {:git, :branch?, status, tail(out)}}
      other -> other
    end
  end

  # Each command in the tree, under one deadline for the whole setup; a timeout ends its group.
  defp setup(run, project, path) do
    deadline = System.monotonic_time(:millisecond) + project.setup_timeout

    Enum.reduce_while(project.setup, :ok, fn [program | _] = command, :ok ->
      left = deadline - System.monotonic_time(:millisecond)
      args = Worktree.env_args(project) ++ [run.sh, "-c", @cd, path | command]

      case left > 0 && shell(run, args, left) do
        {:ok, %{status: 0}} -> {:cont, :ok}
        {:ok, %{status: s, output: out}} -> {:halt, {:refused, {:setup, program, s, tail(out)}}}
        false -> {:halt, {:refused, {:setup, :timeout}}}
        {:unknown, {:timeout, _}} -> {:halt, {:refused, {:setup, :timeout}}}
        {_, reason} -> {:halt, {:refused, {:setup, reason}}}
      end
    end)
  end

  # The start's kind for `Worktree.decide/4`: a resume; `:kept`, when the name's own last row
  # is `ended` at this path and branch, so the tree there is the one kept for it (F-640); or
  # a new start.
  defp start_kind(_state, _name, _place, resume) when resume != nil, do: :resume
  defp start_kind(_state, _name, %{tree: nil}, nil), do: :new

  defp start_kind(state, name, %{cwd: path, tree: tree}, nil) do
    case Table.get(state.db, state.host.name, name) do
      %{cwd: ^path, branch: branch, status: "ended"} when branch == tree.branch ->
        :kept

      _ ->
        :new
    end
  end

  # What a row's `worktree` says once its agent ended with its tree (F-640): kept, until its
  # main releases it. An end written again says it once. A row with no `repo` has a tree that
  # is not this `Sessions`' to keep.
  defp kept(%{repo: repo, worktree: worktree}) when is_binary(repo) do
    cond do
      worktree in [nil, ""] -> "kept"
      worktree == "kept" or String.ends_with?(worktree, "; kept") -> worktree
      true -> worktree <> "; kept"
    end
  end

  defp kept(%{worktree: worktree}), do: worktree

  # SweepBegins (F-311): one sweep at a time. A name's turn is taken here, in this process, so
  # no row is written at its path between the check and the take.
  defp next_sweep(%{sweeps: %{at: nil, queue: [:aside | rest]}} = state) do
    {run, {:ok, root}} = {runner(state), state.worktrees}
    aside = Tree.aside(root)
    task = Task.async(fn -> {:swept, Tree.clear(run, aside)} end)
    put_in(state.sweeps, %{queue: rest, at: %{ref: task.ref, name: nil, path: aside}})
  end

  defp next_sweep(%{sweeps: %{at: nil, queue: [entry | rest]}} = state) do
    state = put_in(state.sweeps.queue, rest)

    case sweepable(state, entry) do
      %{} = row ->
        # The sweep's claims name this process as their healer, so its restart closes the ones
        # it cut (`Acts.interrupt/2` at its init, F-324).
        {run, acts, uses, copies} = {runner(state), state.acts, state.uses, state.copies}
        acts = {acts, actor(state)}
        task = Task.async(fn -> {:swept, sweep_tree(run, acts, {uses, copies}, row)} end)
        put_in(state.sweeps.at, %{ref: task.ref, name: row.name, path: row.cwd})

      nil ->
        next_sweep(state)
    end
  end

  defp next_sweep(state), do: state

  # F-901: the trees taken back are deleted in a turn of the sweeps', asked once and after the
  # sweeps that wait. It starts a task, so a caller's write to the store comes before it.
  defp clear_aside(%{sweeps: %{queue: queue}} = state) do
    asked = if match?({:ok, _}, state.tools) and :aside not in queue, do: [:aside], else: []
    next_sweep(put_in(state.sweeps.queue, queue ++ asked))
  end

  # The row, when its agent ended for good, its cwd is the tree the framework made for it, every
  # row at that path ended too (none stopped and resumable) and was released by its main
  # (F-640, `Start.tla`'s KeptAt), and no call of it is under way. A tree the tidy pass queued
  # (F-689, `Worktree.tla`'s Take) needs no release: every row at its path ended, or none is
  # there, and no call of its name is under way. Its sweep reads it all again.
  defp sweepable(state, {:tidy, item}) do
    if not Map.has_key?(state.pending, item.name) and
         Enum.all?(Table.at(state.db, state.host.name, item.path), &Agents.ended?/1) do
      %{
        cwd: item.path,
        name: item.name,
        project: item.project.name,
        repo: item.project.repo,
        branch: item.branch,
        tidy: %{project: item.project, heavy: state.heavy}
      }
    end
  end

  defp sweepable(state, name) do
    {:ok, root} = state.worktrees
    row = Table.get(state.db, state.host.name, name)

    if Agents.ended?(row) and Worktree.made?(root, row.project, row.name, row.cwd) and
         is_binary(row.branch) and is_binary(row.repo) and
         not Map.has_key?(state.pending, name) and
         Enum.all?(Table.at(state.db, state.host.name, row.cwd), &released?/1),
       do: row
  end

  defp released?(row), do: Agents.ended?(row) and is_integer(row.released_at)

  # SweepRemoves, in the sweep's task: a path git does not list is left with no act; any other
  # is an act first, then the checks and the removal, then the act's outcome. A tree gone,
  # removed now or absent already (not listed and no file at the path), goes on to its copies
  # (F-323, CopyRemoved), so a copy an earlier sweep left is tried again.
  defp sweep_tree(run, acts, {uses, copies}, %{cwd: path} = row) do
    project = %{repo: row.repo}

    answer =
      with {:ok, list} <- git(run, project, :list) do
        case Worktree.listed(list, path) do
          :absent -> with {:ok, :absent} = gone <- absent(run, path), do: gone(acts, row, gone)
          listed -> remove_tree(run, acts, uses, row, list, listed)
        end
      end

    if copies && answer in [{:ok, :removed}, {:ok, :absent}],
      do: remove_copies(acts, copies, row)

    answer
  end

  defp remove_tree(run, {acts, healer}, uses, %{cwd: path, branch: branch} = row, list, listed) do
    project = %{repo: row.repo}
    head = Worktree.head(list, path)
    why = if row[:tidy], do: "nothing to lose", else: "agent ended"
    # What `git worktree remove` deletes with the tree (F-640's new-4), by its top folder.
    ignored = with {:ok, out} <- git(run, project, {:ignored, path}), do: Worktree.ignored(out)
    ignored = if is_list(ignored), do: Enum.take(ignored, 50), else: [inspect(ignored)]
    detail = %{path: path, branch: branch, head: head, why: why, ignored: ignored}

    with {:ok, state} <- tree_state(acts, row, "#{path}@#{head}"),
         {:ok, id} <-
           Acts.claim(acts, @framework, row.name, state, :remove_worktree,
             detail: detail,
             healer: healer
           ) do
      case swept(run, project, uses, row, {listed, head}) do
        {:refused, why} = refused ->
          Acts.settle(acts, id, :failed, reason: why, answer: refused, free: true)
          refused

        answer ->
          Acts.answered(acts, id, answer)
          answer
      end
    end
  end

  # The state a removal claims (F-324, Start.tla's SweepClaims): `<path>@<head>`, or, once an
  # act of it ended, `<path>@<head>~<id>` after the newest one. Acts never reopens an ended row
  # and keeps its state claimed: one a restart cut (`interrupted`), one git did not answer
  # (`unknown`, the tree perhaps still there), and one that removed a tree since made again at
  # that head. So the next attempt is keyed after it, and two sweeps after the same act meet in
  # its claim. An open one is claimed by its own state, and refused `{:claimed, by}`.
  defp tree_state(acts, row, base) do
    case newest_tree_act(acts, row, &(&1 == base or String.starts_with?(&1, base <> "~"))) do
      {:ok, nil} -> {:ok, base}
      {:ok, %{status: status, state: state}} when status in ["claimed", "acted"] -> {:ok, state}
      {:ok, %{id: id}} -> {:ok, "#{base}~#{id}"}
      other -> other
    end
  end

  # A tree gone at the read after a cut removal: git did remove it, so the cut act is recorded
  # `verified`, once (keyed as the next attempt after it), and the sweep goes on to the copies.
  defp gone({acts, _}, %{cwd: path} = row, gone) do
    with {:ok, %{id: id, state: state} = act} <-
           newest_tree_act(acts, row, &String.starts_with?(&1, path <> "@")),
         true <- cut?(act) do
      base = String.replace(state, ~r/~\d+\z/, "")
      detail = %{path: path, cut: id, why: "absent after a cut removal"}

      Acts.record(acts, @framework, row.name, :remove_worktree, :verified, [detail: detail],
        state: "#{base}~#{id}"
      )
    end

    gone
  end

  defp cut?(%{status: "interrupted"}), do: true
  defp cut?(%{status: "settled", outcome: "unknown"}), do: true
  defp cut?(_), do: false

  # The newest removal act of the row's tree whose state still holds (a freed one moved its
  # state into its detail) and matches `match?`.
  defp newest_tree_act(acts, row, match?) do
    with {:ok, rows} <-
           Acts.rows(acts, actor: @framework, target: row.name, act: "remove_worktree") do
      {:ok, rows |> Enum.filter(&(is_binary(&1.state) and match?.(&1.state))) |> List.last()}
    end
  end

  # A path git does not list is gone only when nothing is there: a folder someone made at it
  # is no tree of the framework's, and its copies are left (Start.tla's `other`).
  defp absent(run, path) do
    case shell(run, ["-i", run.sh, "-c", ~S([ ! -e "$1" ] && [ ! -L "$1" ]), "sh", path], @git) do
      {:ok, %{status: 0}} -> {:ok, :absent}
      {:ok, %{status: 1}} -> {:ok, :unlisted}
      other -> other
    end
  end

  # Each copy the app's `copies:` lists is its own act, claimed before its removal and settled
  # by its answer. A sweep's attempt is its state, so each later sweep tries a copy left
  # (`unknown` keeps its state claimed). A list that fails leaves them for the next sweep.
  defp remove_copies(acts, copies, row) do
    at = System.os_time(:millisecond)

    case call_fun(fn -> copies.(%{project: row.project, name: row.name, path: row.cwd}) end) do
      {:ok, found} when is_list(found) -> Enum.each(found, &remove_copy(acts, row, &1, at))
      _ -> :ok
    end
  end

  # A copy's own name keys its act, as one sweep may remove several copies on one host.
  defp remove_copy({acts, healer}, row, %{host: host, path: path, remove: remove} = copy, at) do
    state = "#{host}:#{row.project}/#{Map.get(copy, :name, row.name)}@#{at}"
    detail = %{host: host, path: path, worktree: row.cwd}
    opts = [detail: detail, healer: healer]

    with {:ok, id} <- Acts.claim(acts, @framework, row.name, state, :remove_copy, opts),
         do: Acts.answered(acts, id, call_fun(remove))
  end

  defp call_fun(fun) do
    fun.()
  rescue
    e -> {:unknown, {:raised, Exception.message(e)}}
  end

  defp swept(run, project, uses, %{cwd: path, branch: branch} = row, {listed, head}) do
    with {:ok, status} <- status(run, project, listed, branch, path),
         {:ok, used} <- in_use(uses, row),
         {:ok, used} <- cwd_used(run, row, used),
         :remove <- Worktree.sweep(listed, status, branch, used),
         :ok <- still_saved(run, row, head),
         {:ok, _} <- git(run, project, {:remove, path}),
         {:ok, list} <- git(run, project, :list) do
      if Worktree.listed(list, path) == :absent,
        do: {:ok, :removed},
        else: {:unknown, :still_listed}
    else
      {:keep, why} -> {:refused, why}
      other -> other
    end
  end

  # F-689, `Worktree.tla`'s Recheck: a tree the tidy pass queued is read again after its path
  # was taken, so nothing made since the pass is removed: no heavy run, no process in it, and
  # its head still landed or pushed. A tree its main released is the main's choice, read as
  # before.
  defp cwd_used(run, %{tidy: _, cwd: path}, used) do
    with {:ok, out} <- cwds(run), do: {:ok, used ++ Worktree.cwd_users(out, path)}
  end

  defp cwd_used(_run, _row, used), do: {:ok, used}

  defp still_saved(run, %{tidy: %{project: project, heavy: heavy}, branch: branch}, head) do
    with :ok <- heavy_free(heavy) do
      case saved(run, project, head, branch) do
        {:ok, how} when how in [:landed, :pushed] -> :ok
        {:ok, :unpushed} -> {:refused, :unpushed}
        other -> other
      end
    end
  end

  defp still_saved(_run, _row, _head), do: :ok

  # Whether a head can be lost: `:landed` when merging it into trunk changes nothing
  # (`Worktree.landed?/2`), else `:pushed` when the remote branch of its name contains it, else
  # `:unpushed`. A merge with conflicts exits 1 and is not landed.
  defp saved(_run, _project, nil, _branch), do: {:unknown, :no_head}

  defp saved(run, project, head, branch) do
    landed =
      case git(run, project, {:merged, head}) do
        {:ok, merged} ->
          with {:ok, tree} <- git(run, project, :trunk_tree),
               do: {:ok, Worktree.landed?(merged, tree)}

        {:refused, {:git, :merged, 1, _}} ->
          {:ok, false}

        other ->
          other
      end

    case landed do
      {:ok, true} -> {:ok, :landed}
      {:ok, false} when project.remote == nil -> {:ok, :unpushed}
      {:ok, false} -> pushed(run, project, head, branch)
      other -> other
    end
  end

  defp pushed(run, project, head, branch) do
    with {:ok, out} <- git(run, project, {:pushed, head, branch}),
         do: {:ok, if(String.trim(out) == "", do: :unpushed, else: :pushed)}
  end

  defp heavy_free(heavy) when is_function(heavy, 0) do
    case call_fun(heavy) do
      :ok -> :ok
      {:refused, why} -> {:refused, {:heavy, why}}
      other -> {:unknown, {:heavy, other}}
    end
  end

  defp heavy_free(_), do: {:refused, :no_heavy}

  # How the tidy pass reads the processes' working directories, by the host's system: `/proc`
  # on Linux, `lsof` on macOS. Any other host's are not read, so its pass removes nothing.
  defp cwd_read(programs) do
    case {Programs.os(programs), Programs.fetch(programs, :lsof)} do
      {:linux, _} -> :proc
      {:darwin, {:ok, lsof}} -> {:lsof, lsof}
      {:darwin, {:refused, _}} -> {:none, :no_lsof}
      {os, _} -> {:none, {:os, os}}
    end
  end

  # Every process's working directory, `<pid>\t<cwd>` a line, read from `/proc/<pid>/cwd` by
  # this VM, which runs where the worktrees are (F-640's new-6): a read per process, with no
  # program started, since a shell per process took over 10 s on a loaded host. Only this
  # user's processes can be read. A host with no `/proc` answers unknown: nothing is removed.
  # On macOS, which has no `/proc`, one `lsof` lists them all (F-703); `-w` drops its warnings
  # about other users' processes, which it cannot read either. Any exit but 0 is unknown, since
  # a partial list could miss a process in a tree.
  defp cwds(%{cwds: {:lsof, lsof}} = run) do
    args = ["-w", "-a", "-d", "cwd", "-Fn"]

    case Shell.run(run.host, lsof, args, timeout: @lsof, reaper: run.reaper) do
      {:ok, %{status: 0, output: out}} -> {:ok, Worktree.lsof_cwds(out)}
      {:ok, %{status: status, output: out}} -> {:unknown, {:cwds, {:lsof, status, tail(out)}}}
      {_, why} -> {:unknown, {:cwds, why}}
    end
  end

  defp cwds(%{cwds: {:none, why}}), do: {:unknown, {:cwds, why}}

  defp cwds(%{cwds: :proc}) do
    case File.ls("/proc") do
      {:ok, names} ->
        {:ok,
         for(
           pid <- names,
           pid =~ ~r/\A[0-9]+\z/,
           {:ok, cwd} <- [File.read_link("/proc/#{pid}/cwd")],
           into: "",
           do: "#{pid}\t#{cwd}\n"
         )}

      {:error, why} ->
        {:unknown, {:cwds, why}}
    end
  end

  # F-689: a tidy pass, in a task; this process keeps its caller and where it stopped. The trees
  # are read here, in path order, after the last pass's last one, `cap` of them: whose rows at
  # the path are live, or whose name has a call under way, are kept without a read.
  defp start_tidy(state, scope, dry, cap, from) do
    with true <- state.heavy != nil or {:refused, :no_heavy},
         true <- state.projects != nil or {:refused, :no_projects},
         true <- state.uses != nil or {:refused, :no_uses},
         true <- state.acts != nil or {:refused, :no_acts},
         true <- state.tidy.running == nil or {:refused, {:tidy, :running}},
         {:ok, root} <- state.worktrees,
         {:ok, _git} <- state.git do
      paths = tidy_paths(state, scope, root)

      {later, earlier} =
        Enum.split_with(paths, &(state.tidy.after == nil or &1 > state.tidy.after))

      items = Enum.map(Enum.take(later ++ earlier, cap), &tidy_item(state, root, &1))
      last = List.last(items)
      ctx = Map.take(state, [:heavy, :projects, :uses, :acts])
      run = runner(state)
      {tag, monitor} = tidy_spawn(fn -> tidy_pass(run, ctx, items, dry) end)
      # F-809: a full pass covers the ends counted now; a dry one or one over named trees, none.
      covers = if dry or match?({:names, _}, scope), do: nil, else: state.tidy.ends

      running = %{
        tag: tag,
        monitor: monitor,
        from: from,
        covers: covers,
        before: state.tidy.after
      }

      state = put_in(state.tidy.running, running)
      # A pass over named trees (F-696) is no step of the round over every tree.
      if match?({:names, _}, scope),
        do: {:ok, state},
        else: {:ok, put_in(state.tidy.after, last && last.path)}
    end
  end

  # F-809: the pass runs in a worker that nothing links to Sessions, so its crash comes here as
  # its watcher's DOWN (`TidyOwed.tla`'s Fails) and not as Sessions' own exit. The watcher ends
  # the worker when Sessions ends, so an app's stop leaves no pass behind. The answer comes
  # through the watcher, so it always comes before the watcher's DOWN.
  defp tidy_spawn(work) do
    sessions = self()
    tag = make_ref()

    {_pid, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        me = self()
        worker = spawn_link(fn -> send(me, {tag, work.()}) end)
        watch = Process.monitor(sessions)

        receive do
          {^tag, answer} -> send(sessions, {tag, answer})
          {:EXIT, ^worker, why} -> exit(why)
          {:DOWN, ^watch, :process, _, _} -> Process.exit(worker, :kill)
        end
      end)

    {tag, monitor}
  end

  # F-809, `TidyOwed.tla`'s Ends: an agent's end is counted. It starts the owed pass now unless
  # a pass runs (its answer starts the next) or one waits on the timer.
  defp tidy_end(state) do
    state = update_in(state.tidy.ends, &(&1 + 1))
    if state.tidy.running == nil and state.tidy.timer == nil, do: tidy_owed(state), else: state
  end

  # Starts the owed pass. A busy store puts it off. A refusal of another kind (a part the app
  # gave none of, no worktrees root) serves the ends owed, as a failed pass does, and is logged:
  # trying again would meet the same refusal.
  defp tidy_owed(state) do
    case start_tidy(state, :ended, false, state.tidy.cap, nil) do
      {:ok, state} ->
        state

      other ->
        Logger.warning("caf sessions: the owed tidy pass did not start: #{inspect(other)}")
        tidy_waited(put_in(state.tidy.done, state.tidy.ends))
    end
  rescue
    Store.Busy -> tidy_put_off(state, {:unknown, :store_busy})
  end

  # A pass answered, or its worker died (`TidyOwed.tla`'s Answers, Fails, Refused and Busy).
  # A put-off serves nothing and keeps the cursor where it was; any other answer serves the ends
  # the pass covers. Ends still owed then start a pass at once, unless the answer put it off.
  defp tidied(state, answer) do
    %{from: from, covers: covers, before: before} = state.tidy.running
    if from, do: GenServer.reply(from, answer)
    state = put_in(state.tidy.running, nil)

    if tidy_put_off?(answer) do
      state = put_in(state.tidy.after, before)
      if tidy_owes?(state), do: tidy_put_off(state, answer), else: state
    else
      if not match?({:ok, _}, answer),
        do: Logger.warning("caf sessions: a tidy pass failed: #{inspect(answer)}")

      state = if covers, do: update_in(state.tidy.done, &max(&1, covers)), else: state
      state = put_in(state.tidy.timer, nil)
      state = if covers, do: tidy_waited(state), else: state
      if tidy_owes?(state), do: tidy_owed(state), else: state
    end
  end

  defp tidy_owes?(state), do: state.tidy.ends > state.tidy.done

  # A held heavy lease, or a busy store in the pass or in the lease's read.
  defp tidy_put_off?({:refused, {:heavy, _}}), do: true
  defp tidy_put_off?({:unknown, {:heavy, _}}), do: true
  defp tidy_put_off?({:unknown, :store_busy}), do: true
  defp tidy_put_off?(_), do: false

  # Arms the one timer, unless it is armed; a timer dropped is one `tidy.timer` no longer names,
  # so its message is ignored. The put-off is logged once, when it begins.
  defp tidy_put_off(%{tidy: %{timer: nil}} = state, why) do
    if state.tidy.since == nil,
      do: Logger.info("caf sessions: the tidy pass is put off: #{inspect(why)}")

    ref = make_ref()
    Process.send_after(self(), {:tidy_owed, ref}, state.tidy.retry)
    since = state.tidy.since || System.monotonic_time(:millisecond)
    put_in(state.tidy, %{state.tidy | timer: ref, since: since})
  end

  defp tidy_put_off(state, _why), do: state

  # The owed pass has run after a put-off: logged once, with how long it waited.
  defp tidy_waited(%{tidy: %{since: nil}} = state), do: state

  defp tidy_waited(state) do
    waited = System.monotonic_time(:millisecond) - state.tidy.since
    Logger.info("caf sessions: the tidy pass put off ran after #{waited} ms")
    put_in(state.tidy.since, nil)
  end

  # `:ended`: the trees of rows that ended for good. `:all`: every `<root>/<project>/<name>`.
  defp tidy_paths(state, :ended, root) do
    paths =
      for row <- Table.ended_places(state.db, state.host.name),
          Worktree.made?(root, row.project, row.name, row.cwd),
          uniq: true,
          do: row.cwd

    Enum.sort(paths)
  end

  defp tidy_paths(state, {:names, names}, root) do
    paths =
      for name <- names,
          %{} = row <- [Table.get(state.db, state.host.name, name)],
          Worktree.made?(root, row.project, row.name, row.cwd),
          uniq: true,
          do: row.cwd

    Enum.sort(paths)
  end

  defp tidy_paths(_state, :all, root) do
    paths =
      for project <- ls(root),
          Worktree.name?(project),
          name <- ls(Path.join(root, project)),
          Worktree.name?(name),
          path = Path.join([root, project, name]),
          File.dir?(path),
          do: path

    Enum.sort(paths)
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.sort(names)
      _ -> []
    end
  end

  defp tidy_item(state, root, path) do
    [name, project | _] = path |> Path.relative_to(root) |> Path.split() |> Enum.reverse()
    rows = Table.at(state.db, state.host.name, path)
    newest = Enum.max_by(rows, & &1.id, fn -> nil end)
    busy = [state.sweeps.at[:path] | for({:tidy, %{path: p}} <- state.sweeps.queue, do: p)]

    keep =
      cond do
        live = Enum.find(rows, &(not Agents.ended?(&1))) -> {:live, live.status}
        Map.has_key?(state.pending, name) -> :starting
        path in busy -> :sweeping
        true -> nil
      end

    interrupted = match?(%{status: "refused", reason: "interrupted"}, newest)
    %{path: path, name: name, project: project, keep: keep, interrupted: interrupted}
  end

  defp tidy_pass(run, ctx, items, dry) do
    answer =
      with :ok <- heavy_free(ctx.heavy),
           {:ok, cwds} <- cwds(run) do
        {:ok, Enum.map(items, &{&1, tidy_read(run, ctx, cwds, &1)})}
      end

    case answer do
      {:ok, read} ->
        report = for {i, v} <- read, do: %{path: i.path, name: i.name, verdict: shown(v, dry)}

        queue =
          for {i, {:remove, how, project, branch}} <- read, not dry do
            {:tidy, %{path: i.path, name: i.name, project: project, branch: branch, how: how}}
          end

        if not dry, do: record_pass(ctx.acts, report)
        {:tidied, {:ok, report}, queue}

      other ->
        {:tidied, other, []}
    end
  rescue
    # F-809: a busy store puts the pass off; any other raise is a failure.
    Store.Busy -> {:tidied, {:unknown, :store_busy}, []}
    e -> {:tidied, {:unknown, {:raised, Exception.message(e)}}, []}
  end

  defp shown({:remove, how, _, _}, true), do: {:remove, how}
  defp shown({:remove, how, _, _}, false), do: {:queued, how}
  defp shown(keep, _dry), do: keep

  defp record_pass(acts, report) do
    {queued, kept} = Enum.split_with(report, &match?(%{verdict: {:queued, _}}, &1))
    kept = for %{path: p, verdict: {:keep, why}} <- kept, do: [p, inspect(why)]
    detail = %{queued: Enum.map(queued, & &1.path), kept: kept}
    Acts.record(acts, @framework, "worktrees", :tidy_worktrees, :verified, detail: detail)
  end

  # `Worktree.tla`'s Check: the reads of one tree, with no lock. Each read is made only when
  # the ones before it leave the tree removable.
  defp tidy_read(_run, _ctx, _cwds, %{keep: keep}) when keep != nil, do: {:keep, keep}

  defp tidy_read(run, ctx, cwds, item) do
    with {:ok, project} <- tidy_project(ctx.projects, item.project),
         {:ok, list} <- git(run, project, :list),
         true <- not String.starts_with?(list, "worktree #{item.path}\0") or {:keep, :checkout},
         listed = Worktree.listed(list, item.path),
         {:ok, status} <- tidy_status(run, project, listed, item.path),
         {:ok, used} <- tidy_used(ctx.uses, item, cwds, status),
         {:ok, saved} <- tidy_saved(run, project, list, item.path, listed, status, used) do
      case Worktree.tidy(listed, status, used, saved, item.interrupted) do
        {:remove, how} -> {:remove, how, project, elem(listed, 1)}
        keep -> keep
      end
    else
      {:keep, _} = keep -> keep
      {:refused, why} -> {:keep, why}
      {:unknown, why} -> {:keep, {:unknown, why}}
    end
  end

  defp tidy_project(projects, name) do
    case call_fun(fn -> projects.(name) end) do
      {:ok, %{repo: "/" <> _, trunk: trunk} = p} when is_binary(trunk) ->
        {:ok, %{name: name, repo: p.repo, trunk: trunk, remote: p[:remote]}}

      _ ->
        {:keep, {:unknown, {:project, name}}}
    end
  end

  defp tidy_status(run, project, {:branch, _}, path), do: git(run, project, {:status, path})
  defp tidy_status(_run, _project, _listed, _path), do: {:ok, nil}

  defp tidy_used(uses, item, cwds, "") do
    with {:ok, used} <- in_use(uses, %{project: item.project, name: item.name, cwd: item.path}),
         do: {:ok, used ++ Worktree.cwd_users(cwds, item.path)}
  end

  defp tidy_used(_uses, _item, _cwds, _status), do: {:ok, []}

  defp tidy_saved(run, project, list, path, {:branch, branch}, "", []),
    do: saved(run, project, Worktree.head(list, path), branch)

  defp tidy_saved(_run, _project, _list, _path, _listed, _status, _used), do: {:ok, nil}

  # The app's read of the jobs, services and copies that use the tree. A read that fails, or
  # raises, keeps the tree.
  defp in_use(uses, row) do
    case uses.(%{project: row.project, name: row.name, path: row.cwd}) do
      {:ok, used} when is_list(used) -> {:ok, used}
      {:refused, why} -> {:refused, {:uses, why}}
      other -> {:refused, {:uses, other}}
    end
  rescue
    e -> {:refused, {:uses, Exception.message(e)}}
  end

  defp git(run, project, command, timeout \\ @git) do
    args = Worktree.env_args(project, command) ++ [run.git | Worktree.git(project, command)]

    case shell(run, args, timeout) do
      {:ok, %{status: 0, output: out}} ->
        {:ok, out}

      {:ok, %{status: status, output: out}} ->
        name = if is_tuple(command), do: elem(command, 0), else: command
        {:refused, {:git, name, status, tail(out)}}

      other ->
        other
    end
  end

  # Through the host's env, so git and the setup start from an empty environment.
  defp shell(run, args, timeout),
    do: Shell.run(run.host, run.env, args, timeout: timeout, reaper: run.reaper)

  defp tail(out), do: String.slice(out, -min(String.length(out), 200), 200)

  # The worktrees' root, made, as a physical path; a failure refuses worktree starts only.
  defp root(_host, _sh, _programs, nil), do: {:refused, :no_home}

  defp root(host, sh, programs, home) do
    args = ["-c", @root, "sh", Path.join(home, "worktrees")]

    with {:ok, mkdir} <- Programs.fetch(programs, :mkdir),
         {:ok, %{status: 0, output: "/" <> _ = out}} <-
           Shell.run(host, sh, args ++ [mkdir], timeout: @git) do
      {:ok, String.trim_trailing(out, "\n")}
    else
      {:ok, %{status: status, output: out}} -> {:refused, {:worktrees, status, tail(out)}}
      other -> other
    end
  end

  # The command of a row's viewer, the one `viewer_argv/3` answers: a delegate's follows its
  # event log (`-F`, since the wrapper has not opened it yet when the viewer starts), any other
  # session's is `dtach -a` of its socket.
  defp viewer_command(state, %{role: "delegate", session_id: id}) when is_binary(id) do
    if state.home,
      do: {:ok, [state.ps.tail, "-F", Path.join(Stream.dir(state.home, id), "events.jsonl")]},
      else: {:refused, :no_stream}
  end

  defp viewer_command(_state, %{role: "delegate"}), do: {:refused, {:missing, :session_id}}
  defp viewer_command(state, %{socket: socket}), do: Holder.viewer_argv(state.holder, socket)

  # A start and a resume settle the name's scope before the hold (F-695, `model/tla/Scope.tla`):
  # a unit an ended agent's children kept loaded is stopped, and what was in it is noted on the
  # call's act. A refusal or an unknown of the settle holds nothing.
  defp settled_hold(state, pending, name, cwd) do
    case Holder.Process.settle_scope(state.procs, name) do
      {:ok, {:stopped, stopped}} ->
        if pending[:act], do: Acts.note(state.acts, pending.act, :scope_stopped, stopped)
        hold(state, pending.way, name, cwd)

      {:ok, _} ->
        hold(state, pending.way, name, cwd)

      other ->
        other
    end
  end

  # A delegate's directory and FIFO come before its hold: a follow that fails holds nothing. The
  # program starts at its kind's niceness, so all it runs inherits it (F-312).
  defp hold(state, way, name, cwd) do
    with {:ok, argv} <- prepare(state, way, name) do
      argv = [state.holder.sh, "-c", @cd, cwd | argv]
      nice = Map.get(state.nice, way.kind)
      opts = [env: way.cli.env, nice: nice, stop_within: @scope_stop]

      case Holder.Process.hold(state.procs, name, argv, opts) do
        {:refused, _} = refused ->
          refused

        {:ok, _} ->
          told(way)
          :held

        _unknown ->
          :held
      end
    end
  end

  # HeldTold: a delegate's exit is seen from now on, even before a read finds it live. Only a
  # hold that answered held tells: after an unknown one, a process may start later, and Stream
  # waits to see it live. A tell that fails leaves that to the read as well.
  defp told(%{stream: stream, session_id: id}), do: Stream.held(stream, id, timeout: @stream)
  defp told(_way), do: :ok

  defp prepare(state, %{stream: stream} = way, name) do
    case Stream.follow(stream, way.session_id, name, way.transcript, timeout: @stream) do
      {:ok, %{dir: dir, fifo: fifo}} ->
        programs = %{sh: state.holder.sh, ps: state.procs.ps, sleep: state.procs.sleep}
        {:ok, ClaudeCLI.wrapper(programs, dir, fifo, way.cli.argv)}

      {_, reason} ->
        {:refused, {:follow, reason}}
    end
  end

  # The prompt's file, beside the dtach socket and owned by this user alone; the wrapper removes
  # it once read. A file a hold that failed left is written over by the next start of the name.
  defp prepare(state, %{prompt: prompt} = way, name) when is_binary(prompt) do
    file = Path.join(state.holder.dir, name <> ".prompt")
    {:ok, cat} = state.cat

    with :ok <- File.write(file, prompt),
         :ok <- File.chmod(file, 0o600) do
      {:ok, ClaudeCLI.prompted(state.holder.sh, cat, state.holder.rm, file, way.cli.argv)}
    else
      {:error, reason} -> {:refused, {:prompt_file, reason}}
    end
  end

  defp prepare(_state, way, _name), do: {:ok, way.cli.argv}

  # Stream's row of the delegate after a read of its own log (F-974). `followed/3`'s read is of
  # every log and answers ok when this one's failed, with the row as it was before.
  defp read_now(%{stream: nil}, _row), do: {:unknown, :no_stream}

  defp read_now(state, row),
    do: Stream.read_session(state.stream, row.session_id, timeout: @stream)

  # Stream's row of the delegate, read first when `read?`.
  defp followed(state, row, read?) do
    with true <- state.stream != nil or {:unknown, :no_stream},
         {:ok, _} <-
           if(read?, do: Stream.read(state.stream, timeout: @stream), else: {:ok, :cued}),
         {:ok, %{rows: rows, unreadable: bad}} <- Stream.rows(state.stream, timeout: @stream) do
      followed = Enum.find(rows, &(&1.session == row.session_id))

      cond do
        followed != nil -> {:ok, followed}
        row.session_id in bad -> {:unknown, {:row_unreadable, row.session_id}}
        true -> {:unknown, :not_followed}
      end
    end
  end

  # The held program's record and its socket, read together (`Holder.Process.read/3`).
  defp held(state, row) do
    socket = row.socket

    case Holder.Process.read(state.procs, [socket]) do
      {:ok, %{^socket => reading}} -> {:ok, reading}
      # A reading that leaves this socket out names no record: never a find by name.
      {:ok, _other} -> {:unknown, :no_reading}
      other -> other
    end
  end

  defp open_viewer(state, name, argv, size) do
    case viewer(state.tmux, name, argv, size) do
      {:ok, _pane} -> "open"
      failed -> failed
    end
  end

  defp size({c, r} = size) when is_integer(c) and is_integer(r) and c > 0 and r > 1,
    do: {:ok, size}

  defp size(_size), do: {:refused, {:bad, :size}}

  @doc """
  Opens a viewer of held session `name` on tmux server `tmux`: a tmux session of that name running
  `argv` (`viewer_argv/3`'s answer), tagged as it opens, one row short of `{columns, rows}`, then
  grown, since Claude Code redraws only when its size changes. tmux starts its server when it is
  down. `Recoveries` reopens a lost viewer with it. Answers `{:ok, pane}`, or `Tmux`'s
  refusal or unknown; a pane that opened and was not grown is `{:unknown, {:resize, pane, why}}`.
  """
  @spec viewer(Tmux.server(), String.t(), [String.t()], {pos_integer, pos_integer}) ::
          outcome(String.t())
  def viewer(tmux, name, argv, {columns, rows}) do
    with {:ok, pane} <- Tmux.new_session(tmux, name, argv, size: {columns, rows - 1}) do
      case Tmux.resize_pane(tmux, pane, name, {columns, rows}) do
        {:ok, :resized} -> {:ok, pane}
        failed -> {:unknown, {:resize, pane, failed}}
      end
    end
  end

  defp running_row(state, name) do
    case Table.get(state.db, state.host.name, name) do
      nil -> {:refused, :no_session}
      %{status: "running"} = row -> {:ok, row}
      row -> {:refused, {:not_running, row.status}}
    end
  end

  defp write(state, row, fields) do
    Table.update(state.db, row.id, fields)
    close_viewer(state, row, fields[:status])

    if fields[:status] == "orphan" or fields[:reason] in ["no_exit", "end_cut"],
      do: send(self(), :end_owed)

    announce(state, row)
  end

  # A headless session's viewer is `tail -F` of its log, which outlives the process it shows
  # (an interactive one's `dtach -a` ends with it), so its tmux session is ended with the row
  # (F-224, the end-to-end run's e2e-15). It is a person's window only: an answer other than
  # killed (already gone, or the server down) changes nothing, and a resume opens a new one.
  defp close_viewer(state, row, status) when status in ["stopped", "ended"] do
    if Agents.headless?(row), do: Tmux.kill_session(state.tmux, row.name)
    :ok
  end

  defp close_viewer(_state, _row, _status), do: :ok

  # The rows that owe an end to `Recoveries`, a cut end that is not idle included.
  defp owing_ends(state) do
    late = Table.with_status(state.db, state.host.name, "stopping")
    late = Enum.filter(late, &(&1.reason in ["no_exit", "end_cut"]))

    Enum.filter(
      Table.with_status(state.db, state.host.name, "orphan") ++ late,
      &(is_integer(&1.pid) and is_binary(&1.proc_start))
    )
  end

  # One cue for the ends owed now, sent again in `gap` ms. With none owed no timer runs.
  defp cue_ends(%{end_cue: cue} = state, gap) do
    rows = owing_ends(state)
    if cue.timer, do: Process.cancel_timer(cue.timer)

    if rows == [] do
      %{state | end_cue: %{cue | gap: nil, ref: nil, timer: nil, held: []}}
    else
      state.notify.(%{topic: "owed:#{state.host.name}", ids: Enum.map(rows, & &1.id)})
      ref = make_ref()
      timer = Process.send_after(self(), {:end_owed, ref}, gap)
      held = for %{reason: "end_cut"} = row <- rows, not idle?(state, row), do: row.name
      %{state | end_cue: %{cue | gap: gap, ref: ref, timer: timer, held: held}}
    end
  end

  defp announce(state, row), do: state.notify.(%{topic: topic(state), ids: [row.id]})

  defp topic(state), do: "sessions:#{state.host.name}"
end
