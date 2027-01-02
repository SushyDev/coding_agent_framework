defmodule CodingAgentFramework.Tracker.Fold do
  @moduledoc """
  The state views read, as a pure and total fold of every source's rows.

  A fold holds, per source topic, its scope (`{host, account}`), its kind, whether it is
  `:unread` or read and when, and its rows by id. `read/4` takes what a source answered for a
  cue; `view/2` builds what views show. Nothing here raises on a row's shape: a row that is not
  a map, a nil timestamp, a column of the wrong type or a missing one all fold, and the problem
  is named on that row's entry alone. `view_of/4` builds the view of only some rows' agents.

      iex> alias CodingAgentFramework.Tracker.Fold
      iex> fold = Fold.new() |> Fold.source("registry:h:a", {"h", "a"}, :sessions)
      iex> Fold.view(fold, 0)[{"h", "a"}].age
      :unread
      iex> {fold, _} = Fold.read(fold, "registry:h:a", :all,
      ...>   {:ok, %{read_at: 10, rows: [%{id: 1, session_id: "s", pid: 7, alive: :live}, :junk]}})
      iex> %{sessions: [one, bad], age: 5} = Fold.view(fold, 15)[{"h", "a"}]
      iex> {one.pid, one.alive, bad.problems}
      {7, :live, [:not_a_map]}
  """

  alias CodingAgentFramework.Tracker.{Background, Join, Tree}

  # `index` holds, per topic, the ids of its rows by `Join`'s keys. Only `read/4` writes rows, and
  # it writes the index in the same step.
  defstruct sources: %{}, rows: %{}, index: %{}

  @type topic :: String.t()
  @type scope :: {String.t(), String.t()}
  @type outcome :: :unread | {:ok, %{read_at: term, rows: [term]}} | {:unknown, term}
  @type t :: %__MODULE__{}

  @alive [:live, :replaced, :gone, :unknown]
  # The columns a session entry shows, each with the check its value must pass. `proc_start`
  # with `pid` names the process, as `Sessions.Turn.file/2` matches an agent row's (F-153).
  # `status_updated_at` is when the status was written: the tree reads a background command's
  # end from it (F-259).
  @fields [pid: &is_integer/1, updated_at: &is_integer/1, status_updated_at: &is_integer/1] ++
            Enum.map([:session_id, :name, :status, :cwd, :file, :proc_start], fn k ->
              {k, &is_binary/1}
            end)

  # What of a file's other fields the tree reads: whether an open panel is what it waits on (F-1105).
  @extra ["waitingFor"]

  @doc "An empty fold."
  @spec new() :: t
  def new, do: %__MODULE__{}

  @doc """
  Adds a source, `:unread` until it answers a read. A `bounded` source's whole read answers
  only some of its rows (F-917b), so a row the fold lacks may still be in its table.
  """
  @spec source(t, topic, scope, atom, boolean) :: t
  def source(fold, topic, scope, kind, bounded \\ false) do
    entry = %{
      scope: scope,
      kind: kind,
      bounded: bounded,
      status: :unread,
      read_at: nil,
      marked_at: nil,
      problem: nil,
      owed: []
    }

    %{
      fold
      | sources: Map.put_new(fold.sources, topic, entry),
        rows: Map.put_new(fold.rows, topic, %{}),
        index: Map.put_new(fold.index, topic, %{})
    }
  end

  @doc """
  Takes a reader's read mark (`Reader.mark/3`): its source was read at `at`, also when the read
  wrote nothing. The fold keeps the newest mark, so one that comes late changes nothing, and a
  source's age is from the newer of its table's `read_at` and its newest mark (F-712). A
  topic the fold does not know, or a time that is not an integer, changes nothing.

      iex> alias CodingAgentFramework.Tracker.Fold
      iex> fold = Fold.new() |> Fold.source("t:h", {"h", "a"}, :sessions)
      iex> {fold, _} = Fold.read(fold, "t:h", :all, {:ok, %{read_at: 10, rows: []}})
      iex> fold = fold |> Fold.mark("t:h", 90) |> Fold.mark("t:h", 50)
      iex> Fold.view(fold, 100)[{"h", "a"}].age
      10
  """
  @spec mark(t, topic, integer) :: t
  def mark(fold, topic, at) when is_integer(at) do
    case fold.sources do
      %{^topic => source} ->
        source = %{source | marked_at: max(source.marked_at || at, at)}
        %{fold | sources: Map.put(fold.sources, topic, source)}

      _ ->
        fold
    end
  end

  def mark(fold, _topic, _at), do: fold

  @doc """
  Marks a source as `:loading`: a read of all its rows runs beside the `Tracker` (F-866,
  `TrackerCue.tla`). That read starts after every write cued so far, so nothing is owed until a
  cue comes during it (`owe/3`). `read/4` ends it: rows make the source `:read` and keep what was
  owed, a source with no table yet is `:unread`, and a read that failed makes it `:failed`.

      iex> alias CodingAgentFramework.Tracker.Fold
      iex> fold = Fold.new() |> Fold.source("t:h", {"h", "a"}, :agents) |> Fold.loading("t:h")
      iex> fold = Fold.owe(fold, "t:h", [3])
      iex> {fold, _} = Fold.read(fold, "t:h", :all, {:ok, %{read_at: 1, rows: []}})
      iex> {Fold.status(fold, "t:h"), Fold.owed(fold, "t:h")}
      {:read, [3]}
  """
  @spec loading(t, topic) :: t
  def loading(fold, topic), do: update(fold, topic, &%{&1 | status: :loading, owed: []})

  @doc "Owes `ids` to the source's next read (`owed/2`)."
  @spec owe(t, topic, :all | [term]) :: t
  def owe(fold, topic, ids), do: update(fold, topic, &%{&1 | owed: owing(&1.owed, ids)})

  defp update(fold, topic, fun), do: %{fold | sources: Map.update!(fold.sources, topic, fun)}

  @doc """
  Why the rows of `kinds` cannot be answered yet: `{:loading, topics}` while one of their sources
  is loading, `{:unread, topics}` when a load of one failed, each with every source of `kinds` in
  either state; or nil. An answer built without them would read as "nothing runs" (F-866).

      iex> alias CodingAgentFramework.Tracker.Fold
      iex> fold = Fold.new() |> Fold.source("t:h", {"h", "a"}, :agents) |> Fold.loading("t:h")
      iex> {Fold.unready(fold, [:agents]), Fold.unready(fold, [:leases])}
      {{:loading, ["t:h"]}, nil}
  """
  @spec unready(t, :all | [atom]) :: nil | {:loading | :unread, [topic]}
  def unready(fold, kinds) do
    waiting =
      for {topic, %{status: status} = source} <- Enum.sort(fold.sources),
          kinds == :all or source.kind in kinds,
          status in [:loading, :failed],
          do: {topic, status}

    topics = Enum.map(waiting, &elem(&1, 0))

    cond do
      waiting == [] -> nil
      List.keymember?(waiting, :loading, 1) -> {:loading, topics}
      true -> {:unread, topics}
    end
  end

  @doc """
  A source's status: `:loading` (`loading/2`), `:failed` once a load of it failed, `:unread`
  before its table was ever written or when it cannot open, `:read`, or `:unknown` for a topic the
  fold does not know.
  """
  @spec status(t, topic) :: :loading | :failed | :unread | :read | :unknown
  def status(fold, topic), do: get_in(fold.sources, [topic, :status]) || :unknown

  @doc """
  The ids a read that did not answer left (`read/4`), which the next read of the source reads
  too: a list, or `:all`. `[]` for a topic the fold does not know.

      iex> alias CodingAgentFramework.Tracker.Fold
      iex> fold = Fold.new() |> Fold.source("t:h", {"h", "a"}, :agents)
      iex> {fold, _} = Fold.read(fold, "t:h", [3], {:unknown, :store_busy})
      iex> Fold.owed(fold, "t:h")
      [3]
      iex> {fold, _} = Fold.read(fold, "t:h", [3, 4], {:ok, %{read_at: 1, rows: []}})
      iex> Fold.owed(fold, "t:h")
      []
  """
  @spec owed(t, topic) :: [term] | :all
  def owed(fold, topic), do: get_in(fold.sources, [topic, :owed]) || []

  @doc """
  Folds a source's answer to a read of `ids` (or `:all`). An id read and absent is deleted; with
  `:all` the rows replace the topic's. `:unread` and `{:unknown, reason}` keep the rows and owe
  the ids to the next read (`owed/2`, F-766): a cue is the only word that a row changed, so its
  ids are never dropped unread. An answer clears the ids it read. Returns the fold and the
  `{topic, id}` keys whose rows changed, with `{topic, :source}` when the source's status or
  problem changed. A topic the fold does not know changes nothing. A `Stop` row of `:events` is
  kept with the shells it lists and without the rest of its body (`Background.kept/1`, F-935),
  and a post-tool row with its call's own time (`Tree.timed/1`).
  """
  @spec read(t, topic, :all | [term], outcome) :: {t, [{topic, term}]}
  def read(fold, topic, ids, outcome) do
    case fold.sources do
      %{^topic => source} -> read(fold, topic, source, ids, outcome)
      _ -> {fold, []}
    end
  end

  defp read(fold, topic, source, ids, outcome) do
    {new_source, rows} =
      case outcome do
        {:ok, %{rows: rows} = ok} when is_list(rows) ->
          # The problem stays while an id is owed: rows it left may be old (`TrackerCue.tla`).
          # A load's rows may predate what was cued during it, so its ids stay owed.
          owed =
            if source.status == :loading, do: source.owed, else: answered(source.owed, ids)

          problem = if owed == [], do: nil, else: source.problem

          {%{source | status: :read, read_at: int(ok[:read_at]), problem: problem, owed: owed},
           rows}

        :unread ->
          {%{source | status: :unread, owed: owing(source.owed, ids)}, nil}

        other ->
          status = if source.status == :loading, do: :failed, else: source.status
          owed = owing(source.owed, ids)
          {%{source | status: status, problem: problem(other), owed: owed}, nil}
      end

    # Both ways in pass here: a read of every row, and a read of some by id.
    kept = &(&1 |> Background.kept() |> Tree.timed())
    rows = if rows && source.kind == :events, do: Enum.map(rows, kept), else: rows
    old = fold.rows[topic]
    new = if rows, do: merge(old, ids, rows), else: old

    touched = touched(old, new, ids, rows)
    changed = for id <- touched, old[id] != new[id], do: {topic, id}

    changed =
      if seen(source) == seen(new_source),
        do: changed,
        else: [{topic, :source} | changed]

    {%{
       fold
       | sources: Map.put(fold.sources, topic, new_source),
         rows: Map.put(fold.rows, topic, new),
         index: Map.put(fold.index, topic, index(fold.index[topic], source, touched, old, new))
     }, changed}
  end

  # Moves each touched id from its old row's keys to its new row's. Most writes change no key.
  defp index(index, source, touched, old, new) do
    for id <- touched, old[id] !== new[id], reduce: index do
      index ->
        was = Join.keys(source.kind, source.scope, old[id])
        now = Join.keys(source.kind, source.scope, new[id])
        index = Enum.reduce(was -- now, index, &unlist(&2, &1, id))

        Enum.reduce(now -- was, index, fn key, index ->
          Map.update(index, key, %{id => true}, &Map.put(&1, id, true))
        end)
    end
  end

  # A key with no id left goes, so the index holds only the keys of the rows there are.
  defp unlist(index, key, id) do
    ids = Map.delete(index[key], id)
    if ids == %{}, do: Map.delete(index, key), else: Map.put(index, key, ids)
  end

  # What a change of a source is told by. A load that found no table changed nothing.
  defp seen(%{status: :loading, problem: problem}), do: {:unread, problem}
  defp seen(%{status: status, problem: problem}), do: {status, problem}

  # The keys a read may have changed. A read of some ids drops only those and puts only the rows
  # it answered, so no other key can change: a cue of one row of a large source compares one
  # row, not all of them (F-299). A read of `:all` replaces the topic's rows.
  defp touched(_old, _new, _ids, nil), do: []

  defp touched(_old, _new, ids, rows) when is_list(ids),
    do: Enum.uniq(ids ++ Enum.map(rows, &key/1))

  defp touched(old, new, _all, _rows), do: Enum.uniq(Map.keys(old) ++ Map.keys(new))

  defp answered(_owed, :all), do: []
  defp answered(:all, _ids), do: :all
  defp answered(owed, ids), do: owed -- ids

  defp owing(_owed, :all), do: :all
  defp owing(:all, _ids), do: :all
  defp owing(owed, ids), do: Enum.uniq(owed ++ ids)

  defp problem({:unknown, reason}), do: reason
  defp problem(other), do: {:unexpected, other}

  defp merge(_old, :all, rows), do: Map.new(rows, &{key(&1), &1})

  defp merge(old, ids, rows) do
    old = if is_list(ids), do: Map.drop(old, ids), else: old
    Enum.reduce(rows, old, &Map.put(&2, key(&1), &1))
  end

  # A row with no id is still kept, under a key of its own, so it shows with its problem.
  defp key(%{id: id}) when not is_nil(id), do: id
  defp key(row), do: {:no_id, :erlang.phash2(row)}

  @doc """
  The state per scope at time `now` (ms): its sessions, its sources with their status and age,
  and `age`, the age of its newest read, or `:unread` when no source of it has been read.
  With `kinds`, a list of row kinds, only those kinds' rows are built, each as the whole view
  has it; `sources` and `age` are every source's still (F-299).

      iex> alias CodingAgentFramework.Tracker.Fold
      iex> fold = Fold.new() |> Fold.source("t:h", {"h", "a"}, :leases)
      iex> {fold, _} = Fold.read(fold, "t:h", :all, {:ok, %{read_at: 1, rows: [%{id: 1}]}})
      iex> Fold.view(fold, 1)[{"h", "a"}] |> Map.take([:leases, :sessions])
      %{leases: [%{key: {"t:h", 1}, row: %{id: 1}}], sessions: []}
      iex> Fold.view(fold, 1, [:agents])[{"h", "a"}] |> Map.keys() |> Enum.sort()
      [:age, :sources]
  """
  @spec view(t, integer, :all | [atom]) :: %{scope => map}
  def view(fold, now, kinds \\ :all), do: build(fold, now, kinds, &fold.rows[&1])

  # The view of the rows `rows_of` answers for each topic, as `{id, row}` pairs.
  defp build(fold, now, kinds, rows_of) do
    Enum.reduce(fold.sources, %{}, fn {topic, source}, acc ->
      shown = %{
        status: source.status,
        read_at: source.read_at,
        age: age(source, now),
        problem: source.problem,
        owed: source.owed
      }

      # A kind not asked for is not built: its rows stay in the fold (F-299).
      rows =
        if kinds == :all or source.kind in kinds,
          do: [{source.kind, entries(rows_of.(topic), topic, source.kind)}],
          else: []

      Map.update(acc, source.scope, part(kinds, rows, topic, shown), fn part ->
        rows
        |> Enum.reduce(part, fn {kind, e}, part -> Map.update(part, kind, e, &(&1 ++ e)) end)
        |> Map.update!(:sources, &Map.put(&1, topic, shown))
        |> Map.update!(:age, &newest(&1, shown.age))
      end)
    end)
    |> Map.new(fn {scope, part} -> {scope, sorted(part)} end)
  end

  defp entries(rows, topic, kind),
    do: Enum.map(rows, fn {id, row} -> entry(kind, {topic, id}, row) end)

  @doc """
  The kinds that must be read before `view_of/4` can answer for the rows `named`: the asked
  `kinds`, and with a row named, the agents and the named topics' own kinds, since a row of a
  source not yet read would look missing. Refuses topics no source has, by name.

      iex> alias CodingAgentFramework.Tracker.Fold
      iex> fold = Fold.source(Fold.new(), "t:h", {"h", "a"}, :stream)
      iex> Fold.needs(fold, [:events], [{"t:h", 1}])
      {:ok, [:events, :agents, :host_agents, :stream]}
      iex> Fold.needs(fold, [:events], [{"x:h", 1}])
      {:refused, {:unknown_topics, ["x:h"]}}
  """
  @spec needs(t, :all | [atom], [{topic, term}]) ::
          {:ok, :all | [atom]} | {:refused, {:unknown_topics, [topic]}}
  def needs(fold, kinds, named) do
    topics = named |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    case Enum.reject(topics, &is_map_key(fold.sources, &1)) do
      [] when kinds == :all or topics == [] ->
        {:ok, kinds}

      [] ->
        {:ok,
         Enum.uniq(kinds ++ [:agents, :host_agents] ++ Enum.map(topics, &fold.sources[&1].kind))}

      unknown ->
        {:refused, {:unknown_topics, Enum.sort(unknown)}}
    end
  end

  @doc """
  The view (`view/3`) of only the agents the rows `named` belong to, by `Tracker.Join`'s rule:
  those agents' own rows, and every row of the asked kinds that belongs to one of them. `sources`
  and `age` are every source's still. `missing` lists the named ids with no row in the fold,
  of a source that reads every row: the row is gone or never was. `past_bound` lists those of a
  bounded source (`source/5`), whose whole read answers only some rows (F-917b): such a row may
  be in its table or not, and only a read of the source by that id tells.
  `joined` gives each other named row the agent rows it belongs to now, `[]` for none.
  Every named topic must be a source's (`needs/3`). The rows are found by the fold's index, so
  the work grows with the rows answered.

      iex> alias CodingAgentFramework.Tracker.Fold
      iex> fold = Fold.new()
      ...>   |> Fold.source("sessions:h", {"h", "agents"}, :agents)
      ...>   |> Fold.source("stream:h", {"h", "stream"}, :stream)
      iex> agents = for i <- 1..3, do: %{id: i, host: "h", name: "a\#{i}", session_id: "s\#{i}"}
      iex> {fold, _} = Fold.read(fold, "sessions:h", :all, {:ok, %{read_at: 1, rows: agents}})
      iex> streams = [%{id: 7, session: "s2"}, %{id: 8, session: "old"}]
      iex> {fold, _} = Fold.read(fold, "stream:h", :all, {:ok, %{read_at: 1, rows: streams}})
      iex> named = [{"stream:h", 7}, {"stream:h", 8}, {"stream:h", 9}]
      iex> answer = Fold.view_of(fold, 1, :all, named)
      iex> for %{row: row} <- answer.view[{"h", "agents"}].agents, do: row.name
      ["a2"]
      iex> {answer.missing, answer.past_bound, answer.joined}
      {[{"stream:h", 9}], [], %{{"stream:h", 7} => [{"sessions:h", 2}], {"stream:h", 8} => []}}
  """
  @spec view_of(t, integer, :all | [atom], [{topic, term}]) ::
          %{
            view: %{scope => map},
            missing: [{topic, term}],
            past_bound: [{topic, term}],
            joined: %{{topic, term} => [{topic, term}]}
          }
  def view_of(fold, now, kinds, named) do
    {held, absent} =
      named |> Enum.uniq() |> Enum.split_with(fn {t, id} -> is_map_key(fold.rows[t], id) end)

    {past_bound, missing} = Enum.split_with(absent, fn {t, _} -> fold.sources[t].bounded end)

    sources = for {topic, %{kind: k}} <- fold.sources, k in [:agents, :host_agents], do: topic
    joined = Map.new(held, &{&1, owners(fold, sources, &1)})
    agents = joined |> Map.values() |> Enum.concat() |> Enum.uniq()
    keys = agents |> Enum.flat_map(&keys(fold, &1)) |> Enum.uniq()
    own = Enum.group_by(agents, &elem(&1, 0), &elem(&1, 1))

    rows_of = fn topic ->
      ids = if topic in sources, do: Map.get(own, topic, []), else: ids(fold, topic, keys)
      Enum.map(ids, &{&1, fold.rows[topic][&1]})
    end

    %{
      view: build(fold, now, kinds, rows_of),
      missing: missing,
      past_bound: past_bound,
      joined: joined
    }
  end

  # The agent rows a held row belongs to: an agent's row to itself alone. Once a host has agents, the rows of
  # its name go with it (F-891), since the tree can't say from one of them which has the name.
  defp owners(fold, sources, {topic, _id} = row) do
    of = fn keys -> for t <- sources, id <- ids(fold, t, keys), do: {t, id} end
    own = if topic in sources, do: [row], else: Enum.uniq(of.(keys(fold, row)))

    if Enum.any?(sources, &(fold.sources[&1].kind == :host_agents)) do
      names = for r <- own, {:agent, _} = key <- keys(fold, r), do: key
      Enum.uniq(own ++ of.(names))
    else
      own
    end
  end

  defp keys(fold, {topic, id}) do
    source = fold.sources[topic]
    Join.keys(source.kind, source.scope, fold.rows[topic][id])
  end

  defp ids(fold, topic, keys) do
    index = fold.index[topic]
    for key <- keys, {id, _} <- Map.get(index, key, %{}), uniq: true, do: id
  end

  defp sorted(%{sessions: s} = part), do: %{part | sessions: sort(s)}
  defp sorted(part), do: part

  @doc "The sources that are `:unread`, or whose newest read is older than `bound` ms at `now`."
  @spec behind(t, integer, non_neg_integer) :: [{topic, non_neg_integer | :unread}]
  def behind(fold, now, bound) do
    fold.sources
    |> Enum.sort()
    |> Enum.map(fn {topic, source} -> {topic, age(source, now)} end)
    |> Enum.filter(fn {_, age} -> age == :unread or age > bound end)
  end

  # A scope's part always has its sessions, empty when none, unless the caller asked for kinds
  # without them.
  defp part(kinds, rows, topic, shown) do
    base = if kinds == :all or :sessions in kinds, do: %{sessions: []}, else: %{}
    Map.merge(base, Map.new(rows) |> Map.merge(%{sources: %{topic => shown}, age: shown.age}))
  end

  # A quiet table's `read_at` is its last change, so a newer mark is its last read (F-712).
  defp age(%{status: :unread}, _now), do: :unread

  defp age(%{read_at: at} = source, now) when is_integer(at),
    do: max(now - max(at, source.marked_at || at), 0)

  defp age(_, _), do: :unread

  defp newest(:unread, b), do: b
  defp newest(a, :unread), do: a
  defp newest(a, b), do: min(a, b)

  # Newest first; a session with no time goes last, and the key breaks ties.
  defp sort(entries) when is_list(entries),
    do:
      Enum.sort_by(
        entries,
        &{if(is_integer(&1[:updated_at]), do: -&1.updated_at, else: :none), &1[:key]}
      )

  defp entry(:sessions, key, row) when is_map(row) do
    fields = Map.new(@fields, fn {k, ok?} -> {k, if(ok?.(Map.get(row, k)), do: row[k])} end)

    wrong =
      for {k, ok?} <- @fields, not is_nil(Map.get(row, k)), not ok?.(row[k]), do: {:wrong_type, k}

    alive = Map.get(row, :alive)
    own = Map.get(row, :problem)

    Map.merge(fields, %{
      key: key,
      alive: if(alive in @alive, do: alive, else: :unknown),
      extra: if(is_map(row[:extra]), do: Map.take(row.extra, @extra), else: %{}),
      problems: if(own, do: [own], else: []) ++ wrong
    })
  end

  defp entry(:sessions, key, _row) do
    fields = Map.new(@fields, fn {k, _} -> {k, nil} end)
    Map.merge(fields, %{key: key, alive: :unknown, extra: %{}, problems: [:not_a_map]})
  end

  defp entry(_kind, key, row), do: %{key: key, row: row}

  defp int(v) when is_integer(v), do: v
  defp int(_), do: nil
end
