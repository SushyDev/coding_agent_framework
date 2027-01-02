defmodule CodingAgentFramework.Sessions.Table do
  @moduledoc """
  `agents`: the agent row, one per agent on a host, a main session or a delegate, keyed by
  `{host, name}` (`docs/design.md`, "The parts"). The name is the session's name, its tmux
  session's and its dtach socket's.

  `Sessions` is the one writer. Other parts read the rows only through
  `CodingAgentFramework.Sessions.Agents`, which answers what a status means, so no part outside
  `Sessions` names one.

  `kind` is `main` or `delegate`, the agent's place in the tree; `parent` is a delegate's main
  session (nil for a main session); `project` the project it works on. `role` is how it runs
  (`parent`, Claude Code's terminal interface, or `delegate`, headless). `status` is one of
  `statuses/0`: `declared` (a main session the embedding app named, with no process yet),
  `starting`, `dialog` (an interactive start on a startup dialog, waiting on a person, F-140),
  `running`, `stopping`, `stopped`, `refused`, `unknown`, `orphan` (a live socket
  with no session file past the start's deadline, or a dead socket whose file names a live
  process, `unheld`, for `Recoveries`) and `ended` (a delegate done for good: its report went in
  and no process of it runs again). `reason` says why a row is refused, unknown or orphan, or
  why a stop is late (`no_exit`), is a person's end that a restart cut past its deadline
  (`end_cut`, F-951), or is not done at its deadline though its process is gone
  (`socket_live`; `left`, its scope still holds processes it started, F-1016). `deadline` is the current start's or stop's deadline in wall-clock
  milliseconds, so a restart does not move it. A start in a worktree keeps its project's `repo`
  and its `branch`, with `cwd` the worktree's path, and `worktree` says what the start did with
  it (`added`, `reused`), then `kept` once its agent ended (F-640): the tree stays until its
  main releases it, and `released_at` is that release's wall-clock time, NULL until then.
  `options` is the agent's own launch options as JSON (`ClaudeCLI.Options.encode/1`), or NULL
  for none. `model` is the model the start launched (`--model`), or NULL when its launch named
  none; a resume whose launch names none takes it again, as it takes `options`, so a move or a
  recovery gives the same launch (F-133's new-3). `effort` is the level the session runs at, as
  far as the framework read it (`ClaudeCLI.efforts/0`), and `effort_source` says where from
  (F-347): `launch`, the `--effort` its start or resume launched, a main session's and a
  delegate's alike; `status_line`, the newest status line reading of a running interactive
  session (`Registry`'s `line_effort`), which shows the level Claude Code runs at when the launch
  named none and after an `/effort` in the session; or NULL for both, a launch that named none
  and no reading yet (and every row an earlier build wrote). A headless delegate draws no status
  line, so its row keeps the launch's. A resume whose launch names none takes the row's effort
  again, as it takes the model, and one that names another writes that one (F-346); either way
  its source is `launch` again until a new reading. `release` is the Claude Code release an
  interactive start launched, as its `--version` reads, or NULL when it was not read. `claude`
  is the path of the program the start launched, by which a release not read is read again
  after the start's call (F-424), or NULL for a launch that named none. `mcp` is the JSON list
  of the MCP config files the last start or resume named (`ClaudeCLI.mcp_configs/2`), or NULL
  for a row written before they were kept (F-781c). `expects` is what a headless start's or
  resume's first init should show, as JSON (F-893): `start_hook`, whether its settings have a
  `SessionStart` hook that runs at every start, and `servers`, the names in its MCP config
  files, both as the files were then. It is NULL when they did not read, for an interactive
  session, and on a row an earlier build wrote: nothing is expected of that start. On a release
  whose start lines were not recorded, `unchecked` names that release, and `missing` what its
  first init lacked, or null (`Sessions.StartCheck`). `title`
  is a main session's display title, which its launch gives `--name` and `--remote-control` in
  the name's place, or NULL for none (the name then); the name stays its address (F-275).
  `session_name` and `name_source` are the `name` and `nameSource` of the session file of the
  row's running interactive process, as Claude Code wrote them (F-427b): the launch's `--name`,
  another when a live session held that one (`collision`), or a person's `/rename` (`user`).
  NULL until a read finds the file, and again at each start. A main session's `title` follows
  `session_name`, so a resume launches under the name Claude Code shows.
  `trust` is the operator's rule that trusts the start's folder (F-286): `worktree` (a worktree
  the start made) or `checkout` (a main session's configured checkout), or NULL: the folder's
  trust dialog is then a person's.
  `dialog` is the startup dialog the start's pane shows, or showed last, as JSON (`kind`,
  `options`, `selected`, the imports dialog's `paths` and `shortened`, and an added directory's `paths`), and `answers` each
  kind's answer as JSON (`kind => {label, mark, act, cleared}`, `mark` one of `pressing`, `sent`,
  `unknown`, `cut` and `cleared`, F-144); both NULL until a start meets a dialog
  (`CodingAgentFramework.Sessions.Dialog`).

  **A move** (F-133, `Mover`): `move` is the move's phase (`draining`, `stopping`, `copying`,
  `resuming`), NULL when no move is under way; `move_from` and `move_to` the accounts it goes
  between, `move_act` its row in `Acts`, and `move_deadline` (wall-clock ms) when a move not yet
  past its stop is given up, and from the phase `resuming` on, the resume's own deadline
  (F-211). A start writes none of them, so a move's resume keeps them. `move_waits` is what
  the drain waits on, as JSON (F-690, `Sessions.Agents.move/1`): the drain's bound, its
  blockers as last read and when the move escalated. `move_program` (F-788) marks a refresh,
  a move to a new program on the same account, as JSON: the `old` release, model and effort and
  the `new` release and model, written before its stop, and later its launch time and its first
  failure. A row without it is an account move. A refresh's phases are `stopping`, `verifying`
  and `returning`.

  **An end** (F-143's new-4): `end_asked` is when a main session's end (`Sessions.end_main/3`)
  asked its stop, wall-clock ms, NULL otherwise; a stop of it that answered unknown leaves it,
  so the settle ends the row once its process is gone. `ended_at` is when the row became done
  (`refused` or `ended`, `done/0`), wall-clock ms: the write that first gives it a done status
  stamps it, a later write keeps it, and a status not done or a new start clears it. So a part
  that asks what came after the end (`Mailbox`, a later start's brief) reads the end itself,
  never `updated_at`, which every write moves (F-165). `open/1` gives a done row of an earlier
  file, which has none, its `updated_at`.

  **A usage limit** (F-185; `docs/design.md`, "Usage limits"; `model/tla/Limit.tla`):
  `usage_limit` is the limit the agent's last turn ended at, as JSON
  (`CodingAgentFramework.Sessions.Agents.limit/1`), NULL when none: its reset `until` (Unix
  seconds), its `window`, the `line` it was read from, and the remedy's phase `step`, so a
  restart reads it again. A start writes none of it, so a resume that carries the word to go on
  keeps it until a turn runs after the limit. It names the session and account it was read
  from (`session`, `read_on`, F-498): a start under a new session id, or a resume or move onto
  another account, leaves it read as no limit (`Sessions.Limit.belongs?/2`), and the healer
  clears it.

  **A main's share prompt** (F-1089; `model/tla/Share.tla`): `share_ask` is, as JSON, whether the
  main may leave each account at its weekly share (`CodingAgentFramework.Sessions.Share`), NULL
  when it was never asked. A start writes none of it, so the prompt outlives a restart.

  **A compaction** (F-884; `model/tla/Compaction.tla`): `compacting` is the compaction an
  interactive session's pane was last read in, as JSON (`Sessions.Compaction`), NULL when none.
  It names the start it was read of, so a later one reads none.

  **A side question of the framework's own** (F-1105; `model/tla/Aside.tla`): `aside` says, as JSON,
  that the panel over an interactive session is the framework's, and until when
  (`CodingAgentFramework.Sessions.Agents.aside/2`), NULL when none. It names its start too.

  **The app's metadata** (F-154): `meta` is a map of the embedding app's own keys as JSON
  (`meta_text/1`), given at a start (`Sessions.start/5`'s `meta:`) or set since
  (`Sessions.put_meta/4`), NULL for none. The app reads it back through
  `CodingAgentFramework.Sessions.Agents.meta/1`; the framework reads two keys alone, a
  delegate's `feature` and `role`, whose start moves a feature record (`Records`, F-431).

  **The declared settings of the start** (F-895): `launch_settings` is, as JSON, what the
  settings file the start named holds of the declaration (`t:Accounts.launched/0`), read by
  `CodingAgentFramework.Sessions.Agents.launch_settings/1`. It never holds `permissions`,
  `hooks`, `env` or `autoMode`, nor the value of an agent's own option: those may be private. Every start and resume writes it anew, in the row's
  own write, before the process runs. NULL on a row an earlier build started.

  **The order of the start** (F-891; `model/tla/StartLink.tla`, rule 2): `start_order` is the key of
  the order that the row's start or resume carries out, on a host whose agents another host
  starts (`Sessions.start/5`'s `order:`). NULL for a start that no order asked for.

  **The accounts of the conversation** (F-1066): `ran_on` is the JSON list of the accounts that the
  row's conversation was launched on, its first one first. A start writes its own account, and a
  resume adds the one it launches on (`ran_on/2`). NULL on a row an earlier build wrote: the
  row's own account then, unless `Sessions`' `ran_on:` names others at a start of the app.

  **Indexes.** Nothing is pruned (an ended delegate keeps its row), so each hot read has one:
  by name (the unique key), by status (each settle), by cwd (a start's check that no other
  process holds it), by parent (a parent's delegates), by move (the moves under way) and by
  session id (an app's read of its record's agent, `by/3`). A read by a `meta` key has none:
  its keys are the app's, so it reads the host's rows in SQLite and answers only the matches.

  **Migration** (F-129): a file an earlier build made has `held_sessions`, with no kind, parent
  or project. `open/1` takes its rows into `agents`, ids kept, each of kind `delegate` when it
  ran as one and `main` otherwise, then drops it, in one transaction, so a second open takes
  nothing. A delegate's parent and project come from `Delegates`, which hands them over
  (`Sessions.adopt_tree/3`).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> {:ok, db} = CodingAgentFramework.Sessions.Table.open(path)
      iex> CodingAgentFramework.Sessions.Table.get(db, "laptop", "alpha")
      nil
  """

  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Clock

  @columns ~w(id host name kind parent project socket account role cwd resume status reason
              viewer pid session_id proc_start started_at updated_at deadline repo branch
              worktree options model release move move_from move_to move_act move_deadline
              dialog answers end_asked ended_at meta usage_limit menu title trust effort
              effort_source model_id claude session_name name_source unreadable logged_out
              released_at move_waits mcp move_program launch_settings expects compacting
              start_order ran_on share_ask aside)a

  # What a feed of agents sends (F-755), so a write that changes none of it stamps nothing. Left
  # out: `id`, the key; `updated_at`, the last write's time; `proc_start`, which only tells one
  # process of a pid from another and moves with `pid`; `launch_settings`, evidence that only
  # the framework reads; `start_order`, a key that only a node reads; `ran_on`, which only a
  # launch reads; `share_ask`, which only this host's `Prompts` and `Limits` read.
  @fed @columns --
         [:id, :updated_at, :proc_start, :launch_settings, :start_order, :ran_on, :share_ask]

  @schema """
  CREATE TABLE IF NOT EXISTS agents (
    id INTEGER PRIMARY KEY, host TEXT NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL,
    parent TEXT, project TEXT, socket TEXT NOT NULL, account TEXT, role TEXT, cwd TEXT,
    resume TEXT, status TEXT NOT NULL, reason TEXT, viewer TEXT, pid INTEGER, session_id TEXT,
    proc_start TEXT, started_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, deadline INTEGER,
    repo TEXT, branch TEXT, worktree TEXT, options TEXT, model TEXT, release TEXT, move TEXT,
    move_from TEXT, move_to TEXT, move_act INTEGER, move_deadline INTEGER, dialog TEXT,
    answers TEXT, end_asked INTEGER, ended_at INTEGER, meta TEXT, usage_limit TEXT,
    menu TEXT, title TEXT, trust TEXT, effort TEXT, effort_source TEXT, model_id TEXT,
    claude TEXT, session_name TEXT, name_source TEXT, unreadable TEXT, logged_out TEXT,
    released_at INTEGER, move_waits TEXT, mcp TEXT, move_program TEXT,
    launch_settings TEXT, expects TEXT, compacting TEXT, start_order TEXT, ran_on TEXT,
    share_ask TEXT, aside TEXT, version INTEGER NOT NULL DEFAULT 0, UNIQUE (host, name));
  CREATE INDEX IF NOT EXISTS agents_status ON agents (host, status);
  CREATE INDEX IF NOT EXISTS agents_cwd ON agents (host, cwd);
  CREATE INDEX IF NOT EXISTS agents_parent ON agents (host, parent);
  CREATE INDEX IF NOT EXISTS agents_move ON agents (host, move);
  CREATE INDEX IF NOT EXISTS agents_session ON agents (host, session_id);
  CREATE TABLE IF NOT EXISTS agent_ends (
    id INTEGER PRIMARY KEY, host TEXT NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL,
    parent TEXT, session_id TEXT, branch TEXT, status TEXT NOT NULL, reason TEXT,
    started_at INTEGER NOT NULL, ended_at INTEGER, replaced_at INTEGER NOT NULL);
  CREATE INDEX IF NOT EXISTS agent_ends_name ON agent_ends (host, name);
  """
  @schema @schema <> Clock.schema()
  # F-900: what a feed's wake asks, the host's rows past a version. Made after `@added`, since an
  # earlier build's table has no `version` before it.
  @version_index "CREATE INDEX IF NOT EXISTS agents_version ON agents (host, version);"

  # The columns a later build added to `agents`, so added if missing: the release a session
  # runs (R8), a move's phase on the row (F-133), the model (F-136), and a startup dialog and
  # its answers (F-140), an end asked (F-144), the end's own time (F-165), and the app's own
  # metadata (F-154), a usage limit (F-185), a menu on a running screen (F-198), and a main
  # session's title (F-275), and the folder rule a start is trusted by (F-286), and the effort a
  # start launched (F-346), and where the effort came from (F-347), and the model id a switch
  # confirmed (F-357), and the program a start launched (F-424), and the
  # name Claude Code gave the session (F-427b), and its screen's unreadable prompt (F-503c), and
  # its screen's logged-out line (F-563), and when its main released its worktree (F-640), and
  # the MCP config files its launch named (F-781c), a refresh's programs (F-788), the live settings
  # a start's own file held (F-895), what a headless start's init should show (F-893), a compaction
  # that runs (F-884), the order a start carries out (F-891), the accounts a
  # conversation ran on (F-1066), the framework's own side question (F-1105), and the feed clock's
  # version (F-755): 0 on a row an earlier build wrote,
  # before any stamped change.
  @added [
    agents: [
      "release TEXT",
      "model TEXT",
      "move TEXT",
      "move_from TEXT",
      "move_to TEXT",
      "move_act INTEGER",
      "move_deadline INTEGER",
      "dialog TEXT",
      "answers TEXT",
      "end_asked INTEGER",
      "ended_at INTEGER",
      "meta TEXT",
      "usage_limit TEXT",
      "menu TEXT",
      "title TEXT",
      "trust TEXT",
      "effort TEXT",
      "effort_source TEXT",
      "model_id TEXT",
      "claude TEXT",
      "session_name TEXT",
      "name_source TEXT",
      "unreadable TEXT",
      "logged_out TEXT",
      "released_at INTEGER",
      "move_waits TEXT",
      "mcp TEXT",
      "move_program TEXT",
      "launch_settings TEXT",
      "expects TEXT",
      "compacting TEXT",
      "start_order TEXT",
      "ran_on TEXT",
      "share_ask TEXT",
      "aside TEXT",
      "version INTEGER NOT NULL DEFAULT 0"
    ]
  ]

  # The columns an earlier build added to `held_sessions`; a file older still lacks them.
  @held_added ["deadline INTEGER", "repo TEXT", "branch TEXT", "worktree TEXT", "options TEXT"]

  # Every status, once. The lists below are this part's only readings of a status, and each is
  # checked against this one when the module compiles: a status renamed here and not there
  # fails the build here, not a read in another part at run time.
  @statuses ~w(declared starting dialog running stopping stopped refused unknown orphan ended)
  # No process of the row may live, so its name and its cwd are free for a new start.
  @free ~w(declared stopped refused ended)
  # No process of the row will run again: its start was refused, or it ended.
  @done ~w(refused ended)

  for {list, name} <- [{@free, :free}, {@done, :done}], status <- list do
    unless status in @statuses,
      do: raise(CompileError, description: "#{name} names #{status}, not a status of agents")
  end

  # The most bytes the app's metadata takes on a row: facts about an agent, not a store.
  @meta_max 65_536

  @type db :: Store.db()
  @type row :: %{atom => term}

  @doc "The columns a feed of agents sends: a write that changes none of them stamps nothing."
  @spec fed() :: [atom]
  def fed, do: @fed

  @doc "Every status of the agent row."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "The statuses whose row no process may hold: its name may start again."
  @spec free() :: [String.t()]
  def free, do: @free

  @doc "The statuses of a row no process of which will run again."
  @spec done() :: [String.t()]
  def done, do: @done

  @doc """
  The table's metadata for `CodingAgentFramework.Reader`'s `Tracker` source: a writer's table,
  read now; topic `sessions:<host>`, scope `{host, "agents"}`, rows of kind `:agents`.
  """
  @spec meta() :: map
  def meta do
    %{
      schema: @schema,
      table: "agents",
      reads: nil,
      columns: @columns,
      scope: [],
      filter: [:host],
      topic: "sessions",
      group: "agents",
      kind: :agents,
      name: nil
    }
  end

  @doc """
  Opens (and creates) the file at `path`, with the table, and takes the rows of an earlier
  build's `held_sessions` (see the module doc). Only `Sessions` opens it so; a reader opens it
  with `open_read/1`.
  """
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path) do
    finish = fn db ->
      migrate(db)
      Store.convert(db, "agents", [:reason, :viewer])
      end_times(db)
      :ok = Clock.ensure(db)
    end

    Store.open(path, @schema, added: @added, then: @version_index, finish: finish)
  end

  # A done row an earlier build wrote has no end time; its last write is the best one it kept.
  # A row this build wrote has one, so a second open takes nothing.
  defp end_times(db) do
    Store.query(
      db,
      "UPDATE agents SET ended_at = updated_at " <>
        "WHERE ended_at IS NULL AND status IN (#{Store.marks(length(@done))})",
      @done
    )
  end

  @doc "Opens the file at `path` to read: the table is made if absent, and nothing is taken."
  @spec open_read(String.t()) :: {:ok, db} | {:refused, term}
  def open_read(path), do: Store.open(path, @schema, added: @added, then: @version_index)

  defp migrate(db) do
    if Store.query(db, "SELECT 1 FROM sqlite_master WHERE name = 'held_sessions'", []) != [] do
      for column <- @held_added, do: add(db, column)

      old =
        @columns --
          ([:kind, :parent, :project, :release, :model] ++
             [
               :move,
               :move_from,
               :move_to,
               :move_act,
               :move_deadline,
               :dialog,
               :answers,
               :end_asked,
               :ended_at,
               :meta,
               :usage_limit,
               :menu,
               :title,
               :trust,
               :effort,
               :effort_source,
               :model_id,
               :claude,
               :session_name,
               :name_source,
               :unreadable,
               :logged_out,
               :released_at,
               :move_waits,
               :mcp,
               :move_program,
               :launch_settings,
               :expects,
               :compacting,
               :start_order,
               :ran_on,
               :share_ask,
               :aside
             ])

      Store.transaction(db, fn ->
        Store.query(
          db,
          "INSERT OR IGNORE INTO agents (#{Enum.join([:kind | old], ",")}) " <>
            "SELECT CASE role WHEN 'delegate' THEN 'delegate' ELSE 'main' END, " <>
            "#{Enum.join(old, ",")} FROM held_sessions",
          []
        )

        Store.query(db, "DROP TABLE held_sessions", [])
      end)
    end

    :ok
  end

  defp add(db, column) do
    Store.query(db, "ALTER TABLE held_sessions ADD COLUMN #{column}", [])
  rescue
    _duplicate -> :ok
  end

  @doc """
  Writes a new start of `{host, name}` as `starting`, over any row it had before, and returns
  its id. The caller has checked that the old row, if any, is free. An old row that was done
  (`refused` or `ended`) is a run that will not come back: its end (status, reason,
  `ended_at`, with its kind, parent, session id, branch and start) is kept first, in the same
  transaction, as a row of `agent_ends` that `ends/3` reads (F-556). `start` holds `kind` (by
  default `delegate` for role `delegate`, else `main`), `parent`, `project`, `deadline`, and a
  headless delegate's `session_id`, which the framework
  chose; an interactive session's is nil until its session file names it.
  """
  @spec starting(db, map) :: integer
  def starting(db, %{} = start) do
    {:ok, id} = starting(db, start, nil, fn -> 0 end, fn _db, _name -> :ok end)
    id
  end

  @doc """
  Writes a new start as `starting/2` does, unless its caller has given up (F-829, `Move.tla`'s
  Written): `clock.()` is read inside the write's own transaction, after it holds the write
  lock, and at or past `by` nothing is written. A check before the write would not do: the
  write may wait up to `Store.busy_bound/0` for the lock and then land after its caller read
  the row free and went on. Answers `{:ok, id}` or `{:refused, :caller_gone}`. A `by` of nil
  always writes. `here` is a function of `db` and the name: it marks the name as one of this host in the same
  transaction, or refuses it, and then nothing is written.

      here = fn _db, _name -> :ok end
      Table.starting(db, start, by, fn -> System.os_time(:millisecond) end, here)
      #=> {:refused, :caller_gone}
  """
  @spec starting(db, map, integer | nil, (-> integer), (db, String.t() -> :ok | {:refused, term})) ::
          {:ok, integer} | {:refused, :caller_gone | term}
  def starting(db, %{} = start, by, clock, here) do
    now = System.os_time(:millisecond)

    start =
      Map.put_new(start, :kind, if(start[:role] == "delegate", do: "delegate", else: "main"))

    keys =
      ~w(host name kind parent project socket account role cwd resume session_id deadline repo
         branch options model model_id effort effort_source release claude meta title trust mcp
         launch_settings expects start_order ran_on)a

    fields =
      Enum.map(keys, &{&1, start[&1]}) ++ [status: "starting", started_at: now, updated_at: now]

    reset =
      "reason = NULL, viewer = NULL, pid = NULL, proc_start = NULL, worktree = NULL, " <>
        "dialog = NULL, answers = NULL, end_asked = NULL, ended_at = NULL, " <>
        "session_name = NULL, name_source = NULL, released_at = NULL"

    sets =
      Enum.map_join(keys -- [:host, :name], ",", &"#{&1} = excluded.#{&1}") <>
        ", status = 'starting', started_at = excluded.started_at, " <>
        "updated_at = excluded.updated_at, " <> reset

    Store.transaction(db, fn ->
      # The lock is held here, so no write of this row can come after this read of the clock.
      with false <- by != nil and clock.() >= by,
           :ok <- here.(db, start.name) do
        keep_end(db, get(db, start.host, start.name), now)

        tail = "ON CONFLICT (host, name) DO UPDATE SET #{sets} RETURNING id"
        key = [host: start.host, name: start.name]
        write = fn -> Store.insert(db, "agents", fields, tail) end
        [[id]] = Clock.write(db, "agents", key, @fed, write)
        {:ok, id}
      else
        true -> {:refused, :caller_gone}
        {:refused, _} = refused -> refused
      end
    end)
  end

  @doc """
  The accounts that conversation `resume` was launched on before, by its row, first one first:
  the row's list, or its account alone when it kept none or its session began in this row after
  the list (a `/clear`). `[]` when the row does not name the conversation.

      iex> alias CodingAgentFramework.Sessions.Table
      iex> row = %{account: "b", resume: "s1", session_id: "s1", ran_on: ~s(["a","b"])}
      iex> Table.ran_on(row, "s1")
      ["a", "b"]
      iex> Table.ran_on(%{row | session_id: "s2"}, "s2")
      ["b"]
      iex> Table.ran_on(%{row | ran_on: nil}, "s1")
      ["b"]
      iex> Table.ran_on(row, "s3")
      []
  """
  @spec ran_on(row | nil, String.t()) :: [String.t()]
  def ran_on(%{resume: resume, ran_on: text} = row, id)
      when is_binary(text) and (resume == id or (resume == nil and row.session_id == id)),
      do: JSON.decode!(text)

  def ran_on(%{account: account} = row, id)
      when is_binary(account) and (row.session_id == id or row.resume == id),
      do: [account]

  def ran_on(_row, _id), do: []

  @end_keys ~w(host name kind parent session_id branch status reason started_at ended_at)a

  defp keep_end(db, %{status: status} = old, now) when status in @done do
    fields = Enum.map(@end_keys, &{&1, Map.fetch!(old, &1)}) ++ [replaced_at: now]
    Store.insert(db, "agent_ends", fields)
  end

  defp keep_end(_db, _old, _now), do: :ok

  @doc """
  The ends of `{host, name}`'s earlier runs whose row a later start reused (F-556), newest
  first: each a map of `host`, `name`, `kind`, `parent`, `session_id`, `branch`, `status`,
  `reason`, `started_at`, `ended_at` and `replaced_at` (when the later start wrote over it).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "ends.db")
      iex> {:ok, db} = CodingAgentFramework.Sessions.Table.open(path)
      iex> CodingAgentFramework.Sessions.Table.ends(db, "laptop", "alpha")
      []
  """
  @spec ends(db, String.t(), String.t()) :: [map]
  def ends(db, host, name) do
    keys = @end_keys ++ [:replaced_at]

    Store.query(
      db,
      "SELECT #{Enum.join(keys, ",")} FROM agent_ends WHERE host = ?1 AND name = ?2 " <>
        "ORDER BY id DESC",
      [host, name]
    )
    |> Enum.map(&Map.new(Enum.zip(keys, &1)))
  end

  @doc """
  The app's metadata as the row stores it: `{:ok, json}` for a map whose JSON is at most
  64 KiB, else `{:refused, {:bad, :meta}}`.

      iex> CodingAgentFramework.Sessions.Table.meta_text(%{"team" => "core", ticket: 41})
      {:ok, ~s({"team":"core","ticket":41})}
      iex> CodingAgentFramework.Sessions.Table.meta_text([ticket: 41])
      {:refused, {:bad, :meta}}
  """
  @spec meta_text(term) :: {:ok, String.t()} | {:refused, {:bad, :meta}}
  def meta_text(meta) when is_map(meta) and not is_struct(meta) do
    text = Store.text(meta)
    if byte_size(text) <= @meta_max, do: {:ok, text}, else: {:refused, {:bad, :meta}}
  end

  def meta_text(_meta), do: {:refused, {:bad, :meta}}

  @doc """
  Writes a main session the embedding app declares, `declared`, of kind `main` with no parent,
  when `{host, name}` has no row; a row it has keeps its status and takes the project when it
  has none. Answers the row's id.
  """
  @spec declare(db, String.t(), String.t(), String.t()) :: integer
  def declare(db, host, name, project) do
    now = System.os_time(:millisecond)
    fields = [host: host, name: name, kind: "main", project: project, socket: name]
    fields = fields ++ [status: "declared", started_at: now, updated_at: now]
    tail = "ON CONFLICT (host, name) DO UPDATE SET project = coalesce(project, excluded.project)"
    write = fn -> Store.insert(db, "agents", fields, tail <> " RETURNING id") end
    Clock.write(db, "agents", [host: host, name: name], @fed, write) |> hd() |> hd()
  end

  @doc """
  Writes main session `name`, a conversation an import copied in (F-156), `stopped` with reason
  `imported`, role `parent`, from `fields` (`project`, `account`, `session_id`, `cwd`, `meta`
  as JSON or nil), over a declared row of that name. The caller checked that the row, if any,
  is a declared main session. Answers the row's id.
  """
  @spec imported(db, String.t(), String.t(), map) :: integer
  def imported(db, host, name, fields) do
    now = System.os_time(:millisecond)
    keys = [:project, :account, :session_id, :cwd, :meta]
    given = Enum.map(keys, &{&1, fields[&1]})

    row =
      [host: host, name: name, kind: "main", socket: name, role: "parent"] ++
        given ++ [status: "stopped", reason: "imported", started_at: now, updated_at: now]

    sets =
      Enum.map_join(
        keys ++ [:role, :status, :reason, :updated_at],
        ", ",
        &"#{&1} = excluded.#{&1}"
      )

    tail = "ON CONFLICT (host, name) DO UPDATE SET #{sets} RETURNING id"
    write = fn -> Store.insert(db, "agents", row, tail) end
    Clock.write(db, "agents", [host: host, name: name], @fed, write) |> hd() |> hd()
  end

  @doc """
  Sets `fields` (status, reason, viewer, pid, session_id, proc_start, deadline, worktree,
  parent, project, dialog, answers, end_asked, meta, usage_limit, menu, unreadable, logged_out,
  aside, effort,
  effort_source,
  model, model_id, release (a start's read again, F-410),
  and a move's `move`, `move_from`, `move_to`, `move_act`, `move_deadline`, `move_waits`,
  `move_program`) on
  row `id`, with
  `updated_at`, and `ended_at` as the module doc says: a first done status stamps it, any other
  status clears it.
  """
  @spec update(db, integer, keyword) :: :ok
  def update(db, id, fields) do
    now = System.os_time(:millisecond)
    fields = Keyword.put(fields, :updated_at, now) ++ end_time(db, id, fields[:status], now)
    Clock.write(db, "agents", [id: id], @fed, fn -> Store.update(db, "agents", id, fields) end)
  end

  # Sessions is the one writer, so the read and the write here see no other write between.
  defp end_time(_db, _id, nil, _now), do: []

  defp end_time(db, id, status, now) when status in @done do
    case Store.query(db, "SELECT ended_at FROM agents WHERE id = ?1", [id]) do
      [[nil]] -> [ended_at: now]
      _ended_before -> []
    end
  end

  defp end_time(_db, _id, _status, _now), do: [ended_at: nil]

  @doc "The status of `{host, name}`'s row, or nil: `get/3` for a reader of each tool call (F-988)."
  @spec status(db, String.t(), String.t()) :: String.t() | nil
  def status(db, host, name) do
    sql = "SELECT status FROM agents WHERE host = ?1 AND name = ?2"
    with [[status]] <- Store.query(db, sql, [host, name]), do: status, else: ([] -> nil)
  end

  @doc "The status and `started_at` of `{host, name}`'s row, or nil."
  @spec last_run(db, String.t(), String.t()) :: {String.t(), integer} | nil
  def last_run(db, host, name) do
    sql = "SELECT status, started_at FROM agents WHERE host = ?1 AND name = ?2"
    with [[status, at]] <- Store.query(db, sql, [host, name]), do: {status, at}, else: ([] -> nil)
  end

  @doc "The row of `{host, name}`, or nil."
  @spec get(db, String.t(), String.t()) :: row | nil
  def get(db, host, name) do
    case select(db, "host = ?1 AND name = ?2", [host, name]) do
      [row] -> row
      [] -> nil
    end
  end

  @doc """
  The row of `name` on the first of `hosts` that has one, or nil: a name is unique on its host
  alone. One read by `UNIQUE (host, name)` for each host asked (F-905).

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "first.db")
      iex> {:ok, db} = CodingAgentFramework.Sessions.Table.open(path)
      iex> CodingAgentFramework.Sessions.Table.first(db, ["laptop", "server"], "alpha")
      nil
  """
  @spec first(db, [String.t()], String.t()) :: row | nil
  def first(db, hosts, name), do: Enum.find_value(hosts, &get(db, &1, name))

  @doc """
  The host's rows whose status is `status`, or one of the list `status`, by the index on
  `(host, status)` (F-860c).
  """
  @spec with_status(db, String.t(), String.t() | [String.t()]) :: [row]
  def with_status(_db, _host, []), do: []

  def with_status(db, host, statuses) when is_list(statuses),
    do:
      select(db, "host = ?1 AND status IN (#{Store.marks(length(statuses), 2)})", [
        host | statuses
      ])

  def with_status(db, host, status),
    do: select(db, "host = ?1 AND status = ?2", [host, status])

  @doc """
  The host's rows of agents that have not ended (`Agents.ended?/1`), by the index on
  `(host, status)` (F-860c): every status but `ended`, less a refused delegate. A main session
  whose start was refused has not ended.
  """
  @spec live(db, String.t()) :: [row]
  def live(db, host) do
    statuses = @statuses -- ["ended"]
    marks = Store.marks(length(statuses), 2)

    where =
      "host = ?1 AND status IN (#{marks}) AND NOT (kind = 'delegate' AND status = 'refused')"

    select(db, where, [host | statuses])
  end

  @doc "The host's rows of these names, oldest first, by `UNIQUE (host, name)` (F-860d)."
  @spec named(db, String.t(), [String.t()]) :: [row]
  def named(_db, _host, []), do: []

  def named(db, host, names),
    do: select(db, "host = ?1 AND name IN (#{Store.marks(length(names), 2)})", [host | names])

  @doc "The host's rows whose session is one of these, oldest first, by `agents_session`."
  @spec in_sessions(db, String.t(), [String.t()]) :: [row]
  def in_sessions(_db, _host, []), do: []

  def in_sessions(db, host, ids),
    do: select(db, "host = ?1 AND session_id IN (#{Store.marks(length(ids), 2)})", [host | ids])

  @doc "The host's rows in the directory `cwd`, oldest first, by `agents_cwd` (F-860d)."
  @spec at_cwd(db, String.t(), String.t()) :: [row]
  def at_cwd(db, host, cwd), do: select(db, "host = ?1 AND cwd = ?2", [host, cwd])

  @doc """
  The host's rows that keep a usage limit, every status, oldest first (F-860d). No index: the
  read passes over the host's rows in the file, and only the few that keep one are returned.
  """
  @spec limited(db, String.t()) :: [row]
  def limited(db, host), do: select(db, "host = ?1 AND usage_limit IS NOT NULL", [host])

  @doc """
  The host's rows stamped past `version`, in no order, as these five columns and the `version`,
  by `agents_version` (F-905). -1 asks for every row, one an earlier build wrote (0) too. Each
  of the five but `id`, which never changes, is `fed/0`, so a write that changes one stamps
  its row.
  """
  @spec sessions_since(db, String.t(), integer) :: [map]
  def sessions_since(db, host, version) do
    columns = [:id, :name, :role, :account, :session_id, :version]
    Store.select(db, "agents", columns, "host = ?1 AND version > ?2", [host, version])
  end

  # As `Agents.ended?/1`; the IN lets a read use `agents_status`.
  @ended "status IN ('ended', 'refused') AND NOT (status = 'refused' AND kind <> 'delegate')"

  @doc "What `Agents.ended?/1` asks of a row of `agents`, as SQL, for a statement that reads another table too."
  @spec ended() :: String.t()
  def ended, do: @ended

  @doc "The names of the host's rows of agents that have ended, every one (F-860d): one column."
  @spec ended_names(db, String.t()) :: [String.t()]
  def ended_names(db, host) do
    sql = "SELECT name FROM agents WHERE host = ?1 AND #{@ended} ORDER BY id"
    for [name] <- Store.query(db, sql, [host]), do: name
  end

  @doc """
  Each of the host's rows of agents that have ended (`Agents.ended?/1`), oldest first, as its
  `name`, `project` and `cwd` alone (F-905): a tidy pass looks at each such worktree again.
  """
  @spec ended_places(db, String.t()) :: [map]
  def ended_places(db, host) do
    where = "host = ?1 AND #{@ended} ORDER BY id"
    Store.select(db, "agents", [:name, :project, :cwd], where, [host])
  end

  @doc """
  Each of the host's rows with a process and its start time, of every status, oldest first, as
  its `name`, `pid` and `proc_start` alone (F-905).
  """
  @spec processes(db, String.t()) :: [map]
  def processes(db, host) do
    where = "host = ?1 AND pid IS NOT NULL AND proc_start IS NOT NULL ORDER BY id"
    Store.select(db, "agents", [:name, :pid, :proc_start], where, [host])
  end

  @doc """
  Which of `pids` a row of the host other than row `id` has, in any status (F-905). It passes
  over the host's rows in the file, so it asks nothing for no pid.
  """
  @spec pids_beside(db, String.t(), integer, [integer]) :: [integer]
  def pids_beside(_db, _host, _id, []), do: []

  def pids_beside(db, host, id, pids) do
    where = "host = ?1 AND id != ?2 AND pid IN (#{Store.marks(length(pids), 3)})"
    sql = "SELECT DISTINCT pid FROM agents WHERE #{where}"
    for [pid] <- Store.query(db, sql, [host, id | pids]), do: pid
  end

  @doc "Whether any of the host's rows, of any status, is on `account` (F-860d)."
  @spec on_account?(db, String.t(), String.t()) :: boolean
  def on_account?(db, host, account) do
    sql = "SELECT 1 FROM agents WHERE host = ?1 AND account = ?2 LIMIT 1"
    Store.query(db, sql, [host, account]) != []
  end

  @doc "The host's rows other than `name`'s whose `cwd` is `cwd` and whose process may live."
  @spec holding(db, String.t(), String.t(), String.t()) :: [row]
  def holding(db, host, cwd, name) do
    marks = Store.marks(length(@free), 4)

    select(db, "host = ?1 AND cwd = ?2 AND name != ?3 AND status NOT IN (#{marks})", [
      host,
      cwd,
      name | @free
    ])
  end

  @doc "The host's rows whose `cwd` is `cwd`, whatever their status (F-311's sweep)."
  @spec at(db, String.t(), String.t()) :: [row]
  def at(db, host, cwd), do: select(db, "host = ?1 AND cwd = ?2", [host, cwd])

  @doc """
  Each agent of the host's tree as `%{name, project, parent}`, by `Agents.holds?/1`'s rule, in no
  order: three columns, so a check of `Grants` never reads or decodes a whole row (F-900).
  """
  @spec edges(db, String.t()) :: [map]
  def edges(db, host) do
    sql = "SELECT name, project, parent " <> from_tree()

    for [name, project, parent] <- Store.query(db, sql, [host]),
        do: %{name: name, project: project, parent: parent}
  end

  @doc """
  The rows of `edges/2` as the end of a SELECT of `agents`, with the host as `?1`: for a statement that reads
  them with another table's at one instant (`HostSeats.edges/2`).
  """
  @spec from_tree() :: String.t()
  def from_tree do
    "FROM agents WHERE host = ?1 AND " <>
      "(kind = 'main' OR (kind = 'delegate' AND parent IS NOT NULL))"
  end

  @doc "The host's rows, oldest first."
  @spec rows(db, String.t()) :: [row]
  def rows(db, host), do: select(db, "host = ?1", [host])

  @doc """
  What tells whether an agent's files are still its own (F-895), of every row of every host: a
  name is free of them only when no host has it. Oldest first, without the rows' long texts.
  """
  @spec seats(db) :: [row]
  def seats(db) do
    columns = [:host, :name, :kind, :status, :account, :move]
    Store.select(db, "agents", columns, "1 = 1 ORDER BY id", [])
  end

  @doc """
  Every host's main sessions that started and did not end, each its account and its move's two,
  which are nil while it does not move (F-1074).
  """
  @spec mains(db) :: [row]
  def mains(db) do
    where = "kind = 'main' AND status NOT IN ('declared', 'ended') ORDER BY id"
    Store.select(db, "agents", [:account, :move_from, :move_to], where, [])
  end

  @doc """
  The host's rows that `by` names, oldest first (F-265), filtered in the query:
  `{:session_id, id}`, the row whose current session is `id` (a resume that took a new id
  rewrote the column, so an earlier id finds nothing), or `{:meta, {key, value}}`, the rows
  whose app metadata holds `key` with exactly `value`, a string or an integer of JSON's same
  type (so `1` never matches `true` or `"1"`). An atom key is its string, as `meta_text/1`
  writes it. `{:refused, {:bad, key}}` for a value out of shape, or for a `by` of another key.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "by.db")
      iex> {:ok, db} = CodingAgentFramework.Sessions.Table.open(path)
      iex> CodingAgentFramework.Sessions.Table.by(db, "laptop", {:meta, {"ticket", 41}})
      []
      iex> CodingAgentFramework.Sessions.Table.by(db, "laptop", {:meta, {"ticket", 4.1}})
      {:refused, {:bad, :meta}}
  """
  @spec by(db, String.t(), {atom, term}) :: [row] | {:refused, {:bad, atom}}
  def by(db, host, by) do
    with {:ok, where, args} <- where(by), do: select(db, "host = ?1 AND " <> where, [host | args])
  end

  @doc """
  The condition `by/3` reads with, and its arguments from `?2`, or its refusal: a pure check,
  so a reader refuses a `by` out of shape before it opens a file.

      iex> CodingAgentFramework.Sessions.Table.where({:ticket, 41})
      {:refused, {:bad, :ticket}}
  """
  @spec where(term) :: {:ok, String.t(), list} | {:refused, {:bad, atom}}
  def where({:session_id, id}) when is_binary(id) and id != "",
    do: {:ok, "session_id = ?2", [id]}

  def where({:meta, {key, value}}) do
    with {:ok, path} <- meta_path(key),
         {:ok, type} <- meta_type(value) do
      # Nested so `json_type` never reads a text that is not JSON: SQLite does not promise the
      # order an `AND` evaluates in.
      where =
        "CASE WHEN json_valid(meta) THEN CASE WHEN json_type(meta, ?2) = ?3 " <>
          "THEN json_extract(meta, ?2) END END = ?4"

      {:ok, where, [path, type, value]}
    end
  end

  # A known key with a value out of shape, or a key of no read.
  def where({key, _value}) when is_atom(key), do: {:refused, {:bad, key}}
  def where(_by), do: {:refused, {:bad, :by}}

  # A JSON path of one quoted label, so a key with a dot or a bracket is one key. SQLite's
  # path has no escape for a double quote, so a key with one is refused.
  defp meta_path(key) when is_atom(key) and key not in [nil, true, false],
    do: meta_path(Atom.to_string(key))

  defp meta_path(key) when is_binary(key) and key != "" do
    if String.valid?(key) and not String.contains?(key, "\""),
      do: {:ok, ~s($."#{key}")},
      else: {:refused, {:bad, :meta}}
  end

  defp meta_path(_key), do: {:refused, {:bad, :meta}}

  # JSON's type for the value, as `json_type` names it: SQLite reads a JSON integer as an
  # INTEGER only within 64 bits.
  defp meta_type(value) when is_binary(value), do: {:ok, "text"}

  defp meta_type(value)
       when is_integer(value) and value >= -0x8000000000000000 and value <= 0x7FFFFFFFFFFFFFFF,
       do: {:ok, "integer"}

  defp meta_type(_value), do: {:refused, {:bad, :meta}}

  @doc "The host's rows whose parent is `parent`, oldest first."
  @spec children(db, String.t(), String.t()) :: [row]
  def children(db, host, parent), do: select(db, "host = ?1 AND parent = ?2", [host, parent])

  @doc "The host's rows a move is under way for, oldest first."
  @spec moving(db, String.t()) :: [row]
  def moving(db, host), do: select(db, "host = ?1 AND move IS NOT NULL", [host])

  @doc "The rows with these ids; an id with no row is absent."
  @spec rows_by_id(db, [integer]) :: [row]
  def rows_by_id(db, ids), do: Store.rows_by_id(db, "agents", @columns, ids)

  defp select(db, where, args),
    do: Store.select(db, "agents", @columns, where <> " ORDER BY id", args)
end
