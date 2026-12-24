defmodule CodingAgentFramework.Tracker.Fold do
  @moduledoc """
  The state views read, as a pure and total fold of every source's rows.

  A fold holds, per source topic, its scope (`{host, account}`), its kind, whether it is
  `:unread` or read and when, and its rows by id. `read/4` takes what a source answered for a
  cue; `view/2` builds what views show. Nothing here raises on a row's shape: a row that is not
  a map, a nil timestamp, a column of the wrong type or a missing one all fold, and the problem
  is named on that row's entry alone.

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

  defstruct sources: %{}, rows: %{}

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

  @doc "An empty fold."
  @spec new() :: t
  def new, do: %__MODULE__{}

  @doc "Adds a source, `:unread` until it answers a read."
  @spec source(t, topic, scope, atom) :: t
  def source(fold, topic, scope, kind) do
    entry = %{
      scope: scope,
      kind: kind,
      status: :unread,
      read_at: nil,
      marked_at: nil,
      problem: nil,
      owed: []
    }

    %{
      fold
      | sources: Map.put_new(fold.sources, topic, entry),
        rows: Map.put_new(fold.rows, topic, %{})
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
  problem changed. A topic the fold does not know changes nothing.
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

    old = fold.rows[topic]
    new = if rows, do: merge(old, ids, rows), else: old

    changed =
      for id <- touched(old, new, ids, rows), old[id] != new[id], do: {topic, id}

    changed =
      if seen(source) == seen(new_source),
        do: changed,
        else: [{topic, :source} | changed]

    {%{
       fold
       | sources: Map.put(fold.sources, topic, new_source),
         rows: Map.put(fold.rows, topic, new)
     }, changed}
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
  def view(fold, now, kinds \\ :all) do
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
          do: [{source.kind, entries(fold, topic, source.kind)}],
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

  defp entries(fold, topic, kind),
    do: Enum.map(fold.rows[topic], fn {id, row} -> entry(kind, {topic, id}, row) end)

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
      problems: if(own, do: [own], else: []) ++ wrong
    })
  end

  defp entry(:sessions, key, _row) do
    fields = Map.new(@fields, fn {k, _} -> {k, nil} end)
    Map.merge(fields, %{key: key, alive: :unknown, problems: [:not_a_map]})
  end

  defp entry(_kind, key, row), do: %{key: key, row: row}

  defp int(v) when is_integer(v), do: v
  defp int(_), do: nil
end
