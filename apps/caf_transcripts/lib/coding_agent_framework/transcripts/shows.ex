defmodule CodingAgentFramework.Transcripts.Shows do
  @moduledoc """
  Gives a session's tool calls the app's `show.*` widgets (F-478; `docs/design.md`,
  "Widgets"). The app's rules are `{module, opts}` (`CodingAgentFramework.WidgetRules`), the
  module's `rules(pair, context, opts)` called for every call whose result a read holds:

  - `pair` is `%{tool, input, result, is_error, tool_use_id, at}`, `at` the result's time;
  - `context` is what the caller gives, `%{agent, session, project, cwd, rules_version}`;
    with no `rules_version`, the module's `version(opts)` answers it, within the bound;
  - the rules answer `{:ok, specs}`, each spec `%{kind: "show." <> _, data: map}`
    (`CodingAgentFramework.Widget.show/3` checks it), at most 8 of them, or `{:refused,
    reason}`.

  The call's `tool_call` entry gets `widgets`, the specs' widgets in order, `ref`
  `"<tool_use_id>:<n>"` (`n` from 0), and `widget_problems`, each problem by name and small:

  - a spec's refusal as `{n, reason}` (`Widget.show/3`);
  - `{:refused, reason}`, `{:raised, message}` and `{:exit, reason}`, each `reason` or
    `message` a term of at most 256 bytes, else its inspected text cut to 256 bytes;
  - `{:bad_answer, :not_list}` for `{:ok, _}` without a proper list, `{:bad_answer, :not_ok}`
    for any other answer, and `{:too_many, count}` past 8 specs;
  - `:timeout`, `:over_budget` for a call the read's budget had no time left for, and
    `{:version, why}` when `version/1` gave no version (`why` as `:timeout` or a raise is);
  - `:input_gone` for a call whose tool_use line this reader no longer holds.

  An entry with neither has no key. Nothing is written anywhere: the transcript is Claude
  Code's file, and this is read time.

  A call's name and input come only from its tool_use line as a read of this reader read it,
  never from a cursor: a cursor is the agent's to send back, and may be forged. Each read
  keeps the inputs of the calls it reads in the reader's `inputs` table, by `{path, agent,
  tool_use_id}`, at most 2,000 of them and 16 MiB, an input past 64 KiB not at all, the
  oldest dropped first. A call whose result lands in a later read takes its name and input
  from there; when they are gone, the rules are not asked and the call gets `:input_gone`.

  Each call runs in a process of its own, one after another in file order, killed at `bound`
  ms or when the read's `budget` runs out. That process watches the caller: when the caller
  dies, the rules' work is killed with it. An answer is kept in the reader's `answers` table
  by `{tool_use_id, module, hash of opts, rules_version}`, so a read again, a page back or on,
  asks only for calls not yet answered, and a rules edit with a new version asks again. A
  `:timeout`, `:over_budget` or `{:version, _}` is not kept. The table holds at most 2,000
  answers: past that it is emptied, and the next reads ask again.

      iex> alias CodingAgentFramework.Transcripts.Shows
      iex> call = %{kind: "tool_call", id: "tu-1", name: "show_image", input: %{"path" => "a.png"},
      ...>   result: "ok", is_error: false, done: true, at: 5, ended_at: 7, agent: nil}
      iex> defmodule Doc.Shows do
      ...>   def rules(%{tool: "show_image", input: i}, _context, _opts),
      ...>     do: {:ok, [%{kind: "show.image", data: i}]}
      ...> end
      iex> rules = {Doc.Shows, []}
      iex> bounds = %{bound: 500, budget: 1_000, path: "s.jsonl", tables: nil}
      iex> [shown] = Shows.shown([call], rules, %{rules_version: 1}, bounds)
      iex> [w] = shown.widgets
      iex> {w.kind, w.ref, w.at, w.data}
      {"show.image", "tu-1:0", 7, %{"path" => "a.png"}}
  """

  alias CodingAgentFramework.Widget

  @max_specs 8
  @max_answers 2_000
  @max_inputs 2_000
  @max_input_bytes 16 * 1_048_576
  @max_input 65_536
  @max_reason 256

  @doc """
  New tables for one reader, owned by the calling process and ended with it: `answers` (a
  set), `inputs` (a set, with the counters `:seq`, `:count` and `:bytes`) and `order` (the
  inputs by when they were kept, oldest first). Public, since each `conversation/3` caller
  reads and writes them in its own process.
  """
  @spec tables() :: %{answers: :ets.tid(), inputs: :ets.tid(), order: :ets.tid()}
  def tables do
    inputs = :ets.new(__MODULE__.Inputs, [:set, :public, read_concurrency: true])
    true = :ets.insert(inputs, [{:seq, 0}, {:count, 0}, {:bytes, 0}])

    %{
      answers: :ets.new(__MODULE__.Answers, [:set, :public, read_concurrency: true]),
      inputs: inputs,
      order: :ets.new(__MODULE__.Order, [:ordered_set, :public])
    }
  end

  @doc """
  `entries` with each read call's widgets and problems. `bounds` is `%{bound, budget, path,
  tables}`, `path` the transcript's and `tables` from `tables/0`, or nil to keep nothing.
  """
  @spec shown([map], {module, term}, map, map) :: [map]
  def shown(entries, {module, opts} = rules, context, bounds) do
    deadline = now() + bounds.budget
    keep_inputs(entries, bounds)
    asked = Enum.any?(entries, &match?(%{kind: "tool_call", done: true}, &1))

    case asked and version(rules, context, bounds.bound, deadline) do
      false ->
        entries

      {:problem, why} ->
        each_call(entries, fn _e -> {[], [{:version, why}]} end)

      {:ok, version} ->
        context = Map.put(context, :rules_version, version)
        key = {module, :erlang.phash2(opts), version}
        each_call(entries, &outcome(&1, rules, context, key, bounds, deadline))
    end
  end

  # Each done call once, in file order: a read can give a call twice only by its id.
  defp each_call(entries, found) do
    {entries, _} =
      Enum.map_reduce(entries, MapSet.new(), fn
        %{kind: "tool_call", done: true, id: id} = e, done ->
          if MapSet.member?(done, id),
            do: {e, done},
            else: {put(e, found.(e)), MapSet.put(done, id)}

        e, done ->
          {e, done}
      end)

    entries
  end

  defp put(e, {widgets, problems}) do
    e = if widgets == [], do: e, else: Map.put(e, :widgets, widgets)
    if problems == [], do: e, else: Map.put(e, :widget_problems, problems)
  end

  defp version(_rules, %{rules_version: version}, _bound, _deadline), do: {:ok, version}

  defp version({module, opts}, _context, bound, deadline) do
    left = deadline - now()

    if left <= 0 do
      {:problem, :over_budget}
    else
      case run(fn -> module.version(opts) end, min(bound, left)) do
        {:answer, version} -> {:ok, version}
        {:problem, why} -> {:problem, why}
      end
    end
  end

  defp outcome(e, rules, context, key, bounds, deadline) do
    case called(e, bounds) do
      :gone ->
        {[], [:input_gone]}

      {:ok, name, input} ->
        key = Tuple.insert_at(key, 0, e.id)

        case lookup(bounds.tables, :answers, key) do
          {:ok, found} ->
            found

          :none ->
            left = deadline - now()

            if left <= 0 do
              {[], [:over_budget]}
            else
              pair = %{
                tool: name,
                input: input,
                result: e.result,
                is_error: e.is_error,
                tool_use_id: e.id,
                at: e[:ended_at]
              }

              found = rules |> ask(pair, context, min(bounds.bound, left)) |> widgets(e)
              if kept?(found), do: keep_answer(bounds.tables, key, found)
              found
            end
        end
    end
  end

  # The call's name and input from its tool_use line: this read's, else one an earlier read
  # of this reader kept. A call that came from a cursor's open calls has a nil input.
  defp called(%{input: input, name: name}, _bounds) when input != nil, do: {:ok, name, input}

  defp called(e, bounds) do
    case lookup(bounds.tables, :inputs, {bounds.path, e[:agent], e.id}) do
      {:ok, {name, input}} -> {:ok, name, input}
      :none -> :gone
    end
  end

  defp lookup(nil, _table, _key), do: :none

  defp lookup(tables, table, key) do
    case :ets.lookup(Map.fetch!(tables, table), key) do
      [{_key, found}] -> {:ok, found}
      [{_key, _seq, found}] -> {:ok, found}
      [] -> :none
    end
  rescue
    # The reader ended and its tables with it: this read keeps nothing.
    ArgumentError -> :none
  end

  defp kept?({_widgets, problems}),
    do: not Enum.any?(problems, &(&1 in [:timeout, :over_budget]))

  defp keep_answer(nil, _key, _found), do: :ok

  defp keep_answer(%{answers: answers}, key, found) do
    if :ets.info(answers, :size) >= @max_answers, do: :ets.delete_all_objects(answers)
    :ets.insert(answers, {key, found})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # Every call this read has the tool_use line of, kept for a later read that holds only its
  # result. The first read of a line keeps it; the line is the transcript's, so a later read
  # of it gives the same.
  defp keep_inputs(_entries, %{tables: nil}), do: :ok

  defp keep_inputs(entries, %{tables: tables, path: path}) do
    for %{kind: "tool_call", id: id, name: name, input: input} = e <- entries, input != nil do
      bytes = :erlang.external_size(input)
      if bytes <= @max_input, do: keep_input(tables, {path, e[:agent], id}, {name, input}, bytes)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp keep_input(%{inputs: inputs, order: order}, key, called, bytes) do
    seq = :ets.update_counter(inputs, :seq, 1)

    if :ets.insert_new(inputs, {key, seq, called}) do
      true = :ets.insert(order, {seq, key, bytes})
      count = :ets.update_counter(inputs, :count, 1)
      total = :ets.update_counter(inputs, :bytes, bytes)
      evict(inputs, order, count, total)
    end
  end

  # The oldest first, until both bounds hold. `take` is atomic, so two callers evicting at once
  # never drop one input twice.
  defp evict(_inputs, _order, count, total)
       when count <= @max_inputs and total <= @max_input_bytes,
       do: :ok

  defp evict(inputs, order, _count, _total) do
    with oldest when oldest != :"$end_of_table" <- :ets.first(order),
         [{_seq, key, bytes}] <- :ets.take(order, oldest) do
      :ets.delete(inputs, key)
      count = :ets.update_counter(inputs, :count, -1)
      total = :ets.update_counter(inputs, :bytes, -bytes)
      evict(inputs, order, count, total)
    else
      :"$end_of_table" -> :ok
      # Another caller took it: read the counters again.
      [] -> evict(inputs, order, counter(inputs, :count), counter(inputs, :bytes))
    end
  end

  defp counter(inputs, name), do: :ets.lookup_element(inputs, name, 2)

  defp widgets({:answer, {:ok, specs}}, e) do
    case proper_length(specs, 0) do
      :improper -> {[], [{:bad_answer, :not_list}]}
      count when count > @max_specs -> {[], [{:too_many, count}]}
      _count -> made(specs, e)
    end
  end

  defp widgets({:answer, {:refused, why}}, _e), do: {[], [{:refused, small(why)}]}
  defp widgets({:answer, _answer}, _e), do: {[], [{:bad_answer, :not_ok}]}
  defp widgets({:problem, why}, _e), do: {[], [why]}

  defp made(specs, e) do
    {made, problems} =
      specs
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {spec, n}, {made, problems} ->
        case Widget.show(spec, "#{e.id}:#{n}", e[:ended_at]) do
          {:ok, widget} -> {[widget | made], problems}
          {:refused, why} -> {made, [{n, why} | problems]}
        end
      end)

    {Enum.reverse(made), Enum.reverse(problems)}
  end

  # `length/1` raises on an improper list; the rules' answer is the app's, so it is counted here.
  defp proper_length([], count), do: count
  defp proper_length([_ | rest], count), do: proper_length(rest, count + 1)
  defp proper_length(_other, _count), do: :improper

  defp ask({module, opts}, pair, context, bound),
    do: run(fn -> module.rules(pair, context, opts) end, bound)

  # `work`'s answer as `{:answer, answer}`, or `{:problem, why}` when it gave none within
  # `bound`. The work runs in a worker linked to a child that watches the caller: killing the
  # child at the bound kills the worker by the link, and a caller that dies takes both with it.
  defp run(work, bound) do
    caller = self()
    ref = make_ref()
    {pid, monitor} = spawn_monitor(fn -> watch(caller, ref, work) end)

    receive do
      {^ref, answer} ->
        Process.demonitor(monitor, [:flush])
        answer

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:problem, {:exit, small(Exception.format_exit(reason))}}
    after
      bound ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])

        # The answer may have come between the bound and the kill.
        receive do
          {^ref, _late} -> :ok
        after
          0 -> :ok
        end

        {:problem, :timeout}
    end
  end

  defp watch(caller, ref, work) do
    watching = Process.monitor(caller)
    child = self()
    worker = spawn_link(fn -> send(child, {ref, attempt(work)}) end)

    receive do
      {^ref, answer} -> send(caller, {ref, answer})
      {:DOWN, ^watching, :process, ^caller, _reason} -> Process.exit(worker, :kill)
    end
  end

  defp attempt(work) do
    {:answer, work.()}
  rescue
    error -> {:problem, {:raised, small(Exception.message(error))}}
  catch
    kind, reason -> {:problem, {:exit, small(Exception.format(kind, reason))}}
  end

  # A problem is the reader's to keep and send: an app's term stays when it is small, else it
  # becomes its inspected text, cut to 256 bytes.
  defp small(term) when is_binary(term), do: cut(term)

  defp small(term) do
    if :erlang.external_size(term) <= @max_reason,
      do: term,
      else: cut(inspect(term, limit: 20, printable_limit: @max_reason))
  end

  defp cut(text) when byte_size(text) <= @max_reason, do: text
  defp cut(text), do: Widget.cut(text, @max_reason)

  defp now, do: System.monotonic_time(:millisecond)
end
