defmodule CodingAgentFramework.PaneWatch do
  @moduledoc """
  Tells subscribers what an agent's pane shows it doing, live (F-750, `model/tla/PaneWatch.tla`).
  For the chat that is open: it is lossy, and no record is kept.

  `watch/3` subscribes a process to an agent and answers the watch's pid. The subscriptions
  live in this process alone, so a subscriber monitors that pid and watches again at its
  `:DOWN`. Each agent watched has one reader, however many
  subscribers: one read in flight at a time, each read starting at least `interval/0` after
  the last one started, so at most four a second. A read captures the pane (`Tmux.capture/3`,
  with its escapes) in a process of its own and reads it with `Screen.activity/2`, so a slow
  pane or a slow subscriber never holds the watch. With no subscriber, no read starts.

  After each read, each subscriber is sent the event below when it differs, `at` aside, from
  the last one sent to it: a new subscriber is sent the first read after its watch. A send is
  skipped while the subscriber's mailbox holds more than `room/0` messages, and the next read
  sends it again. A subscriber that exits is dropped.

      %{event: "pane.activity", agent: "app-main", session: "6f1c…", state: :working,
        why: nil, verb: "Ionizing", elapsed_s: 4, tokens_down: nil, tool: nil, compacting: false,
        at: 1_766_000_000_000}

  `compacting` is true while the pane draws a compaction's spinner (F-884).
  `state` is `:working`, `:idle` (`why` names what holds an idle agent, as `Screen.activity/2`
  does) or `:unreadable` (`why`: `"unrecognized"`, `"unknown_release"`, `"no_pane"`,
  `"not_located"`, `"capture"`, `"timeout"` or `"crashed"`). `at` is when the read ended, in ms of the OS
  clock. `session` is what `locate` answers for the agent.

  The same read also sends the reply being written, before the transcript has it, as
  `pane.partial` events (F-751, `model/tla/PanePartial.tla`): `PanePartial` says when and what,
  with `agent`, `session` and `at` added. The read takes the transcript's new bytes first,
  then the screen (`Screen.Partial.read/3` on the same capture), then the transcript's size
  again. Each agent has one `PanePartial`, started again when a watch starts with no other
  subscriber, or when `locate` gives another transcript or the file is shorter than its place;
  its `seq` is kept for the agent's next watch. These are kept and sent only while the agent
  has a subscriber, with the same room rule, but one skipped is not sent again, a final too: a
  subscriber that sees a gap in `seq` reads the transcript, which has the reply. A subscriber
  that joins mid-reply gets it at its next change, not at once. An agent whose `locate` gives
  no transcript, or that `locate` refuses, gets none.

  Started with `tmux:`, the server the panes are on, and `locate:`, a function of an agent's
  name that answers `{:ok, %{release: release, session: session, transcript: path | nil}}` or
  `{:refused, reason}`, called by each read. A pane is found by its tag, the agent's name, as
  `Inlet` finds it.
  """
  use GenServer

  alias CodingAgentFramework.{PanePartial, Screen, Tmux}
  alias CodingAgentFramework.Screen.Partial

  @interval 250
  @room 100
  @call 5_000
  # The most of a transcript one read takes; a longer one is caught up over reads.
  @chunk 4_000_000

  @doc "The least time between two reads' starts for one agent, in ms."
  def interval, do: @interval

  @doc "The most messages a subscriber's mailbox holds for an event to be sent to it."
  def room, do: @room

  @doc """
  Starts a watch. See the moduledoc for `tmux:` and `locate:`; `name:`, if given, is the
  process's name.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  Subscribes `subscriber`, a local process, to `agent`'s activity. Answers `{:ok, pid}`, the
  watch that holds the subscription, also when it already did, so a subscriber may watch again
  at any time; `{:refused, {:not_local, pid}}`; or `{:unknown, {:exit, reason}}` when the watch
  did not answer. The watch keeps its subscriptions in memory: a subscriber monitors `pid`,
  and at its `:DOWN` the subscription is gone.
  """
  @spec watch(GenServer.server(), String.t(), pid) ::
          {:ok, pid} | {:refused, term} | {:unknown, term}
  def watch(watch, agent, subscriber \\ self()) when is_binary(agent) and is_pid(subscriber),
    do: call(watch, {:watch, agent, subscriber})

  @doc """
  Ends `subscriber`'s watch of `agent`. Answers `{:ok, :unwatched}`, also when none was, or
  `{:unknown, {:exit, reason}}` when the watch did not answer.
  """
  @spec unwatch(GenServer.server(), String.t(), pid) :: {:ok, :unwatched} | {:unknown, term}
  def unwatch(watch, agent, subscriber \\ self()) when is_binary(agent) and is_pid(subscriber),
    do: call(watch, {:unwatch, agent, subscriber})

  defp call(watch, request) do
    GenServer.call(watch, request, @call)
  catch
    :exit, reason -> {:unknown, {:exit, reason}}
  end

  @doc "Each agent the watch holds, with its subscribers' count and whether a read is in flight."
  @spec watched(GenServer.server()) :: %{
          String.t() => %{subscribers: non_neg_integer, reading: boolean}
        }
  def watched(watch), do: GenServer.call(watch, :watched, @call)

  @impl true
  def init(opts) do
    tmux = Keyword.fetch!(opts, :tmux)
    locate = Keyword.fetch!(opts, :locate)
    true = is_function(locate, 1)
    # A read that outlives this is ended: a capture is one command, a pane list one more.
    {:ok,
     %{
       tmux: tmux,
       locate: locate,
       bound: 2 * Tmux.bound(tmux) + @call,
       agents: %{},
       downs: %{},
       seqs: %{}
     }}
  end

  @impl true
  def handle_call({:watch, _agent, pid}, _from, state) when node(pid) != node(),
    do: {:reply, {:refused, {:not_local, pid}}, state}

  def handle_call({:watch, agent, pid}, _from, state) do
    entry =
      Map.get(state.agents, agent, %{
        subs: %{},
        reader: nil,
        pane: nil,
        next: nil,
        timer: nil,
        partial: nil
      })

    # A watch of an agent no one watched starts the partial reader again, its seq kept.
    entry =
      if entry.subs == %{},
        do: %{entry | partial: PanePartial.new(state.seqs[agent])},
        else: entry

    state =
      if Map.has_key?(entry.subs, pid) do
        state
      else
        ref = Process.monitor(pid)
        entry = put_in(entry.subs[pid], %{ref: ref, told: nil})

        %{state | downs: Map.put(state.downs, ref, {agent, pid})}
        |> put_entry(agent, entry)
        |> start(agent)
      end

    {:reply, {:ok, self()}, state}
  end

  def handle_call({:unwatch, agent, pid}, _from, state),
    do: {:reply, {:ok, :unwatched}, drop(state, agent, pid)}

  def handle_call(:watched, _from, state) do
    {:reply,
     Map.new(state.agents, fn {agent, e} ->
       {agent, %{subscribers: map_size(e.subs), reading: e.reader != nil}}
     end), state}
  end

  @impl true
  def handle_info({:next, agent}, state) do
    case state.agents[agent] do
      %{subs: subs, reader: nil} when subs == %{} ->
        {:noreply, %{state | agents: Map.delete(state.agents, agent)}}

      %{} = entry ->
        {:noreply, state |> put_entry(agent, %{entry | timer: nil}) |> start(agent)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:read, agent, reader, result, pane, partial}, state) do
    case state.agents[agent] do
      %{reader: {^reader, ref, deadline}} = entry ->
        Process.demonitor(ref, [:flush])
        Process.cancel_timer(deadline)
        state = partial(state, agent, entry, result.session, partial)
        {:noreply, finish(state, agent, %{state.agents[agent] | pane: pane}, result)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:read_bound, agent, reader}, state) do
    case state.agents[agent] do
      %{reader: {^reader, ref, _deadline}} = entry ->
        Process.demonitor(ref, [:flush])
        Process.exit(reader, :kill)
        {:noreply, finish(state, agent, %{entry | pane: nil}, unreadable("timeout"))}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.pop(state.downs, ref) do
      {{agent, ^pid}, _downs} ->
        {:noreply, drop(state, agent, pid)}

      {nil, _downs} ->
        # A reader that ended with no result: it crashed.
        case Enum.find(state.agents, fn {_a, e} -> match?({^pid, ^ref, _}, e.reader) end) do
          {agent, %{reader: {_, _, deadline}} = entry} ->
            Process.cancel_timer(deadline)
            {:noreply, finish(state, agent, %{entry | pane: nil}, unreadable("crashed"))}

          nil ->
            {:noreply, state}
        end
    end
  end

  defp put_entry(state, agent, entry), do: %{state | agents: Map.put(state.agents, agent, entry)}

  defp drop(state, agent, pid) do
    case state.agents[agent] do
      %{subs: %{^pid => %{ref: ref}}} = entry ->
        Process.demonitor(ref, [:flush])
        entry = %{entry | subs: Map.delete(entry.subs, pid)}
        %{state | downs: Map.delete(state.downs, ref)} |> put_entry(agent, entry)

      _ ->
        state
    end
  end

  # A read starts only for an agent with a subscriber, none in flight, and the interval passed;
  # else a timer starts it once the interval passes.
  defp start(state, agent) do
    entry = state.agents[agent]
    now = System.monotonic_time(:millisecond)

    cond do
      entry.subs == %{} or entry.reader != nil or entry.timer != nil ->
        state

      entry.next != nil and now < entry.next ->
        put_entry(state, agent, %{
          entry
          | timer: Process.send_after(self(), {:next, agent}, entry.next - now)
        })

      true ->
        me = self()
        %{tmux: tmux, locate: locate} = state
        %{pane: pane, partial: partial} = entry

        {reader, ref} =
          spawn_monitor(fn -> send(me, read(tmux, locate, agent, pane, partial)) end)

        deadline = Process.send_after(self(), {:read_bound, agent, reader}, state.bound)
        put_entry(state, agent, %{entry | reader: {reader, ref, deadline}, next: now + @interval})
    end
  end

  # Runs in the reader's own process. Answers the message for the watch, with the pane id to
  # keep for the next read (nil after a pane not found or a capture that failed), and the
  # partial reader's step with the state it stepped from: `{from, {partial, event}}`, or nil
  # when it did not run.
  defp read(tmux, locate, agent, pane, partial) do
    case locate.(agent) do
      {:ok, %{release: release, session: session} = at} ->
        # The transcript first, then the screen, then the transcript's size again (F-751).
        path = Map.get(at, :transcript)
        taken = transcript(path, partial)
        {result, screen, pane} = screen(tmux, agent, pane, release)
        step = step(taken, path, screen)
        {:read, agent, self(), Map.put(result, :session, session), pane, step && {partial, step}}

      _refused ->
        {:read, agent, self(), %{state: :unreadable, why: "not_located", session: nil}, pane, nil}
    end
  end

  # An agent with no transcript known (`locate` gives none) has no partial reader.
  defp transcript(nil, _partial), do: nil
  defp transcript(_path, nil), do: nil

  # Another path (a new session, a move, a restart) or a file shorter than the reader's place
  # is another transcript: the reader starts again, its seq kept, as an unwatch and a watch
  # would start it (`PanePartial.tla`).
  defp transcript(path, partial) do
    partial =
      if PanePartial.path(partial) == path,
        do: partial,
        else: PanePartial.new(PanePartial.seq(partial), path)

    at = PanePartial.at(partial)

    case File.stat(path) do
      {:ok, %{size: size}} when size < at ->
        transcript(path, PanePartial.new(PanePartial.seq(partial), path))

      {:ok, %{size: size}} ->
        case pread(path, at, min(size - at, @chunk)) do
          {:ok, bytes} -> {:ok, PanePartial.take(partial, bytes), at + byte_size(bytes)}
          _failed -> {:ok, partial, :unread}
        end

      _failed ->
        {:ok, partial, :unread}
    end
  end

  defp pread(_path, _at, 0), do: {:ok, ""}

  defp pread(path, at, n) do
    with {:ok, file} <- File.open(path, [:read, :binary]) do
      try do
        case :file.pread(file, at, n) do
          {:ok, bytes} -> {:ok, bytes}
          other -> {:error, other}
        end
      after
        File.close(file)
      end
    end
  end

  defp step(nil, _path, _screen), do: nil

  # A transcript not read whole, or that grew across the capture, makes the step send nothing.
  defp step({:ok, partial, read_to}, path, screen) do
    grew =
      case File.stat(path) do
        {:ok, %{size: ^read_to}} -> false
        _ -> true
      end

    PanePartial.step(partial, screen, grew)
  end

  defp screen(tmux, agent, nil, release) do
    with {:ok, panes} <- Tmux.list_panes(tmux),
         pane when pane != nil <-
           Enum.find_value(panes, &(is_map(&1) and &1.tag == agent and &1.pane)) do
      screen(tmux, agent, pane, release)
    else
      _ -> {%{state: :unreadable, why: "no_pane"}, {:unknown, "no_pane"}, nil}
    end
  end

  # A pane id kept from an earlier read is checked by the capture itself, which refuses a pane
  # no longer in the agent's session; the next read lists the panes again. One capture is read
  # twice: for the activity and for the reply being written.
  defp screen(tmux, agent, pane, release) do
    with {:ok, %{text: text, width: width}} <- Tmux.capture(tmux, pane, agent) do
      partial = Partial.read(text, release, width)

      case Screen.activity(text, release) do
        {:ok, activity} ->
          {activity, partial, pane}

        {:unknown, {:unrecognized, _}} ->
          {%{state: :unreadable, why: "unrecognized"}, partial, pane}

        {:refused, {:unknown_release, _}} ->
          {%{state: :unreadable, why: "unknown_release"}, partial, pane}
      end
    else
      _failed -> {%{state: :unreadable, why: "capture"}, {:unknown, "capture"}, nil}
    end
  end

  # The partial reader's step is kept, and its event sent, only while the agent has a
  # subscriber: a read that ends after the last unwatch sends nothing (`OnlyWatched`).
  defp partial(state, _agent, _entry, _session, nil), do: state
  defp partial(state, _agent, %{subs: subs}, _session, _step) when subs == %{}, do: state

  # A watch that started again while the read was in flight started a new reader; the step of
  # the old one is dropped, so the new one's first read only takes its turn.
  defp partial(state, agent, %{partial: from} = entry, session, {from, {partial, event}}) do
    event = event && Map.merge(event, %{agent: agent, session: session})
    if event, do: for({pid, _sub} <- entry.subs, do: tell_partial(pid, event))
    state = %{state | seqs: Map.put(state.seqs, agent, PanePartial.seq(partial))}
    put_entry(state, agent, %{entry | partial: partial})
  end

  defp partial(state, _agent, _entry, _session, _stale), do: state

  defp tell_partial(pid, event) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n <= @room ->
        send(pid, Map.put(event, :at, System.os_time(:millisecond)))

      _ ->
        :skipped
    end
  end

  defp finish(state, agent, entry, result) do
    event = event(agent, result)
    subs = Map.new(entry.subs, fn {pid, sub} -> {pid, tell(pid, sub, event)} end)
    state |> put_entry(agent, %{entry | subs: subs, reader: nil}) |> start(agent) |> idle(agent)
  end

  # An agent with no subscriber keeps its entry until the interval passes, so a watch soon after
  # still waits for it.
  defp idle(state, agent) do
    case state.agents[agent] do
      %{subs: subs, timer: nil} = entry when subs == %{} ->
        wait = max(entry.next - System.monotonic_time(:millisecond), 0)

        put_entry(state, agent, %{entry | timer: Process.send_after(self(), {:next, agent}, wait)})

      _ ->
        state
    end
  end

  defp unreadable(why), do: %{state: :unreadable, why: why, session: nil}

  defp event(agent, result) do
    %{why: nil, verb: nil, elapsed_s: nil, tokens_down: nil, tool: nil, compacting: false}
    |> Map.put(:session, nil)
    |> Map.merge(result)
    |> Map.merge(%{event: "pane.activity", agent: agent, at: System.os_time(:millisecond)})
  end

  defp tell(pid, sub, event) do
    same = Map.delete(event, :at)

    with true <- sub.told != same,
         {:message_queue_len, n} when n <= @room <- Process.info(pid, :message_queue_len) do
      send(pid, event)
      %{sub | told: same}
    else
      _ -> sub
    end
  end
end
