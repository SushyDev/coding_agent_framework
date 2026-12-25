defmodule CodingAgentFramework.HomeMove.Progress do
  @moduledoc """
  How far a move's step is (F-907): the counts its walks keep, handed to the run's `progress`
  function as one map, `%{step:, phase:, seconds:}` and the counts that step has (`entries`,
  `files`, `bytes`). It is called with `phase: :begin` and `phase: :end` around each step, and
  with `phase: :during` from a walk's own loop, at most once every `every` ms by the monotonic
  clock. The map holds no path, so it may go to any log.

  The counts live in a `:counters` array and the next time due in an `:atomics` one, so a walk
  adds to them without a process, a timer or a change to its accumulator. A meter of `nil` is
  no meter: each call is a no-op, and a run without the option is as it was.

  A function that raises would end a move after hours. Its first raise is caught, named in one
  log line, and the function is called no more in that run.

      iex> alias CodingAgentFramework.HomeMove.Progress
      iex> meter = Progress.new(&send(self(), {:p, &1}), 0) |> Progress.begin("chown", [:entries])
      iex> Progress.add(meter, :entries, 2)
      iex> Progress.finish(meter)
      iex> for _ <- 1..3, do: receive(do: ({:p, p} -> {p.phase, p.entries}))
      [begin: 0, during: 2, end: 2]
  """

  require Logger

  defstruct [:fun, :every, :counters, :state, step: nil, keys: [], began: 0]

  @type t :: %__MODULE__{}

  @keys [:entries, :files, :bytes]
  # Slots of `state`: the monotonic ms the next report is due, and 1 once the function raised.
  @due 1
  @off 2

  @doc "A meter for one run that calls `fun` at most once every `every` ms; `nil` for no `fun`."
  @spec new((map -> term) | nil, non_neg_integer) :: t | nil
  def new(nil, _every), do: nil

  def new(fun, every) when is_function(fun, 1) and is_integer(every) and every >= 0 do
    %__MODULE__{
      fun: fun,
      every: every,
      counters: :counters.new(length(@keys), []),
      state: :atomics.new(2, signed: true)
    }
  end

  @doc "Starts `step` with its counts at zero and reports its begin."
  @spec begin(t | nil, String.t(), [atom]) :: t | nil
  def begin(nil, _step, _keys), do: nil

  def begin(meter, step, keys) do
    for i <- 1..length(@keys), do: :counters.put(meter.counters, i, 0)
    now = System.monotonic_time(:millisecond)
    meter = %{meter | step: step, keys: keys, began: now}
    report(meter, :begin, now)
    meter
  end

  @doc "Adds `n` to the count `key`, and reports when a report is due."
  @spec add(t | nil, atom, integer) :: :ok
  def add(nil, _key, _n), do: :ok

  def add(meter, key, n) do
    :counters.add(meter.counters, index(key), n)
    now = System.monotonic_time(:millisecond)
    if now >= :atomics.get(meter.state, @due), do: report(meter, :during, now)
    :ok
  end

  @doc "Reports the end of the meter's step."
  @spec finish(t | nil) :: :ok
  def finish(nil), do: :ok
  def finish(meter), do: report(meter, :end, System.monotonic_time(:millisecond))

  defp report(meter, phase, now) do
    :atomics.put(meter.state, @due, now + meter.every)

    if :atomics.get(meter.state, @off) == 0 do
      counts =
        for key <- meter.keys, into: %{}, do: {key, :counters.get(meter.counters, index(key))}

      seconds = div(now - meter.began, 1_000)
      call(meter, Map.merge(counts, %{step: meter.step, phase: phase, seconds: seconds}))
    end

    :ok
  end

  defp call(meter, progress) do
    meter.fun.(progress)
  catch
    kind, reason ->
      :atomics.put(meter.state, @off, 1)

      Logger.warning(
        "home move: the progress function failed and is called no more in this run: " <>
          Exception.format_banner(kind, reason)
      )
  end

  defp index(:entries), do: 1
  defp index(:files), do: 2
  defp index(:bytes), do: 3
end
