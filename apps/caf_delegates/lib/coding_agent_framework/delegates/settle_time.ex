defmodule CodingAgentFramework.Delegates.SettleTime do
  @moduledoc """
  Where one settle of `Delegates` spent its time (F-903), for the log line of a long one.

  The counts live in the settling process's dictionary from `start/0` to `finish/0`, and are never
  stored. Outside a settle nothing is counted. A call within a counted call counts for itself
  alone, so no time is in the line twice:

      total = the look + the parts asked after it + what is left over

  What is left over is the process's own work and its waits for a scheduler. `Delegates` names its
  reads of the store `store_read`, and its writes `store_write`.

      iex> alias CodingAgentFramework.Delegates.SettleTime
      iex> SettleTime.start()
      iex> SettleTime.look(2, fn -> SettleTime.timed(:registry_rows, fn -> :ok end) end)
      iex> SettleTime.step(:walked, "app-fix", fn -> SettleTime.timed(:usage, fn -> :ok end) end)
      iex> tally = SettleTime.finish()
      iex> {tally.rows, tally.walked, tally.idle, elem(tally.slowest, 0)}
      {2, 1, 0, "app-fix"}
      iex> SettleTime.finish()
      nil
  """

  @type tally :: %{
          total: non_neg_integer,
          look: non_neg_integer,
          rows: non_neg_integer,
          walked: non_neg_integer,
          idle: non_neg_integer,
          slowest: {String.t(), non_neg_integer} | nil,
          parts: %{{:look | :after, atom} => {non_neg_integer, pos_integer}}
        }

  @doc "Begins the counts of a settle."
  @spec start() :: :ok
  def start do
    counts = %{look: 0, rows: 0, walked: 0, idle: 0, slowest: nil, parts: %{}}

    Process.put(
      __MODULE__,
      Map.merge(counts, %{began: us(), look_began: 0, phase: :after, inside: 0})
    )

    :ok
  end

  @doc "Ends them, and answers them with their times in microseconds; nil when none were begun."
  @spec finish() :: tally | nil
  def finish do
    with %{} = t <- Process.delete(__MODULE__) do
      t |> Map.put(:total, us() - t.began) |> Map.drop([:began, :look_began, :phase, :inside])
    end
  end

  @doc "What `call` answers and the ms it took, counted under `part` within a settle."
  @spec timed(atom, (-> answer)) :: {answer, non_neg_integer} when answer: term
  def timed(part, call) do
    began = us()
    outer = Process.get(__MODULE__)
    if outer, do: Process.put(__MODULE__, %{outer | inside: 0})

    try do
      answer = call.()
      {answer, div(us() - began, 1000)}
    after
      # Also when `call` raised, as a busy store does: its time was spent all the same.
      if outer, do: add(part, us() - began, outer.inside)
    end
  end

  defp add(part, took, before) do
    count(fn t ->
      own = took - t.inside
      sum = fn {time, calls} -> {time + own, calls + 1} end
      parts = Map.update(t.parts, {t.phase, part}, {own, 1}, sum)
      %{t | parts: parts, inside: before + took}
    end)
  end

  @doc "Runs `call`, the look at `rows` rows: the parts it asks are named apart."
  @spec look(non_neg_integer, (-> answer)) :: answer when answer: term
  def look(rows, call) do
    count(&%{&1 | rows: rows, phase: :look, look_began: us()})
    call.()
  after
    count(&%{&1 | look: us() - &1.look_began, phase: :after})
  end

  @doc "Runs `call`, one step of the row named `name`: its walk, or its idle step."
  @spec step(:walked | :idle, String.t(), (-> answer)) :: answer when answer: term
  def step(kind, name, call) do
    began = us()
    count(&Map.update!(&1, kind, fn n -> n + 1 end))

    try do
      call.()
    after
      slowest(name, us() - began)
    end
  end

  defp slowest(name, took) do
    count(fn
      %{slowest: {_, most}} = t when most >= took -> t
      t -> %{t | slowest: {name, took}}
    end)
  end

  @doc """
  The counts as the end of a log line, the parts that took longest first.

      iex> CodingAgentFramework.Delegates.SettleTime.line(%{
      ...>   total: 12_000_000, look: 900_000, rows: 40, walked: 3, idle: 2,
      ...>   slowest: {"app-fix", 6_000_000},
      ...>   parts: %{{:look, :registry_rows} => {800_000, 1}, {:after, :usage} => {5_000, 2},
      ...>     {:after, :transcript_read} => {9_000_000, 6}}
      ...> })
      "40 rows looked at, 3 walked, 2 idle steps; the look 900 ms (registry_rows 1x 800 ms); " <>
        "asked transcript_read 6x 9000 ms, usage 2x 5 ms; left over 2095 ms; " <>
        "slowest row app-fix 6000 ms"
  """
  @spec line(tally) :: String.t()
  def line(t) do
    asked = Enum.sum(for {{:after, _}, {time, _}} <- t.parts, do: time)

    slowest =
      with {name, time} <- t.slowest, do: "; slowest row #{name} #{ms(time)}"

    "#{t.rows} rows looked at, #{t.walked} walked, #{t.idle} idle steps; " <>
      "the look #{ms(t.look)} (#{parts(t, :look)}); asked #{parts(t, :after)}; " <>
      "left over #{ms(t.total - t.look - asked)}#{slowest}"
  end

  defp parts(t, phase) do
    asked = for {{^phase, part}, {time, calls}} <- t.parts, do: {time, part, calls}

    names =
      for {time, part, calls} <- Enum.sort(asked, :desc), do: "#{part} #{calls}x #{ms(time)}"

    if names == [], do: "nothing", else: Enum.join(names, ", ")
  end

  defp ms(time), do: "#{div(time, 1000)} ms"

  defp count(change) do
    with %{} = t <- Process.get(__MODULE__), do: Process.put(__MODULE__, change.(t))
  end

  defp us, do: System.monotonic_time(:microsecond)
end
