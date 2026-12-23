defmodule CodingAgentFramework.Reconnects do
  @moduledoc """
  Connects each interactive agent's MCP clients again after the endpoint's listener started
  (F-720, F-720b, `Reconnect.tla`). Claude Code's HTTP MCP client tries a refused server a few
  times, then a few more times in the background, and then gives it up: nothing but `/mcp
  reconnect` typed in its session brings the tools back. A restart of the app under load can
  outlast those tries.

  The part starts after `mcp_http`, last in the tree, so every start of the listener starts it
  again. The endpoint cannot tell a failed client from a quiet one (a failed client sends
  nothing), so at its start every live interactive agent (`live`) is due, once: a claim of act
  `reconnect_mcp` by `actor`, in a state of this start's own. At each cue, and at each
  `interval` while any agent is due, it tries the due agents, at most `at_once` at a time, each
  in a process of its own: `reconnect` (the app's call of `Mailbox.reconnect_mcp/4` with
  `:all`) types only into an idle turn with an empty box, read in the step that types. `all`
  tries only the servers that are not connected, so it cuts no call open on a connected one.

  A refusal of the turn, the screen or a row due first typed nothing: the agent stays due, its
  claim open, and is tried at the next cue or interval. Any other answer settles the claim and
  the agent is no longer due, so an unknown one is never typed again by this start:
  `:reconnected` and `:none_needed` are `verified`, `:failed` is `failed` `:not_connected`, a
  release with no wording of the command is `failed` `{:unknown_command, _}` with nothing
  typed, as `Acts.answered/4` reads the rest. A try that crashes, or runs past `bound` ms and is
  killed, may have typed: it is `unknown`. An agent no longer live is settled `failed`,
  `:not_live`. A claim this part's previous start left open, cut by its stop, is closed
  `interrupted` at its start (`Acts.interrupt/2`). Its tries are linked to it, so they end
  with it.

      {:ok, reconnects} = Reconnects.start_link(live: &live/0, acts: acts,
        actor: "reconnects:laptop", interval: 2_000,
        reconnect: &Mailbox.reconnect_mcp(mailbox, &1, :all))
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Acts

  @act "reconnect_mcp"
  # A refusal that typed nothing: the try comes again at the next cue or interval.
  @again [:turn, :screen]
  # Every try reads a screen, and the Inlet types for all of its host's sessions in one queue,
  # so more tries at once only wait there. Two, so one agent whose turn never goes idle holds
  # up no other.
  @at_once 2
  # Past `Mailbox.reconnect_mcp/4`'s own bound (25 000 ms by default), so its answer comes
  # first and the kill is only for a try that hangs.
  @bound 60_000

  @doc """
  Starts it. Options: `live:` (a function of no argument that answers the names of the live
  interactive agents), `reconnect:` (a function of a name that answers as
  `Mailbox.reconnect_mcp/4`), `acts:`, `actor:`, `interval:` (ms), `at_once:` (tries at a
  time, #{@at_once} by default) and `bound:` (ms a try may run, #{@bound} by default).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

  @doc "Hands it a cue: the due agents are tried. Answers `:ok` at once."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(reconnects, _cue), do: GenServer.cast(reconnects, :try)

  @doc "What it reads, for `Cues`: an agent row's change, and a waiter that holds an idle turn."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(sessions intake:*:*:waiters), cue: &cue/2}

  @doc """
  The agents due, each with its claim's id, and the agents with a try under way.

      Reconnects.due(reconnects)
      #=> {:ok, %{due: %{"app-main" => 12}, trying: ["app-main"]}}
  """
  @spec due(GenServer.server()) :: {:ok, %{due: %{String.t() => term}, trying: [String.t()]}}
  def due(reconnects), do: GenServer.call(reconnects, :due, 5_000)

  @impl true
  def init(%{live: _, reconnect: _, acts: _, actor: _, interval: _} = opts) do
    # A try's end comes as its exit, and a crashed one must not end the part.
    Process.flag(:trap_exit, true)
    state = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

    s = %{
      state: "start:" <> state,
      at_once: Map.get(opts, :at_once, @at_once),
      bound: Map.get(opts, :bound, @bound),
      due: %{},
      tries: %{},
      waits: MapSet.new(),
      timer: nil
    }

    # The claims are read and written after init, so a start holds up no part after it.
    {:ok, Map.merge(opts, s), {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, s) do
    {:ok, _} = Acts.interrupt(s.acts, s.actor)

    due =
      for name <- s.live.(), reduce: %{} do
        due ->
          case Acts.claim(s.acts, s.actor, name, s.state, @act) do
            {:ok, id} -> Map.put(due, name, id)
            _ -> due
          end
      end

    {:noreply, tries(%{s | due: due})}
  end

  @impl true
  def handle_cast(:try, s), do: {:noreply, tries(%{s | waits: MapSet.new()})}

  @impl true
  def handle_call(:due, _from, s),
    do: {:reply, {:ok, %{due: s.due, trying: Enum.map(Map.values(s.tries), & &1.name)}}, s}

  @impl true
  def handle_info(:tick, s), do: {:noreply, tries(%{s | timer: nil, waits: MapSet.new()})}

  def handle_info({:bound, pid}, s) when is_map_key(s.tries, pid) do
    Process.exit(pid, :kill)
    {:noreply, put_in(s.tries[pid].over, true)}
  end

  def handle_info({:EXIT, pid, reason}, s) when is_map_key(s.tries, pid) do
    {try, tries} = Map.pop(s.tries, pid)
    Process.cancel_timer(try.timer)
    s = %{s | tries: tries}

    case Map.fetch(s.due, try.name) do
      {:ok, id} ->
        answer = answer(try, reason, s.bound)

        if again?(answer) do
          {:noreply, tries(%{s | waits: MapSet.put(s.waits, try.name)})}
        else
          settle(s.acts, id, answer)
          {:noreply, tries(%{s | due: Map.delete(s.due, try.name)})}
        end

      # Settled `:not_live` while its try ran: that try's answer is not its claim's.
      :error ->
        {:noreply, tries(s)}
    end
  end

  def handle_info(_message, s), do: {:noreply, s}

  defp answer(_try, {:try, answer}, _bound), do: answer
  defp answer(%{over: true}, _killed, bound), do: {:unknown, {:bound, bound}}

  defp answer(try, reason, _bound) do
    Logger.error("Reconnects: the try for #{try.name} ended: #{inspect(reason)}")
    {:unknown, {:try_down, reason}}
  end

  defp again?({:refused, {kind, _}}) when kind in @again, do: true
  defp again?({:refused, :message_due}), do: true
  # The pass ended the waiter's hold but the turn never read idle: nothing typed.
  defp again?({:unknown, {:held, _}}), do: true
  defp again?(_), do: false

  # The line gave counts of servers still not connected: the command ran, and failed.
  defp settle(acts, id, {:ok, %{done: :failed}} = answer),
    do: Acts.settle(acts, id, :failed, reason: :not_connected, answer: answer, acted: true)

  # Kept, so the row tells `none_needed` from `reconnected`.
  defp settle(acts, id, {:ok, _} = answer),
    do: Acts.settle(acts, id, :verified, answer: answer, acted: true)

  defp settle(acts, id, answer), do: Acts.answered(acts, id, answer)

  defp tries(s) do
    live = MapSet.new(s.live.())
    {gone, due} = Map.split_with(s.due, fn {name, _} -> not MapSet.member?(live, name) end)

    for {_name, id} <- gone,
        do: Acts.settle(s.acts, id, :failed, reason: :not_live)

    trying = MapSet.new(Map.values(s.tries), & &1.name)

    tries =
      due
      |> Map.keys()
      |> Enum.reject(&(MapSet.member?(trying, &1) or MapSet.member?(s.waits, &1)))
      |> Enum.take(max(s.at_once - map_size(s.tries), 0))
      |> Enum.reduce(s.tries, fn name, tries ->
        reconnect = s.reconnect
        pid = spawn_link(fn -> exit({:try, reconnect.(name)}) end)
        timer = Process.send_after(self(), {:bound, pid}, s.bound)
        Map.put(tries, pid, %{name: name, timer: timer, over: false})
      end)

    tick(%{s | due: due, tries: tries})
  end

  # Read again at the interval while an agent is due with no try under way.
  defp tick(%{timer: nil} = s) do
    if map_size(s.due) > map_size(s.tries),
      do: %{s | timer: Process.send_after(self(), :tick, s.interval)},
      else: s
  end

  defp tick(s), do: s
end
