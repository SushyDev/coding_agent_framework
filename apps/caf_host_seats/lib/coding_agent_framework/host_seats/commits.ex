defmodule CodingAgentFramework.HostSeats.Commits do
  @moduledoc """
  Whether the commit that a call from another host is about is here (F-891, unit 8;
  `model/tla/HostCall.tla`, `Fetch`). A tool that lands or proves gets that commit, and reads it from this
  host's repository. No process: `CodingAgentFramework.MCP.HostCaller` asks at each cue, in the call's own
  process, and says how long it waits.
  """

  alias CodingAgentFramework.{HostGit, HostSeats, Store}
  alias CodingAgentFramework.HostGit.Starts

  @typedoc """
  `:here`: what was fetched is the commit or contains it. `{:waits, why}`: a fetch is to come, or it
  can't bring the branch; `why` is what the seat's row is stuck at, or `:not_fetched`.
  `{:rewritten, now}`: a fetch that began after the call brought `now`, which does not contain it.
  """
  @type answer :: :here | {:waits, term} | {:rewritten, String.t()}

  @doc """
  Looks for `commit` of `agent`'s branch on `host`. A branch that went on still has it.

  With `asked?` false, the first look for a call, a fetch is asked for when the commit is not here yet.
  It begins after this call, so what it brings settles the question.

  Options, all required: `place:`, a function of a host and a project's name that answers `{:ok, at}`
  (`t:CodingAgentFramework.HostGit.at/0`) or why there is none; `look:`, a function of a host that begins
  a pass (`HostSeats.Moves.look/2`); and `timeout:`, the bound of the git here.
  """
  @spec look(Store.db(), String.t(), String.t(), String.t(), boolean, keyword) :: answer
  def look(db, host, agent, commit, asked?, opts) do
    with %{} = row <- HostSeats.newest(db, host, agent) || {:waits, :no_start},
         {:ok, at} <- Keyword.fetch!(opts, :place).(host, row.project) do
      has = &HostGit.has(at, &1, commit, timeout: Keyword.fetch!(opts, :timeout))

      with {:ok, false} <- if(asked?, do: {:ok, false}, else: has.(Starts.get(db, row.id))) do
        unless asked? do
          {:ok, _} = Starts.wanted(db, row.id)
          Keyword.fetch!(opts, :look).(host)
        end

        judge(db, row.id, has)
      end
      |> said()
    else
      {:waits, _} = waits -> waits
      no_place -> {:waits, no_place}
    end
  end

  # What is due is read before what was fetched, as a pass writes them the other way round. So a
  # fetch that is over here is one whose commit is read below.
  defp judge(db, id, has) do
    due = HostSeats.due(db, id)
    start = Starts.get(db, id)

    with {:ok, false} <- has.(start) do
      if match?({:fetch, _, _}, due) or start.lost or start.got == nil,
        do: {:waits, why(HostSeats.get(db, id))},
        else: {:rewritten, start.got}
    end
  end

  defp why(%{stuck: nil}), do: :not_fetched
  defp why(%{stuck: stuck}), do: JSON.decode!(stuck)

  defp said({:ok, true}), do: :here
  defp said({:unknown, _} = why), do: {:waits, why}
  defp said(answer), do: answer
end
