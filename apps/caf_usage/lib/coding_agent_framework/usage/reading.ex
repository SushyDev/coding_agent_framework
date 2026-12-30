defmodule CodingAgentFramework.Usage.Reading do
  @moduledoc """
  One account's allowance, its weekly window and its five-hour one. Pure and total: any input
  gives a reading or a named problem, never a raise.

  Two sources give it, both Claude Code's (2.1.322):

  - `parse/1`: the JSON Claude Code hands its `statusLine` command, with
    `rate_limits.seven_day` and `rate_limits.five_hour`, each with `used_percentage` (0 to 100)
    and `resets_at` (Unix seconds), for a subscriber, after the session's first answer from the
    API, and each only while that window's reset has not passed. It must have the weekly window.
  - `windows/1`: a headless session's `rate_limit_event`, whose `unifiedWindows` has
    `five_hour` and `seven_day`, each with `utilization` (0 to 1) and `resetsAt`, measured in
    F-181 (an event of a limit names only the window it closed). Either window may be absent.

  A reading keeps each window's share used, as a float percentage, and its reset: the weekly
  one as `used` and `resets_at`, and the five-hour one as `five_used` and `five_resets_at`, nil
  where the source has none.

      iex> alias CodingAgentFramework.Usage.Reading
      iex> Reading.parse(~s({"rate_limits": {"seven_day": {"used_percentage": 41, "resets_at": 1800000000}}}))
      {:ok, %{used: 41.0, resets_at: 1800000000, five_used: nil, five_resets_at: nil}}
      iex> Reading.parse(~s({"rate_limits": {"seven_day": {"used_percentage": 41, "resets_at": 1800000000},
      ...>   "five_hour": {"used_percentage": 97.5, "resets_at": 1700003600}}}))
      {:ok, %{used: 41.0, resets_at: 1800000000, five_used: 97.5, five_resets_at: 1700003600}}
      iex> Reading.parse(~s({"rate_limits": {"five_hour": {}}}))
      {:malformed, :no_seven_day}
      iex> Reading.windows(%{"five_hour" => %{"utilization" => 0.02, "resetsAt" => 1700003600}})
      {:ok, %{five_used: 2.0, five_resets_at: 1700003600}}
  """

  @type t :: %{
          used: float | nil,
          resets_at: integer | nil,
          five_used: float | nil,
          five_resets_at: integer | nil
        }

  @doc "The status line's reading in `bytes`, or `{:malformed, reason}`."
  @spec parse(binary) :: {:ok, t} | {:malformed, term}
  def parse(bytes) when is_binary(bytes) do
    with {:ok, json} <- decode(bytes),
         %{"rate_limits" => %{"seven_day" => week}} when is_map(week) <- json,
         {:ok, used} <- number(week, "used_percentage"),
         {:ok, resets_at} <- number(week, "resets_at"),
         {:ok, five} <- five_hour(json["rate_limits"]["five_hour"]) do
      {:ok, Map.merge(%{used: used / 1, resets_at: trunc(resets_at)}, five)}
    else
      {:malformed, _} = bad -> bad
      _ -> {:malformed, :no_seven_day}
    end
  end

  def parse(_), do: {:malformed, :not_text}

  @doc """
  Whose status line `bytes` is, and its session's time in the API so far, which moves with each
  answer (F-797); nil for each the text lacks. Total.

      iex> CodingAgentFramework.Usage.Reading.answer(~s({"session_id": "s1", "cost": {"total_api_duration_ms": 1200}}))
      %{session: "s1", api_ms: 1200}
      iex> CodingAgentFramework.Usage.Reading.answer("no JSON")
      %{session: nil, api_ms: nil}
  """
  @spec answer(term) :: %{session: String.t() | nil, api_ms: number | nil}
  def answer(bytes) do
    json = with true <- is_binary(bytes), {:ok, %{} = json} <- decode(bytes), do: json
    json = if is_map(json), do: json, else: %{}
    api_ms = with %{"total_api_duration_ms" => ms} when is_number(ms) <- json["cost"], do: ms

    %{
      session: if(is_binary(json["session_id"]), do: json["session_id"]),
      api_ms: if(is_number(api_ms), do: api_ms)
    }
  end

  @doc """
  The windows a stream's `rate_limit_event` names in its `unifiedWindows`: a partial reading
  with only the windows it has, `{:ok, %{}}` for none, or `{:malformed, reason}`.
  """
  @spec windows(term) :: {:ok, map} | {:malformed, term}
  def windows(unified) when is_map(unified) do
    Enum.reduce_while(
      [{"seven_day", :used, :resets_at}, {"five_hour", :five_used, :five_resets_at}],
      {:ok, %{}},
      fn {key, used_key, resets_key}, {:ok, acc} ->
        case unified[key] do
          nil ->
            {:cont, {:ok, acc}}

          %{} = w ->
            with {:ok, u} <- number(w, "utilization"),
                 {:ok, r} <- number(w, "resetsAt") do
              {:cont, {:ok, Map.merge(acc, %{used_key => u * 100.0, resets_key => trunc(r)})}}
            else
              bad -> {:halt, bad}
            end

          _ ->
            {:halt, {:malformed, {:wrong_type, key}}}
        end
      end
    )
  end

  def windows(_), do: {:malformed, :no_windows}

  @doc """
  What `reading`'s weekly window says at `now` (Unix seconds): `{:assumed, 0.0}` once its reset
  has passed, since the week started anew and nothing used since is known; `{:current, used}`
  before it, however old the reading, since an idle account's share does not grow; `:unknown`
  for what is not a reading. A view shows a reading's age beside it. Pure and total.

      iex> alias CodingAgentFramework.Usage.Reading
      iex> reading = %{used: 41.0, resets_at: 2000, seen_at: 1_000_000}
      iex> Reading.status(reading, 1500)
      {:current, 41.0}
      iex> Reading.status(reading, 2500)
      {:assumed, 0.0}
      iex> Reading.status(reading, 1000 + 6 * 3600)
      {:assumed, 0.0}
      iex> Reading.status(%{reading | resets_at: 99_999}, 1000 + 6 * 3600)
      {:current, 41.0}
  """
  @spec status(term, integer) :: {:current | :assumed, float} | :unknown
  def status(%{used: used, resets_at: resets_at}, now)
      when is_number(used) and is_integer(resets_at) and is_integer(now) do
    if resets_at <= now, do: {:assumed, 0.0}, else: {:current, used / 1}
  end

  def status(_, _), do: :unknown

  @doc """
  Whether two resets (Unix seconds) are of one window (F-455): within 600 s of each other, as
  sessions round a reset differently, and windows are hours apart. No time is like no other.

      iex> alias CodingAgentFramework.Usage.Reading
      iex> {Reading.same_window?(900, 1500), Reading.same_window?(900, 1501)}
      {true, false}
      iex> {Reading.same_window?(nil, 900), Reading.same_window?(nil, nil)}
      {false, true}
  """
  @spec same_window?(integer | nil, integer | nil) :: boolean
  def same_window?(a, b) when is_integer(a) and is_integer(b), do: abs(a - b) <= 600
  def same_window?(a, b), do: a == b

  @doc """
  `reading` as it stands at `now` (Unix seconds): a five-hour window whose reset has passed is
  unread, its share, reset, time and source nil, as the status line itself drops it then. Its
  room is whole all the same (`CodingAgentFramework.Usage.Room`). Anything else is kept as it is.
  Pure and total.

      iex> alias CodingAgentFramework.Usage.Reading
      iex> reading = %{used: 41.0, resets_at: 9000, five_used: 80.0, five_resets_at: 2000}
      iex> Reading.current(reading, 1500).five_used
      80.0
      iex> Reading.current(reading, 2000)
      %{used: 41.0, resets_at: 9000, five_used: nil, five_resets_at: nil}
  """
  @spec current(term, integer) :: term
  def current(%{five_resets_at: resets_at} = reading, now)
      when is_integer(resets_at) and is_integer(now) and resets_at <= now do
    for key <- ~w(five_used five_resets_at five_seen_at five_source)a,
        Map.has_key?(reading, key),
        into: reading,
        do: {key, nil}
  end

  def current(reading, _now), do: reading

  # The five-hour window is absent once its reset passed; one that is there must be whole.
  defp five_hour(nil), do: {:ok, %{five_used: nil, five_resets_at: nil}}

  defp five_hour(%{} = five) do
    with {:ok, used} <- number(five, "used_percentage"),
         {:ok, resets_at} <- number(five, "resets_at"),
         do: {:ok, %{five_used: used / 1, five_resets_at: trunc(resets_at)}}
  end

  defp five_hour(_), do: {:malformed, {:wrong_type, "five_hour"}}

  defp decode(bytes) do
    case JSON.decode(bytes) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:malformed, :not_json}
    end
  end

  defp number(map, key) do
    case map do
      %{^key => n} when is_number(n) -> {:ok, n}
      %{^key => _} -> {:malformed, {:wrong_type, key}}
      _ -> {:malformed, {:missing, key}}
    end
  end
end
