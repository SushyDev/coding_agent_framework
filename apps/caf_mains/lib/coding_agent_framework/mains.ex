defmodule CodingAgentFramework.Mains do
  @moduledoc """
  Each project's main sessions and its checkout (`docs/design.md`, "Main sessions";
  `model/tla/Checkout.tla`). One process per host, with no name, started by the embedding app;
  the one writer of `Mains.Table` (the checkouts' readings) and `Mains.Starts` (its starts).

      {:ok, mains} = Mains.start_link(host: "ws", home: "/srv/caf", db: db, sessions_db: db,
        programs: programs, reaper: reaper, sessions: sessions, mailbox: mailbox,
        usage: usage, accounts: accounts, launch: [claude: claude, env: env],
        projects: %{"app" => %{origin: "git@host:app.git", trunk: "main", setup: [],
          setup_timeout: 60_000, env: %{"HOME" => "/home/me"}}},
        mains: %{"app-main" => "app"})
      Mains.start_main(mains, "app", "app-epic", "Plan the epic.", from: "app-main")
      #=> {:ok, %{name: "app-epic", account: "work", session_id: "…"}}

  **The projects** are data: each names its `origin` (the repository its stacks land on, which
  the checkout is cloned from) and what `Sessions` reads of a project (`Sessions.Worktree`)
  but its `repo`, which is the checkout: `project/3` answers a project as `Sessions` and
  `Delegates` take it.

  **The checkout** (`Mains.Checkout`) of each project is made once, at its start when it has
  none: cloned on trunk under a temporary name, then renamed into place, so a restart in the
  middle of a clone leaves only the temporary directory, which the next start removes. Its
  reading (branch, clean, ahead and behind `origin/<trunk>`) is written to `Mains.Table` at each
  read, every `interval:` ms, for a view. **The pull** is owed after a landing (`landed/2`) and
  at each start of `Mains`, since a landing while it was down told nobody: cleared before its
  fetch, so a landing during the pull owes the next; then `git merge --ff-only`, only from a
  clean checkout on trunk that is not ahead. Any other reading holds the pull back, owed, and
  is a state a view shows; the read after a person cleans the checkout pulls. A clone that
  failed is made again only at the next `landed/2` or start.

  **A checkout's directory has one owner on a home** (F-229; `Checkout.tla`'s `OwnCheckout`).
  A start of `Mains` is refused `{:checkout_taken, path, other_project}` when a row of
  `Mains.Table` of another project, from an earlier config on this home, holds a project's
  path; the project's own row is its own. A directory at the path is taken as the checkout only
  when its `origin` is the project's: each read, and each start in it, reads it first, and
  another one reads `failed` with reason `{:origin_mismatch, path, found}`, refuses a start so,
  and is never cloned over, pulled or changed. A person decides. A project's `dir:` gives two
  origins of one name a directory each.

  **Main sessions** are agent rows of kind `main` in `Sessions`. The ones the app names
  (`mains:`, name to project) are checked by `start_link/1` and declared there right after it,
  before any call to it is read (F-739), so the tree holds them and each can start its first
  delegate. `start_main/5` starts one.

  **A busy store at the start** (F-936; `Checkout.tla`'s Busy) does not end `Mains`. A row that
  `Sessions` answered `{:unknown, _}` for is owed, with the rows after it: `Mains` logs one
  warning, and tries again each `again_after:` ms. Until all are written, every call answers
  `{:unknown, :store_busy}` and did nothing, and no checkout is cloned or pulled. A row that
  `Sessions` refuses ends `Mains` with the refusal's reason.

  **A start** (`start_main/5`; the design's `start_main(project, name, brief)`) checks the
  project and its checkout, and that the name is free: no agent row, or a declared main session
  of that project; any other name, and the reserved names `framework` and the operator's, is
  refused `{:running, name}`. It picks the usable account with the most room for the days until its reset
  (`Usage.pick/4`, by `usable:`), declares the
  agent row, and writes its own row `starting`, the lease's holder; with a `scheduler:` it asks
  for a lease, class `:main` (a person's main session, always admitted), module the project,
  holder `{"main", key}` (`Mains.Work`). Granted, the brief is stored in `Mailbox` from the
  caller, marked by `launch`, and carried by the start as its first message; `Sessions` starts
  the session interactively in the checkout, with the app's MCP config, through its startup
  dialogs (F-140): a dialog that waits on a person answers `{:unknown, {:dialog, kind}}`, and
  the row stays `starting` until the agent row runs or is free. A restart that cut the call
  settles the row by the agent row of its call, or refuses it `interrupted` at its deadline.

  **A checkout under the project's name** (F-156), which an earlier build made, is renamed to
  its directory once no agent row of the project may hold a process, with each account's
  conversations and the home's memory of it (`Mains.Rename`); before that its state is `old`,
  its reason the sessions that hold it, and no clone is made beside it. Each read links again
  a worktree whose checkout moved (`git worktree repair`).

  **Imported conversations** (F-156): at its start, before it declares the app's main
  sessions, `Mains` has `Sessions` write each one `bin/caf-import` copied with a name as a
  stopped main session in its project's checkout (`Mains.Import.manifest/1`,
  `Sessions.import_main/4`), which `resume_main/3` takes up.

  **A resume** (`resume_main/3`, F-177; `Move.tla`'s Resume) runs on the account its row
  names, where its conversation is: a conversation lives only in the account it ran on or was
  imported into. Only after a person's yes does it go to another, which first takes a copy of
  the conversation (`Transcripts.Copy`, the `Mover`'s copy), an act `copy` in `Acts`, then
  resumes there under the same session id. A copy refused leaves the row on its own account,
  the start refused `{:copy, reason}`.

  **The question** (F-1093; `Move.tla`'s Asked): when the main's own account is refused (not
  prepared, logged out, flagged by the app, or its windows spent by `allowance:`) and another is
  not, the resume writes its row `waiting` with a question (`Mains.Question`) and answers at
  once, `asked:` the account `Usage.pick/4` names. The row is a `limit` prompt: resume there, or
  wait. Unanswered, or after `wait`, the row waits for the main's own account. It reads that
  account again at its reset plus `limit_margin:`, or for a refusal with no reset at each pass,
  at the latest every `check_wait:`, and resumes there. Only another refusal of it asks again. A
  yes reads the named account's room again; with none the row waits on, and the prompt says why.
  The row ends with the main: `running` once the main runs by another act, `refused` `ended`
  once it ended. A caller that names the account (`account:`) has the person's yes already.

  **At a usage limit** (F-196; `Limit.tla`'s StartRefusedAtLimit): a start or a resume that
  finds every usable account limited writes its row `waiting` for the soonest reset, its
  request kept on it, and answers at once `{:ok, %{id, name, account: nil, session_id: nil,
  waiting: until}}`. The row is a `limit` prompt (`answer_wait/4`). At the reset plus
  `limit_margin:` (default 120 000 ms) it picks its account again and asks for its lease under
  its own row (StartAtReset); a newer limit makes it wait for that reset. A start's sender is
  told its outcome once by a notice; a resume's has its prompt and its act. While it waits,
  a start, resume or end of the name is refused `{:waiting, name}`, but for a resume that names
  its account, and the end of a main whose resume asks.
  A start picked again whose account checks cannot tell (an unknown, or Usage not yet read)
  asks again at each later pass, until its row's deadline plus `check_wait:` (default 300 000
  ms); past it the row is refused `{:unchecked, bound}` (F-932, PickUnsure); it wakes once at its bound, so no cue is needed.

  After each write `notify` gets `%{topic: "mains:<host>", ids: [id]}`.
  """

  use GenServer

  alias CodingAgentFramework.Store.{Queued, Skip}

  alias CodingAgentFramework.{
    Accounts,
    Acts,
    ClaudeCLI,
    Inlet,
    Intake,
    Mailbox,
    Programs,
    Scheduler
  }

  alias CodingAgentFramework.{Sessions, Shell, Store, Stream, Transcripts, Usage}
  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.Mains.{Checkout, Import, Question, Rename, Starts, Table, Work}
  alias CodingAgentFramework.Sessions.{Agents, Menu, Worktree}
  require Logger

  # Sessions' own timeout for a start; its hold's and its viewer's bounds come on top.
  @call 30_000
  @slack 60_000
  @step 5_000
  # What the end's answer needs to get back through `Mains`, inside a caller's own deadline.
  @reply 1_000
  @git 10_000
  @fetch 120_000
  @framework "framework"
  # After a usage limit's reset, before a waiting start picks again (F-196), as the healer's.
  @margin 120_000
  @check_wait 300_000

  @type outcome(ok) :: {:ok, ok} | {:refused, term} | {:unknown, term}

  @doc """
  Starts `Mains`. Options: `host:` (the name of the host `sessions:` runs on), `home:` (the
  framework home), `db:` (its file), `sessions_db:` (`Sessions`' file, read through
  `Sessions.Agents`), `programs:` (naming git and env), `reaper:` (the host's `Shell.Reaper`),
  `sessions:`, `mailbox:`, `usage:` and `accounts:`, `projects:` (as the module doc says), and
  optionally `mains:` (`%{name => project}`, the main sessions the app declares), `launch:`
  (what every main session's launch shares: `claude:`, `env:`, `tool_timeout:`, `model:`),
  `mcp:` (a function of a main session's name answering `{:ok, path}`, its MCP config, as
  `Delegates` takes it), `scheduler:` and `lease:` (the units a start asks for, default
  `%{"seat" => 1}`), `operator:` (a name no main session may take), `interval:` (ms between the
  checkouts' reads, default 5 000), `again_after:` (ms after a cue's settle, or
  a start's declare, that a busy store skipped until it is tried again, default 5 000), `clone_timeout:` (ms, default 600 000), `intake:` (the
  host's `Intake`) and `intake_db:` (its file), through which the operator answers a main
  session's held permission request (`answer/5`), `inlet:` (the host's `Inlet`), through which
  the operator interrupts a main session's turn (`interrupt/3`), `press:` (the exit press's
  `timeout:` an end passes `Sessions.end_main/3`, the tree's, F-828b; an end with none is
  refused `{:bad, :press}`), `acts:` (the instance's `Acts`, where a
  checkout's rename, an import's rows and a resume's copy are recorded, F-156, F-177),
  `allowance:` (a function of an account answering `:room` or `{:spent, retry_at}`, the
  `Scheduler`'s own, `Usage.Allowance.check/3`; without it every account has room: a resume
  leaves its row's account only when it is refused, F-177), `usable:` (a function of an account
  answering `{:ok, account}` for one a launch may run on now, else why not:
  `CodingAgentFramework.Logins.usable/3`, prepared and logged in, F-181; by default
  `Accounts.ready/2`), `notify:`, `clock:` (wall-clock ms), and
  `name_room:` (bytes, the room the home leaves for an agent's socket, `Config.name_room/1`): a
  start of a longer name is refused `{:bad, :name, {:longer_than, n}}` before any row (F-172).
  A start's call of `Sessions` carries the caller's deadline, the row's less its slack, so a
  request still queued there when `settle` reads the absent agent row at the row's deadline is
  refused `:caller_gone` and makes nothing (F-166's new-1).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `mains:<host>`.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(mains:*)

  @doc """
  Project `name` as `Sessions` and `Delegates` read it: `data` with its `name`, its `dir` (the
  checkout's directory: `data`'s `dir:`, by default the repository's name,
  `Checkout.dir_name/1`, F-156), its `repo`, the checkout under `home`, and its `remote`,
  `"origin"`, the name the checkout's clone gives `origin`: a new branch starts from that
  remote's trunk (F-510).

      iex> CodingAgentFramework.Mains.project("/srv/caf", "app", %{origin: "/src/app_repo", trunk: "main"})
      %{name: "app", dir: "app_repo", origin: "/src/app_repo", repo: "/srv/caf/checkouts/app_repo",
        remote: "origin", trunk: "main"}
  """
  @spec project(String.t(), String.t(), map) :: map
  def project(home, name, data) do
    dir = data[:dir] || Checkout.dir_name(data[:origin])
    repo = if Checkout.dir?(dir), do: Checkout.path(home, dir)
    # `Checkout.git({:clone, …})` names the remote `origin`.
    data
    |> Map.put(:name, name)
    |> Map.put(:dir, dir)
    |> Map.put(:repo, repo)
    |> Map.put(:remote, "origin")
  end

  @doc """
  Starts main session `name` of `project`, with `brief` (a string, or nil for none) as its
  first message (see the module doc). Options: `from:` (the brief's sender: a main session's
  name, or the operator's; the operator's by default), `model:` (the model it runs, else the
  app's launch's, F-141's new-8), `effort:` (how hard it thinks, one of `ClaudeCLI.efforts/0`,
  launched as `--effort` and kept on the agent row; refused `{:bad, :effort}` before any row,
  F-357), `meta:` (a map of the app's own keys kept on the agent row,
  `Sessions.start/5`, F-154; refused `{:bad, :meta}` when not a map), `title:` (the title it is
  shown under in Remote Control's list and on its screen, such as `"Acme - shop"`, which the
  launch gives `--name` and `--remote-control`; the agent name by default, which stays the
  address agents message; checked by `ClaudeCLI.title/1` and refused `{:bad, :title}` before
  any row; kept on the agent row, F-275), `timeout:` (what the caller waits,
  default 300 000 ms; the start goes on past it). Answers `{:ok, %{name, account,
  session_id}}`; `{:refused, reason}`: `{:running, name}`, `{:unknown_project, project}`,
  `{:checkout, state}` while the checkout is not made, `{:origin_mismatch, path, found}` when
  the directory there is a clone of another origin (F-229), `{:lease, why}`, or `Sessions`' refusal
  (a brief longer than a launch's argument carries goes as a pointer to its file,
  `Mailbox.launch/4`, F-155); or `{:unknown, reason}` while its row
  waits, as on a startup dialog (`{:dialog, kind}`). Every usable account limited, it answers
  `{:ok, %{id, name, account: nil, session_id: nil, waiting: until}}` (the module doc's "At a
  usage limit").
  """
  @spec start_main(GenServer.server(), String.t(), String.t(), String.t() | nil, keyword) ::
          outcome(map)
  def start_main(mains, project, name, brief, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 300_000)

    start =
      {:start_main, project, name, brief, opts[:from], {opts[:model], opts[:effort]}, opts[:meta],
       opts[:title]}

    call(mains, start, timeout)
  end

  @doc """
  Resumes main session `name`, whose process ended (its agent row `stopped`), in its checkout
  with its session id (F-141's new-5): new work, so it writes a start's row and asks the
  `Scheduler` for a lease of its own, class main session, as `start_main/5` does, and then
  `Sessions.resume/6` on the account its row names, where its conversation is (F-177). When
  that account is refused (`{:not_prepared, account}`, `{:login, :logged_out}`, `{:allowance,
  retry_at}`) and another is not, the resume waits and asks a person whether it may run there
  (F-1093): `{:ok, %{id, name, account: nil, session_id: nil, waiting: until, asked: account}}`,
  `until` the own account's reset, or nil for a refusal with none. With no other, the resume is
  refused `{:account, account, reason}`, or waits as a start does when every usable account is
  limited (`waiting: until`). A copy refused is `{:copy, reason}`, the row left on its account.
  Options: `account:` (the account a person named for it, which is their yes: it runs there or
  is refused `{:account, account, reason}`, and takes up a resume of it that waits), `model:`
  (else the model its row keeps), `effort:` (as `start_main/5`'s;
  else the effort its row keeps, which a switch or the status line may have moved, F-357),
  `title:` (as `start_main/5`'s:
  a new title, which the row keeps from then on; else the title its row keeps, so an app
  changes a stopped main's title by naming it at its next resume), `state:` (the operator's fix,
  F-144: the state its claim in `Acts` holds, `fix_state/3`'s; the resume is refused `{:moved,
  state}` when the row's is another now) and `timeout:`. Answers as `start_main/5` does;
  refused also `:no_session`, `{:not_main, kind}`, `{:not_stopped, status}` and `{:running,
  name}` while a start of it is under way.

      Mains.resume_main(mains, "app-epic")
      #=> {:ok, %{name: "app-epic", account: "home", session_id: "…"}}
  """
  @spec resume_main(GenServer.server(), String.t(), keyword) :: outcome(map)
  def resume_main(mains, name, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 300_000)
    models = {opts[:model], opts[:effort]}
    {state, title, account} = {Keyword.get(opts, :state, :any), opts[:title], opts[:account]}
    call(mains, {:resume_main, name, models, state, title, account}, timeout)
  end

  @doc """
  Answers the `limit` prompt of start row `id`, a start or resume that waits at a usage limit
  (F-196; `Limit.tla`'s AnswerWait and AnswerLeave), as `who`, once per reset: `"wait"` keeps
  it waiting for its reset, as its default at its deadline would, and the prompt leaves the
  inbox; `"leave"` refuses the row with reason `left`, its brief settled, and its sender told.
  Answers `{:ok, :waiting}` or `{:ok, :left}`; `{:refused, :settled}` for a row no longer
  waiting or answered for this reset; `{:refused, :no_start}`; `{:refused, {:bad, :choice}}`.

  A resume that asks for another account (F-1093) takes `"wait"`, for as long as its own account
  is refused for the same reason, `"leave"`, also after `wait`, and `{"resume", account}`, a yes
  for the account the question names, whose room is read again now. It answers `{:ok,
  :resuming}`; `{:refused, {:no_room, account, reason}}`, the question still open; and
  `{:refused, :settled}` for an account the question does not name.

      Mains.answer_wait(mains, 3, "wait", "sam")
      #=> {:ok, :waiting}
      Mains.answer_wait(mains, 4, {"resume", "spare"}, "sam")
      #=> {:ok, :resuming}
  """
  @spec answer_wait(GenServer.server(), integer, choice, String.t()) :: outcome(atom)
        when choice: String.t() | {String.t(), String.t()}
  def answer_wait(mains, id, choice, who), do: call(mains, {:answer_wait, id, choice, who}, @step)

  @doc """
  The state of main session `name` a fix claims in `Acts` (F-143's new-1): its agent row's
  status, session id and last process (pid and start time), so a resume after another resume
  and stop is a new state, and `held`, the ids of the `PermissionRequest` rows `Intake` holds
  for its session (none without `intake:`), so an answer moves it. The operator's `resume` and
  `answer` tools claim it, then call `resume_main/3` or `answer/5` with it. Answers `{:ok,
  state}`, or refused `:no_session` or `{:not_main, kind}`. Options: `:timeout`, and `fix:`
  (`:interrupt` for the state an interrupt claims, `interrupt/3`; F-258), which adds `offset`,
  the id of the newest hook event `Intake` stored for its session (nil without `intake:` or
  before a start). So each new turn is a new state for an interrupt, as an interactive
  delegate's is, while an answer or a resume is not refused for a hook event that came between
  its read and its act: a main session writes many. The interrupt's state also names
  `interrupted`, the id of the newest row in `Acts` of the operator's interrupt of it whose act
  ran and settled (nil for none, or without `acts:`; F-270, `Team.tla`'s FixActs). An Escape
  that reached a screen that went on running moves no hook event, and without it the first
  interrupt's settled claim would refuse the next as claimed until one came; with it, the next
  is a new state once the first settled. A claim still under way, or one a restart cut, moves
  nothing. A read of `Acts` that did not answer is `{:unknown, {:acts, reason}}`.

      Mains.fix_state(mains, "app-epic")
      #=> {:ok, %{status: "stopped", session_id: "…", pid: 4242, proc_start: "…", held: []}}
      Mains.fix_state(mains, "app-epic", fix: :interrupt)
      #=> {:ok, %{status: "running", session_id: "…", pid: 4242, proc_start: "…", held: [],
      #=>   offset: 812, interrupted: 31}}
  """
  @spec fix_state(GenServer.server(), String.t(), keyword) :: outcome(map)
  def fix_state(mains, name, opts \\ []) do
    request = {:fix_state, name, Keyword.get(opts, :fix)}
    call(mains, request, Keyword.get(opts, :timeout, @step))
  end

  @doc """
  What the operator's fix needs of `state` (`fix_state/3`'s), read from that state alone, so
  its caller checks it before it claims the state (`Team.tla`'s Needed, F-149) and a fix the
  state refuses takes no claim: a `:resume` is refused `{:not_stopped, status}` unless the
  session's process ended (`stopped`) with a session id to take up, as `resume_main/3` refuses
  it. A row `refused` is taken up too when the hold refused its start or resume before any
  process ran, its reason `{:scope_loaded, unit}`, `{:scope, output}` (F-692) or
  `{:scope_unknown, reason}` (F-695): its state's `session_id` is then the id that resume was
  given, from the row's `resume` column, and `resume_main/3` checks that its transcript is on
  the row's account. A start under way or a move is the resume's to meet when it acts. An
  `:interrupt` is refused `:gone` unless its agent row is `running`, as a delegate's whose
  process is gone. An answer's request is checked against `held` by its caller. An `allow` of a request
  that the state's `withheld` names, since no card has all of its input, is `{:refused, {:withheld, why}}`
  (F-1050), so its caller takes no claim and may still deny it.

      Mains.fix_check(:resume, %{status: "declared", session_id: nil})
      #=> {:refused, {:not_stopped, "declared"}}
      Mains.fix_check(:resume, %{status: "refused", session_id: "s1",
        reason: ~s(["scope_loaded","caf-0a1b-app-main"])})
      #=> :ok
      Mains.fix_check(:resume, %{status: "refused", session_id: "s1",
        reason: ~s(["scope_unknown",["scope_record","-"]])})
      #=> :ok
  """
  @spec fix_check(atom | tuple, map) :: :ok | {:refused, term}
  def fix_check(:resume, %{status: "stopped", session_id: sid}) when is_binary(sid), do: :ok

  def fix_check(:resume, %{status: "refused", session_id: sid, reason: reason})
      when is_binary(sid),
      do: if(held_back?(reason), do: :ok, else: {:refused, {:not_stopped, "refused"}})

  def fix_check(:resume, %{status: status}), do: {:refused, {:not_stopped, status}}
  def fix_check(:interrupt, %{status: status}) when status != "running", do: {:refused, :gone}

  def fix_check({:answer, request, "allow"}, %{withheld: held}) when is_map_key(held, request),
    do: {:refused, {:withheld, held[request]}}

  def fix_check(_fix, _state), do: :ok

  # F-692: the reasons of a refused start or resume that leave its conversation to take up.
  # The hold refused it before any process ran: the name's last scope unit still loaded
  # (`{:scope_loaded, unit}`), the scope not started otherwise (`{:scope, output}`), or its
  # settle could not read the unit (`{:scope_unknown, reason}`, F-695). Not
  # `{:live, name}`: a process holds the name's socket. The row keeps the reason as JSON text.
  defp held_back?(reason) when is_binary(reason),
    do: String.starts_with?(reason, [~s(["scope_loaded",), ~s(["scope",), ~s(["scope_unknown",)])

  defp held_back?(_reason), do: false

  # The session id a resume of the main takes up: its row's, or, for a row such a refusal left
  # with its `session_id` empty, the id that start was resuming (its `resume` column).
  defp session_of(%{session_id: sid}) when is_binary(sid), do: sid

  defp session_of(%{status: "refused", resume: sid, reason: reason}) when is_binary(sid),
    do: if(held_back?(reason), do: sid)

  defp session_of(_agent), do: nil

  @doc """
  Answers main session `name`'s held permission request `request` (the id of its
  `PermissionRequest` row, as `fix_state/3`'s `held` names it) with `label`, `allow` or
  `deny`, through `Intake.answer/4`, as an interactive delegate's is answered (F-146's new-5):
  the operator's act, since a main session has no parent. Only while `state:` (the state the
  caller claimed, `fix_state/3`'s) is still the session's; else `{:refused, {:moved, now}}`
  and nothing is sent. Refused `{:not_held, request}` for a request it does not hold,
  `{:withheld, why}` for an `allow` of one whose card has not all of its input (F-1050),
  `:no_intake` without `intake:`, and as `fix_state/3`. Answers `Intake.answer/4`'s answer:
  `{:ok, :sent}`; the dialog may have taken a person's answer first.

      Mains.answer(mains, "app-epic", "41", "allow", state: state)
      #=> {:ok, :sent}
  """
  @spec answer(GenServer.server(), String.t(), String.t(), String.t(), keyword) ::
          outcome(:sent)
  def answer(mains, name, request, label, opts \\ []) do
    claimed = Keyword.get(opts, :state, :any)
    call(mains, {:answer, name, request, label, claimed}, Keyword.get(opts, :timeout, 2 * @step))
  end

  @doc """
  Interrupts main session `name`'s running turn by Escape, through `Inlet.interrupt/3`, as an
  interactive delegate's is interrupted (F-258): the operator's act, since a main session has no
  parent. Only while `state:` (the state the caller claimed, `fix_state/3`'s with `fix:
  :interrupt`) is still the session's; else `{:refused, {:moved, now}}` and no key goes. The press runs in the caller's
  process, so `Mains` answers its other calls meanwhile. Answers what the screen read after the
  press shows: `{:ok, :sent}` once the turn has ended, or `{:unknown, reason}` (`{:escape,
  reason}`, `{:still_running, reading}`); refused `{:screen, reading}` when no turn runs, as
  `Inlet.interrupt/3` and a delegate's interrupt refuse it, `:gone` when its agent row is not
  `running`, `:no_inlet` without `inlet:`, and as `fix_state/3`. Option `:timeout` (default
  30 000 ms), what the press may take.

  A second interrupt (F-270): once the first ended the turn, the screen shows none running and
  it is refused `{:screen, reading}` with no key sent, its claim let go. Once the first
  answered `{:unknown, {:still_running, reading}}` and its claim settled, the state names it
  (`fix_state/3`'s `interrupted`), so the next is claimed on a new state and presses Escape
  again, with no wait for a hook event.

      Mains.interrupt(mains, "app-epic", state: state)
      #=> {:ok, :sent}
  """
  @spec interrupt(GenServer.server(), String.t(), keyword) :: outcome(:sent)
  def interrupt(mains, name, opts \\ []) do
    claimed = Keyword.get(opts, :state, :any)

    with {:ok, %{inlet: inlet, release: release}} <-
           call(mains, {:interrupt, name, claimed}, @step),
         do: Inlet.interrupt(inlet, name, release: release, timeout: opts[:timeout] || @call)
  end

  @doc """
  Ends main session `name` for good (F-143; `Team.tla`'s `MainEnds`): the operator's act
  alone, which the app or the operator's tool `end` calls on a main session. Refused
  `{:starting, name}` while a start of it is under way here, but for one whose call answered
  and whose agent row waits on a startup dialog (F-231): `Sessions` presses that dialog's exit option, or sends
  SIGTERM, and ends it, and the start is then refused, `ended`. `Sessions.end_main/3` refuses
  it while any of its delegates has not ended (`{:delegates, names}`), stops it once idle, and marks its agent row
  `ended`, so the app's end of an owner's services ends every one it owns, kept ones too. Its
  name never starts again. Answers `{:ok, :ended}` or what `Sessions.end_main/3` answers.
  Options: `:timeout`, and `force: true` (F-170), the operator's forced end, whose stop does not
  wait for the rows to the session (`Sessions.stop/3`). Forced, it ends a session that stands at a
  dialog too, with whatever runs beside the dialog, and answers `{:ok, {:ended, at}}` (F-1092).

      Mains.end_main(mains, "app-epic")
      #=> {:ok, :ended}
      #=> {:refused, {:delegates, ["app-epic-api"]}}
  """
  @spec end_main(GenServer.server(), String.t(), keyword) :: outcome(:ended | {:ended, map})
  def end_main(mains, name, opts \\ []) do
    force = Keyword.get(opts, :force, false)

    case Keyword.fetch(opts, :timeout) do
      # The caller's own deadline wins: the stop is cut at it, and answers unknown.
      {:ok, timeout} ->
        call(mains, {:end_main, name, force, max(timeout - @reply, 1)}, timeout)

      :error ->
        with {:ok, wait} <- call(mains, :end_wait, @step),
             do: call(mains, {:end_main, name, force, nil}, wait)
    end
  end

  @doc """
  Something landed in `project`'s trunk: a pull of its checkout is owed, and goes as soon as no
  read or pull of it is under way. For a project with no checkout yet, its clone is made.
  Answers `:ok` at once, or `{:refused, {:unknown_project, project}}`.
  """
  @spec landed(GenServer.server(), String.t()) :: :ok | {:refused, term} | {:unknown, term}
  def landed(mains, project), do: call(mains, {:landed, project}, @step)

  @doc """
  The reading of `project`'s checkout, as `Mains.Table` keeps it: `{:ok, row}`, or `{:refused,
  {:unknown_project, project}}`. Option: `:timeout`.
  """
  @spec checkout(GenServer.server(), String.t(), keyword) :: outcome(map)
  def checkout(mains, project, opts \\ []),
    do: call(mains, {:checkout, project}, Keyword.get(opts, :timeout, @step))

  @doc "Hands it a cue of the agent rows: its starts are settled again. Answers `:ok` at once."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(mains, %{topic: _}), do: GenServer.cast(mains, :settle)

  @doc """
  What `Mains` reads, for `Cues`: the agent rows (a start that runs, or is refused), and the
  logins (the own account of a resume that asks, logged in again).
  """
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(sessions logins), cue: &cue/2}

  defp call(mains, request, timeout) do
    GenServer.call(mains, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_mains}
    :exit, {:timeout, _} -> {:unknown, {:timeout, timeout}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    keys = ~w(host home sessions mailbox usage accounts projects programs reaper)a
    s = Map.new(keys, &{&1, Keyword.fetch!(opts, &1)})

    with {:ok, run} <- Programs.take(s.programs, [:git, :env]),
         {:ok, intake} <- Intake.reader(opts),
         {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         {:ok, projects} <- projects(s.home, s.projects, Table.rows(db, s.host)),
         {:ok, starts} <- Starts.open(Keyword.fetch!(opts, :db)),
         {:ok, agents} <- Agents.open(Keyword.fetch!(opts, :sessions_db), s.host) do
      s =
        Map.merge(s, %{
          projects: projects,
          intake: intake,
          inlet: Keyword.get(opts, :inlet),
          press: Keyword.get(opts, :press),
          db: db,
          starts: starts,
          agents: agents,
          run: %{host: s.programs.host, git: run.git, env: run.env, reaper: s.reaper},
          launch: Keyword.get(opts, :launch, []),
          refused_models: Keyword.get(opts, :refused_models, []),
          replaced_models: Keyword.get(opts, :replaced_models, %{}),
          mcp: Keyword.get(opts, :mcp, fn _ -> {:ok, nil} end),
          scheduler: Keyword.get(opts, :scheduler),
          lease: Keyword.get(opts, :lease, %{"seat" => 1}),
          reserved: [@framework | List.wrap(Keyword.get(opts, :operator))],
          name_room: Keyword.get(opts, :name_room),
          operator: Keyword.get(opts, :operator),
          interval: Keyword.get(opts, :interval, 5_000),
          again: nil,
          again_after: Keyword.get(opts, :again_after, 5_000),
          clone_timeout: Keyword.get(opts, :clone_timeout, 600_000),
          notify: Keyword.get(opts, :notify, fn _ -> :ok end),
          clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
          acts: Keyword.get(opts, :acts),
          allowance: Keyword.get(opts, :allowance, fn _account -> :room end),
          margin: Keyword.get(opts, :limit_margin, @margin),
          check_wait: Keyword.get(opts, :check_wait, @check_wait),
          # F-932: each row's bound whose wake is armed, by id. A newer deadline is a new bound,
          # so it arms its own wake.
          bounds: %{},
          usable: Keyword.get(opts, :usable, &Accounts.ready(s.accounts, &1)),
          # Per project: the task under way, whether a pull is owed, and the last reason a
          # rename of its old checkout was held back for (recorded once in `Acts`).
          checkouts:
            Map.new(projects, fn {name, _} ->
              {name, %{task: nil, owed: false, pulling: false, held: nil}}
            end),
          calls: %{},
          ends: %{},
          waiting: %{}
        })

      # A start waiting for its lease when the Scheduler ends is refused: its queue is gone.
      s = Map.put(s, :scheduler_ref, s.scheduler && Process.monitor(s.scheduler))

      # The config's mains are checked here, so a bad one fails the start; `Sessions` is asked
      # for their rows after it (F-739, "A start waits on nothing").
      mains = Keyword.get(opts, :mains, %{})

      case Enum.find_value(mains, &bad_main(s, &1)) do
        nil ->
          {:ok, Map.put(s, :unwritten, Enum.map(mains, &{:declare, &1})), {:continue, :declare}}

        {:refused, reason} ->
          {:stop, reason}
      end
    else
      {_, reason} -> {:stop, reason}
    end
  end

  defp bad_main(s, {name, project}) do
    cond do
      not Map.has_key?(s.projects, project) -> {:refused, {:unknown_project, project}}
      name in s.reserved -> {:refused, {:reserved, name}}
      true -> nil
    end
  end

  defp projects(home, projects, rows) do
    checked =
      Enum.reduce_while(projects, {:ok, %{}}, fn {name, data}, {:ok, acc} ->
        p = project(home, name, data)

        with true <- (is_binary(p[:origin]) and p.origin != "") or {:refused, {:bad, :origin}},
             true <- Checkout.dir?(p.dir) or {:refused, {:bad, :dir}},
             {:ok, checked} <- Worktree.project(p) do
          {:cont, {:ok, Map.put(acc, name, Map.merge(p, checked))}}
        else
          {:refused, why} -> {:halt, {:refused, {:project, name, why}}}
        end
      end)

    # Two projects in one directory would share a checkout (F-156), and so would a project and
    # the one of an earlier config on this home whose row holds its path (F-229).
    with {:ok, projects} <- checked,
         nil <- Checkout.same_dir(projects) |> same_dir(),
         nil <- Enum.find_value(Enum.sort(projects), &taken(rows, &1)) do
      {:ok, projects}
    end
  end

  defp same_dir(nil), do: nil
  defp same_dir({dir, names}), do: {:refused, {:same_dir, dir, names}}

  defp taken(rows, {name, p}) do
    if other = Checkout.owner(rows, name, p.repo),
      do: {:refused, {:checkout_taken, p.repo, other}}
  end

  # Checkout.tla's Declare and Busy (F-936): the rows in order, each answered one dropped, so a
  # later try repeats none. At the first with no answer the rest stay owed, and one timer brings
  # the next try; `again` is nil only before the first, so a streak logs one line.
  defp declare(%{unwritten: []} = s), do: {:noreply, s, {:continue, :start}}

  defp declare(%{unwritten: [row | rest]} = s) do
    case write_row(s, row) do
      {:ok, _} ->
        declare(%{s | unwritten: rest})

      {:unknown, reason} ->
        if s.again == nil,
          do:
            Logger.warning(
              "mains: #{length(s.unwritten)} main sessions' rows are not written " <>
                "(#{inspect(reason)}): calls answer store_busy, tried again each #{s.again_after} ms"
            )

        {:noreply, %{s | again: Queued.again(:busy, s.again, :declare, s.again_after)}}

      {:refused, reason} ->
        {:stop, reason, s}
    end
  end

  defp write_row(s, {:declare, {name, project}}), do: Sessions.declare(s.sessions, name, project)

  # Each conversation `bin/caf-import` copied with a name becomes a main session's row,
  # stopped, with its session to resume, written by `Sessions` (F-156). Every start reads the
  # manifests again: a row written before answers `:already`, and a refusal (a name another
  # agent holds, a project the config lost) is an act in `Acts` for a person, each start.
  defp write_row(s, {:import, %{name: name} = entry}) do
    answer =
      case Map.fetch(s.projects, entry.project) do
        {:ok, p} -> Sessions.import_main(s.sessions, name, %{entry | cwd: p.repo})
        :error -> {:refused, {:unknown_project, entry.project}}
      end

    case answer do
      {:ok, :already} ->
        answer

      {:ok, _} ->
        record(s, "agent:" <> name, :import, :verified, detail: entry.session_id)
        answer

      {:refused, _} ->
        record(s, "agent:" <> name, :import, :failed, reason: answer)
        {:ok, :refused}

      {:unknown, _} ->
        answer
    end
  end

  defp record(%{acts: nil}, _target, _act, _outcome, _fields), do: :ok

  defp record(s, target, act, outcome, fields),
    do: Acts.record(s.acts, "mains:#{s.host}", target, act, outcome, fields)

  # The declared main sessions are rows before any call to this process is read: a tool call
  # the app sends right after its start may name one, and waits for this first try. While a row
  # is owed, each call is answered `{:unknown, :store_busy}` (`handle_call/3`): a wait would
  # have no bound, and an answer from the rows would say that a declared main does not exist.
  # `Grants` reads the tree from the rows, so a tool call another part reads may find a new
  # main's row missing until then. An imported conversation's row first (F-156), so a declared
  # name it takes is stopped, with its session to resume, not declared.
  @impl true
  def handle_continue(:declare, s) do
    imports =
      for %{name: n} = entry <- Import.manifest(s.home), is_binary(n), do: {:import, entry}

    declare(%{s | unwritten: imports ++ s.unwritten})
  end

  def handle_continue(:start, s) do
    # Checkout.tla's Recover: a clone a restart cut is removed; every checkout owes a pull.
    s =
      Enum.reduce(Map.keys(s.projects), s, fn name, s ->
        File.rm_rf(Checkout.clone_path(s.home, s.projects[name].dir))
        put_in(s.checkouts[name].owed, true)
      end)

    # Each project is a step (F-469): one a busy store stops stays owed, for the next `:read`.
    {_, s} = Skip.steps(__MODULE__, s, Map.keys(s.projects), &step(&2, &1))

    for row <- Starts.starting_rows(s.starts, s.host), do: wake(s, row)
    for row <- Starts.with_status(s.starts, s.host, "waiting"), do: wake(s, row)
    Process.send_after(self(), :read, s.interval)
    {:noreply, __MODULE__ |> Skip.tick(s, &settle/1) |> merged(:settle)}
  end

  @impl true
  # The start settles once the declared rows are written, so a cue before that brings nothing.
  def handle_cast(:settle, %{unwritten: [_ | _]} = s), do: {:noreply, s}

  # F-860 (`CueMerge.tla`): the settle reads the rows afresh, so it answers every cue queued
  # before it.
  def handle_cast(:settle, s) do
    Queued.take({:"$gen_cast", :settle})
    {:noreply, __MODULE__ |> Skip.tick(s, &settle/1) |> merged(:settle)}
  end

  # F-860: taken, the queued cues bring nothing more, so a check a busy store skipped arms its
  # cue again after `again_after:` (`Queued.again/4`).
  defp merged(%{busy: %{streak: n}} = s, cue) when n > 0,
    do: %{s | again: Queued.again(:busy, s.again, {:"$gen_cast", cue}, s.again_after)}

  defp merged(s, _cue), do: s

  # Checkout.tla's Ask (F-936). A landing told now is not lost: the start owes each checkout a pull.
  @impl true
  def handle_call(_request, _from, %{unwritten: [_ | _]} = s),
    do: {:reply, {:unknown, :store_busy}, s}

  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  defp handle_request({:landed, project}, _from, s) do
    if Map.has_key?(s.projects, project) do
      s = put_in(s.checkouts[project].owed, true)
      {:reply, :ok, step(s, project)}
    else
      {:reply, {:refused, {:unknown_project, project}}, s}
    end
  end

  defp handle_request({:checkout, project}, _from, s) do
    reply =
      case Map.has_key?(s.projects, project) && Table.get(s.db, s.host, project) do
        false -> {:refused, {:unknown_project, project}}
        nil -> {:ok, %{project: project, state: "absent"}}
        row -> {:ok, row}
      end

    {:reply, reply, s}
  end

  defp handle_request(
         {:start_main, project, name, brief, from_name, {model, effort}, meta, title},
         from,
         s
       ) do
    with :ok <- name_ok(s, name),
         {:ok, p} <- Map.fetch(s.projects, project) |> known(project),
         :ok <- made(s, project),
         :ok <- free(s, project, name),
         :ok <- not_waiting(s, name),
         :ok <- brief_ok(brief),
         :ok <- model_ok(model),
         :ok <- ClaudeCLI.allowed(model || s.launch[:model], s.refused_models, s.replaced_models),
         :ok <- effort_ok(effort),
         true <- meta == nil or is_map(meta) or {:refused, {:bad, :meta}},
         :ok <- title_ok(title),
         picked = pick(s, nil, model: model),
         :ok <- picked_or_limited(picked) do
      uuid = if brief, do: Stream.uuid()
      start = %{p: p, brief: brief, from: from_name || s.operator, model: model, meta: meta}
      start = Map.merge(start, %{title: title, effort: effort})
      start = Map.put(start, :resume, nil)

      case picked do
        {:ok, account} ->
          begin_start(s, {project, name, uuid}, start, account, from)

        {:refused, {:allowance, until}} ->
          wait(s, {project, name, uuid}, start, limited(s, until))
      end
    else
      refused -> {:reply, refused, s}
    end
  end

  # F-141's new-5: a resume is new work, so it asks for a lease of its own, as a start does.
  # A fix's resume acts only on the state its claim holds (Team.tla's CanAct).
  defp handle_request({:resume_main, name, {model, effort}, claimed, title, named}, from, s) do
    agent = Agents.get(s.agents, name)
    waits = waiting(s, name)

    with :ok <- resumable(s, agent),
         # F-1093: a resume that names its account takes up the one that waits.
         true <- waits == nil or (named != nil and waits.resume != nil) or not_waiting(s, name),
         :ok <- claimed(s, agent, claimed),
         {:ok, p} <- Map.fetch(s.projects, agent.project) |> known(agent.project),
         :ok <- made(s, agent.project),
         :ok <- model_ok(model),
         # The model `launch_model/2` will take: a resume never picks another by itself (F-915).
         # A stored name that is replaced goes on, and `Sessions` launches the new one (F-1054).
         judged = model || newest(s, agent.model) || s.launch[:model],
         :ok <- ClaudeCLI.allowed(judged, s.refused_models, s.replaced_models),
         :ok <- effort_ok(effort),
         :ok <- title_ok(title) do
      start = %{p: p, brief: nil, from: nil, model: model, kept: agent.model, title: title}
      start = Map.merge(start, %{resume: session_of(agent), effort: effort})
      start = Map.put(start, :kept_effort, agent[:effort])

      case if(named, do: named_account(s, agent, named), else: resume_account(s, agent)) do
        {:ok, account, copy} when waits != nil ->
          go(s, waits, start, {account, copy, nil}, from)

        {:ok, account, copy} ->
          row = starting(s, agent.project, name, account, nil, session_of(agent))
          leased(s, row, Map.merge(start, %{account: account, copy: copy}), from)

        # Limit.tla's StartRefusedAtLimit (F-196): no usable account has room.
        {:refused, {:allowance, until}} ->
          wait(s, {agent.project, name, nil}, start, limited(s, until))

        # Move.tla's Asked (F-1093): another has room, and a person says whether to go there.
        {:ask, question} ->
          wait(s, {agent.project, name, nil}, start, asked(s, question))

        refused ->
          {:reply, refused, s}
      end
    else
      refused -> {:reply, refused, s}
    end
  end

  defp handle_request({:answer_wait, id, choice, who}, _from, s) do
    case Starts.get(s.starts, id) do
      %{host: host, status: "waiting"} = row when host == s.host ->
        case {Question.of(row), choice} do
          {%{} = question, {"resume", account}} -> agreed(s, row, question, account, who)
          {question, _choice} -> {:reply, wait_answer(s, row, question, choice, who), s}
        end

      %{host: host} when host == s.host ->
        {:reply, {:refused, :settled}, s}

      _ ->
        {:reply, {:refused, :no_start}, s}
    end
  end

  defp handle_request({:fix_state, name, fix}, _from, s) do
    {:reply, with({:ok, agent} <- main_agent(s, name), do: fix_state_of(s, agent, fix)), s}
  end

  # Team.tla's CanAct: the answer goes out only on the state its claim holds. The hold's one
  # response is Intake's (Hold.tla), as for an interactive delegate's request.
  defp handle_request({:answer, name, request, label, claimed}, _from, s) do
    reply =
      with true <- label in ~w(allow deny) or {:refused, {:bad, :label}},
           true <- s.intake != nil or {:refused, :no_intake},
           {:ok, agent} <- main_agent(s, name),
           :ok <- claimed(s, agent, claimed),
           {:ok, %{held: held} = state} <- fix_state_of(s, agent),
           true <- request in held or {:refused, {:not_held, request}},
           :ok <- fix_check({:answer, request, label}, state) do
        decision = if label == "allow", do: :allow, else: {:deny, "Denied by the operator."}
        Intake.answer(s.intake.pid, String.to_integer(request), decision, timeout: @step)
      end

    {:reply, reply, s}
  end

  # Team.tla's CanAct, as for an answer. Only the check is made here: the press is the
  # caller's, so a turn that takes the Inlet's bound to end holds no other call of Mains.
  defp handle_request({:interrupt, name, claimed}, _from, s) do
    reply =
      with true <- s.inlet != nil or {:refused, :no_inlet},
           {:ok, agent} <- main_agent(s, name),
           :ok <- claimed(s, agent, claimed, :interrupt),
           :ok <- fix_check(:interrupt, agent),
           do: {:ok, %{inlet: s.inlet, release: agent.release}}

    {:reply, reply, s}
  end

  # A start of the name under way would run a second process; Sessions refuses the rest. A
  # start whose call answered and whose agent row waits on a dialog is ended through it
  # (`Dialog.tla`'s AskEnd, F-231): its row then settles refused, `ended`.
  # F-248: the end's own wait, derived from `Sessions`' stop (its steps and, on a dialog, its
  # exit press) and the slack, so no caller waits a number set apart from it. F-828b: the exit
  # press's bound is this process's `press:`, the tree's, never asked of `Sessions` first.
  defp handle_request(:end_wait, _from, %{press: press} = s)
       when is_integer(press) and press > 0,
       do: {:reply, {:ok, Sessions.stop_bound(@call, Sessions.press_wait(press)) + @slack}, s}

  defp handle_request(:end_wait, _from, s), do: {:reply, {:refused, {:bad, :press}}, s}

  defp handle_request({:end_main, name, force, within}, from, s) do
    waits = waiting(s, name)

    cond do
      Enum.any?(Starts.starting_rows(s.starts, s.host), &(&1.name == name)) and
          not on_dialog?(s, name) ->
        {:reply, {:refused, {:starting, name}}, s}

      # One that asks a person (F-1093) may wait for long: its end closes the question.
      waits != nil and Question.of(waits) == nil ->
        {:reply, {:refused, {:waiting, name}}, s}

      true ->
        {sessions, press} = {s.sessions, s.press}
        opts = [timeout: @call, within: within, force: force, press: press]
        task = Task.async(fn -> Sessions.end_main(sessions, name, opts) end)

        {:noreply, put_in(s.ends[task.ref], from)}
    end
  end

  # The start's agent row waits on a dialog and no call of its start is under way here.
  defp on_dialog?(s, name) do
    calling = MapSet.new(Map.values(s.calls), & &1.id)

    match?(%{status: "dialog"}, Agents.get(s.agents, name)) and
      Enum.all?(Starts.starting_rows(s.starts, s.host), fn row ->
        row.name != name or not MapSet.member?(calling, row.id)
      end)
  end

  defp main_agent(s, name) do
    case Agents.get(s.agents, name) do
      nil -> {:refused, :no_session}
      %{kind: "main"} = agent -> {:ok, agent}
      %{kind: kind} -> {:refused, {:not_main, kind}}
    end
  end

  # Only an interrupt's state has the newest hook event: a main session writes many, and an
  # answer or a resume refused `{:moved, now}` for one would be refused for nothing (F-258).
  # It also names the newest interrupt that acted and settled (F-270), so an interrupt whose
  # key reached a screen that went on running leaves a new state for the next one.
  defp fix_state_of(s, agent, fix \\ nil) do
    state = Map.take(agent, [:status, :session_id, :pid, :proc_start])
    # F-692: a refused row's reason says whether a resume takes it up, and with which id.
    state = if agent.status == "refused", do: Map.put(state, :reason, agent.reason), else: state
    state = Map.put(state, :session_id, session_of(agent))
    {held, offset} = hooked(s, agent)
    state = Map.put(state, :held, held)
    calls = if held == [], do: [], else: IntakeTable.inputs(s.intake.db, held)
    state = Map.merge(state, Menu.deny_only(calls))

    if fix == :interrupt do
      with {:ok, last} <- interrupted(s, agent.name),
           do: {:ok, Map.merge(state, %{offset: offset, interrupted: last})}
    else
      {:ok, state}
    end
  end

  # The id of the newest row of the operator's interrupt of `name` in `Acts` whose act ran and
  # settled (Team.tla's FixActs moves the state then), nil for none or with no `acts:`. A claim
  # still under way is not one, so a second interrupt read meanwhile claims the same state and
  # is refused as claimed; a claim a restart cut is not one either, since its key may have gone
  # (`Claim.tla`'s NoActOnCutOffClaim keeps its state). One target's interrupts are few.
  defp interrupted(%{acts: nil}, _name), do: {:ok, nil}

  defp interrupted(s, name) do
    filter = [actor: s.operator, target: name, act: "interrupt"]

    # Half the step, so the read ends within the call of `Mains` it is made in.
    case Acts.newest_acted(s.acts, filter, timeout: div(@step, 2)) do
      {:ok, last} -> {:ok, last}
      {_, reason} -> {:unknown, {:acts, reason}}
    end
  end

  # The session's held PermissionRequests and its newest hook event, as Intake keeps them. An
  # Intake that never started on this host holds none and has read none.
  defp hooked(%{intake: nil}, _agent), do: {[], nil}

  defp hooked(s, %{session_id: sid, account: account})
       when is_binary(sid) and is_binary(account) do
    case IntakeTable.session(s.intake.db, s.host, account, sid) do
      {:ok, %{held: held, last: last}} -> {Enum.map(held, &Integer.to_string/1), last}
      :unread -> {[], nil}
    end
  end

  defp hooked(_s, _agent), do: {[], nil}

  defp claimed(s, agent, state, fix \\ nil)
  defp claimed(_s, _agent, :any, _fix), do: :ok

  defp claimed(s, agent, state, fix) do
    with {:ok, now} <- fix_state_of(s, agent, fix),
         do: if(now == state, do: :ok, else: {:refused, {:moved, now}})
  end

  # `resume` is the session id a resume takes up, nil for a start (F-143's new-5).
  defp starting(s, project, name, account, uuid, resume \\ nil) do
    start = %{host: s.host, project: project, name: name, account: account.name, resume: resume}
    row = Starts.starting(s.starts, Map.merge(start, %{brief_uuid: uuid, deadline: deadline(s)}))
    announce(s, row.id)
    row
  end

  # A start with its account: its agent row declared, then its own row, the lease's holder.
  defp begin_start(s, {project, name, uuid}, start, account, from) do
    case Sessions.declare(s.sessions, name, project) do
      {:ok, _} ->
        row = starting(s, project, name, account, uuid)
        leased(s, row, Map.put(start, :account, account), from)

      refused ->
        {:reply, refused, s}
    end
  end

  defp picked_or_limited({:ok, _}), do: :ok
  defp picked_or_limited({:refused, {:allowance, _}}), do: :ok
  defp picked_or_limited(other), do: other

  # One start or resume of a name at a time: one that waits at a limit holds it (F-196).
  defp not_waiting(s, name),
    do: if(waiting(s, name), do: {:refused, {:waiting, name}}, else: :ok)

  defp waiting(s, name),
    do: Enum.find(Starts.with_status(s.starts, s.host, "waiting"), &(&1.name == name))

  # Limit.tla's StartRefusedAtLimit (F-196): every usable account is limited, so the start's
  # row waits for the soonest reset (`limited/2`), or a resume's own account is refused and it
  # asks for another (`asked/2`). Its request is kept on it and its sender owed the outcome; the
  # caller is answered at once.
  defp wait(s, {project, name, uuid}, start, waits) do
    kept = Map.put(Map.delete(start, :p), :project, project)
    fields = %{host: s.host, project: project, name: name, brief_uuid: uuid, resume: start.resume}
    fields = Map.merge(Map.merge(fields, Map.new(waits)), %{start: kept, tell: start.from})
    row = Starts.waiting(s.starts, fields)
    announce(s, row.id)
    wake(s, row)
    answer = %{id: row.id, name: name, account: nil, session_id: nil, waiting: row.until}
    question = Question.of(row)
    {:reply, {:ok, if(question, do: Map.put(answer, :asked, question["to"]), else: answer)}, s}
  end

  # A row's fields while it waits for a limit's reset, and while it asks. A refusal with no
  # reset (a login, an account not prepared, the app's flag) is read again at each pass, and at
  # its deadline at the latest.
  defp limited(s, until),
    do: [until: until, deadline: until + s.margin, reason: nil, waited: nil]

  defp asked(s, question) do
    until = Question.reset(question)
    at = if until, do: until + s.margin, else: s.clock.() + s.check_wait
    [until: until, deadline: at, reason: Question.text(question), waited: nil]
  end

  # Move.tla's AnswerYes (F-1093): the yes goes to the account the question names and to no
  # other, and its room is read again now. With none the row waits on and says why.
  defp agreed(s, row, question, account, who) do
    with true <- (row.waited == nil and question["to"] == account) or {:refused, :settled},
         {:ok, start} <- request(s, row),
         :ok <- same_session(s, row, start),
         {:room, {:ok, to}} <- {:room, usable(s, account)} do
      copy = %{from: question["own"], why: question["why"]}
      {:noreply, s} = go(s, row, start, {to, copy, who}, nil)
      {:reply, {:ok, :resuming}, s}
    else
      {:room, {_refused, why}} ->
        write(s, row, reason: Question.text(Question.no_room(question, why)))
        {:reply, {:refused, {:no_room, account, why}}, s}

      refused ->
        {:reply, refused, s}
    end
  end

  # A waiting row's start goes on: it has its account and asks for its lease. `who` is the
  # person who said yes to another account than the main's own, or nil.
  defp go(s, row, start, {account, copy, who}, from) do
    # The call's time as `Starts.starting/2` stamps it, which the agent row's start is read by.
    now = System.os_time(:millisecond)
    fields = [status: "starting", account: account.name, called_at: now, deadline: deadline(s)]
    write(s, row, fields ++ [waited: who, reason: nil])
    start = Map.merge(start, %{account: account, copy: copy})
    leased(s, Starts.get(s.starts, row.id), start, from)
  end

  # A question is left also after a person's `wait`: only this frees the row for a home move.
  defp wait_answer(_s, %{waited: by}, question, choice, _who)
       when is_binary(by) and (question == nil or choice != "leave"),
       do: {:refused, :settled}

  defp wait_answer(s, row, _question, "wait", who) do
    write(s, row, waited: who)
    {:ok, :waiting}
  end

  defp wait_answer(s, row, _question, "leave", who) do
    write(s, row, status: "refused", reason: "left", waited: who)
    drop_brief(s, row)
    tell_later()
    {:ok, :left}
  end

  defp wait_answer(_s, _row, _question, _choice, _who), do: {:refused, {:bad, :choice}}

  # Limit.tla's StartAtReset (F-196): a waiting row, at its deadline (the reset plus the margin),
  # whether a person answered `wait` or not, picks its account again and asks for its lease
  # under its own request id; a newer limit makes it wait for that reset. Any other refusal
  # refuses the row; a read that failed decides nothing. A row that asks is taken at each pass.
  defp waits(s) do
    now = s.clock.()

    for row <- Starts.with_status(s.starts, s.host, "waiting"),
        {question, due?} <- [{Question.of(row), row.deadline <= now}],
        question != nil or due?,
        do: {row, question, due?}
  end

  defp waited(s, {row, nil, _due?}), do: repick(s, row, nil)

  # F-1093: the question ends with the main. Else its own account is read again, at its reset
  # for a limit; `due?` is its deadline passed.
  defp waited(s, {row, question, due?}) do
    agent = Agents.get(s.agents, row.name)

    cond do
      Agents.moving?(agent) ->
        s

      Agents.running?(agent) ->
        write(s, row, status: "running", account: agent.account, reason: nil)
        s

      agent == nil or Agents.ended?(agent) ->
        write(s, row, status: "refused", reason: "ended")
        s

      due? or Question.reset(question) == nil ->
        repick(s, row, question)

      true ->
        s
    end
  end

  defp repick(s, row, question) do
    with {:ok, start} <- request(s, row),
         {:ok, account, copy} <- again_account(s, row, start) do
      {:noreply, s} = go(s, row, start, {account, copy, nil}, nil)
      s
    else
      {:ask, new} -> ask_again(s, row, question, new)
      {_, _} = answer when question != nil -> waits_on(s, row, question, answer)
      {_, _} = answer -> not_picked(s, row, answer)
    end
  end

  # One question per refusal (`Move.tla`'s AskedOnce): answered `wait` or open, it stays as it
  # is while the own account is refused for the same reason.
  defp ask_again(s, row, question, new) do
    if question != nil and question["to"] != nil and question["why"] == new["why"],
      do: rest(s, row),
      else: rewait(s, row, asked(s, new))
  end

  # The own account refused and no other with room: a resume that asked waits on.
  defp waits_on(s, row, question, answer) do
    case answer do
      # The soonest reset may be another account's, which is no new refusal of its own.
      {:refused, {:allowance, until}} ->
        case usable(s, question["own"]) do
          {:refused, {:allowance, _own}} -> rewait(s, row, limited(s, until))
          {:refused, why} -> refused_still(s, row, question, why)
          _works_or_unknown -> rest(s, row)
        end

      {:refused, {:account, _own, why}} ->
        refused_still(s, row, question, why)

      {:refused, {:usage, :unread}} ->
        rest(s, row)

      {:unknown, _} ->
        rest(s, row)

      refused ->
        not_picked(s, row, refused)
    end
  end

  defp refused_still(s, row, question, why) do
    if Question.same?(question, why),
      do: rest(s, row),
      else: rewait(s, row, asked(s, Question.new(question["own"], why, nil, s.clock.())))
  end

  # Nothing changed: the row is read again after `check_wait:`, if no cue comes first.
  defp rest(s, row) do
    now = s.clock.()
    if row.deadline <= now, do: rewait(s, row, deadline: now + s.check_wait), else: s
  end

  defp rewait(s, row, fields) do
    write(s, row, fields)
    wake(s, Starts.get(s.starts, row.id))
    s
  end

  defp not_picked(s, row, answer) do
    case answer do
      {:refused, {:allowance, until}} ->
        rewait(s, row, limited(s, until))

      {:refused, {:usage, :unread}} ->
        again_or_refused(s, row)

      {:refused, why} ->
        refuse(s, row, why)
        s

      {:unknown, _} ->
        again_or_refused(s, row)
    end
  end

  # `Limit.tla`'s PickUnsure (F-932): a pick whose checks could not tell decides nothing, so the
  # row asks again at the next pass, until its bound. The bound is read from the row, which a
  # restart keeps. The row wakes once at its bound, so a quiet instance with no cue still gives
  # it up there.
  defp again_or_refused(s, row) do
    bound = row.deadline + s.check_wait

    cond do
      s.clock.() >= bound ->
        refuse(s, row, {:unchecked, bound})
        s

      Map.get(s.bounds, row.id) == bound ->
        s

      true ->
        wake(s, %{row | deadline: bound})
        %{s | bounds: Map.put(s.bounds, row.id, bound)}
    end
  end

  # The row's kept request with its project.
  defp request(s, row) do
    with {:ok, start} <- kept(row),
         {:ok, p} <- Map.fetch(s.projects, start.project) |> known(start.project),
         do: {:ok, Map.put(start, :p, p)}
  end

  # The row's kept request, or the row refused for it (F-390): a request that does not read is
  # never taken as one of nils, which would name a wrong cause.
  defp kept(row) do
    case Starts.request(row) do
      {:ok, start} ->
        {:ok, start}

      {:refused, why} ->
        Logger.warning("mains: start #{row.id}'s kept request is #{why}: the start is refused")
        {:refused, {:request, why}}
    end
  end

  # A start picks again and declares its agent row; a resume takes its row's account first, as
  # `resume_main/3` does, the agent row read now.
  defp again_account(s, row, %{resume: nil} = start) do
    with {:ok, account} <- pick(s, nil, model: newest(s, start.model)),
         {:ok, _} <- Sessions.declare(s.sessions, row.name, row.project),
         do: {:ok, account, nil}
  end

  defp again_account(s, row, start) do
    with :ok <- same_session(s, row, start),
         do: resume_account(s, Agents.get(s.agents, row.name))
  end

  # The main may still be resumed, with the conversation the waiting resume was asked for.
  defp same_session(s, row, start) do
    agent = Agents.get(s.agents, row.name)

    with :ok <- resumable(s, agent),
         true <- session_of(agent) == start.resume or {:refused, {:moved, session_of(agent)}},
         do: :ok
  end

  # Delegate.tla's StartTold, for a main start that waited at a limit: once its row leaves
  # `waiting` and its call, its sender is told by a notice under the row's key, which `Mailbox`
  # takes once; the mark is cleared after.
  defp tell_starts(s) do
    busy = MapSet.new(Map.values(s.calls) ++ Map.values(s.waiting), & &1.id)

    for row <- Starts.owed(s.starts, s.host),
        row.status not in ["waiting", "starting"],
        not MapSet.member?(busy, row.id),
        match?({:ok, _}, tell_start(s, row)),
        do: write(s, row, tell: nil)

    s
  end

  defp tell_start(s, row) do
    at = row.until |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    how = if row.resume, do: "resume", else: "start"

    head =
      "The #{how} of main session #{row.name}, which waited for a usage limit's reset at #{at}"

    # A start that did not happen wakes who asked for it (F-1033).
    {text, wake} =
      if row.status == "running",
        do: {head <> ", has started on #{row.account}.", :news},
        else: {head <> ", did not start: #{row.reason}.", true}

    key = "start:main:#{s.host}:#{row.id}:#{row.created_at}"
    opts = [key: key, kind: :notice, wake: wake, mode: :next_turn]
    Mailbox.notify(s.mailbox, row.tell, text, opts)
  end

  # Schedule.tla: the row is the lease's holder, written before the lease is asked for.
  defp leased(s, row, start, from) do
    case lease(s, row, start.account) do
      {:ok, _lease} ->
        begin(s, row, start, from)

      {:queued, %{id: request}} ->
        {:noreply, put_in(s.waiting[request], %{id: row.id, from: from, start: start})}

      not_granted ->
        {:noreply, refusing(s, row.id, {:lease, lease_refusal(not_granted)}, from)}
    end
  end

  # MainAnswers.tla's Refusal (F-945): a refusal of Mains' own is an answer to itself, as a call's
  # task gives one. Its write is then never behind an act outside, and a busy store keeps it.
  defp refusing(s, id, why, from) do
    ref = make_ref()
    send(self(), {ref, {:refused, why}})
    put_in(s.calls[ref], %{id: id, from: from})
  end

  # MainAnswers.tla's Busy (F-945): the write of an answer met a busy store and did nothing. The
  # start keeps its entry in `waiting` or `calls`, and the answer goes behind those that came
  # meanwhile. Each try waits the store's own bound, so this is no busy loop. The Scheduler's end
  # read first takes the wait, and the grant put back is then dropped.
  defp put_back(s, message) do
    send(self(), message)
    s
  end

  # The settle tells what is owed: one that meets a busy store is tried again by its timer.
  defp tell_later, do: GenServer.cast(self(), :settle)

  @impl true
  def handle_info(:read, s) do
    Process.send_after(self(), :read, s.interval)

    # Each project is a step (F-469): a busy store stops the read at the project it met and
    # keeps the tasks the projects before it started.
    {:noreply,
     Skip.tick(__MODULE__, s, fn s ->
       __MODULE__ |> Skip.steps(s, Map.keys(s.projects), &step(&2, &1)) |> elem(1)
     end)}
  end

  def handle_info(:declare, s), do: declare(s)
  def handle_info(:deadline, s), do: {:noreply, settle(s)}

  # The one more answer to a queued lease: the start goes on, or is refused.
  def handle_info({:lease, request, answer} = message, s) do
    case {Map.pop(s.waiting, request), answer} do
      {{nil, _}, _} ->
        {:noreply, s}

      {{%{id: id, from: from}, waiting}, {:refused, why}} ->
        {:noreply, refusing(%{s | waiting: waiting}, id, {:lease, why}, from)}

      {{%{id: id, from: from, start: start}, waiting}, {:ok, _lease}} ->
        # The call of Sessions starts now: its agent row is told from an earlier one by it.
        called = fn ->
          Starts.update(s.starts, id, called_at: s.clock.(), deadline: deadline(s))
          Starts.get(s.starts, id)
        end

        case Skip.write(__MODULE__, s, called) do
          {:ok, row} -> begin(%{s | waiting: waiting}, row, start, from)
          {:busy, s} -> {:noreply, put_back(s, message)}
        end
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{scheduler_ref: ref} = s) do
    s =
      Enum.reduce(Map.keys(s.waiting), s, fn request, s ->
        {:noreply, s} = handle_info({:lease, request, {:refused, :scheduler_ended}}, s)
        s
      end)

    {:noreply, s}
  end

  def handle_info({ref, answer} = message, s) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    cond do
      Map.has_key?(s.calls, ref) ->
        {%{id: id, from: from}, calls} = Map.pop(s.calls, ref)

        # The write first, then the reply: a busy store leaves both to the next try.
        case Skip.write(__MODULE__, s, fn -> answered(s, Starts.get(s.starts, id), answer) end) do
          {:ok, reply} ->
            tell_later()
            {:noreply, reply_to(from, reply, %{s | calls: calls})}

          {:busy, s} ->
            {:noreply, put_back(s, message)}
        end

      Map.has_key?(s.ends, ref) ->
        {from, ends} = Map.pop(s.ends, ref)
        {:noreply, reply_to(from, answer, %{s | ends: ends})}

      project = Enum.find_value(s.checkouts, fn {p, c} -> if c.task == ref, do: p end) ->
        # A read whose write meets a busy store is skipped (F-469): its task is done either
        # way, so the next `:read` starts another.
        s = put_in(s.checkouts[project].task, nil)
        {:noreply, Skip.tick(__MODULE__, s, &checked(&1, project, answer))}

      true ->
        {:noreply, s}
    end
  end

  defp reply_to(nil, _reply, s), do: s

  defp reply_to(from, reply, s) do
    GenServer.reply(from, reply)
    s
  end

  # -- The checkout ----------------------------------------------------------------------------

  # One task per project at a time: the clone when there is no checkout, else a read, which is
  # a pull when one is owed. The owed pull is cleared as its task starts (Checkout.tla's Fetch),
  # so a landing while it runs owes the next one.
  defp step(s, name) do
    c = s.checkouts[name]
    p = s.projects[name]

    cond do
      c.task != nil ->
        s

      # Checkout.tla's RenameOld: a checkout an earlier build made under the project's name
      # goes to its directory before anything clones one there (OneCheckout).
      old = old_checkout(s, p) ->
        case running_in(s, p, old) do
          [] ->
            s
            |> put(name, state: "renaming", reason: nil)
            |> run_task(name, false, fn -> rename(s, p, old) end)

          names ->
            held_rename(s, name, {:running, names})
        end

      not File.dir?(p.repo) and not c.owed ->
        s

      not File.dir?(p.repo) ->
        s
        |> put(name, state: "cloning", owed: true, reason: nil)
        |> run_task(name, false, fn -> clone(s, p) end)

      true ->
        run_task(s, name, c.owed, fn -> read(s, p, c.owed) end)
    end
  end

  # A task linked to Mains, as a worktree's in `Sessions`: its git commands run with the host's
  # reaper, so Mains' death ends them, and a restart finds only what is on disk.
  defp run_task(s, name, pulling?, fun) do
    task = Task.async(fun)

    put_in(s.checkouts[name], %{
      s.checkouts[name]
      | task: task.ref,
        owed: false,
        pulling: pulling?
    })
  end

  # A task's answer: the reading written, and the pull owed again when a reading held it back,
  # for the read after a person cleans the checkout. One a landing owed while the task ran goes
  # now. A clone or a pull that failed is a state a view shows: the next landing owes it again.
  defp checked(s, name, answer) do
    landed? = s.checkouts[name].owed
    s = put_in(s.checkouts[name].task, nil)

    s =
      case answer do
        # The read that follows at once says what the new checkout is.
        {:cloned, :ok} ->
          put_in(s.checkouts[name].owed, true)

        {:renamed, old} ->
          detail = %{from: old, to: s.projects[name].repo}
          record(s, "checkout:" <> name, :rename, :verified, detail: detail)
          put_in(s.checkouts[name], %{s.checkouts[name] | owed: true, held: nil})

        # The old checkout stays where it was, and the next read tries again.
        {:failed, {:rename, _} = reason} ->
          held_rename(s, name, reason)

        {:read, reading, pulled} ->
          held? = pulled not in [:none, :pulled]
          fields = [state: reading.state, branch: reading.branch, clean: reading.clean]
          fields = fields ++ [ahead: reading.ahead, behind: reading.behind, read_at: s.clock.()]
          fields = if pulled == :pulled, do: fields ++ [pulled_at: s.clock.()], else: fields
          reason = if held?, do: Store.text(pulled), else: nil
          s = put_in(s.checkouts[name].owed, landed? or held?)
          put(s, name, fields ++ [reason: reason, owed: landed? or held?])

        # A lock is a person's to clear: the pull stays owed, as one a reading held back does,
        # and the read after they clear it pulls (F-143). Nothing here removes it.
        {:failed, reason} ->
          state =
            if File.dir?(s.projects[name].repo),
              do: Checkout.failed_state(reason),
              else: "absent"

          owed? = landed? or (state == "locked" and s.checkouts[name].pulling)
          s = put_in(s.checkouts[name].owed, owed?)
          put(s, name, state: state, reason: Store.text(reason), owed: owed?)
      end

    # A new checkout is read, and pulled, at once.
    if landed? or match?({tag, _} when tag in [:cloned, :renamed], answer),
      do: step(s, name),
      else: s
  end

  # -- A checkout an earlier build named by its project (F-156) ---------------------------------

  # Its path, when the project's checkout is not made yet and a checkout under the project's
  # name is, which is no other project's directory.
  defp old_checkout(s, p) do
    old = Checkout.path(s.home, p.name)
    others = for {_, q} <- s.projects, do: q.repo

    if p.name != p.dir and old not in others and File.dir?(old) and not File.exists?(p.repo),
      do: old
  end

  # The agents whose process may live in the project's checkout or its worktrees: a rename
  # under them would move their files away (Checkout.tla's RenameOld guard).
  defp running_in(s, p, old) do
    for row <- Agents.not_free(s.agents), row.project == p.name or row.cwd == old, do: row.name
  end

  defp held_rename(s, name, reason) do
    s = put(s, name, state: "old", reason: Store.text(reason))

    if s.checkouts[name].held == reason do
      s
    else
      record(s, "checkout:" <> name, :rename, :failed, reason: reason)
      put_in(s.checkouts[name].held, reason)
    end
  end

  # Each account's conversations and the home's memory of the old path go to the new one's,
  # entry by entry and never over one, then the checkout itself, last, so a restart part way
  # finds it still at its old path and does the rest; then its worktrees' links.
  defp rename(s, p, old) do
    with {:ok, moves} <- Rename.moves(s.home, account_dirs(s), old, p.repo),
         :ok <- Rename.move_all(moves),
         :ok <- File.rename(old, p.repo) |> io(:rename),
         :ok <- repair(s, p) do
      {:renamed, old}
    else
      {_, reason} -> {:failed, {:rename, reason}}
    end
  end

  defp account_dirs(s) do
    for name <- s.accounts.names, {:ok, dir} <- [Accounts.config_dir(s.accounts, name)], do: dir
  end

  # A worktree whose `.git` names the checkout's git directory at a path gone (a rename, or one
  # a restart cut before its repair) is linked again (`Checkout.tla`'s Repair).
  defp repair(s, p) do
    case Rename.stale_worktrees(p.repo) do
      [] ->
        :ok

      paths ->
        case git(s, p, {:repair, p.repo, paths}, @git) do
          {:ok, _} -> :ok
          other -> other
        end
    end
  end

  defp put(s, name, fields) do
    p = s.projects[name]
    id = Table.put(s.db, s.host, name, [path: p.repo, trunk: p.trunk] ++ fields)
    announce(s, id)
    s
  end

  # Checkout.tla's CloneStart, CloneDone and Rename: under a temporary name, then renamed whole.
  defp clone(s, p) do
    tmp = Checkout.clone_path(s.home, p.name)

    with :ok <- File.mkdir_p(Path.dirname(tmp)) |> io(:mkdir),
         {:ok, _} <- File.rm_rf(tmp) |> io(:rm),
         {:ok, _} <- git(s, p, {:clone, p.origin, p.trunk, tmp}, s.clone_timeout),
         {:ok, _} <- git(s, p, {:head, tmp, p.trunk}, @git),
         :ok <- File.rename(tmp, p.repo) |> io(:rename) do
      {:cloned, :ok}
    else
      {_, reason} -> {:failed, {:clone, reason}}
    end
  end

  defp io(:ok, _what), do: :ok
  defp io({:ok, _} = ok, _what), do: ok
  defp io({:error, reason}, what), do: {:refused, {what, reason}}
  defp io({:error, reason, _file}, what), do: {:refused, {what, reason}}

  # A read, and when a pull is owed (Fetch, Check, Merge): only from a clean checkout on trunk
  # that is not ahead, read before the fetch and again after it; git's `--ff-only` refuses a
  # local commit, and an edit made since that it would overwrite, and carries any other.
  # First of all, its origin: a directory of another origin is never repaired, read or pulled.
  defp read(s, p, owed?) do
    with :ok <- origin(s, p) |> failed_as_is(),
         :ok <- repair(s, p) |> failed(:repair),
         {:ok, first} <- reading(s, p) do
      cond do
        not owed? ->
          {:read, first, :none}

        not Checkout.pullable?(first) ->
          {:read, first, {:held, first.state}}

        true ->
          with {:ok, _} <- git(s, p, {:fetch, p.repo, p.trunk}, @fetch),
               {:ok, fetched} <- reading(s, p),
               {:ok, pulled} <- merge(s, p, fetched) do
            pulled
          else
            {_, reason} -> {:failed, {:pull, reason}}
          end
      end
    end
  end

  defp failed(:ok, _what), do: :ok
  defp failed({_, reason}, what), do: {:failed, {what, reason}}

  defp failed_as_is(:ok), do: :ok
  defp failed_as_is({_, reason}), do: {:failed, reason}

  # F-229 (`Checkout.tla`'s OriginOK): the directory at the project's path is taken as its
  # checkout only when its `origin` is the project's. Another is a person's to decide: the
  # framework never clones over it or changes it. `{:origin_mismatch, path, found}`, `found`
  # nil when it names no origin.
  defp origin(s, p) do
    found =
      case git(s, p, {:origin, p.repo}, @git) do
        {:ok, out} -> {:ok, String.trim(out)}
        {:refused, {:git, 1, _}} -> {:ok, nil}
        other -> other
      end

    case found do
      {:ok, url} ->
        if Checkout.same_origin?(p.origin, url),
          do: :ok,
          else: {:refused, {:origin_mismatch, p.repo, url}}

      {_, reason} ->
        {:refused, {:origin, reason}}
    end
  end

  defp merge(_s, _p, %{state: "ready"} = r), do: {:ok, {:read, r, :pulled}}

  defp merge(_s, _p, %{state: state} = r) when state != "behind",
    do: {:ok, {:read, r, {:held, state}}}

  defp merge(s, p, _behind) do
    merged = git(s, p, {:merge, p.repo, p.trunk}, @git)

    with {:ok, after_merge} <- reading(s, p) do
      case merged do
        {:ok, _} -> {:ok, {:read, after_merge, :pulled}}
        {_, reason} -> {:ok, {:read, after_merge, {:merge, reason}}}
      end
    end
  end

  defp reading(s, p) do
    branch =
      case git(s, p, {:branch, p.repo}, @git) do
        {:ok, out} -> out
        {:refused, {:git, 1, _}} -> nil
        other -> other
      end

    with b when is_binary(b) or is_nil(b) <- branch,
         {:ok, status} <- git(s, p, {:status, p.repo}, @git),
         {:ok, counts} <- git(s, p, {:counts, p.repo, p.trunk}, @git),
         %{} = r <- Checkout.reading(p.trunk, b, status, counts) do
      # git's own lock, which a cut command leaves: a read may still pass, a merge never does.
      # Read, never removed: a person clears it (F-143).
      if File.exists?(Checkout.lock_path(p.repo)),
        do: {:ok, %{r | state: "locked"}},
        else: {:ok, r}
    else
      {_, reason} -> {:failed, {:read, reason}}
    end
  end

  # git under `env -i` with the project's environment, so nothing of the framework's own
  # environment reaches the repository; with the host's reaper. The clone and the fetch reach
  # the remote, so a credential no helper answers fails them at once, never waits on a prompt.
  defp git(s, p, command, timeout) do
    env =
      if Checkout.remote?(command), do: Worktree.remote_env_args(p), else: Worktree.env_args(p)

    args = env ++ [s.run.git | Checkout.git(command)]

    case Shell.run(s.run.host, s.run.env, args, timeout: timeout, reaper: s.run.reaper) do
      {:ok, %{status: 0, output: out}} -> {:ok, out}
      {:ok, %{status: status, output: out}} -> {:refused, {:git, status, tail(out)}}
      other -> other
    end
  end

  defp tail(out), do: String.slice(out, -min(String.length(out), 200), 200)

  # -- A start ---------------------------------------------------------------------------------

  defp name_ok(s, name) do
    cond do
      name in s.reserved ->
        {:refused, {:running, name}}

      # The room the home leaves for its socket (`Config.name_room/1`, F-172).
      (is_binary(name) and s.name_room) && byte_size(name) > s.name_room ->
        {:refused, {:bad, :name, {:longer_than, s.name_room}}}

      not Worktree.name?(name) ->
        {:refused, {:bad, :name}}

      true ->
        :ok
    end
  end

  defp known(:error, project), do: {:refused, {:unknown_project, project}}
  defp known(ok, _project), do: ok

  # Only the rename puts a checkout at its path, so one there is whole (`WholeCheckout`); and
  # it is the project's own only when its origin is (F-229), read now, not from the last read,
  # so a start right after Mains' own start never runs in another origin's clone.
  defp made(s, project) do
    p = s.projects[project]

    cond do
      File.dir?(p.repo) -> origin(s, p)
      row = Table.get(s.db, s.host, project) -> {:refused, {:checkout, row.state}}
      true -> {:refused, {:checkout, "absent"}}
    end
  end

  # A name is free for a new main session when no agent row has it, or a declared one of this
  # project never started since, or one of this project whose start never ran (stopped or
  # refused with no session id: nothing to resume, F-151), and no start of it is under way here.
  defp free(s, project, name) do
    agent = Agents.get(s.agents, name)
    starting = Enum.any?(Starts.starting_rows(s.starts, s.host), &(&1.name == name))

    cond do
      starting -> {:refused, {:running, name}}
      agent == nil -> :ok
      agent.project != project -> {:refused, {:running, name}}
      Agents.declared?(agent) -> :ok
      agent.status in ["stopped", "refused"] and session_of(agent) == nil -> :ok
      true -> {:refused, {:running, name}}
    end
  end

  defp brief_ok(nil), do: :ok

  defp brief_ok(brief) when is_binary(brief) and brief != "", do: :ok

  defp brief_ok(_brief), do: {:refused, {:bad, :brief}}

  defp model_ok(nil), do: :ok
  defp model_ok(model) when is_binary(model) and model != "", do: :ok
  defp model_ok(_model), do: {:refused, {:bad, :model}}

  # F-357: one of the levels `claude --effort` takes, or none.
  defp effort_ok(nil), do: :ok

  defp effort_ok(effort),
    do: if(effort in ClaudeCLI.efforts(), do: :ok, else: {:refused, {:bad, :effort}})

  defp title_ok(nil), do: :ok

  defp title_ok(title) do
    with {:ok, _} <- ClaudeCLI.title(title), do: :ok
  end

  # A main session whose process ended, with a session to resume (fix_check/2, what its fix
  # state says), not moving, and no start of it under way.
  defp resumable(_s, nil), do: {:refused, :no_session}
  defp resumable(_s, %{kind: kind}) when kind != "main", do: {:refused, {:not_main, kind}}

  defp resumable(s, agent) do
    cond do
      Enum.any?(Starts.starting_rows(s.starts, s.host), &(&1.name == agent.name)) ->
        {:refused, {:running, agent.name}}

      Agents.moving?(agent) ->
        {:refused, {:not_stopped, agent.status}}

      true ->
        state = Map.put(agent, :session_id, session_of(agent))
        with :ok <- fix_check(:resume, state), do: transcript_here(s, agent)
    end
  end

  # F-692: a row a refused resume left is taken up only where its conversation is, the account
  # it names. A stopped row's account is the one its process ran on.
  defp transcript_here(s, %{status: "refused", account: account} = agent) do
    with {:ok, dir} <- Accounts.config_dir(s.accounts, account),
         true <- Transcripts.present?(dir, agent.cwd, session_of(agent)) do
      :ok
    else
      _ -> {:refused, {:no_transcript, account}}
    end
  end

  defp transcript_here(_s, _agent), do: :ok

  # F-177: a conversation lives only in the account it ran on or was imported into, so a
  # resume runs on its row's account (`Move.tla`'s ResumeHere). One refused there asks for the
  # picked account among those not refused (Asked, F-1093), and never goes there by itself.
  defp resume_account(s, %{account: own}) do
    case usable(s, own) do
      {:ok, account} ->
        {:ok, account, nil}

      # Every usable account limited is a wait for the soonest reset (F-196), its own among them.
      {:refused, why} ->
        case for(n <- s.accounts.names, n != own, match?({:ok, _}, usable(s, n)), do: n) do
          [] ->
            no_other(own, why)

          others ->
            case pick(s, others) do
              {:ok, account} -> {:ask, Question.new(own, why, account.name, s.clock.())}
              {:refused, {:allowance, at}} -> {:refused, {:allowance, soonest(at, why)}}
              refused -> refused
            end
        end

      # A login check that could not tell is no refusal: the conversation stays where it is,
      # and the resume says why it did not go (F-181).
      {:unknown, why} ->
        {:unknown, {:account, own, why}}
    end
  end

  # Move.tla's Named (F-1093): the account a person named, and no other.
  defp named_account(s, %{account: own}, name) do
    case usable(s, name) do
      {:ok, account} -> {:ok, account, if(name != own, do: %{from: own, why: :named})}
      {outcome, why} -> {outcome, {:account, name, why}}
    end
  end

  defp no_other(_own, {:allowance, _} = why), do: {:refused, why}
  defp no_other(own, why), do: {:refused, {:account, own, why}}

  defp soonest(at, {:allowance, own_at}), do: min(at, own_at)
  defp soonest(at, _why), do: at

  # An account a launch may run on now: prepared, logged in (`claude auth status`, by
  # `usable:`), and with room in both windows and no limit, as the Scheduler's gate reads them.
  defp usable(s, name) do
    with {:ok, account} <- launchable(s, name),
         :room <- s.allowance.(name) do
      {:ok, account}
    else
      {:spent, retry_at} -> {:refused, {:allowance, retry_at}}
      refused -> refused
    end
  end

  defp launchable(s, name), do: s.usable.(name)

  # F-181: new work picks among the usable accounts, by `Usage.pick/4`.
  # F-564: `opts` names the start's `model:` (nil: every model limit counts).
  defp pick(s, among, opts \\ []) do
    with {:ok, %{readings: readings}} <- Usage.readings(s.usage, timeout: @step),
         {:ok, name} <-
           Usage.pick(
             readings,
             among || s.accounts.names,
             div(s.clock.(), 1000),
             [usable: &launchable(s, &1)] ++ opts
           ) do
      Accounts.ready(s.accounts, name)
    else
      :unread -> {:refused, {:usage, :unread}}
      other -> other
    end
  end

  defp lease(%{scheduler: nil}, _row, _account), do: {:ok, nil}

  defp lease(s, row, account) do
    key = Work.key(s.host, row.id)

    Scheduler.request(s.scheduler, %{
      # The row's start time too: a table made anew numbers its rows from 1 again.
      id: "main:#{key}:#{row.created_at}",
      class: :main,
      module: row.project,
      account: account.name,
      units: s.lease,
      holder: {"main", key}
    })
  end

  defp lease_refusal({:refused, why}), do: why
  defp lease_refusal({:unknown, why}), do: {:unknown, why}

  # With its lease: the brief stored from its sender, marked by launch, and carried by the
  # start as its first message; Sessions starts the session in the checkout.
  defp begin(s, row, start, from) do
    with :ok <- brief(s, row, start),
         {:ok, launched} <- launch_first(s, row, start) do
      # The project's checkout is the one the app configured: the operator's rule trusts it,
      # so its trust and imports dialogs are the framework's to press (F-286, F-313).
      launch = [role: :parent, kind: :main, cwd: start.p.repo, project: row.project]
      launch = launch ++ [trusted: :checkout]
      launch = launch ++ (s.launch |> launch_model(start) |> launch_effort(start))
      launch = if launched, do: launch ++ [prompt: launched.text], else: launch
      # A start that names no metadata, and a resume, keep the row's (`Sessions.start/5`).
      launch = if start[:meta], do: launch ++ [meta: start.meta], else: launch
      # A start or resume that names no title keeps the row's, as its metadata.
      launch = if start[:title], do: launch ++ [title: start.title], else: launch
      {sessions, mailbox, mcp} = {s.sessions, s.mailbox, s.mcp}
      copy = copy(s, row, start)

      # The config is made in the task: the embedding app's `issue` may call a part that waits.
      # A resume on another account than its row's copies the conversation there first.
      task =
        Task.async(fn ->
          answer =
            with :ok <- copy.(),
                 {:ok, config} <- mcp.(row.name) do
              launch = if config, do: launch ++ [mcp: config], else: launch
              session(sessions, row, start, launch)
            end

          if launched, do: Mailbox.launched(mailbox, launched.id, answer)
          answer
        end)

      {:noreply, put_in(s.calls[task.ref], %{id: row.id, from: from})}
    else
      not_started -> {:noreply, refusing(s, row.id, not_started, from)}
    end
  end

  # The resume's conversation, from its row's account to the one it resumes on, as the Mover
  # copies a move's (`Move.tla`'s ResumeCopy): the row's process is gone, so it is final. The
  # copy is an act in `Acts`; refused, the row stays on its account (CopyRefused).
  defp copy(s, row, %{copy: %{from: from, why: why}} = start) do
    {accounts, rec, to} = {s.accounts, Map.take(s, [:acts, :host]), start.account.name}

    fn ->
      copied =
        with {:ok, source} <- Accounts.config_dir(accounts, from),
             {:ok, target} <- Accounts.config_dir(accounts, to),
             do: Transcripts.Copy.copy(source, target, start.p.repo, start.resume)

      detail = %{from: from, to: to, session_id: start.resume, because: why}

      case copied do
        :ok ->
          record(rec, "agent:" <> row.name, :copy, :verified, detail: detail)
          :ok

        {:refused, reason} ->
          record(rec, "agent:" <> row.name, :copy, :failed, detail: detail, reason: reason)
          {:refused, {:copy, reason}}
      end
    end
  end

  defp copy(_s, _row, _start), do: fn -> :ok end

  defp brief(_s, %{brief_uuid: nil}, _start), do: :ok

  defp brief(s, row, start) do
    case Mailbox.brief(s.mailbox, start.from, row.name, start.brief, row.brief_uuid) do
      {:ok, _} -> :ok
      other -> {:brief, other}
    end
  end

  # The call carries the caller's deadline, the row's less the slack (F-166's new-1, F-172), as
  # `Delegates`' does (`Delegate.tla`'s Called, CallerLate, TakeStale): `settle/1` reads an
  # absent agent row at the row's deadline as a call that never reached `Sessions`, so a
  # request still in `Sessions`' queue by then must be refused there, not started under a row
  # `Mains` refused.
  defp session(sessions, row, %{resume: nil} = start, launch) do
    opts = [timeout: @call, caller_deadline: row.deadline - @slack]
    Sessions.start(sessions, row.name, start.account, launch, opts)
  end

  defp session(sessions, row, start, launch) do
    opts = [timeout: @call, caller_deadline: row.deadline - @slack]
    Sessions.resume(sessions, row.name, start.account, start.resume, launch, opts)
  end

  # The model a stored name launches on (F-1054): a start kept at a limit, or a row's own.
  defp newest(s, model), do: ClaudeCLI.newest(model, s.replaced_models)

  # The model the caller names (F-141's new-8), else the app's; a resume that names none runs
  # the one its row keeps, as a move's resume does; a row that keeps none (an imported
  # conversation's, F-156) runs the app's.
  defp launch_model(launch, %{model: model}) when is_binary(model),
    do: Keyword.put(launch, :model, model)

  defp launch_model(launch, %{resume: resume, kept: kept})
       when is_binary(resume) and is_binary(kept),
       do: Keyword.delete(launch, :model)

  defp launch_model(launch, _start), do: launch

  # The effort the caller names (F-357), as the model is: a resume that names none runs the one
  # its row keeps (`Sessions` takes it again), and a start that names none the app's, if any.
  defp launch_effort(launch, %{effort: effort}) when is_binary(effort),
    do: Keyword.put(launch, :effort, effort)

  defp launch_effort(launch, %{resume: resume, kept_effort: kept})
       when is_binary(resume) and is_binary(kept),
       do: Keyword.delete(launch, :effort)

  defp launch_effort(launch, _start), do: launch

  # A resume carries no brief: what is queued to it goes in by its waiter once it runs.
  defp launch_first(_s, _row, %{resume: resume}) when is_binary(resume), do: {:ok, nil}

  defp launch_first(s, row, _start) do
    case Mailbox.launch(s.mailbox, row.name, row.deadline) do
      {:ok, %{id: _, text: _} = launched} ->
        {:ok, launched}

      {:ok, :none} ->
        {:ok, nil}

      # F-284: the call gave up, and Mailbox may make the mark after all. Nothing starts, so the
      # mark is undone; Mailbox takes this call after that one, and the refusal's settle of the
      # brief after this one.
      {:unknown, _} = unknown ->
        Mailbox.launch_lost(s.mailbox, row.name, row.deadline)
        {:launch, unknown}

      other ->
        {:launch, other}
    end
  end

  # The call's answer moves the row once: running, or refused; an unknown one (a dialog that
  # waits on a person) leaves it starting for the agent row to settle.
  defp answered(s, row, {:ok, %{session_id: sid}}) do
    write(s, row, status: "running", reason: nil)
    {:ok, %{name: row.name, account: row.account, session_id: sid}}
  end

  defp answered(s, row, {:refused, why}), do: refuse(s, row, why)

  # MainAnswers.tla's BusyMeansNothing (F-945): `Sessions` made nothing, so nothing of the start
  # stays either. Its row is refused and its lease goes with it, and the caller may ask again.
  defp answered(s, row, {:unknown, :store_busy} = busy) do
    refuse(s, row, :store_busy)
    busy
  end

  defp answered(s, row, {:unknown, why} = unknown) do
    write(s, row, reason: why)
    wake(s, row)
    unknown
  end

  # A refused start's brief never goes in (F-141's new-4): its one row is settled, and other
  # rows to the name stay queued for its next start.
  defp refuse(s, row, why) do
    write(s, row, status: "refused", reason: why)
    drop_brief(s, row)
    {:refused, why}
  end

  defp drop_brief(_s, %{brief_uuid: nil}), do: :ok
  defp drop_brief(s, row), do: Mailbox.settle_row(s.mailbox, row.brief_uuid)

  # A start with no call under way here, read again: by the agent row of its call once that row
  # is settled; with none by its deadline, the call never reached Sessions.
  # Each due wait is a step (F-469): a busy store stops the settle there and keeps the starts
  # the waits before it began. The rows' own writes change no state here.
  defp settle(s) do
    case Skip.steps(__MODULE__, s, waits(s), &waited(&2, &1)) do
      {:ok, s} -> __MODULE__ |> Skip.write(s, fn -> settle_rows(s) end) |> elem(1)
      {:busy, s} -> s
    end
  end

  defp settle_rows(s) do
    busy = MapSet.new(Map.values(s.calls) ++ Map.values(s.waiting), & &1.id)

    for row <- Starts.starting_rows(s.starts, s.host), not MapSet.member?(busy, row.id) do
      agent = Agents.get(s.agents, row.name)
      since? = Agents.since?(agent, row.called_at) and not Agents.declared?(agent)

      cond do
        since? and Agents.running?(agent) ->
          write(s, row, status: "running", reason: nil)

        since? and Agents.free?(agent) ->
          write(s, row, status: "refused", reason: agent.status)
          drop_brief(s, row)

        not since? and s.clock.() >= row.deadline ->
          write(s, row, status: "refused", reason: :interrupted)
          drop_brief(s, row)

        true ->
          :ok
      end
    end

    tell_starts(s)
  end

  defp deadline(s), do: s.clock.() + Sessions.start_wait(@call, nil) + @slack

  # One wake at a start's deadline, when a cut call may be settled; not a poll.
  defp wake(s, row),
    do: Process.send_after(self(), :deadline, max(row.deadline - s.clock.(), 0))

  defp write(s, row, fields) do
    Starts.update(s.starts, row.id, fields)
    announce(s, row.id)
  end

  defp announce(s, id), do: s.notify.(%{topic: "mains:#{s.host}", ids: [id]})
end
