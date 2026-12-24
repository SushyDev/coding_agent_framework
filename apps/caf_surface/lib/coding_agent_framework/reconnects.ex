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
  `interval` while anything is left to do, it tries the due agents, at most `at_once` at a
  time and the least recently tried first, each in a process of its own: `reconnect` (the
  app's call of `Mailbox.reconnect_mcp/4` with `:all`) types only into an idle turn with an
  empty box, read in the step that types. `all` tries only the servers that are not
  connected, so it cuts no call open on a connected one.

  A refusal of the turn, the screen or a row due first typed nothing: the agent stays due, its
  claim open, and rests `rest` ms, whatever cues come, before it is tried again. Any other
  answer settles the claim and the agent is no longer due, so an unknown one is never typed
  again by this start: `:reconnected` and `:none_needed` are `verified`, `:failed` is `failed`
  `:not_connected`, a release with no wording of the command is `failed` `{:unknown_command,
  _}` with nothing typed, as `Acts.answered/4` reads the rest. A try that crashes, or runs
  past `bound` ms and is killed, may have typed: it is `unknown`. An agent no longer live is
  settled `failed`, `:not_live`. Its tries are linked to it, so they end with it.

  No answer of `Acts` and no failed read of `live` ends the part: what the store did not take
  is kept and written again at the interval. That is the start's own step (the claims the
  previous start left open, cut by its stop, closed `interrupted` by `Acts.interrupt/2`, then
  `live` read), each claim until `Acts` takes it or says it exists already, and each settle,
  with no second try for it. The first wait of the start's step is logged.

      {:ok, reconnects} = Reconnects.start_link(live: &live/0, acts: acts,
        actor: "reconnects:laptop", interval: 2_000,
        reconnect: &Mailbox.reconnect_mcp(mailbox, &1, :all))
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Acts
  alias CodingAgentFramework.Store.Queued

  @act "reconnect_mcp"
  # A refusal that typed nothing: the try comes again after the agent's rest.
  @again [:turn, :screen]
  # Every try reads a screen, and the Inlet types for all of its host's sessions in one queue,
  # so more tries at once only wait there. Two, so one agent whose turn never goes idle holds
  # up no other.
  @at_once 2
  # Past `Mailbox.reconnect_mcp/4`'s own bound (25 000 ms by default), so its answer comes
  # first and the kill is only for a try that hangs.
  @bound 60_000
  # `sessions` cues come often and a turn can run an hour: a busy agent costs a pass of its
  # waiter and a screen read at most this often. Not measured.
  @rest 30_000

  @doc """
  Starts it. Options: `live:` (a function of no argument that answers the names of the live
  interactive agents), `reconnect:` (a function of a name that answers as
  `Mailbox.reconnect_mcp/4`), `acts:`, `actor:`, `interval:` (ms), `at_once:` (tries at a
  time, #{@at_once} by default), `bound:` (ms a try may run, #{@bound} by default) and `rest:`
  (ms a refused agent waits, #{@rest} by default).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

  @doc "Hands it a cue: the due agents not resting are tried. Answers `:ok` at once."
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
      rest: Map.get(opts, :rest, @rest),
      # The start's step: `:interrupt`, then `:live`, then `:done`.
      step: :interrupt,
      logged: false,
      to_claim: [],
      due: %{},
      # Settles the store did not take, written again at the interval.
      unsettled: [],
      tries: %{},
      resting: %{},
      tried: %{},
      timer: nil
    }

    # The store is read and written after init, so a start holds up no part after it.
    {:ok, Map.merge(opts, s), {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, s), do: {:noreply, pass(s)}

  @impl true
  # F-860 (`CueMerge.tla`): a pass reads the live agents afresh, so it answers every cue
  # queued before it. One that could not read is brought again by its tick.
  def handle_cast(:try, s) do
    Queued.take({:"$gen_cast", :try})
    {:noreply, pass(s)}
  end

  @impl true
  def handle_call(:due, _from, s),
    do: {:reply, {:ok, %{due: s.due, trying: Enum.map(Map.values(s.tries), & &1.name)}}, s}

  @impl true
  def handle_info(:tick, s), do: {:noreply, pass(%{s | timer: nil})}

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
          {:noreply, pass(put_in(s.resting[try.name], now() + s.rest))}
        else
          {:noreply, pass(record(%{s | due: Map.delete(s.due, try.name)}, id, answer))}
        end

      # Settled `:not_live` while its try ran: that try's answer is not its claim's.
      :error ->
        {:noreply, pass(s)}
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

  # One pass: the start's step until done, then the settles and claims left, the agents gone,
  # and the tries. A failed read of `live` leaves everything for the next pass.
  defp pass(s) do
    s = start(s)

    with :done <- s.step, {:ok, live} <- live(s) do
      s |> settles() |> claims(live) |> gone(live) |> tries()
    else
      _ -> s
    end
    |> tick()
  end

  defp start(%{step: :interrupt} = s) do
    case Acts.interrupt(s.acts, s.actor) do
      {:ok, _} -> start(%{s | step: :live})
      other -> waits(s, {:interrupt, other})
    end
  end

  defp start(%{step: :live} = s) do
    case live(s) do
      {:ok, live} -> %{s | step: :done, to_claim: Enum.sort(MapSet.to_list(live))}
      other -> waits(s, other)
    end
  end

  defp start(s), do: s

  defp waits(%{logged: true} = s, _why), do: s

  defp waits(s, why) do
    Logger.warning("Reconnects: the start's step waits for the interval: #{inspect(why)}")
    %{s | logged: true}
  end

  defp live(s) do
    {:ok, MapSet.new(s.live.())}
  catch
    kind, reason -> {:failed, {kind, reason}}
  end

  defp settles(s) do
    Enum.reduce(s.unsettled, %{s | unsettled: []}, fn {id, how}, s -> record(s, id, how) end)
  end

  # Writes a settle; one the store did not take is kept for the next pass.
  defp record(s, id, how) do
    case write(s.acts, id, how) do
      {:unknown, _} -> %{s | unsettled: s.unsettled ++ [{id, how}]}
      _ -> s
    end
  end

  defp write(acts, id, :not_live), do: Acts.settle(acts, id, :failed, reason: :not_live)

  # The line gave counts of servers still not connected: the command ran, and failed.
  defp write(acts, id, {:ok, %{done: :failed}} = answer),
    do: Acts.settle(acts, id, :failed, reason: :not_connected, answer: answer, acted: true)

  # Kept, so the row tells `none_needed` from `reconnected`.
  defp write(acts, id, {:ok, _} = answer),
    do: Acts.settle(acts, id, :verified, answer: answer, acted: true)

  defp write(acts, id, answer), do: Acts.answered(acts, id, answer)

  # A claim not taken is asked again at the next pass; only one that exists already ends it.
  defp claims(s, live) do
    {due, left} =
      for name <- s.to_claim, MapSet.member?(live, name), reduce: {s.due, []} do
        {due, left} ->
          case Acts.claim(s.acts, s.actor, name, s.state, @act) do
            {:ok, id} -> {Map.put(due, name, id), left}
            {:refused, {kind, _}} when kind in [:already_claimed, :claimed] -> {due, left}
            _ -> {due, [name | left]}
          end
      end

    %{s | due: due, to_claim: Enum.reverse(left)}
  end

  defp gone(s, live) do
    {gone, due} = Map.split_with(s.due, fn {name, _} -> not MapSet.member?(live, name) end)
    Enum.reduce(gone, %{s | due: due}, fn {_name, id}, s -> record(s, id, :not_live) end)
  end

  defp tries(s) do
    at = now()
    trying = MapSet.new(Map.values(s.tries), & &1.name)

    s.due
    |> Map.keys()
    |> Enum.reject(&(MapSet.member?(trying, &1) or Map.get(s.resting, &1, at) > at))
    # The least recently tried first, so two agents in long turns hold up no third.
    |> Enum.sort_by(&{Map.has_key?(s.tried, &1), Map.get(s.tried, &1, 0), &1})
    |> Enum.take(max(s.at_once - map_size(s.tries), 0))
    |> Enum.reduce(s, fn name, s ->
      reconnect = s.reconnect
      pid = spawn_link(fn -> exit({:try, reconnect.(name)}) end)
      timer = Process.send_after(self(), {:bound, pid}, s.bound)
      try = %{name: name, timer: timer, over: false}
      %{s | tries: Map.put(s.tries, pid, try), tried: Map.put(s.tried, name, at)}
    end)
  end

  # Read again at the interval while anything is left: the start's step, a claim or a settle
  # the store did not take, or an agent due with no try under way.
  defp tick(%{timer: nil} = s) do
    left =
      s.step != :done or s.to_claim != [] or s.unsettled != [] or
        map_size(s.due) > map_size(s.tries)

    if left, do: %{s | timer: Process.send_after(self(), :tick, s.interval)}, else: s
  end

  defp tick(s), do: s

  defp now, do: System.monotonic_time(:millisecond)
end
