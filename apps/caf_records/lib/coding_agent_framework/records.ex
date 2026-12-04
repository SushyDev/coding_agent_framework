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
  of another form is an alias of one record.

  **Links** are typed and directed (`types/0`). The writer checks a link in the transaction
  that writes it: both ends there and not deleted, and, for `contains`, no cycle with the links
  written (`ContainsAcyclic`). A delete keeps every link, which then reads broken.

  **A feature's status** moves only along `CodingAgentFramework.Records.Status`'s table, by
  hand with a reason, each move a row of the history with its mover and reason
  (`StatusMovesLegal`). `role:` names who a caller is: `"operator"` and `"main"` move by hand;
  anyone else's move is refused.

  Every answer is `{:ok, _}`, `{:refused, reason}` or `{:unknown, reason}`. A record comes back
  as its row with `key` (`"FEAT-12"`) and, where its project has a prefix, `prefixed`.

      {:ok, records} = Records.start_link(db: db, role: fn _ -> "main" end)
      {:ok, %{key: "FEAT-1"}} = Records.create(records, "app-main", %{kind: "feature", title: "Dark mode"})
      {:ok, %{key: "KB-1"}} = Records.create(records, "app-main", %{kind: "knowledge", title: "Themes", body: "…"})
      {:ok, :written} = Records.link(records, "app-main", "KB-1", "relates", "FEAT-1")
      {:ok, %{status: "research"}} = Records.move(records, "app-main", "FEAT-1", %{to: "research", reason: "unclear"})
  """

  use GenServer

  alias CodingAgentFramework.Records.{Status, Table}

  @kinds %{"feature" => "FEAT", "knowledge" => "KB", "proof" => "PRF", "release" => "REL"}
  @words Map.new(@kinds, fn {k, w} -> {w, k} end)
  @types ~w(contains proves relates blocks supersedes split_from)
  @key ~r/\A(?:([A-Z][A-Z0-9]*)-)?(FEAT|KB|PRF|REL)-([1-9][0-9]*)\z/
  @max_list 50
  # The most a priority or a cursor may be: far inside SQLite's 64-bit integers.
  @max_int 1_000_000_000
  @timeout 5_000

  @doc """
  Starts it. Options: `db:` (its SQLite path); optionally `notify:` (a function of one cue),
  `clock:` (a function answering ms), `role:` (a function of a caller's name answering
  `"operator"`, `"main"` or anything else; everyone is a `"main"` by default) and `prefixes:`
  (each project's prefix, `%{"app" => "CAT"}`).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The topics of the cues it writes (`CodingAgentFramework.Cues`): `records`."
  @spec writes() :: [String.t()]
  def writes, do: ~w(records)

  @doc "The kinds, each to its key's word."
  @spec kinds() :: %{String.t() => String.t()}
  def kinds, do: @kinds

  @doc "The link types."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc """
  Writes a record of `fields`: `kind` and `title` (one line), and optionally `body`, `project`,
  `meta` (a map) and, for a feature, `priority` (an integer from 0, lower first). A feature
  starts in `triage`. Answers `{:ok, record}`, or `{:refused, {:bad, field}}`.
  """
  @spec create(GenServer.server(), String.t(), map) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def create(records, by, fields), do: call(records, {:create, by, fields})

  @doc """
  The record `text` names, by key, prefixed key or alias: `{:ok, %{record: record, form: :key |
  :prefixed | :alias}}`, or `{:refused, {:no_record, text}}`. A tombstone is answered with its
  `deleted_at`.
  """
  @spec lookup(GenServer.server(), String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def lookup(records, text), do: call(records, {:lookup, text})

  @doc """
  As `lookup/2`, with the record's links: `links`, each `%{type: type, direction: :out | :in,
  record: other}`, `other` a tombstone for a broken link, at most #{@max_list} of each type and
  direction; and `link_counts`, how many there are of each `{type, direction}`.
  """
  @spec get(GenServer.server(), String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def get(records, text), do: call(records, {:get, text})

  @doc """
  Live records by `filter`: `kind`, `status` (one or a list), `project`, `linked: %{key: key,
  type: type, direction: "out" | "in"}` (the records `key` links to, or that link to it),
  `after` (the cursor a previous answer gave) and `limit` (at most #{@max_list}). The backlog's
  order: priority first (none last), then kind and number. Answers `{:ok, %{records: rows,
  count: all_that_match, cursor: next_or_nil}}`.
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
  or `{:refused, {:cycle, keys}}` for a `contains` that would close a cycle, `keys` its path.
  """
  @spec link(GenServer.server(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, :written | :already} | {:refused, term} | {:unknown, term}
  def link(records, by, from, type, to), do: call(records, {:link, by, from, type, to})

  @doc "Removes a link, broken ones included: `{:ok, :removed}` or `{:ok, :gone}`."
  @spec unlink(GenServer.server(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, :removed | :gone} | {:refused, term} | {:unknown, term}
  def unlink(records, by, from, type, to), do: call(records, {:unlink, by, from, type, to})

  @doc """
  Moves a feature by hand: `change` holds `to` and `reason` (never empty), or `priority`, or
  both. Answers `{:ok, record}`; `{:refused, {:not_a_mover, by}}` for a caller `role:` names
  neither operator nor main; `{:refused, {:not_allowed, %{from: s, to: t, allowed: moves}}}`
  off the table; `{:refused, {:no_reason, key}}`; `{:refused, {:not_a_feature, key}}`.
  """
  @spec move(GenServer.server(), String.t(), String.t(), map) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def move(records, by, key, change), do: call(records, {:move, by, key, change})

  @doc "Deletes a record, the app's act: a tombstone; its links and aliases stay."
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

  @doc "A record's history, oldest first: each create, move, priority change and delete."
  @spec history(GenServer.server(), String.t()) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def history(records, key), do: call(records, {:history, key})

  defp call(records, request) do
    GenServer.call(records, request, @timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_records}
    :exit, {:timeout, _} -> {:unknown, {:timeout, @timeout}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    case Table.open(Keyword.fetch!(opts, :db)) do
      {:ok, db} ->
        {:ok,
         %{
           db: db,
           notify: Keyword.get(opts, :notify, fn _ -> :ok end),
           clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
           role: Keyword.get(opts, :role, fn _ -> "main" end),
           prefixes: Keyword.get(opts, :prefixes, %{})
         }}

      {:refused, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:history, key}, _from, s) do
    {:reply, with({:ok, r, _} <- find(s, key), do: {:ok, Table.facts(s.db, r.id)}), s}
  end

  def handle_call({:lookup, key}, _from, s) do
    {:reply, with({:ok, r, form} <- find(s, key), do: {:ok, %{record: r, form: form}}), s}
  end

  def handle_call({:get, key}, _from, s) do
    reply =
      with {:ok, r, form} <- find(s, key) do
        # At most `@max_list` links of each type and direction, with how many there are.
        groups =
          s.db
          |> Table.links_of(r.id)
          |> Enum.map(fn {f, t, type} ->
            if f == r.id, do: {type, :out, t}, else: {type, :in, f}
          end)
          |> Enum.group_by(fn {type, dir, _} -> {type, dir} end)

        links =
          for {_, group} <- Enum.sort(groups),
              {type, dir, other} <- Enum.take(group, @max_list),
              do: %{type: type, direction: dir, record: view(s, Table.row(s.db, other))}

        counts = Map.new(groups, fn {group, all} -> {group, length(all)} end)
        {:ok, %{record: r, form: form, links: links, link_counts: counts}}
      end

    {:reply, reply, s}
  end

  def handle_call({:list, filter}, _from, s), do: {:reply, select(s, filter, nil), s}

  def handle_call({:search, text, filter}, _from, s) do
    reply =
      if is_binary(text) and String.trim(text) != "",
        do: select(s, filter, text),
        else: {:refused, {:bad, :text}}

    {:reply, reply, s}
  end

  def handle_call({:create, by, _} = request, _from, s), do: write_call(request, by, s)

  def handle_call({kind, by, _, _} = request, _from, s) when kind in [:move, :delete],
    do: write_call(request, by, s)

  def handle_call({kind, by, _, _, _} = request, _from, s) when kind in [:link, :unlink],
    do: write_call(request, by, s)

  def handle_call({:alias, _, _} = request, _from, s), do: write_call(request, "app", s)
  def handle_call(_request, _from, s), do: {:reply, {:refused, {:bad, :request}}, s}

  # Who writes is a name, which the history keeps; then the write, in one transaction.
  defp write_call(_request, by, s) when not is_binary(by) or by == "",
    do: {:reply, {:refused, {:bad, :by}}, s}

  defp write_call(request, _by, s) do
    {reply, ids} = written(Table.transaction(s.db, fn -> write(s, request) end))
    if ids != [], do: s.notify.(%{topic: "records", ids: ids})
    {:reply, reply, s}
  end

  defp write(_s, {:create, _by, f}) when not is_map(f), do: {:refused, {:bad, :fields}}

  defp write(s, {:create, by, f}) do
    with {:ok, kind} <- fetch_in(f, :kind, Map.keys(@kinds)),
         {:ok, title} <- line(f[:title], :title),
         :ok <- optional(f[:body], &is_binary/1, :body),
         :ok <- optional(f[:project], &(is_binary(&1) and &1 != ""), :project),
         {:ok, meta} <- meta(f[:meta]),
         :ok <- priority(kind, f[:priority]) do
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
          status: if(feature, do: "triage"),
          priority: f[:priority],
          meta: meta,
          created_by: by,
          created_at: now,
          updated_at: now
        )

      fact(s, id, by, "created", nil, to_status: if(feature, do: "triage"))
      {{:ok, view(s, Table.row(s.db, id))}, [id]}
    end
    |> written()
  end

  defp write(s, {:link, by, from, type, to}) do
    with true <- type in @types or {:refused, {:bad, :type}},
         {:ok, a} <- live(s, from),
         {:ok, b} <- live(s, to),
         :ok <- acyclic(s, type, a, b) do
      case Table.link(s.db, a.id, b.id, type, by, s.clock.()) do
        :written -> {{:ok, :written}, [a.id, b.id]}
        :already -> {{:ok, :already}, []}
      end
    end
    |> written()
  end

  defp write(s, {:unlink, _by, from, type, to}) do
    with true <- type in @types or {:refused, {:bad, :type}},
         {:ok, a, _} <- find(s, from),
         {:ok, b, _} <- find(s, to) do
      case Table.unlink(s.db, a.id, b.id, type) do
        :removed -> {{:ok, :removed}, [a.id, b.id]}
        :gone -> {{:ok, :gone}, []}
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
         {:ok, fields} <- status_change(r, change, mover) do
      fields =
        if is_integer(change[:priority]),
          do: [{:priority, change[:priority]} | fields],
          else: fields

      if fields == [] do
        {{:refused, {:bad, :change}}, []}
      else
        Table.update(s.db, r.id, [{:updated_at, s.clock.()} | fields])

        # The mover is written on a status move alone: one of `Status.movers/0`.
        moved = fields[:status] != nil

        fact(s, r.id, by, if(moved, do: "moved", else: "prioritized"), if(moved, do: mover),
          from_status: fields[:status] && r.status,
          to_status: fields[:status],
          priority: fields[:priority],
          reason: change[:reason]
        )

        {{:ok, view(s, Table.row(s.db, r.id))}, [r.id]}
      end
    end
    |> written()
  end

  defp write(s, {:delete, by, key, reason}) do
    with true <- is_nil(reason) or is_binary(reason) or {:refused, {:bad, :reason}},
         {:ok, r} <- live(s, key) do
      now = s.clock.()
      Table.update(s.db, r.id, deleted_at: now, updated_at: now)
      fact(s, r.id, by, "deleted", nil, reason: reason)
      {{:ok, view(s, Table.row(s.db, r.id))}, [r.id]}
    end
    |> written()
  end

  defp write(s, {:alias, name, key}) do
    # An alias never has a key's shape, prefixed or not, so aliases and keys stay apart and a
    # lookup has one answer (`Records.tla`'s `KeysUnique`; F-429's new-6).
    with true <-
           (is_binary(name) and name != "" and not Regex.match?(@key, name)) or
             {:refused, {:bad, :alias}},
         {:ok, r, _} <- find(s, key) do
      case Table.add_alias(s.db, name, r.id, s.clock.()) do
        :ok -> {:ok, [r.id]}
        {:taken, _} -> {{:refused, {:alias_taken, name}}, []}
      end
    end
    |> written()
  end

  defp written({_reply, ids} = done) when is_list(ids), do: done
  defp written(refused), do: {refused, []}

  # A move of status: along the table, with a reason; nothing when `to` is not given.
  defp status_change(_r, %{to: nil}, _mover), do: {:ok, []}

  defp status_change(r, %{to: to} = change, mover) do
    cond do
      not is_binary(change[:reason]) or String.trim(change[:reason]) == "" ->
        {:refused, {:no_reason, r.key}}

      not Status.allowed?(r.status, to, r.blocked_from, mover) ->
        allowed = Status.moves(r.status, r.blocked_from, mover)
        {:refused, {:not_allowed, %{from: r.status, to: to, allowed: allowed}}}

      true ->
        blocked_from = if to == "blocked", do: r.status
        {:ok, [status: to, blocked_from: blocked_from]}
    end
  end

  defp status_change(_r, _change, _mover), do: {:ok, []}

  # A `contains` from `a` to `b` closes a cycle when `a` is `b` or `b` contains `a`, however
  # indirectly, by the links written: read here, in the write's transaction.
  defp acyclic(_s, type, _a, _b) when type != "contains", do: :ok
  defp acyclic(_s, _type, a, a), do: {:refused, {:cycle, [a.key, a.key]}}

  defp acyclic(s, _type, a, b) do
    case path(Table.contains(s.db), [[b.id]], MapSet.new([b.id]), a.id) do
      nil -> :ok
      ids -> {:refused, {:cycle, [a.key | Enum.map(ids, &key(Table.row(s.db, &1)))]}}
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

      order = " ORDER BY priority IS NULL, priority, kind, number LIMIT #{limit} OFFSET #{offset}"
      rows = Enum.map(Table.rows(s.db, where <> order, args), &view(s, &1))
      rows = if text, do: Enum.map(rows, &Map.put(&1, :match, match(&1.body, text))), else: rows
      cursor = if offset + length(rows) < count, do: offset + length(rows)
      {:ok, %{records: rows, count: count, cursor: cursor}}
    end
  end

  defp where(s, filter, text) do
    conds = [{"deleted_at IS NULL", []}]

    with {:ok, conds} <- add(conds, filter[:kind], &kind_cond/1),
         {:ok, conds} <- add(conds, filter[:status], &status_cond/1),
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
    if Map.has_key?(@kinds, kind),
      do: {:ok, {"kind = ?", [kind]}},
      else: {:refused, {:bad, :kind}}
  end

  defp project_cond(p) when is_binary(p), do: {:ok, {"project = ?", [p]}}
  defp project_cond(_), do: {:refused, {:bad, :project}}

  defp status_cond(status) when is_binary(status), do: status_cond([status])

  defp status_cond(statuses) when is_list(statuses) and statuses != [] do
    if Enum.all?(statuses, &(&1 in Status.all())),
      do: {:ok, {"status IN (#{Enum.map_join(statuses, ",", fn _ -> "?" end)})", statuses}},
      else: {:refused, {:bad, :status}}
  end

  defp status_cond(_), do: {:refused, {:bad, :status}}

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
      case Regex.run(@key, text) do
        [_, "", word, n] ->
          {Table.by_key(s.db, @words[word], String.to_integer(n)), :key}

        [_, pre, word, n] ->
          {prefixed(s, Table.by_key(s.db, @words[word], String.to_integer(n)), pre), :prefixed}

        nil ->
          {nil, nil}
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
    r = Map.merge(r, %{key: key(r), meta: r.meta && JSON.decode!(r.meta)})

    case s.prefixes[r.project] do
      nil -> r
      pre -> Map.put(r, :prefixed, "#{pre}-#{r.key}")
    end
  end

  defp key(r), do: "#{@kinds[r.kind]}-#{r.number}"

  defp mover(s, by) when is_binary(by), do: to_string(s.role.(by))
  defp mover(_s, _by), do: "unknown"

  defp fact(s, id, by, fact, mover, fields) do
    Table.fact(s.db, [record: id, fact: fact, mover: mover, by: by, at: s.clock.()] ++ fields)
  end

  defp fetch_in(map, field, allowed) do
    if map[field] in allowed, do: {:ok, map[field]}, else: {:refused, {:bad, field}}
  end

  defp line(v, field) when is_binary(v) do
    t = String.trim(v)
    if t != "" and not String.contains?(t, "\n"), do: {:ok, t}, else: {:refused, {:bad, field}}
  end

  defp line(_v, field), do: {:refused, {:bad, field}}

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
