defmodule CodingAgentFramework.Pool.Quiet do
  @moduledoc """
  A pool member's quiet windows (F-621, `model/tla/HostQuiet.tla`): spans of local time in which
  the `Scheduler` grants the member no new pool run. A pure module: the `Scheduler` checks the
  windows when it starts (`check/2`) and reads them at each grant with its own clock
  (`quiet?/3`).

  **A window** is `%{from: "HH:MM", to: "HH:MM", tz: zone}`: from `from`, included, to `to`, not
  included, in the IANA zone `tz`. A window whose `from` is after its `to` crosses midnight, so
  `%{from: "22:00", to: "06:00", tz: "Etc/UTC"}` holds 23:00 and 05:59, not 06:00. A member
  declares a list of them, none by default.

  **The zone database** is a module that implements `Calendar.TimeZoneDatabase`, passed on
  each call and never set as the global one. With nil, only `"Etc/UTC"` resolves, by Elixir's
  own `Calendar.UTCOnlyTimeZoneDatabase`.
  """

  @utc "Etc/UTC"
  @time ~r/\A([01]\d|2[0-3]):([0-5]\d)\z/

  @type window :: %{from: String.t(), to: String.t(), tz: String.t()}

  @doc """
  Checks a member's windows: `:ok`, or `{:bad, why}` naming the first one out of shape.
  `why` is `:shape` (not a list of windows with exactly `from`, `to` and `tz`), `:time` (a
  time not `"HH:MM"` from 00:00 to 23:59), `:empty` (`from` equals `to`), `:no_tz_database`
  (a zone other than `"Etc/UTC"` with no database) or `{:unknown_tz, zone}` (a zone the database
  cannot resolve).

      iex> alias CodingAgentFramework.Pool.Quiet
      iex> Quiet.check([%{from: "00:00", to: "08:30", tz: "Etc/UTC"}], nil)
      :ok
      iex> Quiet.check([%{from: "00:00", to: "24:00", tz: "Etc/UTC"}], nil)
      {:bad, :time}
      iex> Quiet.check([%{from: "00:00", to: "08:30", tz: "Area/City"}], nil)
      {:bad, :no_tz_database}
  """
  @spec check(term, module | nil) :: :ok | {:bad, term}
  def check(windows, db) when is_list(windows) do
    Enum.find_value(windows, :ok, fn window ->
      case bad(window, db) do
        nil -> nil
        why -> {:bad, why}
      end
    end)
  end

  def check(_windows, _db), do: {:bad, :shape}

  defp bad(%{from: from, to: to, tz: tz} = window, db) when map_size(window) == 3 do
    cond do
      not (is_binary(from) and is_binary(to) and is_binary(tz)) -> :shape
      minute(from) == nil or minute(to) == nil -> :time
      from == to -> :empty
      db == nil and tz != @utc -> :no_tz_database
      not match?({:ok, _}, local(0, tz, db)) -> {:unknown_tz, tz}
      true -> nil
    end
  end

  defp bad(_window, _db), do: :shape

  @doc """
  Whether a window of `windows` holds `ms`, wall-clock ms since the epoch, in its zone. The
  windows are ones `check/2` passed with the same database. A window whose zone fails to
  resolve here, as with another database than the checked one, holds every time: a member
  is kept quiet rather than given work its owner did not want.

      iex> alias CodingAgentFramework.Pool.Quiet
      iex> night = [%{from: "22:00", to: "06:00", tz: "Etc/UTC"}]
      iex> at = fn iso -> {:ok, t, 0} = DateTime.from_iso8601(iso); DateTime.to_unix(t, :millisecond) end
      iex> Quiet.quiet?(night, at.("2026-12-14T23:00:00Z"), nil)
      true
      iex> Quiet.quiet?(night, at.("2026-12-14T05:59:59Z"), nil)
      true
      iex> Quiet.quiet?(night, at.("2026-12-14T06:00:00Z"), nil)
      false
  """
  @spec quiet?([window], integer, module | nil) :: boolean
  def quiet?(windows, ms, db) do
    Enum.any?(windows, fn %{from: from, to: to, tz: tz} ->
      case local(ms, tz, db) do
        {:ok, local} -> inside?(minute(from), minute(to), local.hour * 60 + local.minute)
        {:error, _} -> true
      end
    end)
  end

  @doc """
  The first wall-clock ms at or after `ms` that no window of `windows` holds: when a quiet
  member takes work again (F-635). nil when that cannot be told: a zone fails to resolve, so
  `quiet?/3` holds every time, or windows that touch end to end still hold after a week.

      iex> alias CodingAgentFramework.Pool.Quiet
      iex> night = [%{from: "22:00", to: "06:00", tz: "Etc/UTC"}]
      iex> at = fn iso -> {:ok, t, 0} = DateTime.from_iso8601(iso); DateTime.to_unix(t, :millisecond) end
      iex> Quiet.until(night, at.("2026-12-14T23:00:00Z"), nil) == at.("2026-12-15T06:00:00Z")
      true
      iex> Quiet.until(night, at.("2026-12-15T12:00:00Z"), nil) == at.("2026-12-15T12:00:00Z")
      true
  """
  @spec until([window], integer, module | nil) :: integer | nil
  def until(windows, ms, db), do: until(windows, ms, db, 7)

  @doc """
  Whether a window of `windows` holds any time from `from` up to and with `to`: `{:quiet, until}`,
  with `until/3`'s answer for the first that does, or nil (F-1010).

      iex> alias CodingAgentFramework.Pool.Quiet
      iex> night = [%{from: "22:00", to: "06:00", tz: "Etc/UTC"}]
      iex> at = &(&1 |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix(:millisecond))
      iex> Quiet.during(night, at.("2026-12-14T20:00:00Z"), at.("2026-12-14T21:00:00Z"), nil)
      nil
      iex> Quiet.during(night, at.("2026-12-14T21:30:00Z"), at.("2026-12-14T22:30:00Z"), nil) ==
      ...>   {:quiet, at.("2026-12-15T06:00:00Z")}
      true
  """
  @spec during([window], integer, integer, module | nil) :: {:quiet, integer | nil} | nil
  def during(_windows, from, to, _db) when from > to, do: nil

  def during(windows, from, to, db) do
    first = if quiet?(windows, from, db), do: from, else: starts(windows, from, db)
    if first != nil and first <= to, do: {:quiet, until(windows, first, db)}
  end

  @doc """
  The next wall-clock ms after `ms` at which a window of `windows` starts (F-904), or nil for
  none.

      iex> night = [%{from: "22:00", to: "06:00", tz: "Etc/UTC"}]
      iex> at = DateTime.to_unix(~U[2026-12-14 21:00:00Z], :millisecond)
      iex> CodingAgentFramework.Pool.Quiet.starts(night, at, nil) - at
      3_600_000
  """
  @spec starts([window], integer, module | nil) :: integer | nil
  def starts(windows, ms, db) do
    starts =
      for %{from: from, tz: tz} = w <- windows, do: ends(%{w | to: from}, local(ms, tz, db), db)

    starts |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end)
  end

  # Each round moves to the latest end among the windows that hold the time, and a window that
  # starts there is read in the next round.
  defp until(_windows, _ms, _db, 0), do: nil

  defp until(windows, ms, db, rounds) do
    ends = for %{tz: tz} = w <- windows, quiet?([w], ms, db), do: ends(w, local(ms, tz, db), db)

    cond do
      ends == [] -> ms
      nil in ends -> nil
      true -> until(windows, Enum.max(ends), db, rounds - 1)
    end
  end

  # The window's `to` on the local day it is in, or the next day when `to` is not after the
  # time. A `to` that a clock change skips is taken at the later time. One that it repeats is taken
  # at the first time after the one asked: in the second of the two hours the first is past.
  defp ends(%{to: to, tz: tz}, {:ok, local}, db) do
    day = if minute(to) > local.hour * 60 + local.minute, do: 0, else: 1
    {:ok, time} = Time.from_iso8601(to <> ":00")
    naive = NaiveDateTime.new!(Date.add(DateTime.to_date(local), day), time)

    case DateTime.from_naive(naive, tz, db || Calendar.UTCOnlyTimeZoneDatabase) do
      {:ok, at} ->
        DateTime.to_unix(at, :millisecond)

      {:ambiguous, first, second} ->
        DateTime.to_unix(if(DateTime.after?(first, local), do: first, else: second), :millisecond)

      {:gap, _, later} ->
        DateTime.to_unix(later, :millisecond)

      {:error, _} ->
        nil
    end
  end

  defp ends(_window, {:error, _}, _db), do: nil

  # A window that crosses midnight holds the time from its start to midnight and from midnight
  # to its end.
  defp inside?(from, to, now) when from < to, do: now >= from and now < to
  defp inside?(from, to, now), do: now >= from or now < to

  defp local(ms, tz, db) do
    ms
    |> DateTime.from_unix!(:millisecond)
    |> DateTime.shift_zone(tz, db || Calendar.UTCOnlyTimeZoneDatabase)
  end

  defp minute(time) do
    case Regex.run(@time, time) do
      [_, hours, minutes] -> String.to_integer(hours) * 60 + String.to_integer(minutes)
      nil -> nil
    end
  end
end
