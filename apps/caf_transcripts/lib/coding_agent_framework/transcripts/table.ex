defmodule CodingAgentFramework.Transcripts.Table do
  @moduledoc """
  `transcripts_sessions`, one row per transcript a host's `Transcripts` reads, keyed by `{host,
  account, session_id}`, with its fold (`CodingAgentFramework.Transcripts.Fold`) and so its
  offset; and `transcripts_reads`, one row per `{host, account}` read at least once; and the turn costs
  its reads find, `CodingAgentFramework.TurnCosts`' tables, in the same file and transaction. Its table
  code is `CodingAgentFramework.Reader`'s, from `meta/0`. `Transcripts` is the one writer; any
  process may open the file and read. A `{host, account}` with no read row is `:unread`.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> {:ok, db} = CodingAgentFramework.Transcripts.Table.open(path)
      iex> CodingAgentFramework.Transcripts.Table.rows(db, "laptop", "work")
      :unread
  """

  alias CodingAgentFramework.{Reader, Store, TurnCosts}
  alias CodingAgentFramework.Transcripts.Fold

  @schema """
          CREATE TABLE IF NOT EXISTS transcripts_sessions (
            id INTEGER PRIMARY KEY,
            host TEXT NOT NULL, account TEXT NOT NULL, session_id TEXT NOT NULL, path TEXT NOT NULL,
            fold BLOB NOT NULL, rewrites INTEGER NOT NULL, problem TEXT, written_at INTEGER NOT NULL,
            UNIQUE (host, account, session_id));
          CREATE TABLE IF NOT EXISTS transcripts_reads (
            host TEXT NOT NULL, account TEXT NOT NULL, read_at INTEGER NOT NULL,
            PRIMARY KEY (host, account));
          """ <> TurnCosts.schema()

  @type db :: Store.db()

  @doc """
  The table as `Reader` reads and writes it; a `Tracker` source is made from it. A row as read
  holds its fold's fields beside its own: `offset`, `last_reply`, `ends_with_reply`, `prompts`,
  `subagents`, `usage`, `problems`, `problem_count` and `entries`, and the tool calls,
  `tools`, `agent_tools` and `last_event_at` (F-235), and `files`, each subagent file read by
  its agent id: `offset`, `size` (set when it was not read), `tool_use_id` (its parent's
  `Agent` call), `finished` (its meta's), `not_read` (`:finished` for one not read), `partial`
  and `problem` (F-237), and `partial`, true when the first read took only the file's last part
  (F-244), and `shells`, the open background commands by their call's id (F-443).
  """
  @spec meta() :: Reader.meta()
  def meta do
    %{
      schema: @schema,
      table: "transcripts_sessions",
      reads: "transcripts_reads",
      quiet: true,
      scope: [:host, :account],
      key: :session_id,
      data: [:path, :fold, :rewrites, :problem],
      read: [:read_at],
      dump: &dump/2,
      load: &to_row/1,
      topic: "transcripts",
      kind: :transcripts,
      name: :account
    }
  end

  @doc "Opens (and creates) the file at `path`, with the tables."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Reader.open(meta(), path)

  @doc """
  Opens the file as `open/1` does, for its writer, and sets the turn costs an earlier build
  keyed by account aside, to be copied (`CodingAgentFramework.TurnCosts.Repair`, F-892).
  """
  @spec open_writer(String.t()) :: {:ok, db} | {:refused, term}
  def open_writer(path), do: Store.open(path, @schema, finish: &TurnCosts.Repair.set_aside/1)

  @doc """
  A `{host, account}`'s rows and when it was first read, or last read a change (a quiet table,
  F-325); `:unread` before its first read.
  """
  @spec rows(db, String.t(), String.t()) :: :unread | {:ok, %{read_at: integer, rows: [map]}}
  def rows(db, host, account), do: Reader.rows(meta(), db, host: host, account: account)

  @doc "One session's row as `rows/3` gives it, by the table's key (F-870), or nil."
  @spec row(db, String.t(), String.t(), String.t()) :: map | nil
  def row(db, host, account, session_id) do
    key = [host: host, account: account, session_id: session_id]
    List.first(Reader.select(meta(), db, key))
  end

  @doc "The rows with these ids; an id with no row is absent."
  @spec rows_by_id(db, [integer]) :: [map]
  def rows_by_id(db, ids), do: Reader.rows_by_id(meta(), db, ids)

  @doc """
  Writes, per account, each `{session_id, row}` put (`path`, `fold`, `rewrites`, `problem`)
  and records that account's read at `at`, in one transaction. Answers per account, in order,
  the ids written and whether it was the account's first read.
  """
  @spec write(db, String.t(), [{String.t(), [{String.t(), map}]}], integer) :: [map]
  def write(db, host, puts, at) do
    writes =
      for {account, rows} <- puts,
          do:
            {[host: host, account: account], for({sid, row} <- rows, do: {:put, sid, row}),
             [read_at: at]}

    Reader.write(meta(), db, writes)
  end

  @doc """
  Writes as `write/4` does and, in the same transaction, each session's turn costs, `{account,
  session_id, taken}` with `taken` as `CodingAgentFramework.TurnCosts.Fold.take/1` gave it
  (`CodingAgentFramework.TurnCosts.write/5`), so a fold is never saved without the turns it
  read, nor the turns without their fold (F-487). Answers `{results, turn_ids}`; with no turns,
  `write/4`'s results and `[]`.
  """
  @spec write(db, String.t(), [{String.t(), [{String.t(), map}]}], integer, [
          {String.t(), String.t(), map}
        ]) :: {[map], [integer]}
  def write(db, host, puts, at, []), do: {write(db, host, puts, at), []}

  def write(db, host, puts, at, turns) do
    writes =
      for {account, rows} <- puts,
          do:
            {[host: host, account: account], for({sid, row} <- rows, do: {:put, sid, row}),
             [read_at: at]}

    Reader.write(meta(), db, writes, fn ->
      Enum.flat_map(turns, fn {account, sid, taken} ->
        TurnCosts.write(db, host, account, sid, taken)
      end)
    end)
  end

  @doc """
  The accounts under which `host`'s session `session_id` has a transcript row, the first read
  first. A move adds its new account's row and leaves the old one's (F-1066).
  """
  @spec accounts(db, String.t(), String.t()) :: [String.t()]
  def accounts(db, host, session_id) do
    where = "host = ?1 AND session_id = ?2 ORDER BY id"
    rows = Store.select(db, "transcripts_sessions", [:account], where, [host, session_id])
    Enum.map(rows, & &1.account)
  end

  @doc """
  The writer's own view of its rows on a host, by `{account, session_id}`: each one's path,
  whole fold (its seam included, which `rows/3` leaves out), rewrites and problem. A writer
  loads them at its start.
  """
  @spec folds(db, String.t()) :: %{{String.t(), String.t()} => map}
  def folds(db, host) do
    columns = [:account, :session_id, :path, :fold, :rewrites, :problem]

    for row <- Store.select(db, "transcripts_sessions", columns, "host = ?1", [host]),
        into: %{} do
      {{row.account, row.session_id},
       %{path: row.path, fold: load_fold(row.fold), rewrites: row.rewrites, problem: row.problem}}
    end
  end

  @doc """
  The refused calls of the rows with these ids, or of every row of `host` with `:all` (F-381):
  per row its `id`, `account`, `session_id` and its fold's `refusals`
  (`CodingAgentFramework.Transcripts.Fold`), which the rows `rows/3` reads leave out. A row
  with none is left out.
  """
  @spec refusals(db, String.t(), :all | [integer]) :: [map]
  def refusals(db, host, ids) do
    {where, args} =
      case ids do
        :all -> {"host = ?1", [host]}
        ids -> {"host = ?1 AND id IN (#{Store.marks(length(ids), 2)})", [host | ids]}
      end

    for row <-
          Store.select(
            db,
            "transcripts_sessions",
            [:id, :account, :session_id, :fold],
            where,
            args
          ),
        %{refusals: [_ | _] = refusals} <- [load_fold(row.fold)],
        do: %{id: row.id, account: row.account, session_id: row.session_id, refusals: refusals}
  end

  @doc """
  The ids of `host`'s rows, in order, with no fold read: so a reader of every row's refusals
  (`refusals/3`) can read them a few rows at a time (F-826).
  """
  @spec ids(db, String.t()) :: [integer]
  def ids(db, host) do
    for [id] <-
          Store.query(db, "SELECT id FROM transcripts_sessions WHERE host = ?1 ORDER BY id", [
            host
          ]),
        do: id
  end

  @doc """
  A stored fold's term as a home move leaves it once it rewrote the transcripts (F-815):
  `Fold.moved/1` on a fold, so the next read folds each file again and counts the rewrite.
  Any other term is left as it is, as `load_fold/1` reads it as a new fold anyway.

      iex> alias CodingAgentFramework.Transcripts.{Fold, Table}
      iex> {Table.moved(%{Fold.new() | offset: 9, seam: "x"}).seam, Table.moved([:other])}
      {<<0>>, [:other]}
  """
  @spec moved(term) :: term
  def moved(%{offset: _, seam: _, files: %{}} = fold), do: Fold.moved(fold)
  def moved(other), do: other

  @doc """
  A stored fold, or a new one when the bytes are not a fold this writer wrote: total, so a
  broken row is read again from its file's start rather than stopping a read. A subagent file's
  entry stored before F-594 has no `meta_size`, which readers of `files` name directly, so it
  gets the nil of a file whose meta was not read yet (F-786).

      iex> alias CodingAgentFramework.Transcripts.{Fold, Table}
      iex> old = %{Fold.new() | files: %{"a1" => %{offset: 9}}}
      iex> Table.load_fold(:erlang.term_to_binary(old)).files
      %{"a1" => %{offset: 9, meta_size: nil}}
  """
  @spec load_fold(term) :: Fold.t()
  def load_fold(bytes) when is_binary(bytes) do
    fresh = Fold.new()

    # `:safe` on purpose: a name this build does not know means a later build's fold, and a new
    # fold loses nothing here, as the file is still there to read.
    case :erlang.binary_to_term(bytes, [:safe]) do
      %{} = fold -> if Map.keys(fold) == Map.keys(fresh), do: fill_files(fold), else: fresh
      _ -> fresh
    end
  rescue
    ArgumentError -> Fold.new()
  end

  def load_fold(_), do: Fold.new()

  defp fill_files(fold) do
    files = Map.new(fold.files, fn {agent, f} -> {agent, Map.put_new(f, :meta_size, nil)} end)
    %{fold | files: files}
  end

  defp dump(:fold, fold), do: {:blob, :erlang.term_to_binary(fold)}
  defp dump(_, value), do: value

  defp to_row(row) do
    fold = load_fold(row.fold)
    files = Map.new(fold.files, fn {agent, f} -> {agent, Map.delete(f, :seam)} end)
    # A call's input and a refusal's are `refusals/2`'s, not every reader's (F-381).
    kept = Map.drop(fold, [:seam, :message, :inputs, :refusals, :stops, :costs])
    Map.merge(Map.delete(row, :fold), %{kept | files: files})
  end
end
