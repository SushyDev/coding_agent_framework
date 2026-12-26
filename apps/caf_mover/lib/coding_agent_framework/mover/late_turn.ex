defmodule CodingAgentFramework.Mover.LateTurn do
  @moduledoc """
  The bound of a turn that holds an escalated move past its deadline (F-926, `Move.tla`'s
  TurnBound, TurnBoundEnds and TurnBoundUnnamed). Pure.

  An escalated move waits for the agent's background commands with no bound. The end of a command
  wakes the agent, and the turn that begins then holds the move too. That turn gets a bound of its
  own, kept in the row's `move_waits` as `late`:

  - `turn`, the turn's name, or nil when it was not read;
  - `since`, when a step first found it, and `until`, its bound, both in ms.

  Anything that holds the move and is no background command counts as the turn: a dialog, a draft,
  a row being delivered, a `run_delegate` call, a refused stop.

  `late_turns` counts the turns that ended within their bound: `count`, `last_ms` and
  `longest_ms`. So a person sees how near the bound they come.
  """

  @doc """
  The row's waits and its blockers after a step that found `held` at `now`. `turn` names the turn,
  and `ms` is the bound a new one gets.

  The first turn gets a bound, and its blockers say since when they hold the move:

      iex> alias CodingAgentFramework.Mover.LateTurn
      iex> turn = [%{"kind" => "turn", "status" => "busy"}]
      iex> {waits, [held]} = LateTurn.step(%{}, turn, "r1", 1_000, 300)
      iex> {waits["late"], held["started_at"]}
      {%{"turn" => "r1", "since" => 1_000, "until" => 1_300}, 1_000}

  The same turn, or one whose name was not read, keeps it. A turn of another name gets its own,
  also when no step saw the first one end:

      iex> alias CodingAgentFramework.Mover.LateTurn
      iex> turn = [%{"kind" => "turn", "status" => "busy"}]
      iex> {waits, _} = LateTurn.step(%{}, turn, "r1", 1_000, 300)
      iex> {^waits, _} = LateTurn.step(waits, turn, "r1", 1_200, 300)
      iex> {^waits, _} = LateTurn.step(waits, turn, nil, 1_200, 300)
      iex> {waits, _} = LateTurn.step(waits, turn, "r2", 1_250, 300)
      iex> {waits["late"]["until"], waits["late_turns"]}
      {1_550, %{"count" => 1, "last_ms" => 250, "longest_ms" => 250}}

  Once only commands hold the move, the bound is gone:

      iex> alias CodingAgentFramework.Mover.LateTurn
      iex> {waits, _} = LateTurn.step(%{}, [%{"kind" => "turn"}], "r1", 1_000, 300)
      iex> {waits, _} = LateTurn.step(waits, [%{"kind" => "background"}], nil, 1_100, 300)
      iex> Map.keys(waits)
      ["late_turns"]
  """
  @spec step(map, [map], String.t() | nil, integer, pos_integer) :: {map, [map]}
  def step(waits, held, turn, now, ms) do
    late = waits["late"]

    cond do
      not holds?(held) ->
        {ended(waits, now), held}

      late == nil or (turn != nil and late["turn"] not in [nil, turn]) ->
        late = %{"turn" => turn, "since" => now, "until" => now + ms}
        {waits |> ended(now) |> Map.put("late", late), since(held, now)}

      true ->
        late = %{late | "turn" => late["turn"] || turn}
        {Map.put(waits, "late", late), since(held, late["since"])}
    end
  end

  @doc """
  Whether anything but the agent's background commands holds the move.

      iex> alias CodingAgentFramework.Mover.LateTurn
      iex> LateTurn.holds?([%{"kind" => "background"}])
      false
      iex> LateTurn.holds?([%{"kind" => "background"}, %{"kind" => "dialog"}])
      true
  """
  @spec holds?([map]) :: boolean
  def holds?(held), do: Enum.any?(held, &late?/1)

  @doc """
  Whether the turn that still holds the move has had its bound.

      iex> alias CodingAgentFramework.Mover.LateTurn
      iex> turn = [%{"kind" => "turn"}]
      iex> {waits, _} = LateTurn.step(%{}, turn, "r1", 1_000, 300)
      iex> {LateTurn.over?(waits, turn, 1_299), LateTurn.over?(waits, turn, 1_300)}
      {false, true}
      iex> LateTurn.over?(waits, [], 1_300)
      false
  """
  @spec over?(map, [map], integer) :: boolean
  def over?(%{"late" => %{"until" => until}}, held, now), do: now >= until and holds?(held)
  def over?(_waits, _held, _now), do: false

  @doc """
  The blockers as the act of a move given up names them: each that held it past its deadline with
  `held_ms`, how long.

      iex> alias CodingAgentFramework.Mover.LateTurn
      iex> LateTurn.held_for([%{"kind" => "turn", "started_at" => 1_000}], 1_300)
      [%{"kind" => "turn", "started_at" => 1_000, "held_ms" => 300}]
      iex> LateTurn.held_for([%{"kind" => "background", "started_at" => 1}], 1_300)
      [%{"kind" => "background", "started_at" => 1}]
  """
  @spec held_for([map], integer) :: [map]
  def held_for(held, now) do
    for b <- held do
      if late?(b) and is_integer(b["started_at"]),
        do: Map.put(b, "held_ms", now - b["started_at"]),
        else: b
    end
  end

  @doc """
  The waits once the turn no longer holds the move: its bound gone, and its time counted.

      iex> CodingAgentFramework.Mover.LateTurn.ended(%{"bound" => 5}, 9)
      %{"bound" => 5}
  """
  @spec ended(map, integer) :: map
  def ended(%{"late" => %{"since" => since}} = waits, now) do
    ms = now - since
    turns = waits["late_turns"] || %{"count" => 0, "longest_ms" => 0}
    longest = max(turns["longest_ms"], ms)
    turns = %{"count" => turns["count"] + 1, "last_ms" => ms, "longest_ms" => longest}
    waits |> Map.delete("late") |> Map.put("late_turns", turns)
  end

  def ended(waits, _now), do: waits

  defp late?(blocker), do: blocker["kind"] != "background"

  # `started_at`, as a command's blocker has it, so a reader shows both ages the same way.
  defp since(held, at),
    do: for(b <- held, do: if(late?(b), do: Map.put(b, "started_at", at), else: b))
end
