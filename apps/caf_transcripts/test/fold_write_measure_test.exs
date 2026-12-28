defmodule CodingAgentFramework.FoldWriteMeasureTest do
  # How long a save of large folds holds the store's write lock (F-812). It times
  # `Store.transaction/2` itself, from its call (`BEGIN IMMEDIATE` is its first step) to its
  # return (after `COMMIT`), in the writing process, so it reads the same on a build that
  # encodes the folds inside the transaction and on one that encodes them before. Two loads: 5
  # folds at every cap `Transcripts.Fold` keeps, and 50 folds of a busy pass.
  # Not a gate: `mix test --only measure test/fold_write_measure_test.exs`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Transcripts.{Fold, Table}

  @moduletag :measure
  @moduletag timeout: 3_600_000

  @runs 5

  test "the write lock a save of large folds holds" do
    {:ok, db} = Table.open(Path.join(test_dir(), "t.db"))
    %{load: load} = read_load!()

    for {name, puts} <- [
          {"5 folds at their caps", for(n <- 1..5, do: {"s#{n}", row(capped(n))})},
          {"50 folds of a busy pass", for(n <- 1..50, do: {"b#{n}", row(busy(n))})}
        ] do
      bytes = Enum.sum(for {_, row} <- puts, do: byte_size(:erlang.term_to_binary(row.fold)))
      runs = for _ <- 1..@runs, do: timed(fn -> Table.write(db, "h", [{"work", puts}], now()) end)
      {lock, whole} = {median(Enum.map(runs, &elem(&1, 0))), median(Enum.map(runs, &elem(&1, 1)))}

      IO.puts(
        "F-812 measure at load #{load}: #{name}, #{div(bytes, 1024)} KiB encoded: " <>
          "lock held #{lock} ms, whole write #{whole} ms (median of #{@runs})"
      )
    end
  end

  # The lock's time and the whole write's, in microseconds, from a trace of the writer alone.
  defp timed(write) do
    me = self()
    task = Task.async(fn -> receive(do: (:go -> :timer.tc(write))) end)
    trace = :trace.session_create(:f812, me, [])

    try do
      :trace.function(trace, {Store, :transaction, 2}, [{:_, [], [{:return_trace}]}], [])
      :trace.process(trace, task.pid, true, [:call, :monotonic_timestamp])
      send(task.pid, :go)
      {whole, _results} = Task.await(task, scaled(600_000))
      assert_receive {:trace_ts, _, :call, {Store, :transaction, _}, began}, scaled(10_000)

      assert_receive {:trace_ts, _, :return_from, {Store, :transaction, 2}, _, ended},
                     scaled(10_000)

      {System.convert_time_unit(ended - began, :native, :microsecond), whole}
    after
      :trace.session_destroy(trace)
    end
  end

  defp median(us), do: Float.round(Enum.at(Enum.sort(us), div(length(us), 2)) / 1000, 1)

  defp row(fold), do: %{path: "/s.jsonl", fold: fold, rewrites: 0, problem: nil}

  # Every kept list at its cap, each text at its bound (`Transcripts.Fold`'s module doc).
  defp capped(n) do
    Map.merge(Fold.new(), %{
      inputs: Map.new(1..50, &{"tu-#{&1}", text(n, &1, 65_536)}),
      refusals: Enum.map(1..50, &refusal(n, &1)),
      tools: Enum.map(1..200, &tool/1),
      agent_tools: Map.new(1..50, &{"a#{&1}", Enum.map(1..200, fn k -> tool(k) end)}),
      shells: Map.new(1..50, &{"sh#{&1}", shell(n, &1)})
    })
  end

  # A session at work: a full list of calls, a few open inputs, three subagents.
  defp busy(n) do
    Map.merge(Fold.new(), %{
      inputs: Map.new(1..10, &{"tu-#{&1}", text(n, &1, 8_192)}),
      tools: Enum.map(1..200, &tool/1),
      agent_tools: Map.new(1..3, &{"a#{&1}", Enum.map(1..100, fn k -> tool(k) end)})
    })
  end

  defp tool(k), do: %{id: "tu-#{k}", name: "Bash", started_at: k, ended_at: k + 1, ms: 1}

  defp refusal(n, k) do
    %{
      id: "r#{k}",
      agent: nil,
      tool_name: "Bash",
      tool_input: text(n, k + 50, 65_536),
      tool_input_cut: false,
      reason: text(n, k, 4_000),
      kind: "permission-rule",
      at: k,
      uuid: "u#{k}"
    }
  end

  defp shell(n, k),
    do: %{id: nil, summary: "s", command: text(n, k, 4_096), started_at: k, until: nil}

  # A text of `bytes` bytes of its own, so no two share a binary.
  defp text(n, k, bytes),
    do: binary_part(String.duplicate("#{n}-#{k} ", div(bytes, 4) + 1), 0, bytes)

  defp now, do: System.os_time(:millisecond)
end
