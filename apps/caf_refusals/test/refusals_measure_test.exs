defmodule CodingAgentFramework.RefusalsMeasureTest do
  # What a cue for a session with 2,000 written refusals costs (F-826). Before: every refusal of
  # the fold is inserted again with `ON CONFLICT DO NOTHING`, in one transaction that holds the
  # write lock throughout. After: one plain read of which are written, and no transaction. Each
  # input is about 2.8 KB, so the 2,000 bind about 5.7 MB, the size the running app's longest
  # write bound.
  # Not a gate: `mix test --only measure test/refusals_measure_test.exs`.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.TestHost
  alias CodingAgentFramework.Refusals.Table

  @moduletag :measure
  @moduletag timeout: 600_000

  test "a cue for 2,000 written refusals, before and after" do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "refusals.db"))
    rows = for n <- 1..2_000, do: row(n)
    ids = Enum.map(rows, & &1.refusal_id)

    {ms, added} = timed(fn -> Table.add(db, "h", rows, now()) end)
    IO.puts("the first write of 2,000: #{ms} ms, #{length(added)} added")

    for round <- 1..3 do
      {before, []} = timed(fn -> Table.add(db, "h", rows, now()) end)
      {after_ms, written} = timed(fn -> Table.written(db, "h", ids) end)
      2_000 = MapSet.size(written)

      IO.puts(
        "round #{round}: before, the transaction held the lock #{before} ms; " <>
          "after, the read took #{after_ms} ms, with no lock"
      )
    end

    {ms, new} =
      timed(fn ->
        [_ | _] = rows = [row(2_001) | rows]
        written = Table.written(db, "h", Enum.map(rows, & &1.refusal_id))
        Table.add(db, "h", Enum.reject(rows, &(&1.refusal_id in written)), now())
      end)

    IO.puts("after, one new among 2,000: #{ms} ms in all, #{inspect(new)}")
  end

  defp row(n) do
    %{
      refusal_id: "refusal:work:s1:tu-#{n}",
      account: "work",
      session_id: "s1",
      tool_use_id: "tu-#{n}",
      agent: "app-unit",
      subagent: nil,
      tool_name: "Bash",
      tool_input: JSON.encode!(%{command: String.duplicate("x", 2_800)}),
      tool_input_cut: false,
      reason: "Permission to use Bash has been denied.",
      kind: "permission-rule",
      at: now(),
      own: false
    }
  end

  defp now, do: System.os_time(:millisecond)

  defp timed(fun) do
    {us, value} = :timer.tc(fun)
    {Float.round(us / 1000, 1), value}
  end
end
