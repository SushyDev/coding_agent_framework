defmodule CodingAgentFramework.Usage.Room do
  @moduledoc """
  An account's room, one rule for the `Scheduler`'s gate and for every pick of an account
  (`Mains`, `Delegates`, the `Mover`; F-181, decided by the operator). Pure and total.

  Each of the two windows, the five-hour one and the weekly one, has room `100 - used`
  (percent), or the whole 100 once its reset has passed or when the reading lacks it: a window
  past its `resets_at` is reset, with no session needed to say so, so an idle account is never
  dropped as stale. An account's room is the tighter of its two windows (`min`). An account with
  no reading has the whole room: nothing on it has run.

  It is spent while either window is at or above `full_at` (percent, default 100) before its
  reset, or while its limit record (`limited_until`, `CodingAgentFramework.Usage.Limit`) is in
  force: the record is exact where the status line's numbers may be old. A spent account answers
  `{:spent, retry_at}`, `retry_at` in ms the latest of those resets. An account able to spend
  usage credits is spent all the same: credits are never counted as room. A model family's
  limit (`model_limits`, F-564) spends it only for new work on that model, option `model:`
  (`CodingAgentFramework.Usage.Limit.holds?/2`); without the option it is not counted.

      iex> alias CodingAgentFramework.Usage.Room
      iex> Room.room(%{used: 40.0, resets_at: 9_000, five_used: 70.0, five_resets_at: 2_000}, 1_000)
      {:room, 30.0}
      iex> Room.room(%{used: 40.0, resets_at: 9_000, five_used: 70.0, five_resets_at: 2_000}, 2_500)
      {:room, 60.0}
      iex> Room.room(%{used: 10.0, resets_at: 9_000, limited_until: 5_000, can_spend: true}, 1_000)
      {:spent, 5_000_000}
      iex> Room.room(nil, 1_000)
      {:room, 100.0}
      iex> opus = %{model_limits: %{"opus" => %{"until" => 5_000}}}
      iex> {Room.room(opus, 1_000, model: "opus"), Room.room(opus, 1_000, model: "sonnet")}
      {{:spent, 5_000_000}, {:room, 100.0}}
  """

  alias CodingAgentFramework.Usage.Limit

  @day 86_400
  @week 7 * @day
  # The least time (s) a rate counts with: one five-hour window. A start works for hours, so room
  # that resets sooner than that is not worth more, and 1 % left never beats a fresh week.
  @floor 5 * 3_600
  # The five-hour room (percent) under which an account comes after every other.
  @least_five 10.0

  @doc """
  `reading`'s room at `now` (Unix seconds). Options `full_at:` (percent, default 100) and
  `model:` (the model of the new work, whose model limits count).
  """
  @spec room(map | nil, integer, keyword) :: {:room, float} | {:spent, integer}
  def room(reading, now, opts \\ [])
  def room(nil, _now, _opts), do: {:room, 100.0}

  def room(reading, now, opts) when is_map(reading) do
    full = Keyword.get(opts, :full_at, 100.0)

    windows = [
      window(reading[:used], reading[:resets_at], now),
      window(reading[:five_used], reading[:five_resets_at], now)
    ]

    limit =
      case reading[:limited_until] do
        at when is_integer(at) and at > now -> [at]
        _ -> []
      end

    spent =
      limit ++
        models(reading, now, opts) ++ for({used, resets} <- windows, used >= full, do: resets)

    case spent do
      [] -> {:room, Enum.min(for {used, _} <- windows, do: max(100.0 - used, 0.0))}
      resets -> {:spent, Enum.max(resets) * 1000}
    end
  end

  def room(_reading, _now, _opts), do: {:room, 100.0}

  @doc """
  Where an account that is open (`room/3`) stands in a pick at `now`: the largest goes first.
  `{five, enough?, rate}`, compared in that order:

  - `five`: the five-hour room up to 10 %. So every account with 10 % or more is alike here, and
    one with less comes after them all;
  - `enough?`: whether the weekly room is over `week_least:` (percent), true without the option.
    A move gives it, since a move to an account about to be left again is a cost for nothing;
  - `rate`: the weekly room by the time until the weekly reset, in percent a day. The time is
    five hours at least. It is a whole week where no reset is known or the reset has passed: the
    window that begins then is a whole one.

      iex> alias CodingAgentFramework.Usage.Room
      iex> Room.standing(%{used: 80.0, resets_at: 172_800}, 0)
      {10.0, true, 10.0}
      iex> Room.standing(%{used: 80.0, resets_at: 172_800, five_used: 97.0, five_resets_at: 60}, 0, week_least: 20.0)
      {3.0, false, 10.0}
      iex> Room.standing(nil, 0) == Room.standing(%{used: 80.0, resets_at: 100}, 100)
      true
  """
  @spec standing(map | nil, integer, keyword) :: {float, boolean, float}
  def standing(reading, now, opts \\ []) do
    reading = if is_map(reading), do: reading, else: %{}
    {used, resets} = window(reading[:used], reading[:resets_at], now)
    {five_used, _} = window(reading[:five_used], reading[:five_resets_at], now)
    room = max(100.0 - used, 0.0)
    left = if resets, do: max(resets - now, @floor), else: @week

    {min(100.0 - five_used, @least_five), room > Keyword.get(opts, :week_least, -1),
     room * @day / left}
  end

  defp models(reading, now, opts) do
    case Keyword.fetch(opts, :model) do
      {:ok, model} ->
        for {family, %{"until" => at}} <- Limit.models(reading[:model_limits]),
            is_integer(at) and at > now and Limit.holds?(family, model),
            do: at

      :error ->
        []
    end
  end

  # A window's share used before its reset, or 0 once it passed or where it is not known.
  defp window(used, resets, now) when is_number(used) and is_integer(resets) and resets > now,
    do: {used / 1, resets}

  defp window(_used, _resets, _now), do: {0.0, nil}
end
