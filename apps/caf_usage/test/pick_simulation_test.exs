defmodule CodingAgentFramework.PickSimulationTest do
  @moduledoc """
  Three weeks of steady work on three accounts whose weeks reset on different days, under the
  pick (F-1058) and under the rule before it, the most room now in the tighter window.

  One session starts each hour, works `len` hours and costs the same each hour. It stays on its
  account until that is spent, then moves by the same rule. `demand` is a week's work in percent
  of one account's week, so 300 is all three. One percent of the week is 8 % of five hours. The
  move at 90 % (`Share.tla`) is left out, and a move costs nothing.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Usage
  alias CodingAgentFramework.Usage.Room

  @hour 3_600
  @week 7 * 86_400

  # The most room now, the first in name at a tie: what `Usage.pick/4` did before F-1058.
  defp before(readings, now) do
    open = for {name, r} <- readings, {:room, room} <- [Room.room(r, now)], do: {name, room}
    if open == [], do: :none, else: {:ok, open |> Enum.max_by(&elem(&1, 1)) |> elem(0)}
  end

  defp now(readings, now), do: Usage.pick(readings, Map.keys(readings), now)

  defp run(rule, demand, len) do
    accounts =
      for {name, used, days} <- [{"a", 77.0, 2.5}, {"b", 76.0, 4.1}, {"c", 30.0, 6.3}],
          into: %{} do
        {name, %{used: used, resets_at: round(days * 86_400), five_used: 0.0, five_resets_at: 0}}
      end

    start = %{accounts: accounts, sessions: [], empty: 0, lost: 0.0, moves: 0}

    Enum.reduce(0..(21 * 24 - 1), start, fn h, s ->
      s |> resets(h * @hour) |> work(rule, h * @hour, demand / 168 / len, len) |> empty(h * @hour)
    end)
  end

  defp resets(s, now) do
    Enum.reduce(s.accounts, s, fn {name, a}, s ->
      if a.resets_at <= now do
        fresh = %{a | used: 0.0, resets_at: a.resets_at + @week}
        %{s | accounts: %{s.accounts | name => fresh}, lost: s.lost + 100.0 - a.used}
      else
        s
      end
    end)
  end

  defp work(s, rule, now, cost, len) do
    sessions = Enum.filter(s.sessions, fn {_, left} -> left > 0 end) ++ [{nil, len}]

    Enum.reduce(sessions, %{s | sessions: []}, fn {on, left}, s ->
      stays? = on != nil and match?({:room, _}, Room.room(s.accounts[on], now))

      case if(stays?, do: {:ok, on}, else: rule.(s.accounts, now)) do
        {:ok, to} ->
          moves = if on in [nil, to], do: s.moves, else: s.moves + 1
          accounts = Map.update!(s.accounts, to, &spend(&1, now, cost))
          %{s | accounts: accounts, moves: moves, sessions: s.sessions ++ [{to, left - 1}]}

        :none ->
          waits(s, on, left)

        {:refused, {:allowance, _}} ->
          waits(s, on, left)
      end
    end)
  end

  defp waits(s, on, left), do: %{s | sessions: s.sessions ++ [{on, left}]}

  defp spend(%{five_resets_at: at} = a, now, cost) when at <= now,
    do: spend(%{a | five_used: 0.0, five_resets_at: now + 5 * @hour}, now, cost)

  defp spend(a, _now, cost),
    do: %{a | used: min(a.used + cost, 100.0), five_used: min(a.five_used + 8 * cost, 100.0)}

  # An hour in which an account's week is spent while another account has room.
  defp empty(s, now) do
    empty? = Enum.any?(s.accounts, fn {_, a} -> a.used >= 100.0 end)
    room? = Enum.any?(s.accounts, fn {_, a} -> match?({:room, _}, Room.room(a, now)) end)
    if empty? and room?, do: %{s | empty: s.empty + 1}, else: s
  end

  test "less room is lost at the resets, and no account is empty for long beside one with room" do
    rows =
      for demand <- [240, 270, 285, 300, 330], len <- [4, 12] do
        [old, new] =
          for rule <- [&before/2, &now/2] do
            s = run(rule, demand, len)
            %{empty: s.empty, lost: round(s.lost), moves: s.moves}
          end

        if System.get_env("PICK_NUMBERS"), do: IO.puts(inspect({demand, len, old, new}))
        {demand, old, new}
      end

    for {demand, old, new} <- rows do
      assert new.lost <= old.lost
      # Past what the accounts hold together, each is empty at some time under any rule.
      if demand <= 300, do: assert(new.empty <= 24 and new.lost <= 60)
    end

    sum = fn i, key -> rows |> Enum.map(&elem(&1, i)[key]) |> Enum.sum() end
    assert sum.(2, :lost) * 2 < sum.(1, :lost)
  end
end
