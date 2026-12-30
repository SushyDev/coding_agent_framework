defmodule CodingAgentFramework.TurnCosts do
  @moduledoc """
  The token cost of each turn the framework runs (F-487): one row per API message of a
  session's transcript, its subagents' files included, in `turn_costs`, and one per tool call
  of a turn in `turn_tools`. A pure module: it starts no process. `Transcripts` writes the rows
  with `write/5` inside the transaction that saves its fold, so a restart neither loses nor
  doubles a turn (`model/tla/TurnCost.tla`); `read/2` reads them.

  A row of `turn_costs`, keyed by `host, session_id, message_id`. A session that moves to another
  account has its transcript copied there, and its older turns are read again under it: they are
  the same turns (F-892). `account` is the one the turn ran under, the first that stored it.
  `CodingAgentFramework.TurnCosts.Repair` brings an older file, keyed by account too, to this,
  while turns are written.

    * `at` (ms, the message's first line read), `model`, and the message's usage as its last
      line read gives it: `input`, `output`, `cache_read`, `cache_write`;
    * `subagent`: the subagent's agent id for a turn of its own file, else nil;
    * `chain`: the uuid of the prompt that began the turn's chain, nil before the first prompt
      a cut read found; `cause_kind` and `cause_id` (`CodingAgentFramework.TurnCosts.Fold` says
      each kind);
    * `tools`: the turn's `tool_use` names, in order;
    * `agent`, `parent`, `project`, `branch` and `worktree`: the `agents` row of that account
      and session when the row was first written, nil when there is none;
    * `partial`: true when a bounded first read read it, so turns before that read's cut are
      not counted.

  A row of `turn_tools`, keyed by `host, session_id, tool_use_id`: its turn's `message_id`,
  the tool's `name`, and `result_bytes`, the byte size of its result's `content`
  as JSON once its result is read, nil before.

  Tokens only: no price. A price table is the embedding app's.

      iex> alias CodingAgentFramework.{Store, TurnCosts}
      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "costs.db")
      iex> {:ok, db} = Store.open(path, TurnCosts.schema())
      iex> row = %{message_id: "m1", at: 1_000, model: "x", input: 3, output: 4, cache_read: 0,
      ...>   cache_write: 0, subagent: nil, chain: "u1", cause_kind: "operator", cause_id: nil,
      ...>   tools: ["Read"], calls: [{"tu-1", "Read"}], partial: false}
      iex> [_id] = Store.transaction(db, fn ->
      ...>   TurnCosts.write(db, "laptop", "work", "s1", %{rows: [row], results: [{"tu-1", 9}]})
      ...> end)
      iex> {:ok, %{totals: totals}} = TurnCosts.read(path, group_by: [:model])
      iex> {totals.turns, totals.output, totals.result_bytes}
      {1, 4, 9}
  """

  alias CodingAgentFramework.Store
  alias CodingAgentFramework.TurnCosts.Repair

  @schema """
  CREATE TABLE IF NOT EXISTS turn_costs (
    id INTEGER PRIMARY KEY, host TEXT NOT NULL, account TEXT NOT NULL,
    session_id TEXT NOT NULL, message_id TEXT NOT NULL, at INTEGER, model TEXT,
    input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL,
    cache_write INTEGER NOT NULL, subagent TEXT, chain TEXT, cause_kind TEXT NOT NULL,
    cause_id TEXT, tools TEXT NOT NULL, agent TEXT, parent TEXT, project TEXT, branch TEXT,
    worktree TEXT, partial INTEGER NOT NULL, written_at INTEGER NOT NULL,
    UNIQUE (host, session_id, message_id));
  CREATE INDEX IF NOT EXISTS turn_costs_at ON turn_costs (at, id);
  CREATE INDEX IF NOT EXISTS turn_costs_newest ON turn_costs (host, coalesce(at, 0), id);
  CREATE INDEX IF NOT EXISTS turn_costs_agent ON turn_costs (agent, at);
  CREATE INDEX IF NOT EXISTS turn_costs_project ON turn_costs (project, at);
  CREATE TABLE IF NOT EXISTS turn_tools (
    host TEXT NOT NULL, session_id TEXT NOT NULL, message_id TEXT NOT NULL,
    tool_use_id TEXT NOT NULL, name TEXT NOT NULL, result_bytes INTEGER,
    PRIMARY KEY (host, session_id, tool_use_id));
  CREATE INDEX IF NOT EXISTS turn_tools_turn ON turn_tools (host, session_id, message_id);
  """

  # How far a reading of a message got: its lines only add output and calls.
  @old "(turn_costs.output, json_array_length(turn_costs.tools))"
  @new "(excluded.output, json_array_length(excluded.tools))"
  @own "excluded.account = turn_costs.account"

  # `TurnCost.tla`'s Put. The usage is the furthest reading's, so a file a move left behind, read
  # late, takes nothing back. Another account's reading changes nothing else: one cut near the
  # file's end knows no cause, and its cut is not the row's.
  @on_conflict "ON CONFLICT (host, session_id, message_id) DO UPDATE SET " <>
                 Enum.map_join(
                   ~w(model input output cache_read cache_write tools),
                   ", ",
                   &("#{&1} = CASE WHEN #{@new} >= #{@old} " <>
                       "THEN excluded.#{&1} ELSE turn_costs.#{&1} END")
                 ) <>
                 ", " <>
                 Enum.map_join(
                   ~w(chain cause_kind cause_id),
                   ", ",
                   &"#{&1} = CASE WHEN #{@own} THEN excluded.#{&1} ELSE turn_costs.#{&1} END"
                 ) <>
                 ", partial = CASE WHEN #{@own} THEN max(turn_costs.partial, excluded.partial) " <>
                 "ELSE turn_costs.partial END, written_at = excluded.written_at " <>
                 "WHERE #{@own} OR #{@new} > #{@old}"

  @columns ~w(id host account session_id message_id at model input output cache_read
              cache_write subagent chain cause_kind cause_id tools agent parent project branch
              worktree partial written_at)a
  @sums ~w(input output cache_read cache_write)a
  @keys ~w(agent parent project account model branch cause_kind message_kind chain tool day hour role context)a
  @filters ~w(agent agents project account model branch cause_kind tool subagent from until
              include group_by limit next)a
  # The width of a step of the group key `context`.
  @context_step 50_000
  @limit 100
  @max_limit 1_000
  # The newest rows a `Tracker` source's read of every row answers.
  @shown 100

  @doc false
  def on_conflict, do: @on_conflict

  @doc "The SQL that creates both tables; `Transcripts`' table opens it with its own."
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc """
  The topics of the cues the writer sends (`CodingAgentFramework.Cues`): `turn_costs:<host>`,
  with the ids of the rows written, or with no `ids` once an older file's rows are copied
  (`CodingAgentFramework.TurnCosts.Repair`): any row may have changed.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(turn_costs:*)

  @doc """
  The table's metadata for `CodingAgentFramework.Reader`'s `Tracker` source: a writer's table,
  read now; topic `turn_costs:<host>`, scope `{host, "turn_costs"}`, rows of kind
  `:turn_costs`. A read of every row answers the newest #{@shown}; a read by id those rows.
  """
  @spec meta() :: map
  def meta do
    %{
      schema: @schema,
      table: "turn_costs",
      reads: nil,
      columns: @columns,
      scope: [],
      filter: [:host],
      topic: "turn_costs",
      group: "turn_costs",
      kind: :turn_costs,
      name: nil,
      load: &load/1,
      all: &newest/2
    }
  end

  # The index `turn_costs_newest` holds this very order, so the read takes its first rows and
  # sorts none. SQLite uses it only while both name the same expression.
  @newest "host = ?1 ORDER BY coalesce(at, 0) DESC, id DESC LIMIT #{@shown}"

  @doc false
  def newest_where, do: @newest

  defp newest(db, filter),
    do: Store.select(db, "turn_costs", @columns, @newest, [filter[:host]])

  @doc """
  Writes the rows and results `TurnCosts.Fold.take/1` gave for one session, inside the
  caller's open transaction: each row in place of any row with its message id, its usage the
  furthest reading's, its account and attribution the first write's; each call's `turn_tools`
  row once; each result's bytes on its call's row. A row's attribution is read from `agents` in
  the same transaction. A row stored under another account changes only when this reading got
  further, and then only its usage, model and tools. While an older file is copied, the old rows
  of these turns and calls are brought over first (`Repair.bring/5`). Answers the ids of the
  `turn_costs` rows written.
  """
  @spec write(Store.db(), String.t(), String.t(), String.t(), %{rows: [map], results: list}) ::
          [integer]
  def write(db, host, account, session_id, %{rows: rows, results: results}) do
    calls =
      for(row <- rows, {call, _} <- row.calls, do: call) ++ for({call, _} <- results, do: call)

    :ok = Repair.bring(db, host, session_id, Enum.map(rows, & &1.message_id), calls)
    who = attribution(db, host, account, session_id)
    now = System.os_time(:millisecond)
    key = [host: host, session_id: session_id]

    ids =
      Enum.flat_map(rows, fn row ->
        fields =
          key ++
            [
              account: account,
              message_id: row.message_id,
              at: row.at,
              model: row.model,
              input: row.input,
              output: row.output,
              cache_read: row.cache_read,
              cache_write: row.cache_write,
              subagent: row.subagent,
              chain: row.chain,
              cause_kind: row.cause_kind,
              cause_id: row.cause_id,
              tools: JSON.encode!(row.tools),
              agent: who[:agent],
              parent: who[:parent],
              project: who[:project],
              branch: who[:branch],
              worktree: who[:worktree],
              partial: if(row.partial, do: 1, else: 0),
              written_at: now
            ]

        written = Store.insert(db, "turn_costs", fields, @on_conflict <> " RETURNING id")

        for {call, name} <- row.calls do
          Store.insert(
            db,
            "turn_tools",
            key ++ [message_id: row.message_id, tool_use_id: call, name: name],
            "ON CONFLICT DO NOTHING"
          )
        end

        List.flatten(written)
      end)

    for {call, bytes} <- results do
      Store.query(
        db,
        "UPDATE turn_tools SET result_bytes = ?4 " <>
          "WHERE host = ?1 AND session_id = ?2 AND tool_use_id = ?3",
        [host, session_id, call, bytes]
      )
    end

    ids
  end

  # The session's agent, as `agents` has it now; nothing in a file with no such table.
  defp attribution(db, host, account, session_id) do
    case Store.query(
           db,
           "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'agents'",
           []
         ) do
      [] ->
        %{}

      _ ->
        case Store.query(
               db,
               "SELECT name, parent, project, branch, worktree FROM agents " <>
                 "WHERE host = ?1 AND account = ?2 AND session_id = ?3 ORDER BY id DESC LIMIT 1",
               [host, account, session_id]
             ) do
          [[name, parent, project, branch, worktree]] ->
            %{agent: name, parent: parent, project: project, branch: branch, worktree: worktree}

          [] ->
            %{}
        end
    end
  end

  @doc """
  Reads the costs in the store at `path`, read-only, at one instant (`Store.snapshot/2`).
  `query`, a keyword list or a map, all optional:

    * filters: `agent:`, `agents:` (a list), `project:`, `account:`, `model:`, `branch:`,
      `cause_kind:`, `tool:` (turns that called it), `subagent:` (true: a subagent's turns
      only; false: none of them), `from:` and `until:` (ms, `from <= at < until`);
    * `include: :delegates`: an `agent:` or `agents:` filter also takes every agent whose
      stored `parent` chain reaches one of them;
    * `group_by:` a list of #{Enum.map_join(@keys, ", ", &"`#{&1}`")}. `day` and `hour` are
      of `at`, in UTC. Grouping by `tool` counts a turn once in each tool it called, never
      splitting its tokens, and `shared_turns` counts those that called more than one tool;
      a turn with no tool is in the group whose `tool` is nil. `role` is `"subagent"` for a
      turn of a subagent's file, whoever started it; else `"main"` for a row of an agent with
      no `parent`, `"delegate"` for one with a parent, and nil for a row of no known agent.
      `context` is the call's input, `input + cache_read + cache_write`, in steps of
      #{@context_step}: the key is the step's lower bound, a number;
    * `limit:` (default #{@limit}, at most #{@max_limit}) and `next:` (the cursor a read
      answered).

  With `group_by`, answers `{:ok, %{groups: groups, totals: totals, partial: partial, next:
  next}}`: each group `%{key: %{…}, turns, input, output, cache_read, cache_write,
  result_bytes, shared_turns}`, the most tokens first; `totals` the same sums over every turn
  the filters take. With no `group_by`, `rows:` in place of `groups:`: the rows themselves,
  newest first, each with its `result_bytes` and `message_kind`: for a `start` or `message`
  cause, the delivered row's `kind` in `messages`, else nil, and a group key too. `partial` is
  true when turns may be missing: a row the filters take was read by a bounded first read, and
  turns before its cut are not counted, or an older file's turns are still being copied
  (`CodingAgentFramework.TurnCosts.Repair`). `next` is an opaque
  cursor for the next page, nil on the last.

  `{:refused, {:bad, key}}` for a key or value out of shape, or `{:refused, {:sqlite,
  reason}}` when the store cannot be read. A store with no cost rows yet answers none.

      {:ok, %{groups: [%{key: %{agent: "app-unit"}, turns: 40, output: 9_120} | _]}} =
        TurnCosts.read(path, project: "app", group_by: [:agent])
  """
  @spec read(String.t(), keyword | map) :: {:ok, map} | {:refused, term}
  def read(path, query) do
    with {:ok, q} <- query(query) do
      Store.snapshot(path, fn db, tables -> answer(db, tables, q) end)
    end
  end

  defp query(query) when is_list(query) do
    if Keyword.keyword?(query), do: query(Map.new(query)), else: {:refused, {:bad, :query}}
  end

  defp query(query) when is_map(query) do
    case Enum.find(Map.keys(query), &(&1 not in @filters)) do
      nil -> check(query)
      key -> {:refused, {:bad, key}}
    end
  end

  defp query(_query), do: {:refused, {:bad, :query}}

  defp check(q) do
    text? = &(is_nil(&1) or is_binary(&1))
    ms? = &(is_nil(&1) or is_integer(&1))
    groups = Map.get(q, :group_by, [])

    cond do
      bad =
          Enum.find(~w(agent project account model branch cause_kind tool)a, &(not text?.(q[&1]))) ->
        {:refused, {:bad, bad}}

      not (is_nil(q[:agents]) or (is_list(q.agents) and Enum.all?(q.agents, &is_binary/1))) ->
        {:refused, {:bad, :agents}}

      q[:subagent] not in [nil, true, false] ->
        {:refused, {:bad, :subagent}}

      not (ms?.(q[:from]) and ms?.(q[:until])) ->
        {:refused, {:bad, if(ms?.(q[:from]), do: :until, else: :from)}}

      q[:include] not in [nil, :delegates] ->
        {:refused, {:bad, :include}}

      q[:include] == :delegates and is_nil(q[:agent]) and is_nil(q[:agents]) ->
        {:refused, {:bad, :include}}

      not (is_list(groups) and Enum.all?(groups, &(&1 in @keys))) ->
        {:refused, {:bad, :group_by}}

      not (is_nil(q[:limit]) or (is_integer(q.limit) and q.limit in 1..@max_limit)) ->
        {:refused, {:bad, :limit}}

      true ->
        with {:ok, cursor} <- cursor(q[:next], groups != []) do
          {:ok,
           Map.merge(q, %{group_by: Enum.uniq(groups), limit: q[:limit] || @limit, next: cursor})}
        end
    end
  end

  defp cursor(nil, _grouped), do: {:ok, nil}

  defp cursor(text, grouped) when is_binary(text) do
    with {:ok, bytes} <- Base.url_decode64(text, padding: false),
         {:ok, decoded} <- JSON.decode(bytes),
         true <- shape?(decoded, grouped) do
      {:ok, decoded}
    else
      _ -> {:refused, {:bad, :next}}
    end
  end

  defp cursor(_text, _grouped), do: {:refused, {:bad, :next}}

  defp shape?(%{"skip" => n}, true) when is_integer(n) and n >= 0, do: true
  defp shape?(%{"at" => at, "id" => id}, false) when is_integer(at) and is_integer(id), do: true
  defp shape?(_decoded, _grouped), do: false

  defp encode(map), do: map |> JSON.encode!() |> Base.url_encode64(padding: false)

  defp answer(db, tables, q) do
    if "turn_costs" in tables do
      {where, args} = where(q)
      base = base(where, tables)
      totals = totals(db, base, args)

      body =
        if q.group_by == [],
          do: rows(db, base, args, q),
          else: groups(db, base, args, q)

      Map.merge(body, %{
        totals: totals,
        partial: totals.partial or "turn_costs_before" in tables
      })
      |> Map.update!(:totals, &Map.delete(&1, :partial))
    else
      empty = Map.new(@sums ++ ~w(turns result_bytes shared_turns)a, &{&1, 0})
      key = if q.group_by == [], do: :rows, else: :groups
      %{key => [], totals: empty, partial: false, next: nil}
    end
  end

  # Each turn the filters take, with its tool count, the bytes of its results, and the kind in
  # `messages` of the row its `start` or `message` cause names (F-736): read there, never copied.
  defp base(where, tables) do
    kind =
      if "messages" in tables,
        do:
          "(SELECT m.kind FROM messages m WHERE t.cause_kind IN ('start', 'message') " <>
            "AND m.uuid = t.cause_id ORDER BY m.id DESC LIMIT 1)",
        else: "NULL"

    "WITH base AS (SELECT t.*, #{kind} AS message_kind, " <>
      "(SELECT count(DISTINCT x.name) FROM turn_tools x WHERE #{same("x")}) AS ntools, " <>
      "(SELECT sum(x.result_bytes) FROM turn_tools x WHERE #{same("x")}) AS rbytes " <>
      "FROM turn_costs t WHERE #{where}) "
  end

  defp same(x),
    do:
      "#{x}.host = t.host AND #{x}.session_id = t.session_id " <>
        "AND #{x}.message_id = t.message_id"

  defp where(q) do
    parts =
      [
        eq(q, :project),
        eq(q, :account),
        eq(q, :model),
        eq(q, :branch),
        eq(q, :cause_kind),
        agents(q),
        tool(q),
        subagent(q[:subagent]),
        from(q[:from]),
        bound("coalesce(t.at, 0) < ?", q[:until])
      ]
      |> Enum.reject(&is_nil/1)

    # Each `?` is numbered in order, so a filter's SQL never counts its place.
    {sql, args} =
      Enum.reduce(parts, {[], []}, fn {sql, values}, {sqls, args} ->
        {[number(sql, length(args)) | sqls], args ++ values}
      end)

    {if(sql == [], do: "1 = 1", else: sql |> Enum.reverse() |> Enum.join(" AND ")), args}
  end

  defp number(sql, from) do
    {numbered, _} =
      sql
      |> String.split("?")
      |> Enum.with_index()
      |> Enum.map_reduce(from, fn
        {part, 0}, n -> {part, n}
        {part, _}, n -> {"?#{n + 1}" <> part, n + 1}
      end)

    Enum.join(numbered)
  end

  defp eq(q, key), do: if(q[key], do: {"t.#{key} = ?", [q[key]]})

  # A turn with no time counts as at 0, so a `from:` above 0 leaves it out either way, and the
  # bare column is what the index on `at` serves: a day's read then walks that day alone.
  defp from(ms) when is_integer(ms) and ms > 0, do: {"t.at >= ?", [ms]}
  defp from(ms), do: bound("coalesce(t.at, 0) >= ?", ms)

  defp bound(_sql, nil), do: nil
  defp bound(sql, ms), do: {sql, [ms]}

  defp subagent(nil), do: nil
  defp subagent(true), do: {"t.subagent IS NOT NULL", []}
  defp subagent(false), do: {"t.subagent IS NULL", []}

  defp tool(%{tool: name}) when is_binary(name),
    do: {"EXISTS (SELECT 1 FROM turn_tools x WHERE #{same("x")} AND x.name = ?)", [name]}

  defp tool(_q), do: nil

  defp agents(q) do
    names = if(q[:agent], do: [q.agent], else: []) ++ (q[:agents] || [])
    marks = Enum.map_join(names, ",", fn _ -> "?" end)

    cond do
      names == [] and is_nil(q[:agents]) ->
        nil

      names == [] ->
        {"0 = 1", []}

      q[:include] == :delegates ->
        # The delegates under each agent, at any depth, by the parent each row stored.
        {"t.agent IN (WITH RECURSIVE tree(name) AS (SELECT value FROM (SELECT NULL AS value " <>
           Enum.map_join(names, "", fn _ -> "UNION ALL SELECT ? " end) <>
           ") WHERE value IS NOT NULL UNION SELECT c.agent FROM turn_costs c " <>
           "JOIN tree ON c.parent = tree.name WHERE c.agent IS NOT NULL) SELECT name FROM tree)",
         names}

      true ->
        {"t.agent IN (#{marks})", names}
    end
  end

  @sum_sql Enum.map_join(@sums, ", ", &"coalesce(sum(b.#{&1}), 0) AS s_#{&1}")
  @tokens Enum.map_join(@sums, " + ", &"s_#{&1}")

  defp totals(db, base, args) do
    [[turns | rest]] =
      Store.query(
        db,
        base <>
          "SELECT count(*), #{@sum_sql}, coalesce(sum(b.rbytes), 0), " <>
          "coalesce(sum(b.ntools > 1), 0), coalesce(max(b.partial), 0) FROM base b",
        args
      )

    sums(turns, rest)
    |> Map.put(:partial, List.last(rest) == 1)
  end

  defp sums(turns, values) do
    [input, output, cache_read, cache_write, bytes, shared | _] = values

    %{
      turns: turns,
      input: input,
      output: output,
      cache_read: cache_read,
      cache_write: cache_write,
      result_bytes: bytes,
      shared_turns: shared
    }
  end

  defp groups(db, base, args, q) do
    skip = (q.next && q.next["skip"]) || 0
    keys = q.group_by
    tool? = :tool in keys

    # A turn joined to each tool it called, once per name, with that tool's result bytes.
    from =
      if tool?,
        do:
          "FROM base b LEFT JOIN (SELECT host, session_id, message_id, name, " <>
            "sum(result_bytes) AS rb FROM turn_tools GROUP BY 1, 2, 3, 4) x " <>
            "ON x.host = b.host AND x.session_id = b.session_id " <>
            "AND x.message_id = b.message_id",
        else: "FROM base b"

    bytes = if tool?, do: "coalesce(sum(x.rb), 0)", else: "coalesce(sum(b.rbytes), 0)"
    selected = Enum.map_join(keys, ", ", &key_sql/1)

    sql =
      base <>
        "SELECT #{selected}, count(*), #{@sum_sql}, #{bytes}, " <>
        "coalesce(sum(b.ntools > 1), 0) #{from} GROUP BY #{Enum.map_join(1..length(keys), ", ", & &1)} " <>
        "ORDER BY #{@tokens} DESC, #{Enum.map_join(1..length(keys), ", ", & &1)} " <>
        "LIMIT #{q.limit + 1} OFFSET #{skip}"

    found =
      for row <- Store.query(db, sql, args) do
        {values, [turns | rest]} = Enum.split(row, length(keys))
        Map.put(sums(turns, rest), :key, Map.new(Enum.zip(keys, values)))
      end

    {page, more} = Enum.split(found, q.limit)
    next = if more != [], do: encode(%{skip: skip + q.limit})
    %{groups: page, next: next}
  end

  defp key_sql(:tool), do: "x.name"
  defp key_sql(:day), do: "strftime('%Y-%m-%d', b.at / 1000, 'unixepoch')"
  defp key_sql(:hour), do: "strftime('%Y-%m-%dT%H', b.at / 1000, 'unixepoch')"

  defp key_sql(:role),
    do:
      "CASE WHEN b.subagent IS NOT NULL THEN 'subagent' WHEN b.agent IS NULL THEN NULL " <>
        "WHEN b.parent IS NULL THEN 'main' ELSE 'delegate' END"

  defp key_sql(:context),
    do: "(b.input + b.cache_read + b.cache_write) / #{@context_step} * #{@context_step}"

  defp key_sql(key), do: "b.#{key}"

  defp rows(db, base, args, q) do
    {after_sql, after_args} =
      case q.next do
        %{"at" => at, "id" => id} ->
          n = length(args)

          {" WHERE (coalesce(b.at, 0) < ?#{n + 1} OR (coalesce(b.at, 0) = ?#{n + 1} AND b.id < ?#{n + 2}))",
           [at, id]}

        nil ->
          {"", []}
      end

    columns = Enum.map_join(@columns, ", ", &"b.#{&1}")

    sql =
      base <>
        "SELECT #{columns}, b.rbytes, b.message_kind FROM base b#{after_sql} " <>
        "ORDER BY coalesce(b.at, 0) DESC, b.id DESC LIMIT #{q.limit + 1}"

    found =
      for row <- Store.query(db, sql, args ++ after_args) do
        {values, [bytes, message_kind]} = Enum.split(row, length(@columns))

        @columns
        |> Store.row(values)
        |> load()
        |> Map.merge(%{result_bytes: bytes, message_kind: message_kind})
      end

    {page, more} = Enum.split(found, q.limit)

    next =
      case {more, List.last(page)} do
        {[], _} -> nil
        {_, last} -> encode(%{at: last.at || 0, id: last.id})
      end

    %{rows: page, next: next}
  end

  defp load(row) do
    tools =
      case JSON.decode(row.tools || "[]") do
        {:ok, list} when is_list(list) -> list
        _ -> []
      end

    %{row | tools: tools, partial: row.partial == 1}
  end
end
