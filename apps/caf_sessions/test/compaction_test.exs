defmodule CodingAgentFramework.Sessions.CompactionTest do
  @moduledoc """
  The row's `compacting` field (F-884, `Compaction.tla`'s Apply, Up and Shown), as a pure module.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Sessions.Compaction

  doctest Compaction

  @row %{status: "running", role: "parent", started_at: 7, compacting: nil}
  @idle {:ok, %{state: :idle, box: :empty}}

  defp spinner(elapsed), do: {:ok, %{state: :running, compacting: %{elapsed_s: elapsed}}}
  defp row(field), do: %{@row | compacting: JSON.encode!(field)}

  test "the spinner starts one at its clock, and later looks write nothing" do
    {:write, field} = Compaction.seen(nil, spinner(3), 7, 10_000)
    assert %{state: :running, since: 7_000, why: nil, trigger: nil} = Compaction.of(row(field))

    # The clock's whole seconds and a slow look move the reckoned start; the field keeps its own.
    assert Compaction.seen(field, spinner(8), 7, 15_900) == :same
    assert Compaction.seen(field, spinner(nil), 7, 15_900) == :same

    # A spinner with no clock drawn yet starts at the look.
    assert {:write, %{"since" => 10_000}} = Compaction.seen(nil, spinner(nil), 7, 10_000)
  end

  test "a compaction whose start no look read is another one, with its own time" do
    {:write, field} = Compaction.seen(nil, spinner(3), 7, 10_000)
    assert {:write, %{"since" => 58_000}} = Compaction.seen(field, spinner(2), 7, 60_000)
  end

  test "any other screen ends it, and starts none" do
    {:write, field} = Compaction.seen(nil, spinner(0), 7, 10_000)

    for screen <- [@idle, {:ok, %{state: :running}}, {:ok, %{state: :exited}}] do
      assert Compaction.seen(field, screen, 7, 15_000) == {:write, nil}
      assert Compaction.seen(nil, screen, 7, 15_000) == :same
    end
  end

  # Compaction.tla's KeepAtFailed, and the answers its "failed" stands for.
  test "a failed look or a retry line makes a running one unknown, and never ends one" do
    {:write, field} = Compaction.seen(nil, spinner(0), 7, 10_000)

    for {answer, why} <- [
          {{:refused, :no_pane}, "unread"},
          {{:unknown, {:unrecognized, "2.1.354"}}, "unread"},
          {{:unknown, {:timeout, 5_000}}, "unread"},
          {{:ok, %{state: :running, retrying: true}}, "retrying"}
        ] do
      assert Compaction.seen(nil, answer, 7, 15_000) == :same
      {:write, unknown} = Compaction.seen(field, answer, 7, 15_000)
      assert %{state: :unknown, since: 10_000, why: ^why} = Compaction.of(row(unknown))

      # It stays what it is until a look can place the screen, and keeps its start.
      assert Compaction.seen(unknown, answer, 7, 20_000) == :same
      assert Compaction.seen(unknown, spinner(14), 7, 25_000) == {:write, field}
      assert Compaction.seen(unknown, @idle, 7, 25_000) == {:write, nil}
    end
  end

  # Compaction.tla's KeepAtBoot.
  test "a restart makes a running one unknown, and leaves any other" do
    {:write, field} = Compaction.seen(nil, spinner(0), 7, 10_000)
    unknown = Compaction.after_restart(field)
    assert %{state: :unknown, since: 10_000, why: "restart"} = Compaction.of(row(unknown))
    assert Compaction.after_restart(unknown) == nil
    assert Compaction.after_restart(nil) == nil
  end

  # Compaction.tla's KeepAtStart and KeepAtGone.
  test "a field of another start, or of a row that does not run, is none" do
    {:write, field} = Compaction.seen(nil, spinner(0), 7, 10_000)
    assert Compaction.of(%{row(field) | started_at: 8}) == nil
    assert Compaction.field(%{row(field) | started_at: 8}) == nil

    for status <- ["starting", "stopping", "stopped", "ended", "unknown", "refused"],
        do: assert(Compaction.of(%{row(field) | status: status}) == nil, status)

    assert Compaction.of(nil) == nil
  end

  test "a headless row's is its stream's, as the fold's map or the column's text" do
    row = %{@row | role: "delegate"}
    shown = %{state: :unknown, since: 5, trigger: nil, why: "unread"}
    kept = %{state: :unknown, since: 5, why: "unread"}

    assert Compaction.of(row, %{compacting: kept}) == shown
    assert Compaction.of(row, %{compacting: JSON.encode!(kept)}) == shown
    for none <- [nil, %{}, %{compacting: nil}], do: assert(Compaction.of(row, none) == nil)
    assert Compaction.of(%{row | status: "ended"}, %{compacting: kept}) == nil
  end
end
