defmodule CodingAgentFramework.MoverLateTurnTest do
  @moduledoc "The bound of a turn that holds an escalated move past its deadline (F-926). Pure."
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Mover.LateTurn

  doctest LateTurn

  @turn [%{"kind" => "turn", "status" => "busy"}]

  test "a turn first found with no name takes the name read later, and keeps its bound" do
    {waits, _} = LateTurn.step(%{"bound" => 5}, @turn, nil, 1_000, 300)
    {waits, _} = LateTurn.step(waits, @turn, "r1", 1_100, 300)
    assert waits["late"] == %{"turn" => "r1", "since" => 1_000, "until" => 1_300}
    assert waits["bound"] == 5 and waits["late_turns"] == nil
  end

  test "a command beside the turn keeps its own start" do
    held = [%{"kind" => "background", "started_at" => 7} | @turn]
    {_, [command, turn]} = LateTurn.step(%{}, held, "r1", 1_000, 300)
    assert command["started_at"] == 7 and turn["started_at"] == 1_000

    assert [%{"started_at" => 7} = command, %{"held_ms" => 50}] =
             LateTurn.held_for([command, turn], 1_050)

    refute Map.has_key?(command, "held_ms")
  end

  test "the longest turn stays named after a shorter one" do
    {waits, _} = LateTurn.step(%{}, @turn, "r1", 0, 300)
    {waits, _} = LateTurn.step(waits, @turn, "r2", 200, 300)

    assert %{"count" => 2, "last_ms" => 50, "longest_ms" => 200} =
             LateTurn.ended(waits, 250)["late_turns"]
  end
end
