defmodule CodingAgentFramework.Mover.Check do
  @moduledoc ~S"""
  Asks the app's account check once, within a bound (F-849, `Move.tla`'s `check`).

  The app may refuse an account a move or a refresh would start a main session on, for a reason
  only the app can read. The tree hands the `Mover` that check as a function of a request (see
  `ask/3`), and the `Mover` asks it through `ask/3` before the old process is stopped.

  Every answer other than `:ok` is a refusal, each with its own reason, so a broken check is
  never read as a yes and never asked again in a loop:

  - `{:app, reason}`: the check answered `{:refused, reason}`;
  - `{:raised, message}`: it raised or threw;
  - `{:exit, reason}`: it exited, or its process ended without an answer;
  - `{:timeout, ms}`: it gave no answer within the bound, and its process is killed;
  - `{:bad_answer, answer}`: it answered anything else.
  """

  @typedoc "What the `Mover` gives the check: see `ask/3`."
  @type request :: %{
          account: String.t(),
          config_dir: String.t(),
          agent: String.t(),
          act: :move | :refresh | :switch,
          program: %{release: String.t() | nil, model: String.t() | nil}
        }

  @doc """
  Asks `check` with `request` in a process of its own and waits at most `bound` ms. The caller
  is never linked to that process, so a check that crashes cannot end the caller, and one past
  its bound is killed. Answers `:ok` or `{:refused, why}`, `why` as the module doc names it.

      iex> alias CodingAgentFramework.Mover.Check
      iex> Check.ask(fn _ -> :ok end, %{account: "work"}, 1_000)
      :ok
      iex> Check.ask(fn _ -> {:refused, "lacks a feature"} end, %{}, 1_000)
      {:refused, {:app, "lacks a feature"}}
      iex> Check.ask(fn _ -> raise "no sign" end, %{}, 1_000)
      {:refused, {:raised, "no sign"}}
      iex> Check.ask(fn _ -> true end, %{}, 1_000)
      {:refused, {:bad_answer, true}}
  """
  @spec ask((request -> term), map, pos_integer) :: :ok | {:refused, term}
  def ask(check, request, bound) when is_function(check, 1) and is_integer(bound) and bound > 0 do
    parent = self()
    ref = make_ref()
    {pid, monitor} = spawn_monitor(fn -> send(parent, {ref, answer(check, request)}) end)

    receive do
      {^ref, answer} ->
        Process.demonitor(monitor, [:flush])
        answer

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:refused, {:exit, reason}}
    after
      bound ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        # An answer that came between the bound and the kill is dropped: the bound decides.
        receive do
          {^ref, _late} -> :ok
        after
          0 -> :ok
        end

        {:refused, {:timeout, bound}}
    end
  end

  defp answer(check, request) do
    case check.(request) do
      :ok -> :ok
      {:refused, reason} -> {:refused, {:app, reason}}
      other -> {:refused, {:bad_answer, other}}
    end
  rescue
    e -> {:refused, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:refused, {:exit, reason}}
    :throw, value -> {:refused, {:raised, "throw: " <> inspect(value)}}
  end
end
