defmodule CodingAgentFramework.Runs.HostRuns do
  @moduledoc """
  `host_runs`: the heavy commands that agents on other hosts run there themselves, each under a lease of
  this instance's `CodingAgentFramework.Scheduler` (F-891, unit 10; `model/tla/HostRun.tla`). A table of
  the instance's store. Only the link's transaction writes it, through these functions.
  `CodingAgentFramework.Runs.HostAsker` asks for the leases.

  **The facts.** `run`: the command's wrapper asked its node for a lease. Its body is `%{"run" => id,
  "pid" => pid, "start" => time, "class" => "heavy", "command" => text, "place" => key, "wait" => ms, "commit" => id}`.
  `pid` and `start` name the wrapper's process, which becomes the command. `place` is a place key or nil.
  `commit` is the snapshot of the agent's worktree (`CodingAgentFramework.Runs.RunTree`). Without one, as from an
  older node, the run has its own host alone.
  `fetch`, when it is there, are the paths that come back, one a line (`CodingAgentFramework.Runs.RunBack`).
  `timeout`, in ms, and `data` are there when the wrapper named them, and mean what they do for a run asked here.
  `run_over`, its body `%{"run" => id}`: that process is gone.

  **The order** `run`, its body the run's `"run"`, `"pid"`, `"start"`, `"class"` and `"line"`. The line is
  one that `CodingAgentFramework.Runs.Plug` would say to a wrapper here: `granted <lease>`, `refused <why>
  <time>` or, while it waits, `queued …`. It is nil when there is nothing to say yet. The order has the
  process each time, so a node that lost its store watches it again (`lost/2`). `"keeps"` names the options that this
  instance took (`keeps/1`). An instance of an older release names none, so the node refuses the run.

  **A run on another host** (`model/tla/HostLog.tla`). Its order has `"job"` and `"host"` too, from when that job
  started. The row keeps the job whose order the node took (`taken`), since the node makes the log's file with it.
  The end's order has `"size"`, how long the log is on the agent's host, and `"gap"`, nil or why it is not whole.

  **The lease.** Its holder is `{"host_run", "<host> <id>"}`, and `states/2` answers the `Scheduler` for it.
  The run is live until its node says `run_over`, or a person removes the host. That its host is silent
  changes nothing, for the command has no timeout.

  **The owner** is `"proven"` when the node read that the agent's name is true, and `"typed"` where it can't. It is nil from
  a node of an older build, which reads as typed.

  A row is `open`, then `over`. `sweep/2` drops one some days after its end, never an open one.

  **The folder** (`model/tla/RunFolder.tla`). A run that goes to another host has the number of the folder that
  holds its tree here (`CodingAgentFramework.Runs.RunFolder`), until it is over.

      iex> alias CodingAgentFramework.Runs.HostRuns
      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "host_runs.db")
      iex> {:ok, db} = HostRuns.open(path)
      iex> body = %{"run" => "toolu_1", "pid" => "42", "start" => "Mon", "class" => "heavy",
      ...>   "command" => "mix test", "place" => nil, "wait" => 60_000}
      iex> fact = %{agent: "app-fix", kind: "run", fence: 2, age: 40, body: body}
      iex> HostRuns.apply_fact(db, "mac", 2, fact)
      {:ok, [], [%{topic: "host_runs:mac"}]}
      iex> [%{run: "toolu_1"} = row] = HostRuns.due(db, ["mac"])
      iex> [%{kind: "run", body: %{"line" => "granted 7"}}] = HostRuns.answered(db, row, "granted 7")
      iex> HostRuns.states(db, ["mac toolu_1"])
      %{"mac toolu_1" => :live}
      iex> HostRuns.apply_fact(db, "mac", 2, %{fact | kind: "run_over", body: %{"run" => "toolu_1"}})
      iex> HostRuns.states(db, ["mac toolu_1"])
      %{"mac toolu_1" => :ended}
  """

  alias CodingAgentFramework.Runs
  alias CodingAgentFramework.Store

  @columns ~w(host run agent fence pid start class command place wait age at state line over_at folder
              tree job on_host taken size gap back owner timeout data)a
  @key "host = ?1 AND run = ?2"

  @schema """
  CREATE TABLE IF NOT EXISTS host_runs (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
    run TEXT NOT NULL, agent TEXT NOT NULL, fence INTEGER NOT NULL, pid TEXT NOT NULL,
    start TEXT NOT NULL, class TEXT NOT NULL, command TEXT NOT NULL, place TEXT,
    wait INTEGER NOT NULL, age INTEGER NOT NULL, at INTEGER NOT NULL, state TEXT NOT NULL,
    line TEXT, over_at INTEGER, UNIQUE (host, run));
  CREATE INDEX IF NOT EXISTS host_runs_open ON host_runs (id) WHERE state = 'open';
  """
  # A store of an older build has the table without these.
  @added [
    host_runs: [
      "folder INTEGER",
      "tree TEXT",
      "job TEXT",
      "on_host TEXT",
      "taken TEXT",
      "size INTEGER",
      "gap TEXT",
      "back TEXT",
      "owner TEXT",
      "timeout INTEGER",
      "data TEXT"
    ]
  ]
  @commit ~r/\A[0-9a-f]{40,64}\z/

  @type row :: map

  @doc "Opens the instance's store with the table, before a `Link` writes it."
  @spec open(String.t()) :: {:ok, Store.db()} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added)

  @doc """
  Applies a fact `run` or `run_over`. `now` is the fence that the instance knows of the agent.

  A run that is open has its order again, since its node may have lost the first one with its store. One
  that is over is refused: its process is gone, so another one asks under its id. So is one of an agent
  that was given up. A body out of shape is `{:refused, {:bad_fact, kind}}`. A `run_over` of a run that is
  not known changes nothing.
  """
  @spec apply_fact(Store.db(), String.t(), integer, map) ::
          {:ok, [map], [map]} | {:refused, term}
  def apply_fact(db, host, now, %{kind: "run", fence: fence} = fact) do
    with {:ok, run} <- read(host, fact) do
      case get(db, host, run.run) do
        nil when fence < now -> {:ok, [closed(db, run, "refused old_fence -")], []}
        nil -> {:ok, [], opened(db, run)}
        %{state: "open"} = row -> {:ok, [order(row, row.line)], []}
        _over -> {:ok, [order(run, "refused used -")], []}
      end
    end
  end

  def apply_fact(db, host, _now, %{kind: "run_over", body: %{"run" => id}}) when is_binary(id) do
    over(db, "#{@key} AND state = 'open'", [host, id])
    {:ok, [], cues(host)}
  end

  def apply_fact(_db, _host, _now, %{kind: kind}), do: {:refused, {:bad_fact, kind}}

  defp read(host, %{agent: agent, fence: fence, age: age, body: body}) do
    names = ~w(run pid start class command place wait)a
    run = names |> Map.new(&{&1, body[Atom.to_string(&1)]}) |> Map.put(:tree, body["commit"])
    run = Map.merge(run, %{back: body["fetch"], owner: body["owner"]})
    run = Map.merge(run, %{timeout: body["timeout"], data: body["data"]})
    texts = [run.run, run.pid, run.start, run.class, run.command, run.place || "none"]

    good? =
      Enum.all?(texts, &(is_binary(&1) and &1 != "")) and is_integer(age) and
        is_integer(run.wait) and run.wait > 0 and run.owner in ["proven", "typed", nil] and
        (run.tree == nil or (is_binary(run.tree) and run.tree =~ @commit)) and
        (run.back == nil or (is_binary(run.back) and Runs.fetch_paths(run.back) != :bad)) and
        (run.timeout == nil or (is_integer(run.timeout) and run.timeout > 0)) and
        Runs.data(run.data) != :bad and
        match?({:ok, _}, Runs.caller(run.pid, run.start)) and not (run.run =~ ~r/\s/)

    if good?,
      do: {:ok, Map.merge(run, %{host: host, agent: agent, fence: fence, age: age})},
      else: {:refused, {:bad_fact, "run"}}
  end

  defp opened(db, run) do
    insert(db, run, state: "open")
    cues(run.host)
  end

  defp closed(db, run, line) do
    insert(db, run, state: "over", line: line, over_at: now())
    order(run, line)
  end

  defp insert(db, run, more),
    do: Store.insert(db, "host_runs", Map.to_list(run) ++ [{:at, now()} | more], "")

  defp order(%{agent: agent, fence: fence} = run, line) do
    body = %{"run" => run.run, "pid" => run.pid, "start" => run.start, "class" => run.class}

    away = %{
      "job" => run[:job],
      "host" => run[:on_host],
      "size" => run[:size],
      "gap" => run[:gap]
    }

    body = if run[:job], do: Map.merge(body, away), else: body
    body = if keeps(run) == [], do: body, else: Map.put(body, "keeps", keeps(run))
    %{agent: agent, kind: "run", fence: fence, body: Map.put(body, "line", line)}
  end

  @doc """
  The names of the options that `run` has, of those that an instance of an older release would drop.

      iex> CodingAgentFramework.Runs.HostRuns.keeps(%{timeout: 5_000, data: nil})
      ["timeout"]
  """
  @spec keeps(map) :: [String.t()]
  def keeps(run), do: for(name <- [:timeout, :data], run[name] != nil, do: Atom.to_string(name))

  defp cues(host), do: [%{topic: "host_runs:#{host}"}]

  @doc """
  The last answer to the run of `row`, kept with its order: `[]` when the run is over by now, or has its
  answer.
  """
  @spec answered(Store.db(), row, String.t()) :: [map]
  def answered(db, row, line) do
    sql =
      "UPDATE host_runs SET line = ?3 WHERE #{@key} AND state = 'open' AND line IS NULL RETURNING id"

    if Store.query(db, sql, [row.host, row.run, line]) == [], do: [], else: [order(row, line)]
  end

  @doc "The run of `row` has the job `job`, which started on `host`. Answers its order, `[]` when the run is over."
  @spec started(Store.db(), row, String.t(), String.t()) :: [map]
  def started(db, row, job, host) do
    sql =
      "UPDATE host_runs SET job = ?3, on_host = ?4 WHERE #{@key} AND state = 'open' AND line IS NULL " <>
        "RETURNING id"

    if Store.query(db, sql, [row.host, row.run, job, host]) == [],
      do: [],
      else: [order(get(db, row.host, row.run), nil)]
  end

  @doc """
  The run on another host ended with `line`. `size` bytes of its log are on the agent's host, and `gap` is nil when
  that is all of it. Answers its order, `[]` when the run is over.
  """
  @spec ended(Store.db(), row, String.t(), non_neg_integer, String.t() | nil) :: [map]
  def ended(db, row, line, size, gap) do
    sql =
      "UPDATE host_runs SET line = ?3, size = ?4, gap = ?5 WHERE #{@key} AND state = 'open' " <>
        "AND line IS NULL RETURNING id"

    if Store.query(db, sql, [row.host, row.run, line, size, gap]) == [],
      do: [],
      else: [order(get(db, row.host, row.run), line)]
  end

  @doc "The paths that the run of `row` brings back."
  @spec back(row) :: [String.t()]
  def back(%{back: back}), do: Runs.fetch_paths(back)

  @doc """
  The order that says where the run of `row` stands in the queue, or what it got (F-1030). It is no
  answer, so it is not kept.
  """
  @spec queued(row, String.t()) :: [map]
  def queued(row, line), do: [order(row, line)]

  @doc """
  Gives the open run of `row` the lowest number that no open run of its agent has, on any host. It keeps the one
  that it has. Answers no order: read the number with `get/3`. A run that is over by now gets none.
  """
  @spec take_folder(Store.db(), row) :: []
  def take_folder(db, row) do
    held =
      "SELECT folder FROM host_runs WHERE agent = ?3 AND state = 'open' AND folder IS NOT NULL"

    next = "SELECT 1 AS n UNION SELECT folder + 1 FROM (#{held})"

    sql =
      "UPDATE host_runs SET folder = (SELECT min(n) FROM (#{next}) WHERE n NOT IN (#{held})) " <>
        "WHERE #{@key} AND state = 'open' AND folder IS NULL"

    Store.query(db, sql, [row.host, row.run, row.agent])
    []
  end

  @doc """
  The tree of the run of `row` is gone, so it has its own host alone from now on. Answers the order that says `line`
  once: `[]` when this was written before, or the run is over.
  """
  @spec alone(Store.db(), row, String.t()) :: [map]
  def alone(db, row, line) do
    sql =
      "UPDATE host_runs SET tree = NULL WHERE #{@key} AND state = 'open' AND tree IS NOT NULL RETURNING id"

    if Store.query(db, sql, [row.host, row.run]) == [], do: [], else: [order(row, line)]
  end

  @doc "Whether an open run of `agent` has the folder `number`."
  @spec folder_held?(Store.db(), String.t(), pos_integer) :: boolean
  def folder_held?(db, agent, number),
    do: rows(db, "agent = ?1 AND state = 'open' AND folder = ?2", [agent, number]) != []

  @doc """
  The node of `host` answered an `order` `run`. Of one that names a job the row keeps that: the job's log can go there
  now. What became of the run is said by the node's own facts.
  """
  @spec settle(Store.db(), String.t(), map) :: {:ok, [], []}
  def settle(db, host, %{body: %{"run" => run, "job" => job}}) when is_binary(job) do
    Store.query(db, "UPDATE host_runs SET taken = ?3 WHERE #{@key} AND job = ?3", [host, run, job])

    {:ok, [], []}
  end

  def settle(_db, _host, _order), do: {:ok, [], []}

  @doc """
  The node of `host` has a new store. The order of each open run is written again, with its process, so the
  node has the row again and watches it. No lease is released for that.
  """
  @spec lost(Store.db(), String.t()) :: {:ok, [map], []}
  def lost(db, host) do
    rows = rows(db, "host = ?1 AND state = 'open' ORDER BY id", [host])
    {:ok, for(row <- rows, do: order(row, row.line)), []}
  end

  @doc """
  A person passed over a fact, as the link's `passed:`. A `run` is refused, and its wrapper hears that. A
  `run_over` counts all the same. The last value is the state of the run's row, nil for a fact that can't
  be read.
  """
  @spec passed(Store.db(), String.t(), map) :: {:ok, [map], [map], map}
  def passed(db, host, %{kind: "run_over", body: %{"run" => id}} = fact) when is_binary(id) do
    {:ok, orders, cues} = apply_fact(db, host, 0, fact)
    row = get(db, host, id)
    {:ok, orders, cues, %{run: row && row.state}}
  end

  def passed(db, host, %{kind: "run"} = fact) do
    with {:ok, run} <- read(host, fact),
         nil <- get(db, host, run.run) do
      {:ok, [closed(db, run, "refused passed -")], [], %{run: "over"}}
    else
      {:refused, _} -> {:ok, [], [], %{run: nil}}
      row -> {:ok, [], [], %{run: row.state}}
    end
  end

  def passed(_db, _host, _fact), do: {:ok, [], [], %{run: nil}}

  @doc """
  A person removed `host`, so each of its runs is over and its lease goes, in the transaction of
  `CodingAgentFramework.Link.remove/2`. Answers the cues. A command there may still run: the person said
  that the host does not come back.
  """
  @spec removed(Store.db(), String.t()) :: [map]
  def removed(db, host) do
    over(db, "host = ?1 AND state = 'open'", [host])
    cues(host)
  end

  defp over(db, where, args) do
    at = "?#{length(args) + 1}"
    sql = "UPDATE host_runs SET state = 'over', over_at = #{at} WHERE #{where}"
    Store.query(db, sql, args ++ [now()])
  end

  @doc "The open runs of `hosts` with no answer yet, oldest first."
  @spec due(Store.db(), [String.t()]) :: [row]
  def due(db, hosts) do
    where =
      "state = 'open' AND line IS NULL AND host IN (SELECT value FROM json_each(?1)) ORDER BY id"

    rows(db, where, [JSON.encode!(hosts)])
  end

  @doc """
  The runs that went with no end while they could go to another host (rule 8 of `HostLog.tla`), also of a host that
  a person removed. A job of one may still run. `stopped/2` takes it from this list.
  """
  @spec left(Store.db()) :: [row]
  def left(db),
    do: rows(db, "state = 'over' AND line IS NULL AND tree IS NOT NULL ORDER BY id", [])

  @doc "The end of a run of `left/1` is asked for, and `Runs.Follow` keeps that. Its line says that its caller is gone."
  @spec stopped(Store.db(), row) :: []
  def stopped(db, row) do
    sql = "UPDATE host_runs SET line = ?3 WHERE #{@key} AND state = 'over' AND line IS NULL"
    Store.query(db, sql, [row.host, row.run, "ended unknown caller_gone"])
    []
  end

  @doc "The row of a run, or nil."
  @spec get(Store.db(), String.t(), String.t()) :: row | nil
  def get(db, host, run), do: db |> rows(@key, [host, run]) |> List.first()

  @doc "A run's key, as its lease's holder has it."
  @spec key(row) :: String.t()
  def key(%{host: host, run: run}), do: "#{host} #{run}"

  @doc """
  What the `Scheduler` asks of the holders `host_run`: `:live` for a run that is open and `:ended` for one
  that is over. One with no row is `{:unknown, :no_row}`, which releases nothing, however long.
  """
  @spec states(Store.db(), [String.t()]) :: %{String.t() => :live | :ended | {:unknown, term}}
  def states(db, keys) do
    Map.new(keys, fn key ->
      row = with [host, run] <- String.split(key, " ", parts: 2), do: get(db, host, run)

      case row do
        %{state: "open"} -> {key, :live}
        %{state: "over"} -> {key, :ended}
        _ -> {key, {:unknown, :no_row}}
      end
    end)
  end

  @doc """
  How many ms ago the wrapper first asked: the time that its node held the fact, by the node's clock, and
  the time that the row is here, by this one. A clock that was set back counts as none.
  """
  @spec waited(row) :: non_neg_integer
  def waited(row), do: max(row.age, 0) + max(now() - row.at, 0)

  @doc "Drops the rows that were over more than `keep` ms ago."
  @spec sweep(Store.db(), non_neg_integer) :: []
  def sweep(db, keep) do
    sql = "DELETE FROM host_runs WHERE state = 'over' AND over_at < ?1"
    Store.query(db, sql, [now() - keep])
  end

  defp rows(db, where, args) do
    sql = "SELECT #{Enum.join(@columns, ", ")} FROM host_runs WHERE #{where}"
    for values <- Store.query(db, sql, args), do: Store.row(@columns, values)
  end

  defp now, do: System.system_time(:millisecond)
end
