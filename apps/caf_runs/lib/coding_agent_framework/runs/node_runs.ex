defmodule CodingAgentFramework.Runs.NodeRuns do
  @moduledoc """
  `node_runs`: the heavy commands that the agents of a node run on its own host (F-891, unit 10;
  `model/tla/HostRun.tla`, the node's half). A table of the node's store. Only the function that
  `CodingAgentFramework.Link.Node.write/2` runs writes it, so a row and its fact are one commit.
  `CodingAgentFramework.Runs.NodeAsker` holds the connections. `Runs.HostRuns` is the other side.

  A row has the wrapper's process, its pid and its start time. That process becomes the command. It is
  `open` until the process is gone, then `over`. `line` is the last thing the instance said: a place in
  the queue, a note, or the answer.

  A run on another host has a `job`, on `on_host` (unit 10e; `model/tla/HostLog.tla`). `size` comes with its
  end: how long its log is here. `gap` says why that is not the whole log: `unread`, as the rest can't be read
  any more, or `cut`, as it is over the bound.

  `tree` is nil until the instance is told of the run, which waits for the snapshot of the agent's worktree
  (`Runs.RunTree`). Then it is the snapshot's commit, or `none` for a run that stays on this host.

  `keeps` is what the last order said of the run's options, their names (`Runs.HostRuns.keeps/1`) with spaces between.
  It is empty when the order named none, and nil until one came.

  An order `run` has the process too. One for a run with no row makes it, as after a lost store. One that
  names another process than the row gives the row that process, since the instance has its lease.

      iex> alias CodingAgentFramework.Runs.NodeRuns
      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "node_runs.db")
      iex> {:ok, db} = NodeRuns.open(path)
      iex> run = %{run: "toolu_1", agent: "app-fix", pid: "42", start: "Mon", class: "heavy",
      ...>   command: "mix test", place: nil, wait: 60_000}
      iex> [] = NodeRuns.ask(db, run, 2)
      iex> [%{kind: "run", fence: 2, body: %{"run" => "toolu_1"}}] = NodeRuns.ready(db, run, nil)
      iex> NodeRuns.ready(db, run, nil)
      []
      iex> body = %{"run" => "toolu_1", "pid" => "42", "start" => "Mon", "line" => "granted 7"}
      iex> order = %{n: 3, agent: "app-fix", kind: "run", fence: 2, body: body}
      iex> [^order] = NodeRuns.due(db, [order])
      iex> NodeRuns.take(db, order)
      [%{agent: "app-fix", kind: "done", fence: 2, about: 3, body: %{}}]
      iex> {NodeRuns.due(db, [order]), NodeRuns.get(db, "toolu_1").line}
      {[], "granted 7"}
      iex> NodeRuns.over(db, NodeRuns.get(db, "toolu_1"))
      [%{agent: "app-fix", kind: "run_over", fence: 2, body: %{"run" => "toolu_1"}}]
      iex> NodeRuns.live(db)
      []
  """

  alias CodingAgentFramework.Runs.HostRuns
  alias CodingAgentFramework.Store

  @columns ~w(run agent fence pid start state line job on_host size gap tree keeps)a

  @schema """
  CREATE TABLE IF NOT EXISTS node_runs (run TEXT PRIMARY KEY, agent TEXT NOT NULL,
    fence INTEGER NOT NULL, pid TEXT NOT NULL, start TEXT NOT NULL, state TEXT NOT NULL,
    line TEXT, over_at INTEGER);
  CREATE INDEX IF NOT EXISTS node_runs_open ON node_runs (run) WHERE state = 'open';
  CREATE TABLE IF NOT EXISTS node_run_orders (n INTEGER PRIMARY KEY);
  """

  # A store of a build before the runs on other hosts has the table without them.
  @added [
    node_runs: [
      "job TEXT",
      "on_host TEXT",
      "size INTEGER",
      "gap TEXT",
      "tree TEXT DEFAULT 'none'",
      "keeps TEXT"
    ]
  ]

  @type row :: %{
          run: String.t(),
          agent: String.t(),
          fence: integer,
          pid: String.t(),
          start: String.t(),
          state: String.t(),
          line: String.t() | nil,
          job: String.t() | nil,
          on_host: String.t() | nil,
          size: non_neg_integer | nil,
          gap: String.t() | nil,
          tree: String.t() | nil,
          keeps: String.t() | nil
        }

  @doc "Opens the node's store with the tables."
  @spec open(String.t()) :: {:ok, Store.db()} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added)

  @doc "Stores a run that no row has. The instance is told by `ready/3`, once the run has its snapshot."
  @spec ask(Store.db(), map, integer) :: [map]
  def ask(db, run, fence) do
    row = Map.to_list(Map.take(run, [:run, :agent, :pid, :start]))
    Store.insert(db, "node_runs", row ++ [fence: fence, state: "open", tree: nil])
    []
  end

  @doc """
  Answers the fact `run` (rule 1), once, with the `commit` of the run's snapshot. nil: the run stays on this host.
  `wait` is what is left of its wait, in ms. `fetch`, the paths to bring back, goes only with a commit: a run on
  this host has its files here. `timeout` and `data` go when the wrapper named them. `owner` says whether the agent's name is `"proven"` or `"typed"`. `[]` when it was told before, or is over.
  """
  @spec ready(Store.db(), map, String.t() | nil) :: [map]
  def ready(db, run, commit) do
    sql =
      "UPDATE node_runs SET tree = ?4 WHERE run = ?1 AND pid = ?2 AND start = ?3 AND state = 'open' " <>
        "AND tree IS NULL RETURNING fence"

    case Store.query(db, sql, [run.run, run.pid, run.start, commit || "none"]) do
      [] ->
        []

      [[fence]] ->
        names = ~w(run pid start class command place wait)a

        body =
          names
          |> Map.new(&{Atom.to_string(&1), Map.fetch!(run, &1)})
          |> Map.put("commit", commit)
          |> Map.put("owner", Map.get(run, :owner, "typed"))

        back = if commit, do: Map.get(run, :fetch, []), else: []
        body = if back == [], do: body, else: Map.put(body, "fetch", Enum.join(back, "\n"))
        options = for name <- HostRuns.keeps(run), do: {name, run[String.to_existing_atom(name)]}
        [%{agent: run.agent, kind: "run", fence: fence, body: Enum.into(options, body)}]
    end
  end

  @doc "Those of `orders` that are a `run` which was not taken yet."
  @spec due(Store.db(), [map]) :: [map]
  def due(db, orders) do
    had =
      for [n] <- Store.query(db, "SELECT n FROM node_run_orders", []), into: MapSet.new(), do: n

    Enum.filter(orders, &(&1.kind == "run" and &1.n not in had))
  end

  @doc """
  Takes the order `run`, and answers the fact that settles it (rules 3 and 6). A run whose process is
  gone stays over.
  """
  @spec take(Store.db(), map) :: [map]
  def take(db, %{n: n, agent: agent, fence: fence, body: body}) do
    row = [run: body["run"], agent: agent, fence: fence, pid: body["pid"], start: body["start"]]
    away = [job: body["job"], on_host: body["host"], size: body["size"], gap: body["gap"]]
    keeps = Enum.join(body["keeps"] || [], " ")
    same = "node_runs.pid = excluded.pid AND node_runs.start = excluded.start"

    Store.insert(
      db,
      "node_runs",
      row ++ away ++ [state: "open", line: body["line"], tree: "none", keeps: keeps],
      """
      ON CONFLICT (run) DO UPDATE SET agent = excluded.agent, fence = excluded.fence,
        line = CASE WHEN #{same} THEN coalesce(excluded.line, node_runs.line) ELSE excluded.line END,
        job = CASE WHEN #{same} THEN coalesce(excluded.job, node_runs.job) ELSE excluded.job END,
        on_host = excluded.on_host, size = excluded.size, gap = excluded.gap, keeps = excluded.keeps,
        pid = excluded.pid, start = excluded.start, state = 'open', over_at = NULL
      WHERE node_runs.state = 'open' OR NOT (#{same})
      """
    )

    Store.insert(db, "node_run_orders", n: n)
    [%{agent: agent, kind: "done", fence: fence, about: n, body: %{}}]
  end

  @doc "The process of `row` is gone: answers the fact `run_over`, once (rule 4)."
  @spec over(Store.db(), row) :: [map]
  def over(db, row) do
    sql =
      "UPDATE node_runs SET state = 'over', over_at = ?4 " <>
        "WHERE run = ?1 AND pid = ?2 AND start = ?3 AND state = 'open' RETURNING run"

    case Store.query(db, sql, [row.run, row.pid, row.start, now()]) do
      [] -> []
      [_] -> [%{agent: row.agent, kind: "run_over", fence: row.fence, body: %{"run" => row.run}}]
    end
  end

  @doc "The row of a run, or nil."
  @spec get(Store.db(), String.t()) :: row | nil
  def get(db, run),
    do: db |> Store.select("node_runs", @columns, "run = ?1", [run]) |> List.first()

  @doc "The open run that `id` names: by its own id, by `run-<id>`, as the wrapper prints it, or by its job. Or nil."
  @spec named(Store.db(), String.t()) :: row | nil
  def named(db, id) do
    where = "state = 'open' AND ?1 IN (run, 'run-' || run, job) ORDER BY run = ?1 DESC"
    db |> Store.select("node_runs", @columns, where, [id]) |> List.first()
  end

  @doc "The runs whose process was there at the last look."
  @spec live(Store.db()) :: [row]
  def live(db), do: Store.select(db, "node_runs", @columns, "state = 'open' ORDER BY rowid", [])

  @doc "The process of a run, as `CodingAgentFramework.Runs.states/2` takes it."
  @spec process(map) :: String.t()
  def process(%{pid: pid, start: start}), do: "#{pid} #{start}"

  @doc """
  Drops the numbers of taken orders that are gone (`orders` are all that are there), and the rows that were
  over more than `keep` ms ago. A row that is open never goes.
  """
  @spec prune(Store.db(), [map], non_neg_integer) :: []
  def prune(db, orders, keep) do
    there = JSON.encode!(Enum.map(orders, & &1.n))
    gone = "n NOT IN (SELECT value FROM json_each(?1))"
    Store.query(db, "DELETE FROM node_run_orders WHERE #{gone}", [there])
    old = "state = 'over' AND over_at < ?1"
    Store.query(db, "DELETE FROM node_runs WHERE #{old}", [now() - keep])
  end

  defp now, do: System.system_time(:millisecond)
end
