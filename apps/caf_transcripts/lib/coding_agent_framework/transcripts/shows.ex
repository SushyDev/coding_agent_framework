defmodule CodingAgentFramework.Transcripts.Shows do
  @moduledoc """
  Gives a session's tool calls the app's `show.*` widgets (F-478; `docs/design.md`,
  "Widgets"). The app's rules are `{module, opts}` (`CodingAgentFramework.WidgetRules`), the
  module's `rules(pair, context, opts)` called for every call whose result a read holds:

  - `pair` is `%{tool, input, result, is_error, tool_use_id, at}`, `at` the result's time;
  - `context` is what the caller gives, `%{agent, session, project, cwd, rules_version}`;
  - the rules answer `{:ok, specs}`, each spec `%{kind: "show." <> _, data: map}`
    (`CodingAgentFramework.Widget.show/3` checks it), at most 8 of them, or `{:refused,
    reason}`.

  The call's `tool_call` entry gets `widgets`, the specs' widgets in order, `ref`
  `"<tool_use_id>:<n>"` (`n` from 0), and `widget_problems`, each problem by name: a spec's
  refusal as `{n, reason}`, `{:refused, reason}`, `{:too_many, count}`, `{:bad_answer,
  answer}`, `{:raised, message}`, `{:exit, reason}`, `:timeout`, or `:over_budget` for a call
  the read's budget had no time left for. An entry with neither has no key. Nothing is written
  anywhere: the transcript is Claude Code's file, and this is read time.

  Each call runs in a process of its own, unlinked, one after another in file order, killed at
  `bound` ms or when the read's `budget` runs out. An answer is kept in `memo` (an ETS table,
  or nil) by the call's id and the context's `rules_version`, so a read again, a page back or
  on, asks only for calls not yet answered; a rules edit with a new `rules_version` asks again.
  A `:timeout` or `:over_budget` is not kept. `memo` holds at most 2,000 answers: past that
  it is emptied, and the next reads ask again.

      iex> alias CodingAgentFramework.Transcripts.Shows
      iex> call = %{kind: "tool_call", id: "tu-1", name: "show_image", input: %{"path" => "a.png"},
      ...>   result: "ok", is_error: false, done: true, at: 5, ended_at: 7}
      iex> defmodule Doc.Shows do
      ...>   def rules(%{tool: "show_image", input: i}, _context, _opts),
      ...>     do: {:ok, [%{kind: "show.image", data: i}]}
      ...> end
      iex> rules = {Doc.Shows, []}
      iex> [shown] = Shows.shown([call], rules, %{}, %{bound: 500, budget: 1_000, memo: nil})
      iex> [w] = shown.widgets
      iex> {w.kind, w.ref, w.at, w.data}
      {"show.image", "tu-1:0", 7, %{"path" => "a.png"}}
  """

  alias CodingAgentFramework.Widget

  @max_specs 8
  @memo_max 2_000

  @doc """
  `entries` with each read call's widgets and problems, and every entry's `kept_input` (the
  input `Fold.opened/4` kept for this) taken out. `bounds` is `%{bound, budget, memo}`.
  """
  @spec shown([map], {module, term}, map, map) :: [map]
  def shown(entries, rules, context, bounds) do
    deadline = now() + bounds.budget

    {entries, _} =
      Enum.map_reduce(entries, MapSet.new(), fn e, done ->
        case e do
          %{kind: "tool_call", done: true, id: id, name: name} when is_binary(name) ->
            if MapSet.member?(done, id) do
              {Map.delete(e, :kept_input), done}
            else
              found = outcome(e, rules, context, bounds, deadline)
              {put(Map.delete(e, :kept_input), found), MapSet.put(done, id)}
            end

          e ->
            {Map.delete(e, :kept_input), done}
        end
      end)

    entries
  end

  defp put(e, {widgets, problems}) do
    e = if widgets == [], do: e, else: Map.put(e, :widgets, widgets)
    if problems == [], do: e, else: Map.put(e, :widget_problems, problems)
  end

  defp outcome(e, rules, context, bounds, deadline) do
    key = {e.id, context[:rules_version]}

    case lookup(bounds.memo, key) do
      {:ok, found} ->
        found

      :none ->
        left = deadline - now()

        if left <= 0 do
          {[], [:over_budget]}
        else
          found = e |> run(rules, context, min(bounds.bound, left)) |> widgets(e)
          if kept?(found), do: keep(bounds.memo, key, found)
          found
        end
    end
  end

  defp lookup(nil, _key), do: :none

  defp lookup(memo, key) do
    case :ets.lookup(memo, key) do
      [{_key, found}] -> {:ok, found}
      [] -> :none
    end
  rescue
    # The reader ended and its table with it: this read keeps no answer.
    ArgumentError -> :none
  end

  defp kept?({_widgets, problems}),
    do: not Enum.any?(problems, &(&1 in [:timeout, :over_budget]))

  defp keep(nil, _key, _found), do: :ok

  defp keep(memo, key, found) do
    if :ets.info(memo, :size) >= @memo_max, do: :ets.delete_all_objects(memo)
    :ets.insert(memo, {key, found})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp widgets({:answer, {:ok, specs}}, e) when is_list(specs) and length(specs) <= @max_specs do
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

  defp widgets({:answer, {:ok, specs}}, _e) when is_list(specs),
    do: {[], [{:too_many, length(specs)}]}

  defp widgets({:answer, {:refused, why}}, _e), do: {[], [{:refused, why}]}
  defp widgets({:answer, answer}, _e), do: {[], [{:bad_answer, answer}]}
  defp widgets({:problem, why}, _e), do: {[], [why]}

  # The rules' answer for one call as `{:answer, answer}`, or `{:problem, why}` when they gave
  # none within `bound`.
  defp run(e, rules, context, bound) do
    pair = %{
      tool: e.name,
      input: e[:kept_input] || e.input,
      result: e.result,
      is_error: e.is_error,
      tool_use_id: e.id,
      at: e[:ended_at]
    }

    caller = self()
    ref = make_ref()
    {pid, monitor} = spawn_monitor(fn -> send(caller, {ref, answer(rules, pair, context)}) end)

    receive do
      {^ref, answer} ->
        Process.demonitor(monitor, [:flush])
        answer

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:problem, {:exit, Exception.format_exit(reason)}}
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

  defp answer({module, opts}, pair, context) do
    {:answer, module.rules(pair, context, opts)}
  rescue
    error -> {:problem, {:raised, Exception.message(error)}}
  catch
    kind, reason -> {:problem, {:exit, Exception.format(kind, reason)}}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
