defmodule CodingAgentFramework.Runs.NodeOwn do
  @moduledoc """
  The checker of `kill_own` on a node (F-891, unit 10g), as `CodingAgentFramework.MCP` takes it in `own:`. A pid goes to
  `CodingAgentFramework.Own` as it is. **A run** is ended by its wrapper: `Own` signals that process, and the run ends as
  after any other stop (rules 8 and 9 of `model/tla/HostLog.tla`). So it works at each stage, and with the link down.

  - The run is an open one of this node, named by its id, by `run-<id>` or by its job. Its row has the wrapper's pid and
    start time. One that is over, or whose process is gone, is refused `{:no_run, id}`, and nothing is signaled.
  - The process must be the caller's: `Own` proves it as it does for a pid, and reads that its start time is the row's.
    The agent's name in the row was typed, so it proves nothing.
  - The answer is a pid's with `run`. For a run on another host whose wrapper is gone, `job` says what comes next. This
    node does not know when that job ended. A wrapper that is still there promises nothing, so there is no `job`.
  - A run takes `:term` alone, as in `Own`.

  `own:` is `{CodingAgentFramework.Own, own}`, and `runs:` a function that answers the `NodeAsker`'s pid or nil.

      own = {NodeOwn, %{own: {Own, own}, runs: fn -> asker end}}
      #=> kill_own(run_id: "run-toolu_1"): {:ok, %{run: "run-toolu_1", pid: 4242, signal: :term, sent: true,
      #     gone: true, job: "will be asked to end"}}
  """

  alias CodingAgentFramework.Runs.{NodeAsker, NodeRuns}

  @type t :: %{own: {module, term}, runs: (-> pid | nil)}

  @doc "Proves `target` the caller's, as `CodingAgentFramework.Own.prove/3` does. A run's proof is its wrapper's."
  @spec prove(t, String.t(), term) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def prove(%{own: {mod, own}, runs: runs}, caller, {:run, id}) do
    with asker when is_pid(asker) <- runs.(),
         {:ok, row, linked?} <- NodeAsker.open(asker, id),
         {:ok, proof} <- mod.prove(own, caller, {:pid, String.to_integer(row.pid)}),
         # After the proof, which has a start time of its own: so both are of the row's process.
         {:ok, ^caller} <- mod.owner(own, NodeRuns.process(row)) do
      {:ok, Map.merge(proof, %{run: id, job: if(row.size == nil, do: row.job), linked: linked?})}
    else
      nil -> {:unknown, :no_asker}
      {:ok, _another} -> {:refused, :not_own}
      # It went since the row was read.
      {:refused, why} when why in [:no_process, :no_owner] -> {:refused, {:no_run, id}}
      no -> no
    end
  end

  def prove(%{own: {mod, own}}, caller, target), do: mod.prove(own, caller, target)

  @doc "Sends `signal` to what `proof` names, as `CodingAgentFramework.Own.signal/3` does."
  @spec signal(t, map, :term | :kill) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def signal(%{own: {mod, own}}, %{run: run} = proof, :term) do
    with {:ok, answer} <- mod.signal(own, proof, :term),
         do: {:ok, answer |> Map.put(:run, run) |> Map.merge(next(answer, proof))}
  end

  def signal(_at, %{run: _}, _signal), do: {:refused, {:bad, :signal}}
  def signal(%{own: {mod, own}}, proof, signal), do: mod.signal(own, proof, signal)

  defp next(%{gone: true}, %{job: job, linked: linked?}) when job != nil do
    %{
      job:
        if(linked?,
          do: "will be asked to end",
          else: "will be asked to end once the link is back"
        )
    }
  end

  defp next(_there, _proof), do: %{}
end
