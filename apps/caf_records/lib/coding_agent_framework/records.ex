defmodule CodingAgentFramework.Records do
  @moduledoc """
  Records (F-430; `docs/design.md`, "Records"; `model/tla/Records.tla`): features, knowledge
  articles, proofs and releases, each with a key, typed links between them, and a feature's
  status. One per instance: the one writer of the records' tables
  (`CodingAgentFramework.Records.Table`), so each write is one transaction and the next number,
  the cycle check and the alias check read what is written. Every write cues `records`.

  **Keys.** Each kind has one sequence for the instance: `FEAT-n`, `KB-n`, `PRF-n`, `REL-n`. A
  delete leaves a tombstone and the sequence only grows, so a key is never handed out twice
  (`KeysUnique`). A project's prefix is a field: with `prefixes: %{"app" => "CAT"}`,
  `CAT-FEAT-12` is a written form of `FEAT-12` while FEAT-12's project is `app`. An imported key
  of another form is an alias of one record. An instance may give the feature kind more words
  (F-578, `CodingAgentFramework.Records.Keys`): with `key_word: "WORK"` and `aliases:`,
  `FEAT-12`, `WORK-12` and each alias word's `-12` name one record, and answers show
  `WORK-12`.

  **Types** (F-578). A feature may have a type from the instance's `types`; with
  `type_required: true` a create without one is refused. A record made before has none.

  **Links** are typed and directed (`types/0`). The writer checks a link in the transaction
  that writes it: both ends there and not deleted, and, for `contains`, no cycle with the links
  written (`ContainsAcyclic`). A delete keeps every link, which then reads broken.

  **A container's members have an order** (F-883, `RecordPlans.tla`), the one of their `contains`
  links: `link/6` and `place/5` say where a member goes, and `list/2` and `get/2` show it. It
  never contradicts a `blocks` link between two live members (`OrderKeepsBlocks`): a write that
  would is refused. A place the operator set holds (`OperatorOrder`): no other caller moves or
  unlinks that member, moves another across it, or gets round it by an unlink and a link.

  **Every write leaves a fact** (F-883) in the history: a create, a move, an edit, a link and an
  unlink, a place, an alias and a delete. A call that finds it already so writes nothing and leaves none.

  **A plan** (F-883, `CodingAgentFramework.Records.Plan`) is several of these acts in one
  transaction, all or none, against what its caller last read (`plan/3`).

  **A feature's status** moves only along its table (`CodingAgentFramework.Records.Status`:
  caf's feature table, or the app's own, F-558), when the app's guard holds, by hand with a
  reason, each move a row of the history with its mover and reason
  (`StatusMovesLegal`). `role:` names who a caller is: `"operator"` and `"main"` move by hand;
  anyone else's move is refused.

  **Moves by events** (F-431, mover `event`, only along the table's event edges): a delegate's
  start whose agent row's `meta` names a `feature` and a `role` (`Records.Events`): a
  `research` start moves it to `research`, a `builder` start to `development`, a `reviewer`
  start to `review`; and a proof linked `proves` to it, in the link's own write, moves it to
  `test`. An event from a status its edge does not leave moves nothing, and the history keeps
  a fact `event_not_moved` with the status and the target, once: a start is read once, by its
  key, kept in `record_events` with what came of it, so a read again after a restart applies
  nothing twice and a refused move is never tried again.

  Every answer is `{:ok, _}`, `{:refused, reason}` or `{:unknown, reason}`. A record comes back
  as its row with `key` (`"FEAT-12"`) and, where its project has a prefix, `prefixed`.

      {:ok, records} = Records.start_link(db: db, role: fn _ -> "main" end)
      {:ok, %{key: "FEAT-1"}} = Records.create(records, "app-main", %{kind: "feature", title: "Dark mode"})
      {:ok, %{key: "KB-1"}} = Records.create(records, "app-main", %{kind: "knowledge", title: "Themes", body: "…"})
      {:ok, :written} = Records.link(records, "app-main", "KB-1", "relates", "FEAT-1")
      {:ok, %{status: "research"}} = Records.move(records, "app-main", "FEAT-1", %{to: "research", reason: "unclear"})
  """

  use GenServer

  alias CodingAgentFramework.Store.{Queued, Skip}
  alias CodingAgentFramework.Intake
  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.Mailbox.Table, as: MailboxTable
  alias CodingAgentFramework.Records.{Events, Keys, Order, Plan, Requests, Status, Table}

  @types ~w(contains proves relates blocks supersedes split_from)
  @max_list 50
  # The most facts one page of `changes/3` has, and how many it has when not told.
  @max_changes 200
  @changes 50
  # The most a priority or a cursor may be: far inside SQLite's 64-bit integers.
  @max_int 1_000_000_000
  # The largest id SQLite gives a row.
  @max_id 9_223_372_036_854_775_807
  @timeout 5_000
  # The most bytes a body given to `create/3` or `edit/4` may have (F-883): an edit writes the
  # old body and the new one under the shared file's write lock.
  @max_body 262_144
  # Its place in `Intake`'s prompts is given again this often, as `Interventions`' is (F-351).
  @place_every 24 * 60 * 60 * 1000
  # The same work after a busy store skipped it, so a start's sweep never waits a day (F-787).
  @again 30_000
  # Its name among the readers whose places `Intake` keeps.
  @reader "records"
  # What a block of the rule carries, which `Intake`'s row of that `Stop` keeps.
  @reminder_mark "Record the request first"
  @reminder "Record the request first: records(act: \"create\", kind: \"feature\", title: ..., " <>
              "asked: true) for a new one, records(act: \"mark\", key: \"FEAT-n\") for one that " <>
              "is there, or records(act: \"mark\", key: \"none\", reason: ...) when it asks nothing."

  @doc """
  Starts it. Options: `db:` (its SQLite path); optionally `notify:` (a function of one cue),
  `clock:` (a function answering ms), `again_after:` (ms after a cue's read a busy store
  skipped until it reads again, default 5 000), `role:` (a function of a caller's name answering
  `"operator"`, `"main"` or anything else; everyone is a `"main"` by default), `prefixes:`
  (each project's prefix, `%{"app" => "CAT"}`), `table:` (an app's status table,
  `CodingAgentFramework.Records.Status.new/1`; caf's feature table by default) and `guards:`
  (`{module, opts}`: `module.guard(record, move, links, opts)` is called in each status move's
  write, `move` as `%{from, to, mover, by, reason}` and `links` as `get/2`'s, every one, and
  answers `:ok` or `{:refused, reason}`, the move's answer), and the feature kind's keys and
  types (`CodingAgentFramework.Records.Keys.new/1`): `types` (none by default),
  `type_required` (false by default), `key_word` ("FEAT" by default) and `aliases` (words
  that also name the feature kind, such as `["WORK"]`). A bad table, guards or keys stop the
  start with `{:bad, why}`. The request rule (F-430b) reads requests only
  when given `intake_db:` and `mailbox_db:` (the files of `Intake`'s and `Mailbox`'s tables),
  `host:`, `agent:` (`fun(account, session_id) -> name | nil`) and optionally `intake:` (a
  function answering the host's `Intake`, which keeps its place in the prompts, reader
  `records`). At each start it sweeps: a request whose turn ended with no hold to keep it is
  filed then. The moves by events read delegates' starts only when given `delegates_db:` (the
  file of `Delegates`' and `Sessions`' tables) and `host:`; a first start reads from the
  newest row, so no start before the part existed moves anything. Then it reads at its start
  and at each cue of `reads/0`.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The topics of the cues it writes (`CodingAgentFramework.Cues`): `records`."
  @spec writes() :: [String.t()]
  def writes, do: ~w(records)

  @doc "What it reads, for `Cues`: `Delegates`' rows, whose starts move features (F-431)."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(delegates), cue: &cue/2}

  @doc "A cue of `reads/0`: it reads the starts past its place."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(records, %{topic: _}), do: GenServer.cast(records, :events)

  @doc "The kinds, each to its own key word."
  @spec kinds() :: %{String.t() => String.t()}
  def kinds, do: Keys.kinds()

  @doc "The link types."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc """
  Writes a record of `fields`: `kind` and `title` (one line), and optionally `body`, `project`,
  `meta` (a map) and, for a feature, `priority` (an integer from 0, lower first) and `type`
  (one of the instance's `types`). A feature starts in the table's `create` state (`triage` by
  default). Answers `{:ok, record}`, `{:refused, {:bad, field}}`, or `{:refused, {:missing,
  :type}}` for a feature with no type when the instance requires one, or `{:refused, {:too_long,
  :body, #{@max_body}}}` for a body of more bytes than that.
  """
  @spec create(GenServer.server(), String.t(), map) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def create(records, by, fields), do: call(records, {:create, by, fields})

  @doc """
  The record `text` names, by key (under any of the feature kind's words), prefixed key or
  alias: `{:ok, %{record: record, form: :key |
  :prefixed | :alias}}`, or `{:refused, {:no_record, text}}`. A tombstone is answered with its
  `deleted_at`.
  """
  @spec lookup(GenServer.server(), String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def lookup(records, text), do: call(records, {:lookup, text})

  @doc """
  As `lookup/2`, with the record's links: `links`, each `%{type: type, direction: :out | :in,
  record: other}`, `other` a tombstone for a broken link, at most #{@max_list} of each type and
  direction; `link_counts`, how many there are of each `{type, direction}`; and `seen`, as
  `list/2`'s.
  """
  @spec get(GenServer.server(), String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def get(records, text), do: call(records, {:get, text})

  @doc """
  Live records by `filter`: `kind`, `status` (one or a list), `type` (one or a list of the
  instance's types), `project`, `linked: %{key: key,
  type: type, direction: "out" | "in"}` (the records `key` links to, or that link to it),
  `after` (the cursor a previous answer gave) and `limit` (at most #{@max_list}). The backlog's
  order: priority first (none last), then kind and number; but what a record `contains`
  (`linked` out) comes in its own order, each with `placed_by`: `"operator"` when the operator set
  its place, else nil. Answers `{:ok, %{records: rows,
  count: all_that_match, cursor: next_or_nil, seen: id}}`: `seen` is the newest fact's id, read
  with the rows, so `changes/3` since it gives what came after them.
  """
  @spec list(GenServer.server(), map) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def list(records, filter), do: call(records, {:list, filter})

  @doc """
  Live records whose title or body holds `text` (any case), as `list/2` answers, each with
  `match`: the first line of its body that holds it, or nil.
  """
  @spec search(GenServer.server(), String.t(), map) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def search(records, text, filter \\ %{}), do: call(records, {:search, text, filter})

  @doc """
  Links `from` to `to` by `type`, checked in the write: `{:ok, :written}`, `{:ok, :already}`,
  `{:refused, {:bad, :type}}`, `{:refused, {:no_record, key}}`, `{:refused, {:deleted, key}}`,
  or `{:refused, {:cycle, keys}}` for a `contains` or a `blocks` that would close a cycle of
  its type, `keys` its path.

  A `contains` puts the new member in `from`'s order. `opts` says where: `before: key`, a member,
  or `last: true`. With neither it takes the last position that contradicts no `blocks` link, and
  when that is not the end, the fact `linked` names the member it stands `before`. One already a
  member keeps its place (`place/5` moves it). Refused besides:

    * `{:block_order, %{container: key, pairs: [{blocker, blocked}], placed: [key]}}`: the
      position named, or every one, contradicts these links; or, for a `blocks`, the two are
      members of `container` in the other order. `placed` are those of them the operator placed
    * `{:operator_placed, keys}`: a caller that is not the operator unlinked the record there, and
      it would come back on the other side of these members, which the operator placed
    * `{:not_in, %{container: key, member: key}}`: `before` is no member
    * `{:bad, :before}`, `{:bad, :last}`, `{:bad, :opts}`: another type of link, the member itself,
      both options, or none of them

  The operator's link with `before:` or `last:` is a place the operator set, as `place/5`'s.

      {:ok, :written} = Records.link(records, "app-main", "FEAT-1", "contains", "FEAT-3", before: "FEAT-2")
  """
  @spec link(GenServer.server(), String.t(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, :written | :already} | {:refused, term} | {:unknown, term}
  def link(records, by, from, type, to, opts \\ []),
    do: call(records, {:link, by, from, type, to, opts})

  @doc """
  Moves a member in its container's order, by an operator or a main session: `change` is
  `%{before: key}` or `%{last: true}`, and optionally `reason`. Answers `{:ok, :placed}`, or `{:ok,
  :already}` when it stands there. Refused `{:bad, :change}`, `{:bad, :before}`, `{:bad, :reason}`,
  `{:not_a_mover, by}`, `{:no_record, key}`, `{:deleted, key}`, and `{:not_in, …}` and
  `{:block_order, …}` as `link/6`'s.

  The operator's place holds, also when the member stood there already: `list/2` shows the member
  with `placed_by: "operator"`. A main session is then refused `{:operator_placed, keys}`: `keys` is
  that member when it would move it, else each placed member its own would cross.

  `%{release: true}` gives such a place up, and the member keeps its position: `{:ok, :released}`,
  or `{:ok, :already}` when the operator set no place there. Only the operator does: a main session
  is refused `{:operator_placed, [key]}`, or `:operator_only` when there is nothing to release.

      {:ok, :placed} = Records.place(records, "app-main", "FEAT-1", "FEAT-3", %{before: "FEAT-2"})
      {:ok, :placed} = Records.place(records, "operator", "FEAT-1", "FEAT-2", %{last: true})
      {:refused, {:operator_placed, ["FEAT-2"]}} =
        Records.place(records, "app-main", "FEAT-1", "FEAT-3", %{last: true})
  """
  @spec place(GenServer.server(), String.t(), String.t(), String.t(), map) ::
          {:ok, :placed | :released | :already} | {:refused, term} | {:unknown, term}
  def place(records, by, container, member, change),
    do: call(records, {:place, by, container, member, change})

  @doc """
  Removes a link, broken ones included: `{:ok, :removed}` or `{:ok, :gone}`. A live member whose
  place the operator set is unlinked by the operator alone; anyone else is refused
  `{:operator_placed, [key]}`.
  """
  @spec unlink(GenServer.server(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, :removed | :gone} | {:refused, term} | {:unknown, term}
  def unlink(records, by, from, type, to), do: call(records, {:unlink, by, from, type, to})

  @doc """
  Moves a feature by hand: `change` holds `to` and `reason` (never empty), `priority`, or
  `type` (one of the instance's types; its own history row, `typed`), or several. Answers `{:ok, record}`; `{:refused, {:not_a_mover, by}}` for a caller `role:` names
  neither operator nor main; `{:refused, {:not_allowed, %{from: s, to: t, allowed: moves}}}`
  off the table; `{:refused, {:no_reason, key}}`; `{:refused, {:not_a_feature, key}}`.
  """
  @spec move(GenServer.server(), String.t(), String.t(), map) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def move(records, by, key, change), do: call(records, {:move, by, key, change})

  @doc """
  The states `by` may move feature `key` to now, by the table: `{:ok, %{key: key, status: s,
  to: states}}`. The app's guards are read only by the move itself.

      {:ok, %{status: "triage", to: ["research", "development", "blocked", "dropped"]}} =
        Records.moves(records, "app-main", "FEAT-1")
  """
  @spec moves(GenServer.server(), String.t(), String.t()) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def moves(records, by, key), do: call(records, {:moves, by, key})

  @doc """
  Changes a live record's text, by an operator or a main session: `change` holds `title` (one
  line), `body` (a text, or nil for none) or both, and optionally `reason`. The history keeps a
  fact `edited` with the whole title and body from before. Text that is already so writes
  nothing. A body given is at most #{@max_body} bytes, as in `create/3`; one stored before that
  limit still reads, and its title is still edited. Answers `{:ok, record}`; `{:refused, {:bad,
  :change}}` for neither; `{:refused, reason}` with `{:bad, field}`, `{:too_long, :body,
  #{@max_body}}`, `{:not_a_mover, by}`, `{:no_record, key}` or `{:deleted, key}`.

      {:ok, %{title: "Dark theme"}} =
        Records.edit(records, "app-main", "FEAT-1", %{title: "Dark theme", reason: "its name"})
  """
  @spec edit(GenServer.server(), String.t(), String.t(), map) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def edit(records, by, key, change), do: call(records, {:edit, by, key, change})

  @doc """
  Deletes a record, the operator's act alone: a tombstone; its links and aliases stay. Anyone
  `role:` does not call `"operator"` is refused `{:refused, :operator_only}`, so an instance
  without a `role:`, where everyone is a `"main"`, deletes nothing.
  """
  @spec delete(GenServer.server(), String.t(), String.t(), String.t()) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def delete(records, by, key, reason), do: call(records, {:delete, by, key, reason})

  @doc """
  Adds `name`, an imported key of another form, as an alias of the record `key` names, the app's
  act: `:ok`, or `{:refused, {:alias_taken, name}}` when another record has it.
  """
  @spec add_alias(GenServer.server(), String.t(), String.t()) ::
          :ok | {:refused, term} | {:unknown, term}
  def add_alias(records, name, key), do: call(records, {:alias, name, key})

  @doc """
  The facts that name a record, oldest first. Each has `fact`, `by`, `reason`, `at` and its
  record's `key` and `project`, and where they apply:

    * `moved`, `event_not_moved`: `from_status`, `to_status`, `mover`; `created`: `to_status`
    * `prioritized`: `priority`; `typed`: a `reason` as `"bug -> task"`, then `": "` and the
      caller's reason when it gave one
    * `linked`, `unlinked`: `type`, and `other`, the key it goes to, with `other_project`. The
      fact is in the history of both ends; `key` is the one the link goes from. A `linked` with
      `before` was put before that member
    * `placed`: `key` the member, `other` its container, and `before`, or nil for the end;
      `released`: the same two, when the operator gave its place up
    * `edited`: `old_title` and `old_body`, whole
    * `aliased`: the alias as its `reason`; `deleted`

  A later version may write a fact of another word, so a reader passes over one it does not know.
  """
  @spec history(GenServer.server(), String.t()) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def history(records, key), do: call(records, {:history, key})

  @doc """
  What was written since: the facts of `project` (a name, nil for the records with no project, or
  `:all`), oldest first. `opts` is `since:` (a fact's id, 0 by default: from the first) and
  `limit:` (1 to #{@max_changes}, #{@changes} by default). Answers `{:ok, %{facts: facts, next:
  id, more: more?}}`: `next` is the last fact's id, or `since` when there is none, and is the
  `since:` of the next page. Refused `{:bad, :project}`, `{:bad, :since}`, `{:bad, :limit}` or
  `{:bad, :opts}`.

  A fact is as `history/2` gives it, but for `old_body`, which only the history has. A link
  between two projects is one fact and belongs to both, each as it was at that write.

      {:ok, %{seen: seen}} = Records.list(records, %{project: "app"})
      {:ok, %{facts: [%{fact: "moved", key: "FEAT-1"}], next: next, more: false}} =
        Records.changes(records, "app", since: seen)
  """
  @spec changes(GenServer.server(), String.t() | nil | :all, keyword) ::
          {:ok, %{facts: [map], next: non_neg_integer, more: boolean}}
          | {:refused, term}
          | {:unknown, term}
  def changes(records, project, opts \\ []), do: call(records, {:changes, project, opts})

  @doc """
  Applies several acts in one transaction, all or none, by an operator or a main session. `plan` is

    * `key`: a text of the caller's own. The same steps sent again under it, after an unknown
      answer, write nothing and answer as before, with `again: true`
    * `project`: the one its caller read, nil for the records with none, or `:all`. A step on a
      record of another is refused; a link needs one end in it, a `contains` its container
    * `seen`: what its caller has read, from `list/2`, `get/2`, `changes/3` or the plan before
    * `steps`: 1 to #{Plan.limits().steps}, in the order they are written. Their bodies have at
      most #{Plan.limits().bodies} bytes together

  A step is a map of `act`, a `reason` that is never empty, and the act's fields:

    * `"create"`: `create/3`'s but `asked`, its `project` the plan's; `ref`, a name for later steps
    * `"edit"`: `key`, and `title`, `body` or both
    * `"move"`: `key`, and `to`, `priority`, `type` or several
    * `"link"`: `from`, `type`, `to`, and `before` or `last`; `"unlink"`: `from`, `type`, `to`
    * `"place"`: `container`, `member`, and `before`, `last` or `release`

  Where a step names a record it may also name one an earlier step creates, `%{ref: name}`. Each
  step is checked as its single act, on what the steps before it wrote.

  Answers `{:ok, %{refs: %{name => key}, facts: {first, last} | nil, seen: id, again: boolean}}`:
  the ids of its facts, nil when all was so already, and the `seen` for the next plan. That is
  its own last fact, or the `seen` given when the project has facts its caller did not read.
  Refused, with nothing written:

    * `{:bad, field}`, `{:not_a_mover, by}`
    * `{:too_many, %{steps: n, max: max}}`, `{:too_large, %{bodies: bytes, max: max}}`
    * `{:key_taken, key}`: the key was used for other steps, or by another caller
    * `{:changed, %{newest: id, parts: parts}}`: written since `seen`. Each part is `%{step: i, key:
      key, part: part, fact: id}`, `part` one of `:text`, `:status`, `:priority`, `:type`, `:members`
      (a container's) and `{:link, type}`. The caller reads `changes/3` from its `seen` up to
      `newest`, and no less, before it plans again
    * `{:step, i, reason}`: step `i`, from 0, is refused: its single act's reason, or `{:bad,
      field}`, `{:no_reason, act}`, `{:no_ref, name}`, `{:ref_taken, name}`, `{:other_project, key}`

      {:ok, %{refs: %{"new" => "FEAT-9"}, seen: seen}} =
        Records.plan(records, "app-main", %{
          key: "split FEAT-1",
          project: "app",
          seen: seen,
          steps: [
            %{act: "create", kind: "feature", title: "Themes", project: "app", ref: "new", reason: "split"},
            %{act: "link", from: "FEAT-1", type: "contains", to: %{ref: "new"}, reason: "a part of it"},
            %{act: "move", key: "FEAT-1", priority: 1, reason: "first"}
          ]
        })
  """
  @spec plan(GenServer.server(), String.t(), map) ::
          {:ok, %{refs: map, facts: {integer, integer} | nil, seen: integer, again: boolean}}
          | {:refused, term}
          | {:unknown, term}
  def plan(records, by, plan), do: call(records, {:plan, by, plan})

  @doc """
  Marks `by`'s newest open request (`CodingAgentFramework.Records.Requests`) as filed: `change`
  is `%{key: "FEAT-n"}`, a live feature it is filed to, or `%{key: "none", reason: text}` for a
  prompt that asks nothing. Answers `{:ok, %{source: source, record: key | nil}}`,
  `{:refused, :no_open_request}`, or `{:refused, :no_requests}` when the part reads no requests.
  `create/3` with `asked: true` marks it with the feature it writes.
  """
  @spec mark(GenServer.server(), String.t(), map) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def mark(records, by, change), do: call(records, {:mark, by, change})

  @doc """
  The request rule for the app's held `Stop` (`Records.tla`'s StopPass, Fallback): a
  `ToolHooks.stop/3` as it stands, so an app's own `stop/3` calls it first and its block wins.
  A main session's turn with a request still open is blocked once with a short reminder to
  record it; at its next `Stop`, each request still open is filed as a `triage` feature from its
  text (title its first line, body the whole text, mover `records`, reason
  `unrecorded_request`), and the turn passes. Any other turn passes, and so does every `Stop`
  while the part is not running: its sweep at the next start files what that left.

      def stop(event, opts, part) do
        with :pass <- CodingAgentFramework.Records.stop_rule(event, opts, part),
             do: App.Board.done?(part.(:mailbox), event.agent)
      end
  """
  @spec stop_rule(map, term, (atom -> pid | nil)) :: :pass | {:block, String.t()}
  def stop_rule(event, _opts, part) do
    with pid when is_pid(pid) <- part.(:records),
         {:block, reason} <- call(pid, {:stop, event}) do
      {:block, reason}
    else
      _ -> :pass
    end
  end

  defp call(records, request) do
    GenServer.call(records, request, @timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_records}
    :exit, {:timeout, _} -> {:unknown, {:timeout, @timeout}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    with {:ok, table} <- Status.new(opts[:table]),
         {:ok, guards} <- guards(opts[:guards]),
         {:ok, keys} <- Keys.new(opts),
         {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         {:ok, requests} <- requests(opts),
         {:ok, events} <- events(opts) do
      s = %{
        db: db,
        notify: Keyword.get(opts, :notify, fn _ -> :ok end),
        clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
        role: Keyword.get(opts, :role, fn _ -> "main" end),
        prefixes: Keyword.get(opts, :prefixes, %{}),
        table: table,
        guards: guards,
        keys: keys,
        requests: requests,
        events: events,
        intake: Keyword.get(opts, :intake, fn -> nil end),
        # The reason of the plan's step being written; nil for a single act.
        why: nil,
        # The place `Intake` last stored for this reader.
        given: nil,
        again: nil,
        again_after: Keyword.get(opts, :again_after, 5_000)
      }

      {:ok, s, {:continue, :sweep}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  # The app's guards (F-558): `{module, opts}`, the module's `guard/4` called in each move's
  # write.
  defp guards(nil), do: {:ok, nil}

  defp guards({module, _opts} = guards) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :guard, 4),
      do: {:ok, guards},
      else: {:refused, {:bad, :guards}}
  end

  defp guards(_guards), do: {:refused, {:bad, :guards}}

  # The request reader's sources, when the tree gives them: `Intake`'s and `Mailbox`'s files.
  defp requests(opts) do
    if opts[:intake_db] do
      with {:ok, intake} <- IntakeTable.open(opts[:intake_db]),
           {:ok, mailbox} <- MailboxTable.open(Keyword.fetch!(opts, :mailbox_db)) do
        {:ok,
         %{
           intake: intake,
           mailbox: mailbox,
           host: Keyword.fetch!(opts, :host),
           agent: Keyword.fetch!(opts, :agent),
           role: Keyword.get(opts, :role, fn _ -> "main" end)
         }}
      end
    else
      {:ok, nil}
    end
  end

  # The event reader's source, when the tree gives it: `Delegates`' and `Sessions`' file.
  defp events(opts) do
    if opts[:delegates_db],
      do: Events.open(opts[:delegates_db], Keyword.fetch!(opts, :host)),
      else: {:ok, nil}
  end

  # The sweep after a start (`Records.tla`'s Sweep, F-429's new-5): each request whose turn
  # ended while no hold kept it (the framework was down at its `Stop`, or its hold was drained)
  # is filed now. A first start reads from the sources' ends, so no request asked before the
  # part existed is filed. It sweeps again once a day, when it gives its place to `Intake` again,
  # so its prune keeps every prompt not read yet and the place never goes stale while it runs.
  #
  # A busy store skips the work (F-787): the sweep, the event read and the place are tried again
  # after `@again`, and until then a cue or a call reads on as it always does.
  @impl true
  def handle_continue(:sweep, s) do
    send(self(), :place)
    {:noreply, Skip.tick(__MODULE__, s, &catch_up/1)}
  end

  @impl true
  # F-860 (`CueMerge.tla`): the read goes on from the stored place, so it answers every cue
  # queued before it.
  def handle_cast(:events, s) do
    Queued.take({:"$gen_cast", :events})
    {:noreply, __MODULE__ |> Skip.tick(s, &read_events/1) |> merged(:events)}
  end

  # F-860: taken, the queued cues bring nothing more, so a check a busy store skipped arms its
  # cue again after `again_after:` (`Queued.again/4`).
  defp merged(%{busy: %{streak: n}} = s, cue) when n > 0,
    do: %{s | again: Queued.again(:busy, s.again, {:"$gen_cast", cue}, s.again_after)}

  defp merged(s, _cue), do: s

  @impl true
  def handle_info(:place, s) do
    s = Skip.tick(__MODULE__, s, &(&1 |> catch_up() |> give_place()))
    Process.send_after(self(), :place, if(s.busy.streak > 0, do: @again, else: @place_every))
    {:noreply, s}
  end

  defp catch_up(s) do
    if s.requests, do: sweep(s)
    read_events(s)
  end

  @impl true
  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  defp handle_request({:history, key}, _from, s) do
    {:reply, with({:ok, r, _} <- find(s, key), do: {:ok, fact_views(s, Table.facts(s.db, r.id))}),
     s}
  end

  # One more than the page is read, which says whether there is more.
  defp handle_request({:changes, project, opts}, _from, s) do
    reply =
      with {:ok, since, limit} <- page(project, opts) do
        {facts, rest} = s.db |> Table.changes(project, since, limit + 1) |> Enum.split(limit)
        next = if facts == [], do: since, else: List.last(facts).id
        {:ok, %{facts: fact_views(s, facts), next: next, more: rest != []}}
      end

    {:reply, reply, s}
  end

  defp handle_request({:lookup, key}, _from, s) do
    {:reply, with({:ok, r, form} <- find(s, key), do: {:ok, %{record: r, form: form}}), s}
  end

  defp handle_request({:get, key}, _from, s) do
    reply =
      with {:ok, r, form} <- find(s, key) do
        counts = Map.new(link_groups(s, r), fn {group, all} -> {group, length(all)} end)
        links = link_views(s, r, @max_list)
        seen = Table.newest_fact(s.db)
        {:ok, %{record: r, form: form, links: links, link_counts: counts, seen: seen}}
      end

    {:reply, reply, s}
  end

  defp handle_request({:moves, by, key}, _from, s) do
    reply =
      with {:ok, r} <- live(s, key),
           true <- r.kind == "feature" or {:refused, {:not_a_feature, r.key}} do
        to = Status.moves(s.table, r.status, r.blocked_from, mover(s, by))
        {:ok, %{key: r.key, status: r.status, to: to}}
      end

    {:reply, reply, s}
  end

  defp handle_request({:list, filter}, _from, s), do: {:reply, select(s, filter, nil), s}

  defp handle_request({:search, text, filter}, _from, s) do
    reply =
      if is_binary(text) and String.trim(text) != "",
        do: select(s, filter, text),
        else: {:refused, {:bad, :text}}

    {:reply, reply, s}
  end

  defp handle_request({:create, by, _} = request, _from, s), do: write_call(request, by, s)

  defp handle_request({kind, by, _, _} = request, _from, s) when kind in [:move, :edit, :delete],
    do: write_call(request, by, s)

  defp handle_request({kind, by, _, _, _} = request, _from, s) when kind in [:unlink, :place],
    do: write_call(request, by, s)

  defp handle_request({:link, by, _, _, _, _} = request, _from, s),
    do: write_call(request, by, s)

  defp handle_request({:alias, _, _} = request, _from, s), do: write_call(request, "app", s)

  defp handle_request({:plan, by, _}, _from, s) when not is_binary(by) or by == "",
    do: {:reply, {:refused, {:bad, :by}}, s}

  defp handle_request({:plan, by, plan}, _from, s) do
    with {:ok, plan} <- Plan.new(plan),
         true <- mover(s, by) in ~w(operator main) or {:refused, {:not_a_mover, by}},
         true <- plan.seen <= Table.newest_fact(s.db) or {:refused, {:bad, :seen}} do
      write = fn request, reason -> write(%{s | why: reason}, request) end
      context = %{db: s.db, by: by, at: s.clock.(), find: &find(s, &1), write: write}
      {reply, ids} = Plan.run(plan, context)
      if ids != [], do: s.notify.(%{topic: "records", ids: ids})
      {:reply, reply, s}
    else
      refused -> {:reply, refused, s}
    end
  end

  defp handle_request({:mark, by, _} = request, _from, s), do: write_call(request, by, s)

  defp handle_request({:stop, event}, _from, s), do: {:reply, stop(s, event), s}

  defp handle_request(_request, _from, s), do: {:reply, {:refused, {:bad, :request}}, s}

  # Who writes is a name, which the history keeps; then the write, in one transaction.
  defp write_call(_request, by, s) when not is_binary(by) or by == "",
    do: {:reply, {:refused, {:bad, :by}}, s}

  defp write_call(request, _by, s) do
    # The requests are read before the write's transaction (F-836): read inside it, a slow
    # read of the two sources held the shared file's write lock for as long as it took.
    if marks?(request) and s.requests != nil, do: scan(s)
    {reply, ids} = written(Table.transaction(s.db, fn -> write(s, request) end))
    if ids != [], do: s.notify.(%{topic: "records", ids: ids})
    {:reply, reply, s}
  end

  # Whether the write marks its caller's newest open request (`mark_newest/3`).
  defp marks?({:mark, _by, %{key: _}}), do: true
  defp marks?({:create, _by, %{asked: true}}), do: true
  defp marks?(_request), do: false

  defp write(_s, {:create, _by, f}) when not is_map(f), do: {:refused, {:bad, :fields}}

  defp write(s, {:create, by, f}) do
    with {:ok, kind} <- fetch_in(f, :kind, Map.keys(Keys.kinds())),
         {:ok, title} <- line(f[:title], :title),
         :ok <- body(f[:body]),
         :ok <- optional(f[:project], &(is_binary(&1) and &1 != ""), :project),
         {:ok, meta} <- meta(f[:meta]),
         :ok <- priority(kind, f[:priority]),
         {:ok, type} <- Keys.type(s.keys, kind, f[:type], :create),
         true <-
           f[:asked] in [nil, false] or (f[:asked] == true and kind == "feature") or
             {:refused, {:bad, :asked}} do
      now = s.clock.()
      number = Table.next_number(s.db, kind)
      feature = kind == "feature"

      id =
        Table.insert(s.db,
          kind: kind,
          number: number,
          project: f[:project],
          title: title,
          body: f[:body],
          status: if(feature, do: s.table.create),
          priority: f[:priority],
          meta: meta,
          type: type,
          created_by: by,
          created_at: now,
          updated_at: now
        )

      made = %{id: id, project: f[:project]}
      fact(s, made, by, "created", nil, to_status: if(feature, do: s.table.create))
      # `asked: true` marks the caller's newest open request with it (`Records.tla`'s Record).
      marked = if f[:asked] == true, do: mark_newest(s, by, record: id)
      {{:ok, Map.put(view(s, Table.row(s.db, id)), :marked, marked)}, [id]}
    end
    |> written()
  end

  defp write(s, {:link, by, from, type, to, opts}) do
    with true <- type in @types or {:refused, {:bad, :type}},
         {:ok, want} <- link_want(type, opts),
         {:ok, a} <- live(s, from),
         {:ok, b} <- live(s, to),
         {:ok, want} <- named(s, want, a, b),
         :ok <- acyclic(s, type, a, b),
         {:new, true} <- {:new, not Table.linked?(s.db, a.id, b.id, type)},
         {:ok, before} <- room(s, type, a, b, want),
         :ok <- if(type == "contains", do: uncrossed(s, by, a, b, before), else: :ok) do
      :written = Table.link(s.db, a.id, b.id, type, by, s.clock.())

      if type == "contains" do
        Order.put(s.db, a.id, b.id, before)
        # A position the operator did not name is no place of theirs.
        if want != :any and operator?(s, by), do: Order.pin(s.db, a.id, b.id, "operator")
      end

      link_fact(s, by, "linked", a, type, b, before: before)

      if type == "proves" and a.kind == "proof" and b.kind == "feature" and
           is_binary(s.table.events["proves"]),
         do: event_move(s, b, s.table.events["proves"], by, "#{a.key} proves it")

      {{:ok, :written}, [a.id, b.id]}
    else
      {:new, false} -> {{:ok, :already}, []}
      refused -> refused
    end
    |> written()
  end

  defp write(s, {:place, by, container, member, change}) do
    with true <- mover(s, by) in ~w(operator main) or {:refused, {:not_a_mover, by}},
         {:ok, want} <- place_want(change),
         :ok <- optional(change[:reason], &is_binary/1, :reason),
         {:ok, a} <- live(s, container),
         {:ok, b} <- live(s, member),
         true <- Table.linked?(s.db, a.id, b.id, "contains") or not_in(a, b),
         pinned = b.id in Order.pins(s.db, a.id),
         true <- operator?(s, by) or not pinned or {:refused, {:operator_placed, [b.key]}} do
      if want == :release,
        do: release(s, by, a, b, pinned, change[:reason]),
        else: put_member(s, by, a, b, pinned, want, change[:reason])
    end
    |> written()
  end

  defp write(s, {:unlink, by, from, type, to}) do
    with true <- type in @types or {:refused, {:bad, :type}},
         {:ok, a, _} <- find(s, from),
         {:ok, b, _} <- find(s, to),
         :ok <- if(type == "contains", do: leaves(s, by, a, b), else: :ok) do
      case Table.unlink(s.db, a.id, b.id, type) do
        :removed ->
          if type == "contains", do: Order.tidy(s.db, a.id)
          link_fact(s, by, "unlinked", a, type, b)
          {{:ok, :removed}, [a.id, b.id]}

        :gone ->
          {{:ok, :gone}, []}
      end
    end
    |> written()
  end

  defp write(_s, {:move, _by, _key, change}) when not is_map(change),
    do: {:refused, {:bad, :change}}

  defp write(s, {:move, by, key, change}) do
    mover = mover(s, by)

    with true <- mover in ~w(operator main) or {:refused, {:not_a_mover, by}},
         {:ok, r} <- live(s, key),
         true <- r.kind == "feature" or {:refused, {:not_a_feature, r.key}},
         :ok <- priority("feature", change[:priority]),
         {:ok, type} <- Keys.type(s.keys, "feature", change[:type], :update),
         {:ok, fields} <- status_change(s, r, change, mover),
         :ok <- guard(s, r, fields[:status], mover, by, change[:reason]) do
      fields =
        if is_integer(change[:priority]),
          do: [{:priority, change[:priority]} | fields],
          else: fields

      typed = type != nil and type != r.type
      fields = if typed, do: [{:type, type} | fields], else: fields

      # The type it has already: nothing is written, so no fact is left.
      if fields == [] do
        {if(type, do: {:ok, r}, else: {:refused, {:bad, :change}}), []}
      else
        Table.update(s.db, r.id, [{:updated_at, s.clock.()} | fields])

        # The mover is written on a status move alone: one of `Status.movers/0`.
        moved = fields[:status] != nil

        if moved or fields[:priority] != nil do
          fact(s, r, by, if(moved, do: "moved", else: "prioritized"), if(moved, do: mover),
            from_status: fields[:status] && r.status,
            to_status: fields[:status],
            priority: fields[:priority],
            reason: change[:reason]
          )
        end

        # A type change is its own history row, its reason the old type and the new.
        if typed, do: fact(s, r, by, "typed", nil, reason: typed_reason(r, type, change))

        {{:ok, view(s, Table.row(s.db, r.id))}, [r.id]}
      end
    end
    |> written()
  end

  defp write(_s, {:edit, _by, _key, change}) when not is_map(change),
    do: {:refused, {:bad, :change}}

  defp write(s, {:edit, by, key, change}) do
    with true <- mover(s, by) in ~w(operator main) or {:refused, {:not_a_mover, by}},
         {:ok, text} <- edit_text(change),
         :ok <- optional(change[:reason], &is_binary/1, :reason),
         {:ok, r} <- live(s, key) do
      case Enum.reject(text, fn {field, v} -> Map.fetch!(r, field) == v end) do
        [] ->
          {{:ok, r}, []}

        fields ->
          Table.update(s.db, r.id, [{:updated_at, s.clock.()} | fields])
          old = [old_title: r.title, old_body: r.body]
          fact(s, r, by, "edited", nil, [{:reason, change[:reason]} | old])
          {{:ok, view(s, Table.row(s.db, r.id))}, [r.id]}
      end
    end
    |> written()
  end

  defp write(s, {:delete, by, key, reason}) do
    with true <- mover(s, by) == "operator" or {:refused, :operator_only},
         true <- is_nil(reason) or is_binary(reason) or {:refused, {:bad, :reason}},
         {:ok, r} <- live(s, key) do
      now = s.clock.()
      Table.update(s.db, r.id, deleted_at: now, updated_at: now)
      # Deleted, it pins nothing.
      for container <- Order.pinned_in(s.db, r.id), do: Order.tidy(s.db, container)
      fact(s, r, by, "deleted", nil, reason: reason)
      {{:ok, view(s, Table.row(s.db, r.id))}, [r.id]}
    end
    |> written()
  end

  defp write(s, {:alias, name, key}) do
    # An alias never has a key's shape, prefixed or not, so aliases and keys stay apart and a
    # lookup has one answer (`Records.tla`'s `KeysUnique`; F-429's new-6).
    with true <-
           (is_binary(name) and name != "" and Keys.parse(s.keys, name) == :none) or
             {:refused, {:bad, :alias}},
         {:ok, r, _} <- find(s, key) do
      case Table.add_alias(s.db, name, r.id, s.clock.()) do
        :written ->
          fact(s, r, "app", "aliased", nil, reason: name)
          {:ok, [r.id]}

        :already ->
          {:ok, []}

        {:taken, _} ->
          {{:refused, {:alias_taken, name}}, []}
      end
    end
    |> written()
  end

  defp write(%{requests: nil}, {:mark, _by, _change}), do: {:refused, :no_requests}

  defp write(s, {:mark, by, %{key: key} = change}) do
    with {:ok, fields, answer} <- mark_fields(s, key, change[:reason]),
         source when is_binary(source) <- mark_newest(s, by, fields) do
      {{:ok, %{source: source, record: answer}}, []}
    else
      nil -> {:refused, :no_open_request}
      refused -> refused
    end
    |> written()
  end

  defp write(_s, {:mark, _by, _change}), do: {:refused, {:bad, :change}}

  # The starts past the place and those still pending (`Records.tla`'s ReadStart). The rows
  # are read first, outside the write's transaction, so the shared file is locked only for the
  # writes: each start not kept yet, with its move, and the place, in one transaction. Only this
  # process moves the place, so a read before the transaction reads what it then writes past.
  # A full batch reads on at once.
  defp read_events(%{events: nil} = s), do: s

  defp read_events(s) do
    place =
      case Table.place(s.db, "delegates") do
        nil -> Events.ends(s.events)
        place -> place
      end

    pending = Enum.map(Table.pending_events(s.db, Events.prefix(s.events.host)), &Events.id/1)
    {starts, moved} = Events.read(s.events, place, pending)

    ids =
      Table.transaction(s.db, fn ->
        ids = for start <- starts, id = start_event(s, start), do: id
        Table.put_place(s.db, "delegates", moved)
        ids
      end)

    if ids != [], do: s.notify.(%{topic: "records", ids: Enum.uniq(ids)})
    if moved - place >= Events.batch(), do: GenServer.cast(self(), :events)
    s
  end

  # One start, unless it is kept already (`Records.tla`'s `done`): kept with what came of it,
  # and the feature's id when it wrote to one.
  defp start_event(s, start) do
    done = Table.event(s.db, start.source)

    cond do
      done not in [nil, "pending"] ->
        nil

      start.state == :started ->
        {outcome, id} = tied_event(s, start)
        Table.put_event(s.db, start.source, outcome, id, s.clock.())
        id

      true ->
        Table.put_event(s.db, start.source, Atom.to_string(start.state), nil, s.clock.())
        nil
    end
  end

  defp tied_event(s, start) do
    with {:ok, key, _} <- Events.tie(start.meta),
         to when is_binary(to) <- s.table.events[start.meta["role"]] || :untied,
         {:ok, r} <- live(s, key),
         true <- r.kind == "feature" do
      reason = "#{start.meta["role"]} #{start.name} started (#{start.source})"
      {event_move(s, r, to, start.name, reason), r.id}
    else
      :untied -> {"untied", nil}
      _ -> {"no_feature", nil}
    end
  end

  # An event's move of feature `r` to `to` (`Records.tla`'s Event): along its edge from the
  # status it reads, or nothing, with a fact `event_not_moved` naming the status and the target.
  defp event_move(s, r, to, by, reason) do
    # A guard's refusal moves nothing, and the event is kept as not moved with its reason.
    {allowed, reason} =
      if Status.allowed?(s.table, r.status, to, r.blocked_from, "event") do
        case guard(s, r, to, "event", by, reason) do
          :ok -> {true, reason}
          {:refused, why} -> {false, "#{reason}; guard: #{inspect(why)}"}
        end
      else
        {false, reason}
      end

    if allowed do
      Table.update(s.db, r.id, status: to, blocked_from: left(s, r, to), updated_at: s.clock.())

      fact(s, r, by, "moved", "event",
        from_status: r.status,
        to_status: to,
        reason: reason
      )

      "moved"
    else
      fact(s, r, by, "event_not_moved", "event",
        from_status: r.status,
        to_status: to,
        reason: reason
      )

      "not_moved"
    end
  end

  # A request is marked with a live feature, or `none` with a reason.
  defp mark_fields(_s, "none", reason) do
    if is_binary(reason) and String.trim(reason) != "",
      do: {:ok, [no_request: reason], nil},
      else: {:refused, {:no_reason, "none"}}
  end

  defp mark_fields(s, key, _reason) do
    with {:ok, r} <- live(s, key),
         true <- r.kind == "feature" or {:refused, {:not_a_feature, r.key}},
         do: {:ok, [record: r.id], r.key}
  end

  # Marks `agent`'s newest open request with `fields`: its source, or nil when none is open.
  # It runs in the write's transaction, so it reads only the requests kept: `write_call/3`
  # scanned the sources before.
  defp mark_newest(%{requests: nil}, _agent, _fields), do: nil

  defp mark_newest(s, agent, fields) do
    case List.last(Table.open_requests(s.db, agent)) do
      nil ->
        nil

      r ->
        Table.mark(s.db, r.source, fields ++ [by: agent, marked_at: s.clock.()])
        r.source
    end
  end

  # The request rule a turn's held `Stop` asks (`Records.tla`'s StopPass and Fallback): a main
  # session's turn with requests open is blocked once, with the reminder; at a later `Stop` of
  # the session, once that block went out (its `Intake` row is deciding or answered with it),
  # each request still open is filed as a `triage` feature first, and the turn passes. Nothing
  # is written for the block: what holds it is `Intake`'s row, so a block that never went out
  # (the call timed out) leaves the next `Stop` to remind again.
  defp stop(%{requests: nil}, _event), do: :pass

  defp stop(s, %{agent: agent, account: account, session_id: sid})
       when is_binary(agent) and is_binary(sid) do
    open = if mover(s, agent) == "main", do: open_requests(s, agent), else: []

    cond do
      open == [] ->
        :pass

      # At most one block a turn: one since the turn's prompt, or since the oldest request open.
      Requests.blocked?(
        s.requests,
        account,
        sid,
        since(s, account, sid, hd(open).at),
        @reminder_mark
      ) ->
        file(s, open)
        :pass

      true ->
        {:block, @reminder}
    end
  end

  defp stop(_s, _event), do: :pass

  defp since(s, account, sid, at) do
    case Requests.turn_start(s.requests, account, sid) do
      nil -> at
      start -> min(start, at)
    end
  end

  # The requests of `agent` (or of every main session, for nil) not filed yet, oldest first.
  # Each read first keeps the requests in the next rows of the sources (at most a batch of
  # each), so the places move past every row read and an open request holds no place.
  defp open_requests(s, agent) do
    scan(s)
    Table.open_requests(s.db, agent)
  end

  # A source with no place yet is read from its end, whoever reads first (F-787): a call may come
  # before the start's sweep has run, and no request asked before the part existed is filed.
  defp scan(s) do
    kept = %{intake: Table.place(s.db, "intake"), mailbox: Table.place(s.db, "mailbox")}

    places =
      if kept.intake && kept.mailbox,
        do: kept,
        else: Map.merge(Requests.ends(s.requests), kept, fn _, last, place -> place || last end)

    {found, moved} = Requests.read(s.requests, places, s.clock.())

    # The file is locked only here, for the rows found and the places, in one transaction
    # (F-836). Only this process moves the places, so the read before it is still current.
    if found != [] or moved != kept do
      Table.transaction(s.db, fn ->
        Table.add_requests(s.db, found)
        if moved.intake != kept.intake, do: Table.put_place(s.db, "intake", moved.intake)
        if moved.mailbox != kept.mailbox, do: Table.put_place(s.db, "mailbox", moved.mailbox)
      end)
    end

    :ok
  end

  # The sweep (`Records.tla`'s Sweep): each open request whose turn ended with no hold to keep
  # it is filed.
  defp sweep(s) do
    s
    |> open_requests(nil)
    |> Enum.filter(&Requests.ended?(s.requests, &1))
    |> then(&file(s, &1))
  end

  # Each request filed as a `triage` feature from its text, mover `records`, reason
  # `unrecorded_request`, and marked with it, row first (`Records.tla`'s Kept).
  defp file(_s, []), do: :ok

  defp file(s, requests) do
    ids = Table.transaction(s.db, fn -> Enum.map(requests, &file_one(s, &1)) end)
    s.notify.(%{topic: "records", ids: ids})
  end

  defp file_one(s, r) do
    now = s.clock.()
    meta = %{"request" => r.source, "agent" => r.agent, "session_id" => r.session_id}

    id =
      Table.insert(s.db,
        kind: "feature",
        number: Table.next_number(s.db, "feature"),
        title: title(r.text),
        body: r.text,
        status: s.table.create,
        meta: JSON.encode!(meta),
        created_by: "records",
        created_at: now,
        updated_at: now
      )

    fact(s, %{id: id, project: nil}, "records", "created", "records",
      to_status: s.table.create,
      reason: "unrecorded_request"
    )

    Table.mark(s.db, r.source, record: id, by: "records", marked_at: now)
    id
  end

  # A request's title: its first line that is not blank, at most 120 characters.
  defp title(text) do
    line =
      (text || "")
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.find("", &(&1 != ""))

    if line == "", do: "(an empty request)", else: String.slice(line, 0, 120)
  end

  defp give_place(s) do
    with pid when pid != nil <- s.intake.(),
         place when is_integer(place) <- Table.place(s.db, "intake"),
         {:ok, given} <- Intake.place(pid, @reader, "UserPromptSubmit", place) do
      %{s | given: given}
    else
      _ -> s
    end
  end

  # A record's links grouped by type and direction, each `{type, direction, other_id}`.
  defp link_groups(s, r) do
    s.db
    |> Table.links_of(r.id)
    |> Enum.map(fn {f, t, type} -> if f == r.id, do: {type, :out, t}, else: {type, :in, f} end)
    |> Enum.group_by(fn {type, dir, _} -> {type, dir} end)
  end

  # Its links as `%{type, direction, record}`, at most `limit` of each type and direction
  # (nil: every one).
  defp link_views(s, r, limit) do
    for {_, group} <- Enum.sort(link_groups(s, r)),
        {type, dir, other} <- if(limit, do: Enum.take(group, limit), else: group),
        do: %{type: type, direction: dir, record: view(s, Table.row(s.db, other))}
  end

  defp written({_reply, ids} = done) when is_list(ids), do: done
  defp written(refused), do: {refused, []}

  # A move of status: along the table, with a reason; nothing when `to` is not given.
  defp status_change(_s, _r, %{to: nil}, _mover), do: {:ok, []}

  defp status_change(s, r, %{to: to} = change, mover) do
    cond do
      not is_binary(change[:reason]) or String.trim(change[:reason]) == "" ->
        {:refused, {:no_reason, r.key}}

      not Status.allowed?(s.table, r.status, to, r.blocked_from, mover) ->
        allowed = Status.moves(s.table, r.status, r.blocked_from, mover)
        {:refused, {:not_allowed, %{from: r.status, to: to, allowed: allowed}}}

      true ->
        {:ok, [status: to, blocked_from: left(s, r, to)]}
    end
  end

  defp status_change(_s, _r, _change, _mover), do: {:ok, []}

  # The state a move into a blocking state leaves, kept so the feature goes back to it.
  defp left(s, r, to), do: if(Status.keeps_left?(s.table, to), do: r.status)

  # The app's guard on a status move, in the write's transaction, so it reads the links and
  # the records as this write sees them (`Records.tla`'s GuardOK, GuardsHeld). Its refusal is
  # the move's answer; nothing is written.
  defp guard(%{guards: nil}, _r, _to, _mover, _by, _reason), do: :ok
  defp guard(_s, _r, nil, _mover, _by, _reason), do: :ok

  defp guard(%{guards: {module, opts}} = s, r, to, mover, by, reason) do
    move = %{from: r.status, to: to, mover: mover, by: by, reason: reason}

    case module.guard(r, move, link_views(s, r, nil), opts) do
      :ok -> :ok
      {:refused, _} = refused -> refused
      other -> {:refused, {:guard, {:bad_answer, other}}}
    end
  rescue
    error -> {:refused, {:guard, {:raised, Exception.message(error)}}}
  end

  # Where a new member is to go: `Order`'s want, its member still a key.
  defp link_want(_type, []), do: {:ok, :any}
  defp link_want("contains", before: key) when is_binary(key), do: {:ok, {:before, key}}
  defp link_want("contains", last: true), do: {:ok, :last}

  defp link_want(_type, [{field, _} | _]) when field in [:before, :last],
    do: {:refused, {:bad, field}}

  defp link_want(_type, _opts), do: {:refused, {:bad, :opts}}

  defp place_want(change) when is_map(change) do
    case Map.to_list(Map.take(change, [:before, :last, :release])) do
      [before: key] when is_binary(key) -> {:ok, {:before, key}}
      [before: _] -> {:refused, {:bad, :before}}
      [last: true] -> {:ok, :last}
      [release: true] -> {:ok, :release}
      _ -> {:refused, {:bad, :change}}
    end
  end

  defp place_want(_change), do: {:refused, {:bad, :change}}

  # The member a call names to stand before: live, in `a`, and not `b` itself.
  defp named(s, {:before, key}, a, b) do
    with {:ok, m} <- live(s, key),
         true <- m.id != b.id or {:refused, {:bad, :before}},
         true <- Table.linked?(s.db, a.id, m.id, "contains") or not_in(a, m),
         do: {:ok, {:before, m.id}}
  end

  defp named(_s, want, _a, _b), do: {:ok, want}

  defp not_in(a, b), do: {:refused, {:not_in, %{container: a.key, member: b.key}}}

  defp put_member(s, by, a, b, pinned, want, reason) do
    with {:ok, want} <- named(s, want, a, b),
         {:ok, before} <- room(s, "contains", a, b, want),
         :ok <- uncrossed(s, by, a, b, before) do
      # Its place now is before the next one, a deleted one too, as `room/5` answers a place.
      stands = Order.next(s.db, a.id, b.id) == before

      # The operator's place is written also where the member stands: it holds from then on.
      pin = operator?(s, by) and not pinned

      if stands and not pin do
        {{:ok, :already}, []}
      else
        if not stands, do: Order.put(s.db, a.id, b.id, before)
        if pin, do: Order.pin(s.db, a.id, b.id, "operator")
        place_fact(s, by, "placed", a, b, before: before, reason: reason)
        {{:ok, :placed}, [a.id, b.id]}
      end
    end
  end

  defp release(s, by, a, b, pinned, reason) do
    cond do
      not operator?(s, by) ->
        {:refused, :operator_only}

      not pinned ->
        {{:ok, :already}, []}

      true ->
        Order.pin(s.db, a.id, b.id, nil)
        Order.tidy(s.db, a.id)
        place_fact(s, by, "released", a, b, reason: reason)
        {{:ok, :released}, [a.id, b.id]}
    end
  end

  # A place's one fact: of the member, naming its container.
  defp place_fact(s, by, fact, a, b, more),
    do: fact(s, b, by, fact, nil, [other: a.id, other_project: a.project] ++ more)

  defp operator?(s, by), do: mover(s, by) == "operator"

  # Whether `b` gets before `before` in `a` past no member the operator placed (`RecordPlans.tla`'s
  # Crosses), unless the operator moves it. A record that never was in `a` crosses none.
  defp uncrossed(s, by, a, b, before) do
    with false <- operator?(s, by),
         [_ | _] = ids <- Order.crossed(s.db, a.id, b.id, before) do
      keys = keys(s, ids)
      {:refused, {:operator_placed, Enum.map(ids, &keys[&1])}}
    else
      _ -> :ok
    end
  end

  # Whether `by` may unlink member `b` of `a`; its slot is kept when it is not the operator's
  # unlink. A deleted member or container holds no place.
  defp leaves(s, by, a, b) do
    cond do
      operator?(s, by) or a.deleted_at != nil or b.deleted_at != nil -> :ok
      b.id in Order.pins(s.db, a.id) -> {:refused, {:operator_placed, [b.key]}}
      true -> Order.leave(s.db, a.id, b.id)
    end
  end

  # Whether the order holds this link (`RecordPlans.tla`'s OrderKeepsBlocks), read in the write's
  # transaction: for a `contains`, the member `b` then stands before, or nil; for a `blocks`, no
  # container has the two the other way round.
  defp room(s, "contains", a, b, want) do
    # A position is checked on the member named and on those `b`'s own links name.
    pairs = Order.pairs(s.db, b.id)
    named = with {:before, id} <- want, do: [id], else: (_ -> [])
    ids = Enum.uniq(named ++ Enum.flat_map(pairs, &Tuple.to_list/1)) -- [b.id]

    with {:wrong, pairs} <- Order.position(Order.members(s.db, a.id, ids), b.id, pairs, want),
         do: block_order(s, a.id, pairs)
  end

  defp room(s, "blocks", a, b, _want) do
    case Order.against(s.db, a.id, b.id) do
      nil -> {:ok, nil}
      container -> block_order(s, container, [{a.id, b.id}])
    end
  end

  defp room(_s, _type, _a, _b, _want), do: {:ok, nil}

  defp block_order(s, container, pairs) do
    ids = pairs |> Enum.flat_map(&Tuple.to_list/1) |> Enum.uniq()
    pins = Order.pins(s.db, container)
    keys = keys(s, [container | ids])
    placed = for id <- ids, id in pins, do: keys[id]
    pairs = Enum.map(pairs, fn {a, b} -> {keys[a], keys[b]} end)
    {:refused, {:block_order, %{container: keys[container], pairs: pairs, placed: placed}}}
  end

  # A `contains` or a `blocks` from `a` to `b` closes a cycle when `a` is `b` or `b` reaches
  # `a` by links of that type, however indirectly, by the links written: read here, in the
  # write's transaction.
  defp acyclic(_s, type, _a, _b) when type not in ~w(contains blocks), do: :ok
  defp acyclic(_s, _type, a, a), do: {:refused, {:cycle, [a.key, a.key]}}

  defp acyclic(s, type, a, b) do
    # Every link is read only for a cycle's path.
    case Table.reaches?(s.db, b.id, a.id, type) &&
           path(Table.links_by_type(s.db, type), [[b.id]], MapSet.new([b.id]), a.id) do
      none when none in [nil, false] -> :ok
      ids -> {:refused, {:cycle, [a.key | Enum.map(ids, &key(s, Table.row(s.db, &1)))]}}
    end
  end

  # Breadth first from each path's last id; a path is answered from its first id to `goal`.
  defp path(_contains, [], _seen, _goal), do: nil

  defp path(contains, paths, seen, goal) do
    case Enum.find(paths, &(hd(&1) == goal)) do
      nil ->
        next =
          for [last | _] = p <- paths,
              id <- Map.get(contains, last, []),
              not MapSet.member?(seen, id) or id == goal,
              do: [id | p]

        seen = MapSet.union(seen, MapSet.new(next, &hd/1))
        path(contains, Enum.uniq_by(next, &hd/1), seen, goal)

      p ->
        Enum.reverse(p)
    end
  end

  defp select(_s, filter, _text) when not is_map(filter), do: {:refused, {:bad, :filter}}

  defp select(s, filter, text) do
    with {:ok, where, args} <- where(s, filter, text),
         {:ok, offset} <- cursor(filter[:after]),
         {:ok, limit} <- limit(filter[:limit]) do
      [[count]] =
        CodingAgentFramework.Store.query(
          s.db,
          "SELECT COUNT(*) FROM records WHERE #{where}",
          args
        )

      container = if text, do: nil, else: container(s, filter[:linked])

      place =
        if container,
          do:
            "(SELECT place FROM record_links WHERE from_id = #{container} AND " <>
              "to_id = records.id AND type = 'contains'), "

      order =
        " ORDER BY #{place}priority IS NULL, priority, kind, number " <>
          "LIMIT #{limit} OFFSET #{offset}"

      rows = Enum.map(Table.rows(s.db, where <> order, args), &view(s, &1))
      rows = if container, do: placed_by(rows, Order.pins(s.db, container)), else: rows
      rows = if text, do: Enum.map(rows, &Map.put(&1, :match, match(&1.body, text))), else: rows
      cursor = if offset + length(rows) < count, do: offset + length(rows)
      seen = Table.newest_fact(s.db)
      {:ok, %{records: rows, count: count, cursor: cursor, seen: seen}}
    end
  end

  # The record whose members a list shows, in their order; `where/3` has checked the filter.
  defp container(s, %{key: key, type: "contains"} = l) do
    with "out" <- Map.get(l, :direction, "out"), {:ok, r, _} <- find(s, key) do
      r.id
    else
      _ -> nil
    end
  end

  defp container(_s, _linked), do: nil

  defp placed_by(rows, pins),
    do: Enum.map(rows, &Map.put(&1, :placed_by, if(&1.id in pins, do: "operator")))

  defp where(s, filter, text) do
    conds = [{"deleted_at IS NULL", []}]

    with {:ok, conds} <- add(conds, filter[:kind], &kind_cond/1),
         {:ok, conds} <- add(conds, filter[:status], &status_cond(s, &1)),
         {:ok, conds} <- add(conds, filter[:type], &type_cond(s, &1)),
         {:ok, conds} <- add(conds, filter[:project], &project_cond/1),
         {:ok, conds} <- add(conds, text, &text_cond/1),
         {:ok, conds} <- add(conds, filter[:linked], &linked_cond(s, &1)) do
      {sql, args} =
        Enum.reduce(conds, {[], []}, fn {c, a}, {sql, args} ->
          {[number(c, length(args)) | sql], args ++ a}
        end)

      {:ok, Enum.join(Enum.reverse(sql), " AND "), args}
    end
  end

  # Numbers each `?` of a condition after the arguments before it.
  defp number(cond, before) do
    {parts, _} =
      cond
      |> String.split("?")
      |> Enum.map_reduce(before, fn part, n -> {{part, n}, n + 1} end)

    [{first, _} | rest] = parts
    first <> Enum.map_join(rest, fn {part, n} -> "?#{n}" <> part end)
  end

  defp add(conds, nil, _cond), do: {:ok, conds}

  defp add(conds, value, cond) do
    with {:ok, c} <- cond.(value), do: {:ok, conds ++ [c]}
  end

  defp kind_cond(kind) do
    if Map.has_key?(Keys.kinds(), kind),
      do: {:ok, {"kind = ?", [kind]}},
      else: {:refused, {:bad, :kind}}
  end

  defp project_cond(p) when is_binary(p), do: {:ok, {"project = ?", [p]}}
  defp project_cond(_), do: {:refused, {:bad, :project}}

  defp status_cond(s, status) when is_binary(status), do: status_cond(s, [status])

  defp status_cond(s, statuses) when is_list(statuses) and statuses != [] do
    if Enum.all?(statuses, &(&1 in Status.all(s.table))),
      do: {:ok, {"status IN (#{Enum.map_join(statuses, ",", fn _ -> "?" end)})", statuses}},
      else: {:refused, {:bad, :status}}
  end

  defp status_cond(_s, _), do: {:refused, {:bad, :status}}

  defp type_cond(s, type) when is_binary(type), do: type_cond(s, [type])

  defp type_cond(s, types) when is_list(types) and types != [] do
    if Enum.all?(types, &(&1 in s.keys.types)),
      do: {:ok, {"type IN (#{Enum.map_join(types, ",", fn _ -> "?" end)})", types}},
      else: {:refused, {:bad, :type}}
  end

  defp type_cond(_s, _), do: {:refused, {:bad, :type}}

  defp text_cond(text) when is_binary(text) and text != "",
    do:
      {:ok,
       {"(instr(lower(title), lower(?)) > 0 OR instr(lower(coalesce(body, '')), lower(?)) > 0)",
        [text, text]}}

  defp text_cond(_), do: {:refused, {:bad, :text}}

  defp linked_cond(s, %{key: key, type: type} = l) when is_binary(key) and type in @types do
    with {:ok, r, _} <- find(s, key) do
      case Map.get(l, :direction, "out") do
        "out" ->
          {:ok,
           {"id IN (SELECT to_id FROM record_links WHERE from_id = ? AND type = ?)", [r.id, type]}}

        "in" ->
          {:ok,
           {"id IN (SELECT from_id FROM record_links WHERE to_id = ? AND type = ?)", [r.id, type]}}

        _ ->
          {:refused, {:bad, :direction}}
      end
    end
  end

  defp linked_cond(_s, _linked), do: {:refused, {:bad, :linked}}

  defp cursor(nil), do: {:ok, 0}
  defp cursor(n) when is_integer(n) and n in 0..@max_int, do: {:ok, n}
  defp cursor(_), do: {:refused, {:bad, :after}}

  defp limit(nil), do: {:ok, @max_list}
  defp limit(n) when is_integer(n) and n in 1..@max_list, do: {:ok, n}
  defp limit(_), do: {:refused, {:bad, :limit}}

  defp match(nil, _text), do: nil

  defp match(body, text) do
    down = String.downcase(text)

    body
    |> String.split("\n")
    |> Enum.find(&String.contains?(String.downcase(&1), down))
    |> case do
      nil -> nil
      line -> line |> String.trim() |> String.slice(0, 160)
    end
  end

  # The record `text` names: by key, by prefixed key while its project has that prefix, or by
  # alias.
  defp find(s, text) when is_binary(text) do
    found =
      case Keys.parse(s.keys, text) do
        {:ok, nil, kind, n} -> {Table.by_key(s.db, kind, n), :key}
        {:ok, pre, kind, n} -> {prefixed(s, Table.by_key(s.db, kind, n), pre), :prefixed}
        :none -> {nil, nil}
      end

    case found do
      {%{} = r, form} ->
        {:ok, view(s, r), form}

      _ ->
        case Table.by_alias(s.db, text) do
          nil -> {:refused, {:no_record, text}}
          r -> {:ok, view(s, r), :alias}
        end
    end
  end

  defp find(_s, text), do: {:refused, {:no_record, text}}

  defp prefixed(s, %{project: p} = r, pre) when is_binary(p),
    do: if(Map.get(s.prefixes, p) == pre, do: r)

  defp prefixed(_s, _r, _pre), do: nil

  defp live(s, text) do
    with {:ok, r, _} <- find(s, text) do
      if r.deleted_at, do: {:refused, {:deleted, r.key}}, else: {:ok, r}
    end
  end

  defp view(s, r) do
    r = Map.merge(r, %{key: key(s, r), meta: r.meta && JSON.decode!(r.meta)})

    case s.prefixes[r.project] do
      nil -> r
      pre -> Map.put(r, :prefixed, "#{pre}-#{r.key}")
    end
  end

  defp key(s, r), do: Keys.key(s.keys, r.kind, r.number)

  defp mover(s, by) when is_binary(by), do: to_string(s.role.(by))
  defp mover(_s, _by), do: "unknown"

  # One fact of record `r`, in the write's transaction, with the project it has now.
  defp fact(s, r, by, fact, mover, fields) do
    row = [record: r.id, project: r.project, fact: fact, mover: mover, by: by, at: s.clock.()]
    # A create, a link and an unlink take no reason of their own; a plan's step has one.
    Table.fact(s.db, row ++ Keyword.put_new(fields, :reason, s.why))
  end

  # A link's one fact: of the record it goes from, naming the one it goes to.
  defp link_fact(s, by, fact, a, type, b, more \\ []) do
    fields = [other: b.id, other_project: b.project, link_type: type]
    fact(s, a, by, fact, nil, fields ++ more)
  end

  defp page(project, _opts)
       when not (is_nil(project) or project == :all or (is_binary(project) and project != "")),
       do: {:refused, {:bad, :project}}

  defp page(_project, opts) do
    with true <-
           (Keyword.keyword?(opts) and Keyword.keys(opts) -- [:since, :limit] == []) or
             {:refused, {:bad, :opts}},
         since when is_integer(since) and since in 0..@max_id <- Keyword.get(opts, :since, 0),
         {_, n} when is_integer(n) and n in 1..@max_changes <-
           {:limit, Keyword.get(opts, :limit, @changes)} do
      {:ok, since, n}
    else
      {:refused, _} = refused -> refused
      {:limit, _} -> {:refused, {:bad, :limit}}
      _ -> {:refused, {:bad, :since}}
    end
  end

  # Facts as an answer gives them, their records as keys.
  defp fact_views(s, facts) do
    keys = keys(s, Enum.flat_map(facts, &[&1.record, &1.other, &1.before]))

    for f <- facts do
      f
      |> Map.drop([:record, :link_type])
      |> Map.merge(%{key: keys[f.record], other: keys[f.other], before: keys[f.before]})
      |> Map.put(:type, f.link_type)
    end
  end

  # Each record's key, by its id.
  defp keys(s, ids) do
    ids = ids |> Enum.uniq() |> Enum.reject(&is_nil/1)
    Map.new(Table.numbers(s.db, ids), fn {id, {kind, n}} -> {id, Keys.key(s.keys, kind, n)} end)
  end

  defp typed_reason(r, type, change) do
    reason = change[:reason]
    why = if is_binary(reason) and String.trim(reason) != "", do: ": " <> reason, else: ""
    "#{r.type || "none"} -> #{type}" <> why
  end

  # An edit's fields, those given: a key that is there with nil is a body taken away.
  defp edit_text(change) do
    given = Map.take(change, [:title, :body])

    with true <- given != %{} or {:refused, {:bad, :change}},
         {:ok, title} <-
           if(is_map_key(given, :title), do: line(given.title, :title), else: {:ok, nil}),
         :ok <- body(given[:body]) do
      {:ok, if(title, do: %{given | title: title}, else: given)}
    end
  end

  defp fetch_in(map, field, allowed) do
    if map[field] in allowed, do: {:ok, map[field]}, else: {:refused, {:bad, field}}
  end

  defp line(v, field) when is_binary(v) do
    t = String.trim(v)
    if t != "" and not String.contains?(t, "\n"), do: {:ok, t}, else: {:refused, {:bad, field}}
  end

  defp line(_v, field), do: {:refused, {:bad, field}}

  # Only a body that is given is checked: a longer one stored before still reads.
  defp body(b) when is_binary(b) and byte_size(b) > @max_body,
    do: {:refused, {:too_long, :body, @max_body}}

  defp body(b), do: optional(b, &is_binary/1, :body)

  defp optional(nil, _check, _field), do: :ok
  defp optional(v, check, field), do: if(check.(v), do: :ok, else: {:refused, {:bad, field}})

  defp priority(_kind, nil), do: :ok
  defp priority("feature", p) when is_integer(p) and p in 0..@max_int, do: :ok
  defp priority(_kind, _p), do: {:refused, {:bad, :priority}}

  # The app's own fields, written as JSON: one that does not encode is refused before the write.
  defp meta(nil), do: {:ok, nil}

  defp meta(m) when is_map(m) do
    {:ok, JSON.encode!(m)}
  rescue
    _ -> {:refused, {:bad, :meta}}
  end

  defp meta(_), do: {:refused, {:bad, :meta}}
end
