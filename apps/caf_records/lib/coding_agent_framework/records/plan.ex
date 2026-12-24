defmodule CodingAgentFramework.Records.Plan do
  @moduledoc """
  One plan of several steps, written all or none (F-883; `RecordPlans.tla`'s Take).
  `CodingAgentFramework.Records.plan/3` is its one caller.

  `new/1` checks the plan's own shape and limits, with nothing read and no lock taken. `run/2`
  is one transaction, in this order:

    1. **The key.** A plan applied before under the same key answers what it answered then, and
       writes nothing (`PlanOnce`). It comes before `seen`: read after it, an applied plan sent
       again would be refused by its own facts (`Break_RecordPlans_KeyAfterSeen`).
    2. **The project.** Each step is on a record of the project the caller read.
    3. **`seen`.** Each part a step changes has no fact newer than `seen` (`NoLostUpdate`).
    4. **The steps**, each as its single act and on what the steps before it wrote. The first one
       refused rolls the transaction back (`AllOrNone`).

      iex> alias CodingAgentFramework.Records.Plan
      iex> step = %{act: "edit", key: "FEAT-1", title: "Dark theme", reason: "its name"}
      iex> {:ok, %{steps: [%{act: "edit"}]}} = Plan.new(%{key: "k", project: "app", seen: 0, steps: [step]})
      iex> Plan.new(%{key: "k", project: "app", seen: 0, steps: List.duplicate(step, 51)})
      {:refused, {:too_many, %{steps: 51, max: 50}}}
      iex> Plan.new(%{key: "k", project: "app", seen: 0, steps: [%{step | act: "delete"}]})
      {:refused, {:step, 0, {:bad, :act}}}
  """

  alias CodingAgentFramework.Records.Table

  # Both bound how long one plan holds the shared file's write lock (F-883, "Unit 5").
  @max_steps 50
  @max_bodies 1_048_576

  # Each act's fields: those that name a record, those it must have besides, and the others.
  @acts %{
    "create" => {[], [:kind, :title], [:body, :project, :priority, :meta, :type, :ref]},
    "edit" => {[:key], [], [:title, :body]},
    "move" => {[:key], [], [:to, :priority, :type]},
    "link" => {[:from, :to], [:type], [:before, :last]},
    "unlink" => {[:from, :to], [:type], []},
    "place" => {[:container, :member], [], [:before, :last, :release]}
  }

  @typedoc "A plan `new/1` has checked."
  @type t :: %{
          key: String.t(),
          project: String.t() | nil | :all,
          seen: non_neg_integer,
          steps: [map, ...],
          digest: binary
        }

  @typedoc """
  What `run/2` works with: the open file, the caller, the time, `find` (a record by its key) and
  `write` (one act's request and its reason, written in the open transaction: its answer and the
  ids it changed).
  """
  @type context :: %{
          db: Table.db(),
          by: String.t(),
          at: integer,
          find: (String.t() -> {:ok, map, atom} | {:refused, term}),
          write: (tuple, String.t() -> {{:ok, term} | {:refused, term}, [integer]})
        }

  @doc "The most steps a plan has, and the most bytes its bodies have together."
  @spec limits() :: %{steps: pos_integer, bodies: pos_integer}
  def limits, do: %{steps: @max_steps, bodies: @max_bodies}

  @doc """
  The plan, checked as far as it can be without a read: its fields, its limits, and of each step
  its act, its reason, its fields and the names it uses.
  """
  @spec new(term) :: {:ok, t} | {:refused, term}
  def new(%{key: key, seen: seen, steps: steps} = plan) do
    project = Map.get(plan, :project, :none)

    with :ok <- check(is_binary(key) and String.trim(key) != "", {:bad, :key}),
         :ok <-
           check(
             project in [nil, :all] or (is_binary(project) and project != ""),
             {:bad, :project}
           ),
         :ok <- check(is_integer(seen) and seen >= 0, {:bad, :seen}),
         :ok <-
           check(is_list(steps) and steps != [] and Enum.all?(steps, &is_map/1), {:bad, :steps}),
         n = length(steps),
         :ok <- check(n <= @max_steps, {:too_many, %{steps: n, max: @max_steps}}),
         bytes = bodies(steps),
         :ok <- check(bytes <= @max_bodies, {:too_large, %{bodies: bytes, max: @max_bodies}}),
         :ok <- steps(steps, project) do
      digest = :crypto.hash(:sha256, :erlang.term_to_binary(steps, [:deterministic]))
      {:ok, %{key: key, project: project, seen: seen, steps: steps, digest: digest}}
    end
  end

  def new(plan) when is_map(plan) do
    missing = Enum.find([:key, :seen, :steps], &(not is_map_key(plan, &1)))
    {:refused, {:bad, missing}}
  end

  def new(_plan), do: {:refused, {:bad, :plan}}

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:refused, reason}

  defp bodies(steps), do: Enum.sum(for %{body: b} when is_binary(b) <- steps, do: byte_size(b))

  # The names each step may use are those of the creates before it.
  defp steps(steps, project) do
    steps
    |> Enum.with_index()
    |> Enum.reduce_while([], fn {step, i}, refs ->
      case step(step, project, refs) do
        {:refused, reason} -> {:halt, {:refused, {:step, i, reason}}}
        :ok -> {:cont, if(step[:ref], do: [step.ref | refs], else: refs)}
      end
    end)
    |> then(&if is_list(&1), do: :ok, else: &1)
  end

  defp step(%{act: act} = step, project, refs) when is_map_key(@acts, act) do
    {keys, must, may} = @acts[act]
    named = keys ++ if(is_map_key(step, :before), do: [:before], else: [])
    reason = step[:reason]

    # A field no act has is refused and not passed over: a `before` misspelled would else put a
    # member at the end.
    with :ok <- check(is_binary(reason) and String.trim(reason) != "", {:no_reason, act}),
         [] <- Map.keys(step) -- ([:act, :reason] ++ keys ++ must ++ may),
         [] <- Enum.reject(keys ++ must, &is_map_key(step, &1)),
         [] <- Enum.reject(named, &key?(step[&1])),
         :ok <- used(for(f <- named, %{ref: ref} <- [step[f]], do: ref), refs) do
      if act == "create", do: created(step, project, refs), else: :ok
    else
      [field | _] -> {:refused, {:bad, field}}
      refused -> refused
    end
  end

  defp step(_step, _project, _refs), do: {:refused, {:bad, :act}}

  defp key?(%{ref: ref} = key), do: is_binary(ref) and map_size(key) == 1
  defp key?(key), do: is_binary(key)

  defp used(names, refs) do
    case Enum.reject(names, &(&1 in refs)) do
      [] -> :ok
      [name | _] -> {:refused, {:no_ref, name}}
    end
  end

  # A record a plan makes is of the plan's project, as every other one it changes.
  defp created(step, project, refs) do
    ref = step[:ref]

    cond do
      ref != nil and not (is_binary(ref) and ref != "") -> {:refused, {:bad, :ref}}
      ref in refs -> {:refused, {:ref_taken, ref}}
      project != :all and step[:project] != project -> {:refused, {:bad, :project}}
      true -> :ok
    end
  end

  @doc """
  Writes the plan in one transaction. The answer is `Records.plan/3`'s; with it, the ids of the
  records it changed.
  """
  @spec run(t, context) :: {{:ok, map} | {:refused, term}, [integer]}
  def run(plan, c) do
    Table.transaction(c.db, fn ->
      with :new <- kept(plan, c),
           :ok <- own(plan, c),
           :ok <- unchanged(plan, c) do
        write(plan, c)
      else
        answer -> {answer, []}
      end
    end)
  catch
    # Thrown out of the transaction, which rolls back every step before the refused one.
    {:plan_refused, reason} -> {{:refused, reason}, []}
  end

  defp kept(plan, c) do
    case Table.plan(c.db, plan.key) do
      nil ->
        :new

      %{by: by, digest: digest} = row when by == c.by and digest == plan.digest ->
        facts = if row.first, do: {row.first, row.last}
        {:ok, %{refs: JSON.decode!(row.refs), facts: facts, seen: row.seen, again: true}}

      _other ->
        {:refused, {:key_taken, plan.key}}
    end
  end

  # A step on a record of another project is refused: its caller read no fact of that one, and
  # `changes/3` of its own would never show it one (`Break_RecordPlans_AnyProject`).
  defp own(%{project: :all}, _c), do: :ok

  defp own(plan, c) do
    each(plan, fn step, i ->
      found = for key <- owners(step), is_binary(key), {:ok, r, _} <- [c.find.(key)], do: r
      made = Enum.any?(owners(step), &is_map/1)

      # A key that names nothing is refused by the step itself.
      if made or found == [] or Enum.any?(found, &(&1.project == plan.project)),
        do: [],
        else: [{:refused, {:step, i, {:other_project, hd(found).key}}}]
    end)
    |> case do
      [] -> :ok
      [refused | _] -> refused
    end
  end

  # The records one of which has to be the project's: a link may lead out of it or into it.
  defp owners(%{act: "create"}), do: []
  defp owners(%{act: "place", container: k}), do: [k]
  defp owners(%{act: act, type: "contains", from: k}) when act in ["link", "unlink"], do: [k]
  defp owners(%{act: act, from: a, to: b}) when act in ["link", "unlink"], do: [a, b]
  defp owners(%{key: k}), do: [k]

  # Compared once, before the first step, so the plan's own facts never count.
  defp unchanged(plan, c) do
    parts =
      each(plan, fn step, i ->
        for {part, keys} <- parts(step), {:ok, [r | _] = records} <- [records(c, keys)] do
          {%{step: i, key: r.key, part: part}, {part, Enum.map(records, & &1.id)}}
        end
      end)

    # Fifty places in one list are one part, read once.
    newest =
      for {_, touched} <- Enum.uniq_by(parts, &elem(&1, 1)),
          into: %{},
          do: {touched, Table.newest_of(c.db, touched, plan.seen)}

    case for {part, touched} <- parts, id = newest[touched], do: Map.put(part, :fact, id) do
      [] ->
        :ok

      changed ->
        newest = changed |> Enum.map(& &1.fact) |> Enum.max()
        {:refused, {:changed, %{newest: newest, parts: changed}}}
    end
  end

  # What a step changes, each with the keys of the records it is of (`RecordPlans.tla`'s Touch).
  defp parts(%{act: "create"}), do: []
  defp parts(%{act: "edit", key: k}), do: [{:text, [k]}]
  defp parts(%{act: "place", container: k}), do: [{:members, [k]}]

  defp parts(%{act: "move", key: k} = step),
    do: for({f, part} <- moved(), step[f] != nil, do: {part, [k]})

  defp parts(%{type: "contains", from: k}), do: [{:members, [k]}]
  defp parts(%{type: type, from: a, to: b}), do: [{{:link, type}, [a, b]}]

  defp moved, do: [to: :status, priority: :priority, type: :type]

  # None for a record this plan creates, or one that is not there: neither has a newer fact.
  defp records(c, keys) do
    found = for key <- keys, is_binary(key), {:ok, r, _} <- [c.find.(key)], do: r
    if length(found) == length(keys), do: {:ok, found}, else: :none
  end

  defp each(plan, fun),
    do: plan.steps |> Enum.with_index() |> Enum.flat_map(fn {step, i} -> fun.(step, i) end)

  defp write(plan, c) do
    # Nothing of its project came between `seen` and this plan: then its own last fact is read
    # too. Else `seen` stays, so what its caller has not read stays unread.
    read_all = Table.changes(c.db, plan.project, plan.seen, 1) == []
    before = Table.newest_fact(c.db)

    {refs, ids} =
      plan.steps
      |> Enum.with_index()
      |> Enum.reduce({%{}, []}, fn {step, i}, {refs, ids} ->
        case c.write.(request(step, c.by, refs), step.reason) do
          {{:ok, answer}, changed} ->
            {if(step[:ref], do: Map.put(refs, step.ref, answer.key), else: refs), changed ++ ids}

          {{:refused, reason}, _} ->
            throw({:plan_refused, {:step, i, reason}})
        end
      end)

    newest = Table.newest_fact(c.db)
    {first, last} = if newest > before, do: {before + 1, newest}, else: {nil, nil}
    seen = if read_all, do: newest, else: plan.seen
    row = [key: plan.key, by: c.by, digest: plan.digest, refs: JSON.encode!(refs)]
    Table.put_plan(c.db, row ++ [first: first, last: last, seen: seen, at: c.at])

    answer = %{refs: refs, facts: first && {first, last}, seen: seen, again: false}
    {{:ok, answer}, Enum.uniq(ids)}
  end

  # The single act's request, its names now keys.
  defp request(step, by, refs) do
    {keys, _, _} = @acts[step.act]

    # Only where a step names a record: a map in another field is the act's to refuse.
    step =
      Map.new(step, fn {field, value} ->
        if is_map(value) and field in [:before | keys],
          do: {field, Map.fetch!(refs, value.ref)},
          else: {field, value}
      end)

    case step do
      %{act: "create"} ->
        {:create, by, Map.drop(step, [:act, :ref, :reason])}

      %{act: "edit", key: key} ->
        {:edit, by, key, Map.take(step, [:title, :body, :reason])}

      %{act: "move", key: key} ->
        {:move, by, key, Map.take(step, [:to, :priority, :type, :reason])}

      %{act: "link", from: from, type: type, to: to} ->
        {:link, by, from, type, to, step |> Map.take([:before, :last]) |> Map.to_list()}

      %{act: "unlink", from: from, type: type, to: to} ->
        {:unlink, by, from, type, to}

      %{act: "place", container: container, member: member} ->
        {:place, by, container, member, Map.take(step, [:before, :last, :release, :reason])}
    end
  end
end
