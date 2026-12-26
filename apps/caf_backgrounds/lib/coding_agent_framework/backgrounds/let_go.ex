defmodule CodingAgentFramework.Backgrounds.LetGo do
  @moduledoc """
  Lets go on what a cut had stopped when the framework went down (F-888,
  `model/tla/ScriptCut.tla`'s `Recover`).

  A cut (`Backgrounds.Cut`) stops a command where it stands, and until it is decided the command
  is not to be ended. If the framework goes down then, nothing else lets it go on. So this part
  starts before all slower ones. At its start it sends SIGCONT to each process of each command
  whose row says `stilling`, once, by pid and start time.

  It is done before its `start_link/1` answers, so before `Backgrounds` can take a new cut. A
  signal is bounded by the holder's `timeout:`. It writes nothing: `Backgrounds` finds the same
  rows at its own start, sends SIGCONT again and settles them. What it could not reach it logs, and
  the start goes on. A row that says `cut` is left: that command is to be ended.

      LetGo.start_link(db: "caf.db", host: "ws", programs: programs, holder: holder)
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Backgrounds.{Cut, Stop, Table}
  alias CodingAgentFramework.Holder

  @doc """
  Starts the part. Options: `db:` (the file of the table `backgrounds`), `host:`, `programs:` and
  `holder:` (the host's).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    host = Keyword.fetch!(opts, :host)

    with {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         {:ok, procs} <-
           Holder.Process.new(Keyword.fetch!(opts, :programs), Keyword.fetch!(opts, :holder)) do
      for %{stop: "stilling"} = row <- Table.open_rows(db, host), do: let_go(procs, row)
    else
      {_, why} -> Logger.warning("caf: no stopped command could be let go on: #{inspect(why)}")
    end

    {:ok, nil, :hibernate}
  end

  defp let_go(procs, row) do
    {stored, _clients} = Stop.stored(row.stop_found)

    case Cut.let_go(%{procs: procs, stored: stored, poll: 0, still: 0}, :restarted) do
      {:refused, {:works, :restarted}} ->
        :ok

      {:unknown, {:still, why}} ->
        Logger.warning(
          "caf: background command #{row.task} of #{row.agent} may stand still: #{inspect(why)}"
        )
    end
  end
end
