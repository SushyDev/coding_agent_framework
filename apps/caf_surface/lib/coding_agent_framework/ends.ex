defmodule CodingAgentFramework.Ends do
  @moduledoc """
  The owner's end of each agent that ended, in a process of its own: `tokens` is handed the
  names and removes their tool tokens (`MCP.tidy/2`, F-988). Then `act` (the app's call of
  `Services.owner_ended/3`) ends the services each owns, which waits on hosts, and a cue runs in
  the part that sends it, so the cue only hands the ids on. Then `sweep` (the app's call of
  `Sessions.sweep/3`) is handed the names, so each one's worktree is removed once no one needs
  it and its main released it (F-311, F-640): after its services ended, so a service it owned no
  longer keeps the tree.

  `ended` is a function of `:all`, a list of agent row ids (`Sessions`' cue), `{:names, names}` or `{:host, host}` (the
  cue of agents on a host). It answers the names of the agents among them that have ended
  (`HostSeats.ended_names/3`). At its start it acts on every agent that has ended,
  since a cue sent while it was down is lost; `owner_ended/3` takes nothing from an owner with
  no running service, so acting twice on one end does nothing more, and a sweep of a tree
  already removed finds it unlisted and writes nothing. That start is the tree's, so the sweep
  at the tree's start is this one.

  A node runs it too, for the tokens alone: `ended` answers the agents whose run is over there
  (`Sessions.Agents.stopped_names/2`), and `act` and `sweep` do nothing.

      {:ok, ends} = Ends.start_link(ended: &ended/1, tokens: &tidy_tokens/1, act: &Services.owner_ended(services, &1),
        sweep: &Sessions.sweep(sessions, &1))
      Ends.cue(ends, %{topic: "sessions:ws", ids: [4]})
  """

  use GenServer

  @doc "Starts it. Options: `ended:`, `tokens:`, `act:` and `sweep:`, as the module's doc says."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

  @doc """
  Hands it a `sessions:` or `host_agents:` cue. The ids of the second are names, and with none it is about all agents of
  that host. Answers `:ok` at once.
  """
  @spec cue(GenServer.server(), map) :: :ok
  def cue(ends, %{topic: "host_agents:" <> _, ids: names}),
    do: GenServer.cast(ends, {:ended, {:names, names}})

  def cue(ends, %{topic: "host_agents:" <> host}),
    do: GenServer.cast(ends, {:ended, {:host, host}})

  def cue(ends, %{ids: ids}) when is_list(ids), do: GenServer.cast(ends, {:ended, ids})
  def cue(_ends, _cue), do: :ok

  @doc "What it reads, for `Cues`: the cues of the agents here and on hosts."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(sessions host_agents), cue: &cue/2}

  @impl true
  def init(%{ended: _, tokens: _, act: _, sweep: _} = s),
    do: {:ok, s, {:continue, {:ended, :all}}}

  @impl true
  def handle_continue(ids, s), do: handle_cast(ids, s)

  @impl true
  def handle_cast({:ended, ids}, s) do
    names = s.ended.(ids)
    if names != [], do: s.tokens.(names)
    for name <- names, do: s.act.(name)
    if names != [], do: s.sweep.(names)
    {:noreply, s}
  end
end
