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
  `:here`: what was fetched is the commit or contains it. `{:waits, why, asked?}`: a fetch is to come, or
  none can; `why` is what the seat's row is stuck at, `:not_fetched`, or why nothing could be read.
  `asked?` says whether a fetch was asked for this call, and the next look gets that word.
  `{:rewritten, now}`: a fetch that began after the call brought `now`, which does not contain it.
  """
  @type answer :: :here | {:waits, term, boolean} | {:rewritten, String.t()}

  @typedoc """
  Where the newest commit of a start is. `:here` has the ref in this host's repository. `:there`: it was not
  fetched yet, and `stuck` is the row's word on the last try that failed, or nil. `:lost`: the host answered and
  does not have it. `before` is the commit fetched before that, which is still at `ref`, or nil.
  """
  @type where ::
          {:here, %{commit: String.t(), ref: String.t()}}
          | {:there, stuck :: String.t() | nil}
          | {:lost, %{before: String.t() | nil, ref: String.t()}}

  @doc "Where the newest commit of start `id` is, or nil when no agent ever ran for it. It asks no host and runs no git."
  @spec newest(Store.db(), pos_integer) :: where | nil
  def newest(db, id) do
    with %{run_n: n} = row when n != nil <- HostSeats.get(db, id) do
      start = Starts.get(db, id)
      ref = HostGit.ref(start)

      cond do
        not HostSeats.fetched?(db, row, start) -> {:there, row.stuck}
        start.lost -> {:lost, %{before: start.tip, ref: ref}}
        start.tip == nil -> {:there, row.stuck}
        true -> {:here, %{commit: start.tip, ref: ref}}
      end
    else
      _never_ran -> nil
    end
  end

  @doc """
  Looks for `commit` of `agent`'s branch on `host`. A branch that went on still has it.

  With `asked?` false a fetch is asked for, unless the commit is seen to be here. Where there is no start or
  no `place:`, none can be asked for.
  It begins after this call, so what it brings settles the question.

  Options, all required: `place:`, a function of a host and a project's name that answers `{:ok, at}`
  (of `t:CodingAgentFramework.HostGit.at/0` only `local` and `project` are read) or why there is none; `look:`, a function of a host that begins
  a pass (`HostSeats.Moves.look/2`); and `timeout:`, the bound of the git here.
  """
  @spec look(Store.db(), String.t(), String.t(), String.t(), boolean, keyword) :: answer
  def look(db, host, agent, commit, asked?, opts) do
    with %{} = row <- HostSeats.newest(db, host, agent) || :no_start,
         {:ok, at} <- Keyword.fetch!(opts, :place).(host, row.project) do
      has = &HostGit.has(at, &1, commit, timeout: Keyword.fetch!(opts, :timeout))

      # A git that can't be read now does not say that the commit is here, so a fetch is asked for then too.
      if not asked? and has.(Starts.get(db, row.id)) == {:ok, true} do
        :here
      else
        unless asked? do
          {:ok, _} = Starts.wanted(db, row.id)
          Keyword.fetch!(opts, :look).(host)
        end

        judge(db, row.id, has)
      end
    else
      why -> {:waits, why, asked?}
    end
  end

  # What is due is read before what was fetched, as a pass writes them the other way round. So a
  # fetch that is over here is one whose commit is read below.
  defp judge(db, id, has) do
    due = HostSeats.due(db, id)
    start = Starts.get(db, id)

    # A fetch was asked for before each of these answers.
    case has.(start) do
      {:ok, true} ->
        :here

      {:ok, false} ->
        if match?({:fetch, _, _}, due) or start.lost or start.got == nil,
          do: {:waits, why(HostSeats.get(db, id)), true},
          else: {:rewritten, start.got}

      unread ->
        {:waits, unread, true}
    end
  end

  defp why(%{stuck: nil}), do: :not_fetched
  defp why(%{stuck: stuck}), do: JSON.decode!(stuck)
end
