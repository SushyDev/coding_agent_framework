defmodule CodingAgentFramework.MoverBackgroundTest do
  @moduledoc "Which background commands hold a move, from its two reads (F-888). Pure."
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Mover.Background

  doctest Background

  defp group(pid, more \\ []) do
    base = %{pid: pid, command: "sh -c #{pid}", started_at: pid, above: [], waiter: false}
    Map.merge(base, Map.new(more))
  end

  defp row(task, pid, more \\ []) do
    base = %{task: task, pid: pid, owner: nil, command: "run #{task}", started_at: 1, unread: nil}
    base |> Map.merge(%{only_waits: false, looks_like: nil}) |> Map.merge(Map.new(more))
  end

  defp named(groups, rows, unread \\ "not_found", shell? \\ false) do
    for b <- Background.blockers(groups, rows, unread, shell?),
        do: {b["task"], b["pid"], b["no_pid"], b["unread"]}
  end

  test "a group with a row is named by it, and one with none by its own command line" do
    groups = {:ok, [group(9), group(12)]}
    assert named(groups, {:ok, [row("b1", 9)]}) == [{"b1", 9, nil, nil}, {nil, 12, nil, nil}]

    assert [_, %{"command" => "sh -c 12", "started_at" => 12} = bare] =
             Background.blockers(groups, {:ok, [row("b1", 9)]}, "", false)

    refute Map.has_key?(bare, "task")
  end

  test "the waiter, and what runs below a named command, are left out" do
    groups = {:ok, [group(9), group(11, above: [10, 9]), group(20, waiter: true)]}
    assert named(groups, {:ok, [row("b1", 9)]}) == [{"b1", 9, nil, nil}]

    # With no row for 9, no one knows that 11 is its runner's.
    assert named(groups, {:ok, []}) == [{nil, 9, nil, nil}, {nil, 11, nil, nil}]
  end

  test "a row whose process has no group below the session holds nothing" do
    assert named({:ok, []}, {:ok, [row("b1", 9)]}) == []
    assert named({:ok, [group(20, waiter: true)]}, {:ok, [row("b1", 9)]}, "", true) == []
  end

  test "a row with no known process is named while a group has no row, or none is found" do
    monitor = row("m1", nil, unread: "monitor")
    rows = {:ok, [row("b1", 9), monitor]}
    assert named({:ok, [group(9)]}, rows) == [{"b1", 9, nil, nil}]
    assert named({:ok, [group(9)]}, rows, "", true) == [{"b1", 9, nil, nil}]

    assert named({:ok, [group(9), group(12)]}, rows) ==
             [{"b1", 9, nil, nil}, {nil, 12, nil, nil}, {"m1", nil, "monitor", nil}]

    assert named({:ok, []}, {:ok, [monitor]}) == []
    assert named({:ok, []}, {:ok, [monitor]}, "", true) == [{"m1", nil, "monitor", nil}]
  end

  test "with the groups not read every row is named and says so" do
    rows = {:ok, [row("b1", 9), row("m1", nil, unread: "monitor")]}

    for groups <- [{:unknown, :no_proc}, nil] do
      assert named(groups, rows, "no_proc") ==
               [{"b1", 9, nil, "no_proc"}, {"m1", nil, "monitor", "no_proc"}]
    end
  end

  test "with the rows not read the groups alone are named" do
    for rows <- [nil, {:refused, :no_backgrounds}, {:unknown, {:timeout, 5_000}}] do
      assert named({:ok, [group(9), group(20, waiter: true)]}, rows) == [{nil, 9, nil, nil}]
      assert named({:unknown, :no_proc}, rows) == []
    end
  end
end
