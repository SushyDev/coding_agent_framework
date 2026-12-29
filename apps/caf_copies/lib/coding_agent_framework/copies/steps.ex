defmodule CodingAgentFramework.Copies.Steps do
  @moduledoc """
  The steps of one sync under its one bound (F-1009). Each step runs in turn and gets what is left
  of the bound. A step that is cut at the bound is named in the reason, with how long each step
  before it took, so a refusal says where the time went. A step sent to the host goes through
  `host/3`, which sends nothing once the bound has passed. Pure but for the clock.

      steps = Steps.start(60_000, reaper: reaper)
      {:ok, _, steps} = Steps.host(steps, :push, fn opts -> push(opts) end)
      Steps.host(steps, :reset, fn opts -> reset(opts) end)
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
  A timeout may come with more than its `ms`, as the send's does (`Copies.Ends`), and keeps it.

      iex> alias CodingAgentFramework.Copies.Steps
      iex> steps = Steps.start(1_000, [])
      iex> {:ok, "a", %{took: [head: _]}} = Steps.run(steps, :head, fn _opts -> {:ok, "a"} end)
      iex> Steps.run(steps, :push, fn _opts -> {:cut, {:timeout, 900}} end)
      {:cut, {:timeout, %{ms: 900, step: :push, took: []}}}
      iex> Steps.run(steps, :send, fn _opts -> {:cut, {:timeout, %{ms: 9, ends: %{}}}} end)
      {:cut, {:timeout, %{ms: 9, step: :send, took: [], ends: %{}}}}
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

  @doc """
  Runs a step that is sent to the host, as `run/3` does, but only while the bound has time left
  (F-1012). With none, nothing is sent and the answer is a timeout of 0 ms. It is `:free`: each
  step before it answered, so no host side of the sync is left to take the copy's lock. A step
  sent then could still take it after the turn is given back.

      iex> alias CodingAgentFramework.Copies.Steps
      iex> steps = %{Steps.start(1_000, []) | took: [head: 1_200]}
      iex> late = %{steps | deadline: steps.deadline - 1_000}
      iex> Steps.host(late, :push, fn _opts -> raise "sent" end)
      {:free, {:timeout, %{ms: 0, step: :push, took: [head: 1_200]}}}
  """
  @spec host(t, atom, (keyword -> term)) :: {:ok, term, t} | term
  def host(steps, name, fun) do
    if clock() < steps.deadline,
      do: run(steps, name, fun),
      else: {:free, {:timeout, %{ms: 0, step: name, took: steps.took}}}
  end

  # The timeout may be the innermost of nested pairs, as a local read's is:
  # `{:refused, {:index, {:unknown, {:timeout, ms}}}}`.
  defp named({:timeout, ms}, at) when is_integer(ms), do: {:timeout, Map.put(at, :ms, ms)}
  defp named({:timeout, %{ms: _} = had}, at), do: {:timeout, Map.merge(at, had)}
  defp named({kind, why}, at), do: {kind, named(why, at)}
  defp named(why, _at), do: why

  @doc """
  A named timeout as the words of a log line.

      iex> CodingAgentFramework.Copies.Steps.words(%{ms: 900, step: :reset, took: [head: 41, list: 9]})
      "timeout in reset; head 41 ms, list 9 ms"
      iex> CodingAgentFramework.Copies.Steps.words(%{ms: 900, step: :trees, took: []})
      "timeout in trees"
      iex> ends = %{here: "load 9.10: ended", host: "no_answer"}
      iex> CodingAgentFramework.Copies.Steps.words(%{ms: 9, step: :send, took: [list: 9], ends: ends})
      "timeout in send; list 9 ms; here load 9.10: ended; host no_answer"
  """
  @spec words(map) :: String.t()
  def words(%{ends: %{here: here, host: host}} = named),
    do: words(Map.delete(named, :ends)) <> "; here #{here}; host #{host}"

  def words(%{step: step, took: []}), do: "timeout in #{step}"

  def words(%{step: step, took: took}),
    do:
      "timeout in #{step}; " <> Enum.map_join(took, ", ", fn {name, ms} -> "#{name} #{ms} ms" end)

  defp noted(steps, name, began), do: %{steps | took: steps.took ++ [{name, clock() - began}]}
  defp clock, do: System.monotonic_time(:millisecond)
end
