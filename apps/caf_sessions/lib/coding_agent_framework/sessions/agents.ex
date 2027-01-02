defmodule CodingAgentFramework.Sessions.Agents do
  @moduledoc """
  The agent rows as every other part reads them (`docs/design.md`, "The parts"): the tree, one
  agent's row, and what its status means. `Grants`, the `Tracker`, `Mailbox`, `Delegates` and
  the embedding app read `Sessions`' state only here, never by naming a status or a column's
  value themselves, so a status renamed in `Sessions` changes this module alone.

  A pure module over a reader's own connection to `Sessions`' file (`open/2`), which never
  writes, so a reader never waits on `Sessions`' process, which itself waits on `Mailbox` in a
  stop. The tree functions are also total functions of rows (`tree/1`), so the `Tracker` folds
  the rows of its view by the same rule `Grants` reads from the file.

  **The tree** (`tree/1`): every row of kind `main` (a main session is never archived), and
  every row of kind `delegate` with its parent. A delegate that ended keeps its place and its
  edge, so what it kept goes to its parent and a message to it is answered as ended; it no
  longer holds its parent's cap (`active?/1`). Each entry is `%{name, kind, project, parent,
  account, session_id, host, status}`, `kind` being `"main"` or `"delegate"`.

      iex> alias CodingAgentFramework.Sessions.Agents
      iex> rows = [%{id: 1, host: "h", name: "app-main", kind: "main", parent: nil, project: "app",
      ...>   account: nil, session_id: nil, status: "declared"},
      ...>  %{id: 2, host: "h", name: "app-fix", kind: "delegate", parent: "app-main",
      ...>   project: "app", account: "work", session_id: "s1", status: "running"},
      ...>  %{id: 3, host: "h", name: "app-old", kind: "delegate", parent: "app-main",
      ...>   project: "app", account: "work", session_id: "s0", status: "ended"}]
      iex> Enum.map(Agents.tree(rows), &{&1.name, &1.parent})
      [{"app-main", nil}, {"app-fix", "app-main"}, {"app-old", "app-main"}]
      iex> rows |> Enum.filter(&Agents.active?/1) |> Enum.map(& &1.name)
      ["app-main", "app-fix"]
  """

  alias CodingAgentFramework.{Accounts, Transcripts}
  alias CodingAgentFramework.Sessions.{Dialog, Limit, Menu, Table}

  @enforce_keys [:db, :host]
  defstruct [:db, :host]

  @type t :: %__MODULE__{db: Table.db(), host: String.t()}
  @type row :: Table.row()

  # The phases `Mover` steps, as `Sessions` writes them: a new one is added here.
  @phases ~w(draining stopping copying resuming verifying returning)
  @entry [:name, :kind, :project, :parent, :account, :session_id, :host, :status]

  @doc "A reader of `host`'s agent rows in `Sessions`' file at `path`."
  @spec open(String.t(), String.t()) :: {:ok, t} | {:refused, term}
  def open(path, host) do
    with {:ok, db} <- Table.open_read(path), do: {:ok, %__MODULE__{db: db, host: host}}
  end

  @doc """
  The host's rows in `Sessions`' file at `path`, oldest first, read once through a read-only
  connection that is closed after (F-195): for a reader outside the tree, which opens no
  writer's file. `{:ok, []}` before `Sessions` made its table; `{:refused, {:sqlite, reason}}`
  for a file it cannot open.
  """
  @spec read_only(String.t(), String.t()) :: {:ok, [row]} | {:refused, term}
  def read_only(path, host),
    do: CodingAgentFramework.Store.read_only(path, "agents", [], &Table.rows(&1, host))

  @doc """
  The host's rows that `by` names in `Sessions`' file at `path`, read once as `read_only/2`
  reads (F-265): `Table.by/3` says each `by` and its refusal. `{:ok, []}` before `Sessions`
  made its table.
  """
  @spec read_only(String.t(), String.t(), {atom, term}) :: {:ok, [row]} | {:refused, term}
  def read_only(path, host, by) do
    with {:ok, _where, _args} <- Table.where(by),
         do: CodingAgentFramework.Store.read_only(path, "agents", [], &Table.by(&1, host, by))
  end

  @doc """
  The host's rows whose status is one of `statuses` in `Sessions`' file at `path`, read once as
  `read_only/2` reads (F-905), so a reader of the running agents decodes no ended one.
  """
  @spec read_only_with_status(String.t(), String.t(), [String.t()]) ::
          {:ok, [row]} | {:refused, term}
  def read_only_with_status(path, host, statuses) do
    read = &Table.with_status(&1, host, statuses)
    CodingAgentFramework.Store.read_only(path, "agents", [], read)
  end

  @doc """
  The host's rows whose name may not start again (`free?/1` false) in `Sessions`' file at `path`,
  read once as `read_only/2` reads (F-905).
  """
  @spec read_only_not_free(String.t(), String.t()) :: {:ok, [row]} | {:refused, term}
  def read_only_not_free(path, host),
    do: read_only_with_status(path, host, Table.statuses() -- Table.free())

  @doc """
  Whether agent `name` may call tools (F-988, `ToolToken.tla`): `:ok` while a process of its row may
  live, so while the row is not `free?/1`. Else refused, `:agent_ended` for one that ended or whose
  start was refused, and `:agent_stopped` for any other, one with no row too. `MCP` asks this at each
  call, so it reads the status alone.
  """
  @spec live(t, String.t()) :: :ok | {:refused, :agent_ended | :agent_stopped}
  def live(%__MODULE__{db: db, host: host}, name) do
    status = Table.status(db, host, name)

    cond do
      status in Table.done() -> {:refused, :agent_ended}
      status == nil or status in Table.free() -> {:refused, :agent_stopped}
      true -> :ok
    end
  end

  # On a node a run's end leaves its row `stopped`: the end itself is written on the workstation alone.
  # Such a row is live again only by a new start.
  @over %{ended: Table.done(), stopped: ["stopped" | Table.done()]}

  @doc """
  Whether agent `name`'s last run is over, and the row's `started_at`, which names that run:
  `{:over | :not_over, started_at}`, or nil with no row (F-988). `by` is `:ended` on a workstation, where a
  stopped agent may still be resumed, and `:stopped` on a node. `MCP` asks it to know which token is dead.

      Sessions.Agents.last_run(agents, "app-fix", :ended)
      #=> {:over, 1798329600000}
  """
  @spec last_run(t, String.t(), :ended | :stopped) :: {:over | :not_over, integer} | nil
  def last_run(%__MODULE__{db: db, host: host}, name, by) do
    with {status, at} <- Table.last_run(db, host, name),
         do: {if(status in @over[by], do: :over, else: :not_over), at}
  end

  @doc "The names among the rows with these ids (or all, `:all`) whose last run is over on a node."
  @spec stopped_names(t, :all | [integer]) :: [String.t()]
  def stopped_names(%__MODULE__{} = agents, :all),
    do: for(row <- with_status(agents, @over.stopped), do: row.name)

  def stopped_names(%__MODULE__{db: db, host: host}, ids) do
    for %{host: ^host} = row <- Table.rows_by_id(db, ids),
        row.status in @over.stopped,
        do: row.name
  end

  @doc "The host's rows, oldest first."
  @spec rows(t) :: [row]
  def rows(%__MODULE__{db: db, host: host}), do: Table.rows(db, host)

  @doc "Every host's rows, each its host, name, kind, status, account and move (`Table.seats/1`)."
  @spec seats(t) :: [row]
  def seats(%__MODULE__{db: db}), do: Table.seats(db)

  @doc """
  The accounts of every host's main sessions that started and did not end (`ended?/1`), a stopped
  one's too, each once. One under way to another account has both, from the move's first step
  until its row is no longer moving (F-1074).
  """
  @spec main_accounts(t) :: [String.t()]
  def main_accounts(%__MODULE__{db: db}) do
    for row <- Table.mains(db),
        account <- [row.account, row.move_from, row.move_to],
        is_binary(account),
        uniq: true,
        do: account
  end

  @doc """
  The host's rows whose status is one of `statuses`, oldest first, filtered in the query
  (F-860c): a reader that needs a few statuses reads only them, not every ended agent.
  """
  @spec with_status(t, [String.t()]) :: [row]
  def with_status(%__MODULE__{db: db, host: host}, statuses) when is_list(statuses),
    do: Table.with_status(db, host, statuses)

  @doc """
  The host's rows of agents that have not ended (`ended?/1` false), oldest first, filtered in
  the query (F-860c). A name with no row here has ended, or has no row at all.
  """
  @spec live(t) :: [row]
  def live(%__MODULE__{db: db, host: host}), do: Table.live(db, host)

  @doc """
  The live rows (`live/1`), `also`, the rows of `names` they lack, and every row of each of
  `sessions`, each read in one query by the indexes (F-860d), oldest first, each row once.

  A name has one row (`UNIQUE (host, name)`), and a session may have more than one, so a
  reader that keys these by name, or by session, finds for each of `names` and `sessions` what
  it found in `rows/1`, an ended owner too, and reads no other ended row.
  """
  @spec live_and(t, [String.t() | nil], [String.t() | nil], [row]) :: [row]
  def live_and(%__MODULE__{db: db, host: host} = agents, names, sessions, also \\ []) do
    rows = Map.new(live(agents) ++ also, &{&1.id, &1})
    known = MapSet.new(Map.values(rows), & &1.name)
    names = for n <- names, is_binary(n), not MapSet.member?(known, n), uniq: true, do: n
    ids = for id <- sessions, is_binary(id), uniq: true, do: id
    more = Table.named(db, host, names) ++ Table.in_sessions(db, host, ids)
    rows |> Map.merge(Map.new(more, &{&1.id, &1})) |> Map.values() |> Enum.sort_by(& &1.id)
  end

  @doc """
  The host's rows whose name may not start again (`free?/1` false), oldest first, by the index
  on `(host, status)` (F-860d).
  """
  @spec not_free(t) :: [row]
  def not_free(agents), do: with_status(agents, Table.statuses() -- Table.free())

  @doc "The host's rows of these names, every status, oldest first, by the key."
  @spec named(t, [String.t()]) :: [row]
  def named(%__MODULE__{db: db, host: host}, names), do: Table.named(db, host, names)

  @doc "Every row of the host whose session is one of `ids`, oldest first, by the index."
  @spec in_sessions(t, [String.t() | nil]) :: [row]
  def in_sessions(%__MODULE__{db: db, host: host}, ids),
    do: Table.in_sessions(db, host, for(id <- ids, is_binary(id), uniq: true, do: id))

  @doc """
  Which agent has which session, of each row that changed since `version`: its `id`, `name`,
  `role`, `account`, `session_id` (nil for none) and `version`, every status, in no order
  (F-905). -1 gives every row. A reader that keeps them by `id` and asks past the highest
  `version` it has seen holds what the table holds: a write that changes one of these stamps
  its row with a higher version in the same transaction (`Store.Clock`), and no row is ever
  deleted. `headless?/1` reads such a row.
  """
  @spec sessions_since(t, integer) :: [map]
  def sessions_since(%__MODULE__{db: db, host: host}, version),
    do: Table.sessions_since(db, host, version)

  @doc """
  Every row of the host in the directory `cwd`, oldest first, by the index `agents_cwd`. `cwd`
  is a path: a row with no directory is in none, so no read gives it.
  """
  @spec at_cwd(t, String.t()) :: [row]
  def at_cwd(%__MODULE__{db: db, host: host}, cwd) when is_binary(cwd),
    do: Table.at_cwd(db, host, cwd)

  @doc """
  Each of the host's agents with a process and its start time, every status, oldest first, as
  its `name`, `pid` and `proc_start` alone (F-905).
  """
  @spec processes(t) :: [map]
  def processes(%__MODULE__{db: db, host: host}), do: Table.processes(db, host)

  @doc "The host's rows that keep a usage limit, every status, oldest first (`Table.limited/2`)."
  @spec limited(t) :: [row]
  def limited(%__MODULE__{db: db, host: host}), do: Table.limited(db, host)

  @doc "Whether any of the host's rows, of any status, is on `account`."
  @spec on_account?(t, String.t()) :: boolean
  def on_account?(%__MODULE__{db: db, host: host}, account),
    do: Table.on_account?(db, host, account)

  @doc "The host's delegate rows whose parent is `parent`, oldest first, by the parent index."
  @spec delegates_of(t, String.t()) :: [row]
  def delegates_of(%__MODULE__{db: db, host: host}, parent),
    do: for(%{kind: "delegate"} = row <- Table.children(db, host, parent), do: row)

  @doc "Agent `name`'s row, or nil."
  @spec get(t, String.t()) :: row | nil
  def get(%__MODULE__{db: db, host: host}, name), do: Table.get(db, host, name)

  @doc """
  The ends of agent `name`'s earlier runs whose row a later start reused, newest first
  (`Table.ends/3`): how each ended (status, reason, `ended_at`) after its row reads the new run.
  """
  @spec ends(t, String.t()) :: [map]
  def ends(%__MODULE__{db: db, host: host}, name), do: Table.ends(db, host, name)

  @doc "The tree of the host's rows, read now: `tree/1` of `rows/1`."
  @spec read_tree(t) :: [map]
  def read_tree(agents), do: tree(rows(agents))

  @doc """
  The tree as `Grants` asks it: each agent's `name`, `project` and `parent`, and nothing else of
  its row (F-900). It holds the agents `read_tree/1` holds, an ended one too, in no order.
  """
  @spec read_edges(t) :: [
          %{name: String.t(), project: String.t() | nil, parent: String.t() | nil}
        ]
  def read_edges(%__MODULE__{db: db, host: host}), do: Table.edges(db, host)

  @doc """
  One entry for each name, of the entries `here` and those of other hosts, `there` (F-891). Both have `name`,
  and one here has its row's `kind` and `status` too.

  An agent here that has not ended always wins, so one of a host never hides it. One that ended gives way to
  the host's. `there` has each name once, and none that was started here since
  (`HostSeats.edges/2`): so an agent that was started here after its time on a host, and ended, stands.

      iex> alias CodingAgentFramework.Sessions.Agents
      iex> here = [%{name: "a", kind: "delegate", status: "running"},
      ...>   %{name: "b", kind: "delegate", status: "ended"}]
      iex> there = for name <- ~w(a b c), do: %{name: name, on_host: "box"}
      iex> for e <- Agents.with_hosts(here, there), do: {e.name, e[:on_host]}
      [{"a", nil}, {"b", "box"}, {"c", "box"}]
  """
  @spec with_hosts([map], [map]) :: [map]
  def with_hosts(here, []), do: here

  def with_hosts(here, there) do
    names = MapSet.new(there, & &1.name)
    kept = Enum.reject(here, &(ended?(&1) and &1.name in names))
    live = MapSet.new(kept, & &1.name)
    kept ++ Enum.reject(there, &(&1.name in live))
  end

  @doc "The tree of `rows`, as the module doc says: a total function of the rows it is given."
  @spec tree([row]) :: [map]
  def tree(rows) when is_list(rows) do
    for %{} = row <- rows, holds?(row), do: Map.take(row, @entry)
  end

  @doc """
  Whether a row is an agent of the tree: a main session's always, a delegate's when it names
  its parent. A row of no known kind is none. `Table.edges/2` asks the same in SQL.

      iex> CodingAgentFramework.Sessions.Agents.holds?(%{kind: "delegate", parent: "m", status: "ended"})
      true
  """
  @spec holds?(row | nil) :: boolean
  def holds?(%{kind: "main"}), do: true
  def holds?(%{kind: "delegate", parent: p}) when is_binary(p), do: true
  def holds?(_), do: false

  @doc """
  Whether an agent has ended: a delegate whose start was refused or that is done for good, so
  no process of it will run again and what it owned ends with it; a main session once the
  operator ended it (`Sessions.end_main/3`, F-143), and not for a refused start, after which
  its name may start again. A name with no row has not.

      iex> CodingAgentFramework.Sessions.Agents.ended?(%{kind: "main", status: "ended"})
      true
      iex> CodingAgentFramework.Sessions.Agents.ended?(%{kind: "main", status: "refused"})
      false
  """
  @spec ended?(row | nil) :: boolean
  def ended?(%{kind: "delegate", status: status}), do: status in Table.done()
  def ended?(%{kind: "main", status: "ended"}), do: true
  def ended?(_), do: false

  @doc """
  Whether an agent of the tree has not ended: a delegate so holds its parent's cap.
  """
  @spec active?(row | nil) :: boolean
  def active?(row), do: holds?(row) and not ended?(row)

  @doc """
  Whether no process of the row may live, so its name may start again: a declared main
  session, a stopped or refused start, an ended delegate, or no row at all.
  """
  @spec free?(row | nil) :: boolean
  def free?(nil), do: true
  def free?(%{status: status}), do: status in Table.free()

  @doc """
  Whether the row is a main session declared and not started since (F-141): `Mains` may start
  a main session under its name.

      iex> CodingAgentFramework.Sessions.Agents.declared?(%{kind: "main", status: "declared"})
      true
  """
  @spec declared?(row | nil) :: boolean
  def declared?(%{kind: "main", status: "declared"}), do: true
  def declared?(_), do: false

  @doc "Whether the row's process runs, as its start or a settle confirmed it."
  @spec running?(row | nil) :: boolean
  def running?(%{status: "running"}), do: true
  def running?(_), do: false

  @doc """
  What a read of agent `name`'s pane needs (F-768, `PaneWatch`'s `locate`): the release its
  running session was started with, as the start read it, its session id, and the account and
  directory it runs in, which name its transcript (F-751). One read of the
  row on the reader's own connection, so it never waits on `Sessions`' process. Refused
  `:unknown_agent` for no row, `{:not_running, status}` for a row whose process does not run,
  and `:no_release` for a running row with no release read (a headless delegate, or a start
  whose release was not read yet).

      iex> {:ok, agents} = CodingAgentFramework.Sessions.Agents.open(":memory:", "ws")
      iex> CodingAgentFramework.Sessions.Agents.pane(agents, "nobody")
      {:refused, :unknown_agent}
  """
  @spec pane(t, String.t()) ::
          {:ok,
           %{release: String.t(), session: String.t() | nil, account: String.t(), cwd: String.t()}}
          | {:refused, term}
  def pane(agents, name) do
    case get(agents, name) do
      nil ->
        {:refused, :unknown_agent}

      row ->
        cond do
          not running?(row) -> {:refused, {:not_running, row.status}}
          is_binary(row.release) -> {:ok, Map.merge(where(row), %{release: row.release})}
          true -> {:refused, :no_release}
        end
    end
  end

  defp where(row), do: %{session: row.session_id, account: row.account, cwd: row.cwd}

  @doc """
  The startup dialog the agent's start waits on, for a view (F-140): `%{kind, options,
  selected, paths, answers}` (a start's menu's with its `title` and `at`, its read's),
  `answers` each kind's answer so far (`%{kind => %{label, mark}}`; a start's menu's only for
  the read shown, F-206), or nil when its row is not on one. Such a row is neither started nor
  idle, and not free: its lease stays held. A person answers it through
  `Sessions.answer_dialog/5`.

      iex> row = %{status: "dialog", answers: nil,
      ...>   dialog: ~s({"kind":"trust","options":["No, exit","Yes"],"selected":"No, exit"})}
      iex> CodingAgentFramework.Sessions.Agents.dialog(row).kind
      :trust
  """
  @spec dialog(row | nil) :: map | nil
  def dialog(%{status: "dialog"} = row) do
    with %{} = shown <- Dialog.shown(row), do: Map.put(shown, :answers, Dialog.answers(row))
  end

  def dialog(_), do: nil

  @doc """
  The numbered menu a running interactive session's screen shows (F-198, `Sessions.Menu`), as
  its pane was last read: `%{"at", "title", "detail", "options", "selected"}` and, once
  answered, `"label"`, `"by"` and `"mark"`; nil when the row is not running, or its field is
  from an earlier start. A person answers it through `Sessions.answer_menu/5`.

      iex> row = %{status: "running", started_at: 5,
      ...>   menu: ~s({"start":5,"at":9,"title":"Pick","detail":[],"options":["A","B"],"selected":"A"})}
      iex> CodingAgentFramework.Sessions.Agents.menu(row)["options"]
      ["A", "B"]
      iex> CodingAgentFramework.Sessions.Agents.menu(%{row | started_at: 6})
      nil
  """
  @spec menu(row | nil) :: map | nil
  def menu(%{status: "running", started_at: start} = row) do
    case Menu.of(row) do
      %{"start" => ^start} = field -> field
      _ -> nil
    end
  end

  def menu(_), do: nil

  @doc """
  The open unreadable prompt of a running row's screen (F-503c, `Inlet.tla`): `%{"at",
  "start"}`, `at` when it opened and `start` the row's start it belongs to, with `"by" => "look"`
  while a look opened it and no typed write asked for it (F-1095, `Sessions.Unread`); nil when
  none is open, the row is not running, or the field is from an earlier start.

      iex> row = %{status: "running", started_at: 5, unreadable: ~s({"at":9,"start":5})}
      iex> CodingAgentFramework.Sessions.Agents.unreadable(row)
      %{"at" => 9, "start" => 5}
  """
  @spec unreadable(row | nil) :: map | nil
  def unreadable(%{status: "running", started_at: start, unreadable: text})
      when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{"at" => at, "start" => ^start} = field} when is_integer(at) -> field
      _ -> nil
    end
  end

  def unreadable(_), do: nil

  @doc """
  The framework's own side question over the row's session at `now` (F-1105, `model/tla/Aside.tla`):
  `%{"start", "question", "status", "at", "until"}`, `status` what the session file said before its
  panel opened (`"idle"` or `"shell"`), and the times in wall-clock ms. Nil when there is none, when
  the field is from an earlier start, and from `until` on, so a field left behind hides no dialog
  for longer. `Sessions.aside/5` writes it; `Sessions.Turn.behind/3` is how a session file is read
  with it.

      iex> alias CodingAgentFramework.Sessions.Agents
      iex> text = ~s({"start":5,"question":"Say OK.","status":"idle","at":10,"until":20})
      iex> row = %{started_at: 5, aside: text}
      iex> {Agents.aside(row, 19)["status"], Agents.aside(row, 20)}
      {"idle", nil}
      iex> Agents.aside(%{row | started_at: 6}, 19)
      nil
  """
  @spec aside(row | nil, integer) :: map | nil
  def aside(%{started_at: start, aside: text}, now) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{"start" => ^start, "at" => at, "until" => until} = field}
      when is_integer(at) and is_integer(until) and now < until ->
        field

      _ ->
        nil
    end
  end

  def aside(_, _now), do: nil

  @doc """
  A running row's screen ended a turn with the account's login lost (F-563, `Login.tla`):
  `%{"at", "start", "reason"}`, `at` the look that read it, `start` the row's start it belongs
  to, and `reason` `Screen`'s (`"expired"`, `"logged_out"`); nil when no look read it since the
  screen last showed anything else, the row is not running, or the field is from an earlier
  start.

      iex> row = %{status: "running", started_at: 5, logged_out: ~s({"at":9,"start":5,"reason":"expired"})}
      iex> CodingAgentFramework.Sessions.Agents.logged_out(row)
      %{"at" => 9, "start" => 5, "reason" => "expired"}
  """
  @spec logged_out(row | nil) :: map | nil
  def logged_out(%{status: "running", started_at: start, logged_out: text})
      when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{"at" => at, "start" => ^start} = field} when is_integer(at) -> field
      _ -> nil
    end
  end

  def logged_out(_), do: nil

  @doc """
  What the row's last start had of the declared settings in its own settings file (F-895). A
  running session never reads that file again, so this holds until its next start.

  `values` are the keys the declaration gave the file, and `own` the names of those the agent's
  own launch options set, which win over a declared one. `covers` is `:all`, or `:live` for a
  record of the first form, which names only the live keys: it says nothing of another key.
  `{:unknown, :not_recorded_at_start}` for a row an earlier build started, or one never started.

      iex> alias CodingAgentFramework.Sessions.Agents
      iex> text = ~s({"form":2,"declared":{"autoCompactWindow":300000},"own":["model"]})
      iex> Agents.launch_settings(%{launch_settings: text})
      {:ok, %{values: %{"autoCompactWindow" => 300_000}, own: ["model"], covers: :all}}
      iex> Agents.launch_settings(%{launch_settings: ~s({"idleCompaction":false})})
      {:ok, %{values: %{"idleCompaction" => false}, own: [], covers: :live}}
      iex> Agents.launch_settings(%{launch_settings: nil})
      {:unknown, :not_recorded_at_start}
  """
  @spec launch_settings(row) ::
          {:ok, %{values: map, own: [String.t()], covers: :all | :live}}
          | {:unknown, :not_recorded_at_start}
  def launch_settings(%{launch_settings: nil}), do: {:unknown, :not_recorded_at_start}

  def launch_settings(%{launch_settings: text}) do
    case JSON.decode!(text) do
      %{"form" => 2, "declared" => values, "own" => own} ->
        {:ok, %{values: values, own: own, covers: :all}}

      live ->
        {:ok, %{values: live, own: [], covers: :live}}
    end
  end

  @doc """
  Why the row's last start lost its login, kept once the row ended (F-589): the `reason` of its
  record of the line (`logged_out/1`'s field), `"expired"` or `"logged_out"`. It reads a row
  of any status, while the record names the row's start. Nil with no record of that start.
  `logged_out/1` stays the running row's reading, which a write decides by.

      iex> row = %{status: "ended", started_at: 5, logged_out: ~s({"at":9,"start":5,"reason":"expired"})}
      iex> CodingAgentFramework.Sessions.Agents.lost_login(row)
      "expired"
      iex> CodingAgentFramework.Sessions.Agents.logged_out(row)
      nil
  """
  @spec lost_login(row | nil) :: String.t() | nil
  def lost_login(%{started_at: start, logged_out: text}) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{"at" => at, "start" => ^start, "reason" => reason}}
      when is_integer(at) and is_binary(reason) ->
        reason

      _ ->
        nil
    end
  end

  def lost_login(_), do: nil

  @doc "Whether a start or a resume of the row is under way."
  @spec starting?(row | nil) :: boolean
  def starting?(%{status: "starting"}), do: true
  def starting?(_), do: false

  @doc """
  Whether a move of the agent is under way (`Mover`, F-133): from its drain until it runs on
  the other account. `Mailbox` hands it no row that would start a turn, and `Delegates` starts
  no delegate under it and takes its end for the move's, not a kill.

      iex> CodingAgentFramework.Sessions.Agents.moving?(%{move: "draining"})
      true
  """
  @spec moving?(row | nil) :: boolean
  def moving?(%{move: phase}) when is_binary(phase), do: true
  def moving?(_), do: false

  @doc "The host's rows a move is under way for, by index (nothing is pruned)."
  @spec moving(t) :: [row]
  def moving(%__MODULE__{db: db, host: host}), do: Table.moving(db, host)

  @doc """
  The move under way: `%{phase, from, to, act, deadline, waits, program}`, or nil when none is.
  `program` is a refresh's (F-788): `old` and `new`, each with `release` and `model` (and the
  old `effort`), its launch time `since` and its first failure `why`; nil for an account move.
  `waits` is what its drain waits on, as the `Mover` last wrote it (F-690), or nil: `bound`,
  the drain's bound (wall-clock ms); `blockers`, each a map with `kind` (`background`, `turn`,
  `dialog`, `sending`, `call`, `draft`, a draft in the input box, `scope`, what the stopped session
  started is not over since `started_at`, F-1016, or `stop`, the stop's other refusal) and what names it (a
  background command's `pid`, `command` and `started_at`, and `cut`, what became of ending one that
  only waits, F-888; the `rows` going in, each its `id`,
  `from`, `kind`, `via` and `sent_at`; the waiting calls' `keys`; the stop's `refused`; or
  `unread`, one word, for what could not be read); `read_at`; `cuts`, the words for each
  command tried, one for each try, by its task; `escalated`, when the move told
  the agent and the operator; and, on a refresh's way back, `unknown`, its last attempt's
  answer. A `phase` that a later build wrote is `{:unknown, text}` (F-982): this build's
  `Mover` takes no step of such a move.

      iex> CodingAgentFramework.Sessions.Agents.move(%{move: "stopping", move_from: "a",
      ...>   move_to: "b", move_act: 3, move_deadline: 9, move_waits: ~s({"bound":5})})
      %{phase: "stopping", from: "a", to: "b", act: 3, deadline: 9, waits: %{"bound" => 5},
        program: nil}
  """
  @spec move(row | nil) :: map | nil
  def move(%{move: phase} = row) when is_binary(phase) do
    %{
      phase: if(phase in @phases, do: phase, else: {:unknown, phase}),
      from: row.move_from,
      to: row.move_to,
      act: row.move_act,
      deadline: row.move_deadline,
      waits: waits(row[:move_waits]),
      program: waits(row[:move_program])
    }
  end

  def move(_), do: nil

  defp waits(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = waits} -> waits
      _ -> nil
    end
  end

  defp waits(_), do: nil

  @doc """
  The embedding app's own metadata on the row (F-154): the map its start's `meta:` gave or
  `Sessions.put_meta/4` set since, as JSON gives it back (string keys), or `%{}` for none. The
  framework never reads it.

      iex> CodingAgentFramework.Sessions.Agents.meta(%{meta: ~s({"ticket":41})})
      %{"ticket" => 41}
  """
  @spec meta(row | nil) :: map
  def meta(%{meta: text}) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = meta} -> meta
      _ -> %{}
    end
  end

  def meta(_), do: %{}

  @doc """
  The usage limit the row's last turn ended at (F-185, `Sessions.Table`'s `usage_limit`), as
  JSON gives it back (string keys: `until`, the reset in Unix seconds, `window`, `line`,
  `step`), or nil when the row is not `limited`. `Sessions.Turn` answers `:limited` for such a
  row: never idle, never an ended turn, until a turn of it runs after the limit.

  A limit read from another session or on another account than the row's now is nil too
  (`Sessions.Limit.belongs?/2`, F-498): the agent runs where it does not apply, so nothing holds
  its rows by it.

      iex> alias CodingAgentFramework.Sessions.Agents
      iex> Agents.limit(%{usage_limit: ~s({"until":1800000000,"step":"look"})})
      %{"until" => 1800000000, "step" => "look"}
      iex> Agents.limit(%{usage_limit: nil})
      nil
      iex> field = ~s({"until":1800000000,"step":"look","session":"s1","read_on":"work"})
      iex> Agents.limit(%{usage_limit: field, account: "spare", session_id: "s2"})
      nil
  """
  @spec limit(row | nil) :: map | nil
  def limit(%{usage_limit: text} = row) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{"until" => until} = limit} when is_integer(until) ->
        if Limit.belongs?(limit, row), do: limit

      _ ->
        nil
    end
  end

  def limit(_), do: nil

  @doc """
  The row as `Mailbox` reads its turn at `now` (Unix seconds): with its limit while the limit's
  reset has not passed, so its turn is `:limited` and no row goes in (`Boxes.tla`'s
  `NoRowIntoLimit`: a row would start a turn that hits the limit again), and without it after,
  so the word to go on and the rows held go into its ended turn as into any.

      iex> alias CodingAgentFramework.Sessions.Agents
      iex> row = %{usage_limit: ~s({"until":100,"step":"idle"})}
      iex> {Agents.unheld(row, 99) == row, Agents.unheld(row, 100).usage_limit}
      {true, nil}
  """
  @spec unheld(row | nil, integer) :: row | nil
  def unheld(row, now) do
    case limit(row) do
      %{"until" => until} when now >= until -> %{row | usage_limit: nil}
      _ -> row
    end
  end

  @doc "Whether the row runs headless (a delegate's stream), not Claude Code's terminal interface."
  @spec headless?(row | nil) :: boolean
  def headless?(%{role: "delegate"}), do: true
  def headless?(_), do: false

  @doc """
  The transcript a row's session writes: its account's config directory, its working directory
  and its session id, by `Transcripts.path/3`. Every part that reads a row's transcript names
  it here, so two parts never name two files for one session (F-819). A row with no session,
  working directory or account is `{:refused, {:no_session, status}}`.

      iex> alias CodingAgentFramework.{Accounts, Sessions.Agents}
      iex> {:ok, accounts} = Accounts.new("/h", ["work"])
      iex> Agents.transcript(accounts, %{account: "work", cwd: "/src/app", session_id: "s1"})
      {:ok, "/h/accounts/work/claude/projects/-src-app/s1.jsonl"}
      iex> Agents.transcript(accounts, %{account: nil, cwd: nil, session_id: nil, status: "declared"})
      {:refused, {:no_session, "declared"}}
  """
  @spec transcript(Accounts.t(), map) :: {:ok, String.t()} | {:refused, term}
  def transcript(accounts, %{account: account, cwd: cwd, session_id: sid})
      when is_binary(account) and is_binary(cwd) and is_binary(sid) do
    with {:ok, dir} <- Accounts.config_dir(accounts, account),
         do: Transcripts.path(dir, cwd, sid)
  end

  def transcript(_accounts, row), do: {:refused, {:no_session, row[:status]}}

  @doc """
  The sessions of the interactive agents whose process may run, as `{account, session_id,
  path}` (F-819): every row not free (`free?/1`) and not headless (`headless?/1`) with a
  transcript (`transcript/2`). `Transcripts` reads them at each timed pass, so a start, a
  resume, a move or a restart is read with no message sent. A headless delegate's transcript
  is its `Delegates`' to read.

      iex> alias CodingAgentFramework.{Accounts, Sessions.Agents}
      iex> {:ok, accounts} = Accounts.new("/h", ["work"])
      iex> rows = [%{account: "work", cwd: "/a", session_id: "s1", status: "running", role: nil},
      ...>  %{account: "work", cwd: "/a", session_id: "s2", status: "ended", role: nil},
      ...>  %{account: "work", cwd: "/a", session_id: "s3", status: "running", role: "delegate"}]
      iex> Agents.live_sessions(rows, accounts)
      [{"work", "s1", "/h/accounts/work/claude/projects/-a/s1.jsonl"}]
  """
  @spec live_sessions(t | [row], Accounts.t()) :: [{String.t(), String.t(), String.t()}]
  # F-860d: the clause below keeps only rows that are not free.
  def live_sessions(%__MODULE__{} = agents, accounts),
    do: live_sessions(not_free(agents), accounts)

  def live_sessions(rows, accounts) when is_list(rows) do
    for row <- rows,
        not free?(row) and not headless?(row),
        {:ok, path} <- [transcript(accounts, row)],
        do: {row.account, row.session_id, path}
  end

  @doc "Whether the row's start, whose call was asked at wall-clock ms `at`, is that call's or later."
  @spec since?(row | nil, integer) :: boolean
  def since?(%{started_at: started}, at) when is_integer(started), do: started >= at
  def since?(_, _), do: false

  @doc """
  Whether an agent that may run has session `session_id` on `account`: one whose status is
  `unknown` counts. `by_session/3` names the agent of an ended one too. Reads the table alone.
  """
  @spec live?(t, String.t(), String.t()) :: boolean
  def live?(agents, account, session_id) do
    Enum.any?(in_sessions(agents, [session_id]), fn row ->
      row.account == account and row.session_id == session_id and not free?(row)
    end)
  end

  @doc "The name of the agent whose session on `account` is `session_id`, or nil."
  @spec by_session(t, String.t(), String.t()) :: String.t() | nil
  def by_session(agents, account, session_id) do
    Enum.find_value(in_sessions(agents, [session_id]), fn row ->
      if row.account == account and row.session_id == session_id, do: row.name
    end)
  end

  @doc """
  Where agent `name` works, for its jobs and services: `{:ok, %{project, name, worktree}}`, the
  worktree being its row's `cwd`, or `{:refused, :no_worktree}` for a name with no project or
  no directory yet.
  """
  @spec place(t, String.t()) :: {:ok, map} | {:refused, :no_worktree}
  def place(agents, name) do
    case get(agents, name) do
      %{project: p, cwd: "/" <> _ = cwd} when is_binary(p) ->
        {:ok, %{project: p, name: name, worktree: cwd}}

      _ ->
        {:refused, :no_worktree}
    end
  end

  @doc """
  The names among the rows with these ids, all rows (`:all`) or `{:names, names}` whose agent has ended. It reads
  this host's agents alone; `HostSeats.ended_names/3` reads those on other hosts too.
  """
  @spec ended_names(t, :all | [integer] | {:names, [String.t()]}) :: [String.t()]
  def ended_names(%__MODULE__{db: db, host: host}, :all), do: Table.ended_names(db, host)

  def ended_names(%__MODULE__{} = agents, {:names, names}),
    do: Enum.filter(names, &ended?(get(agents, &1)))

  def ended_names(%__MODULE__{db: db} = agents, ids) do
    for row <- Table.rows_by_id(db, ids), row.host == agents.host, ended?(row), do: row.name
  end

  @doc "How many of `parent`'s delegates have not ended, besides the names in `also`: its cap."
  @spec children(t, String.t(), [String.t()]) :: non_neg_integer
  def children(agents, parent, also \\ []) do
    named = for %{name: n} = row <- delegates_of(agents, parent), active?(row), do: n

    length(Enum.uniq(named ++ also))
  end
end
