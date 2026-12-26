defmodule CodingAgentFramework.Backgrounds.Bounded do
  @moduledoc """
  Calls that end at a bound, whatever they do (F-888): each runs in a process of its own, which is
  killed when its time is up. So a function of the app that hangs, raises or exits is an answer.
  """

  @doc """
  Runs `funs` side by side, `ms` for all of them. Answers in their order: `{:ok, value}`,
  `{:unknown, :timeout}`, or `{:unknown, reason}` for one that ended without a value.

      iex> hangs = fn -> receive do: (:never -> :ok) end
      iex> CodingAgentFramework.Backgrounds.Bounded.all([fn -> 1 end, hangs, fn -> exit(:x) end], 50)
      [{:ok, 1}, {:unknown, :timeout}, {:unknown, :x}]
  """
  @spec all([(-> value)], non_neg_integer) :: [{:ok, value} | {:unknown, term}] when value: term
  def all(funs, ms) do
    started =
      for fun <- funs do
        {pid, ref} = spawn_monitor(fn -> exit({:said, fun.()}) end)

        # The timer ends it also when this process ends first, so the receive below has an end too.
        {:ok, timer} = :timer.kill_after(ms, pid)
        {ref, timer}
      end

    for {ref, timer} <- started do
      receive do
        {:DOWN, ^ref, :process, _pid, why} ->
          :timer.cancel(timer)
          said(why)
      end
    end
  end

  @doc "Runs one function as `all/2` does."
  @spec run((-> value), non_neg_integer) :: {:ok, value} | {:unknown, term} when value: term
  def run(fun, ms), do: hd(all([fun], ms))

  defp said({:said, value}), do: {:ok, value}
  defp said(:killed), do: {:unknown, :timeout}
  defp said(why), do: {:unknown, why}
end
