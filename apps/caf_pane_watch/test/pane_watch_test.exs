defmodule CodingAgentFramework.PaneWatchTest.Probe do
  @moduledoc "A `Tmux` over another one that tells the test when each capture starts and ends."
  @behaviour CodingAgentFramework.Tmux

  alias CodingAgentFramework.Tmux

  defstruct [:inner, :test]

  @impl true
  def capture(s, pane, session) do
    send(s.test, {:capture, session, :start, System.monotonic_time(:millisecond)})
    result = Tmux.capture(s.inner, pane, session)
    send(s.test, {:capture, session, :end, System.monotonic_time(:millisecond)})
    result
  end

  @impl true
  def key(s), do: Tmux.key(s.inner)
  @impl true
  def bound(s), do: Tmux.bound(s.inner)
  @impl true
  def new_session(s, session, argv, opts), do: Tmux.new_session(s.inner, session, argv, opts)
  @impl true
  def list_panes(s), do: Tmux.list_panes(s.inner)
  @impl true
  def list_clients(s), do: Tmux.list_clients(s.inner)
  @impl true
  def write(s, pane, session, input), do: Tmux.write(s.inner, pane, session, input)
  @impl true
  def kill_pane(s, pane, session), do: Tmux.kill_pane(s.inner, pane, session)
  @impl true
  def respawn_pane(s, pane, session, argv), do: Tmux.respawn_pane(s.inner, pane, session, argv)
  @impl true
  def resize_pane(s, pane, session, size), do: Tmux.resize_pane(s.inner, pane, session, size)
  @impl true
  def kill_session(s, session), do: Tmux.kill_session(s.inner, session)
  @impl true
  def kill_server(s), do: Tmux.kill_server(s.inner)
end

defmodule CodingAgentFramework.PaneWatchTest do
  @moduledoc """
  `PaneWatch` on a real tmux server this test owns, its panes running `ScreenStandIn` with
  2.1.322's captured screens. Each rule of `model/tla/PaneWatch.tla` is checked here on the
  events and captures it announces.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{PaneWatch, Screen, ScreenStandIn, Tmux}
  alias CodingAgentFramework.PaneWatchTest.Probe
  alias CodingAgentFramework.Tmux.CLI

  @release "2.1.322"

  setup do
    dir = test_dir()

    {:ok, server} =
      CLI.new(programs(), {:socket, Path.join(dir, "tmux.sock")}, timeout: scaled(5_000))

    on_exit(fn -> Tmux.kill_server(server) end)
    on_exit(fn -> end_recorded(dir) end)
    probe = %Probe{inner: server, test: self()}

    locate = fn
      "gone" -> {:refused, :not_found}
      agent -> {:ok, %{release: @release, session: "s-" <> agent}}
    end

    {:ok,
     dir: dir, server: server, watch: start_supervised!({PaneWatch, tmux: probe, locate: locate})}
  end

  # Told at the watch, then on change: a turn runs, and Escape ends it.
  test "a watch is told what the pane shows, then each change", ctx do
    open(ctx, "alpha", ["--screen", "running"])
    assert {:ok, ctx.watch} == PaneWatch.watch(ctx.watch, "alpha")

    assert_receive %{event: "pane.activity", agent: "alpha", session: "s-alpha", state: :working} =
                     working

    assert %{verb: "Ionizing", why: nil, elapsed_s: nil, tokens_down: nil, tool: nil} = working
    assert working.compacting == false
    assert is_integer(working.at)

    escape(ctx, "alpha")
    assert_receive %{event: "pane.activity", agent: "alpha", state: :idle, why: nil, verb: nil}
    refute_received %{event: "pane.activity", state: :working}
  end

  # OneReader and Spaced: two subscribers, one read in flight at a time, starts 250 ms apart.
  test "two subscribers share one reader, its reads spaced by the interval", ctx do
    open(ctx, "alpha")
    other = forwarder()
    began = System.monotonic_time(:millisecond)
    assert {:ok, ctx.watch} == PaneWatch.watch(ctx.watch, "alpha")
    assert {:ok, ctx.watch} == PaneWatch.watch(ctx.watch, "alpha", other)
    assert %{"alpha" => %{subscribers: 2}} = PaneWatch.watched(ctx.watch)

    assert_receive %{event: "pane.activity", state: :idle}
    assert_receive {:forwarded, %{event: "pane.activity", state: :idle}}

    reads = for _ <- 1..6, do: read("alpha")

    for [{_, end1}, {start2, _}] <- Enum.chunk_every(reads, 2, 1, :discard),
        do: assert(start2 >= end1)

    # A capture starts some time after its read does, and that time varies with the load, so two
    # captures may be closer than two reads. None starts before its read may, counted from the
    # watch.
    for {{start, _}, n} <- Enum.with_index(reads),
        do: assert(start - began >= n * PaneWatch.interval())

    # OnChange: the pane did not change, so nothing more was sent.
    refute_received %{event: "pane.activity"}
  end

  # NoReadForNone: once the last subscriber leaves, the agent's reads stop. Another agent's
  # reads mark the time passing.
  test "with no subscriber left, no read starts", ctx do
    open(ctx, "alpha")
    open(ctx, "beta")
    assert {:ok, ctx.watch} == PaneWatch.watch(ctx.watch, "alpha")
    assert_receive %{agent: "alpha", state: :idle}
    assert {:ok, :unwatched} = PaneWatch.unwatch(ctx.watch, "alpha")
    assert {:ok, _} = await(fn -> {:ok, PaneWatch.watched(ctx.watch)} end, &(&1 == %{}))
    flush_captures("alpha")

    assert {:ok, ctx.watch} == PaneWatch.watch(ctx.watch, "beta")
    for _ <- 1..3, do: read("beta")
    refute_received {:capture, "alpha", _, _}
  end

  # DeadDropped.
  test "a subscriber that exits is dropped", ctx do
    open(ctx, "alpha")
    other = forwarder()
    assert {:ok, ctx.watch} == PaneWatch.watch(ctx.watch, "alpha", other)
    assert_receive {:forwarded, %{state: :idle}}
    # The kill is the subscriber's alone, not this test's.
    Process.unlink(other)
    Process.exit(other, :kill)
    assert {:ok, _} = await(fn -> {:ok, PaneWatch.watched(ctx.watch)} end, &(&1 == %{}))
  end

  # Told, with the slow subscriber beside: a full mailbox misses each event, and the reader
  # goes on for the other.
  test "a slow subscriber misses events and never holds the reader", ctx do
    open(ctx, "alpha", ["--screen", "running"])
    slow = spawn_link(fn -> receive do: (:stop -> :ok) end)
    for _ <- 0..PaneWatch.room(), do: send(slow, :junk)
    assert {:ok, ctx.watch} == PaneWatch.watch(ctx.watch, "alpha", slow)
    assert {:ok, ctx.watch} == PaneWatch.watch(ctx.watch, "alpha")

    assert_receive %{state: :working}
    escape(ctx, "alpha")
    assert_receive %{state: :idle}
    read("alpha")

    assert {:messages, junk} = Process.info(slow, :messages)
    assert Enum.uniq(junk) == [:junk] and length(junk) == PaneWatch.room() + 1
    send(slow, :stop)
  end

  test "an unreadable pane, a pane not found and an agent not located", ctx do
    open(ctx, "alpha", [], garbled: true)

    for agent <- ["alpha", "nowhere", "gone"], do: PaneWatch.watch(ctx.watch, agent)

    assert_receive %{agent: "alpha", state: :unreadable, why: "unrecognized", session: "s-alpha"}
    assert_receive %{agent: "nowhere", state: :unreadable, why: "no_pane", session: "s-nowhere"}
    assert_receive %{agent: "gone", state: :unreadable, why: "not_located", session: nil}
  end

  # Answers once the stand-in drew its screen: a read before that is `unrecognized`, an event
  # the test does not expect. A garbled pane is never read, so it is not waited for.
  defp open(ctx, name, args \\ [], opts \\ []) do
    script = ScreenStandIn.write!(ctx.dir, @release, stand_in_idle(), opts)
    {:ok, _} = Tmux.new_session(ctx.server, name, [script | args], size: {120, 40})
    if !opts[:garbled], do: assert({:ok, _} = await(fn -> drawn(ctx.server, name) end))
  end

  defp drawn(server, name) do
    with {:ok, panes} <- Tmux.list_panes(server),
         pane when pane != nil <- Enum.find_value(panes, &(&1.tag == name && &1.pane)),
         {:ok, %{text: text}} <- Tmux.capture(server, pane, name),
         do: Screen.activity(text, @release)
  end

  defp escape(ctx, name) do
    {:ok, panes} = Tmux.list_panes(ctx.server)
    pane = Enum.find_value(panes, &(&1.tag == name && &1.pane))
    {:ok, :sent} = Tmux.write(ctx.server, pane, name, {:keys, ["Escape"]})
  end

  # The next whole capture of `agent`: its start and end.
  defp read(agent) do
    assert_receive {:capture, ^agent, :start, start}
    assert_receive {:capture, ^agent, :end, ended}
    {start, ended}
  end

  defp flush_captures(agent) do
    receive do
      {:capture, ^agent, _, _} -> flush_captures(agent)
    after
      0 -> :ok
    end
  end

  defp forwarder do
    test = self()
    spawn_link(fn -> forward(test) end)
  end

  defp forward(test) do
    receive do
      message ->
        send(test, {:forwarded, message})
        forward(test)
    end
  end
end
