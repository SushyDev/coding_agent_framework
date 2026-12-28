defmodule CodingAgentFramework.Copies.Steps do
  @moduledoc """
  The steps of one sync under its one bound (F-1009). Each step runs in turn and gets what is left
  of the bound. A step that is cut at the bound is named in the reason, with how long each step
  before it took, so a refusal says where the time went. Pure but for the clock.

      steps = Steps.start(60_000, reaper: reaper)
      {:ok, _, steps} = Steps.run(steps, :push, fn opts -> push(opts) end)
      Steps.run(steps, :reset, fn opts -> reset(opts) end)
      #=> {:cut, {:timeout, %{ms: 59_613, step: :reset, took: [push: 387]}}}
  """

  @type t :: %{deadline: integer, opts: keyword, took: keyword(non_neg_integer)}

  @doc "The steps of a sync that begins now and has `timeout` ms. `opts` may hold `:reaper`."
  @spec start(pos_integer, keyword) :: t
  def start(timeout, opts),
    do: %{deadline: clock() + timeout, opts: Keyword.take(opts, [:reaper]), took: []}

  @doc """
  Runs the step `name`: `fun` gets the options of a `Shell.run/4`, `:timeout` being what is left of
  the bound. Its `:ok` or `{:ok, value}` answers `{:ok, value, steps}`, the step's time noted. Any
  other answer is the sync's end and comes back as it is, but for a timeout, which names the step.

      iex> alias CodingAgentFramework.Copies.Steps
      iex> steps = Steps.start(1_000, [])
      iex> {:ok, "a", %{took: [head: _]}} = Steps.run(steps, :head, fn _opts -> {:ok, "a"} end)
      iex> Steps.run(steps, :push, fn _opts -> {:cut, {:timeout, 900}} end)
      {:cut, {:timeout, %{ms: 900, step: :push, took: []}}}
  """
  @spec run(t, atom, (keyword -> term)) :: {:ok, term, t} | term
  def run(%{took: took} = steps, name, fun) do
    began = clock()

    case fun.([timeout: max(steps.deadline - began, 1)] ++ steps.opts) do
      :ok -> {:ok, nil, noted(steps, name, began)}
      {:ok, value} -> {:ok, value, noted(steps, name, began)}
      ended -> named(ended, %{step: name, took: took})
    end
  end

  # The timeout may be the innermost of nested pairs, as a local read's is:
  # `{:refused, {:index, {:unknown, {:timeout, ms}}}}`.
  defp named({:timeout, ms}, at) when is_integer(ms), do: {:timeout, Map.put(at, :ms, ms)}
  defp named({kind, why}, at), do: {kind, named(why, at)}
  defp named(why, _at), do: why

  @doc """
  A named timeout as the words of a log line.

      iex> CodingAgentFramework.Copies.Steps.words(%{ms: 900, step: :reset, took: [head: 41, list: 9]})
      "timeout in reset; head 41 ms, list 9 ms"
      iex> CodingAgentFramework.Copies.Steps.words(%{ms: 900, step: :trees, took: []})
      "timeout in trees"
  """
  @spec words(map) :: String.t()
  def words(%{step: step, took: []}), do: "timeout in #{step}"

  def words(%{step: step, took: took}),
    do:
      "timeout in #{step}; " <> Enum.map_join(took, ", ", fn {name, ms} -> "#{name} #{ms} ms" end)

  defp noted(steps, name, began), do: %{steps | took: steps.took ++ [{name, clock() - began}]}
  defp clock, do: System.monotonic_time(:millisecond)
end
