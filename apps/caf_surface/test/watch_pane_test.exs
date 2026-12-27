defmodule CodingAgentFramework.WatchPaneTest do
  @moduledoc """
  `watch_pane/3` on the tree's own `PaneWatch` (F-768): two whole trees in this test VM, each
  under its own home with its own tmux server, each watching its own agent. `locate` reads the
  agent's row, which the test writes into the tree's own `caf.db`: the release its running
  session started with, not the one a later start would read. The pane is `ScreenStandIn`,
  tagged with the agent's name on the tree's own server, drawing the release's captures.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Config, HeadlessStandIn, ScreenStandIn, Tmux}
  alias CodingAgentFramework.Sessions.Table

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    # Names of this test's own, so another test's instances in this VM never meet them.
    n = System.unique_integer([:positive])
    %{dir: dir, a: config(dir, "pane-a-#{n}"), b: config(dir, "pane-b-#{n}")}
  end

  defp config(dir, instance) do
    home = Path.join(dir, instance)

    {:ok, c} =
      Config.new(
        home: home,
        instance: instance,
        programs: programs().paths,
        accounts: ["work"],
        ports: %{intake: free_port(), mcp: free_port()},
        claude: HeadlessStandIn.write!(dir, :on_message),
        env: %{home: dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"},
        user: user(),
        interval: 200,
        undeclared_cues: :raise,
        pressure: calm_pressure(dir)
      )

    File.mkdir_p!(home)
    {:ok, server} = CodingAgentFramework.server(c)
    on_exit(fn -> Tmux.kill_server(server) end)
    %{config: c, server: server}
  end

  defp start(%{config: c}), do: start_supervised!({CodingAgentFramework, c}, id: c.instance)

  # Agent `name`'s row in the tree's own file, as its start writes it: `running` with the release
  # it read. With no pid, `Sessions`' settle decides nothing of it and leaves it running.
  defp agent(%{config: c}, name, fields) do
    {:ok, db} = Table.open(Config.path(c, "caf.db"))
    base = %{account: "work", session_id: "s-" <> name, cwd: c.home, project: nil, meta: nil}
    id = Table.imported(db, "ws", name, base)
    Table.update(db, id, fields)
    id
  end

  # Agent `name`'s pane on the tree's own server, once the stand-in has drawn its screen, whose
  # last line is the mode line: a watch before that is rightly told `unrecognized`.
  defp pane(ctx, %{config: c, server: server}, name, release, args) do
    dir = Path.join([ctx.dir, c.instance <> "-panes", name])
    File.mkdir_p!(dir)
    script = ScreenStandIn.write!(dir, release, stand_in_idle())
    {:ok, _} = Tmux.new_session(server, name, [script | args], size: {120, 40})
    assert {:ok, _} = await(fn -> drawn(server, name) end)
  end

  defp drawn(server, name) do
    with {:ok, panes} <- Tmux.list_panes(server),
         pane when pane != nil <- Enum.find_value(panes, &(&1.tag == name && &1.pane)),
         {:ok, %{text: text}} <- Tmux.capture(server, pane, name),
         true <- String.replace(text, ~r/\e\[[0-9;]*m/, "") =~ "auto mode on",
         do: {:ok, :drawn}
  end

  test "two instances in one VM each watch their own agent, read with its running release",
       ctx do
    start(ctx.a)
    start(ctx.b)
    {a, b} = {ctx.a.config.instance, ctx.b.config.instance}

    # Each tree's agent of the name runs a release of its own, and only its own tree has the pane.
    agent(ctx.a, "app-main", status: "running", release: "2.1.322")
    agent(ctx.b, "app-main", status: "running", release: "2.1.354")
    pane(ctx, ctx.a, "app-main", "2.1.322", ["--screen", "running"])
    pane(ctx, ctx.b, "app-main", "2.1.354", [])

    assert {:ok, _} = CodingAgentFramework.watch_pane(a, "app-main")

    assert_receive %{event: "pane.activity", agent: "app-main", session: "s-app-main"} = seen,
                   scaled(10_000)

    assert %{state: :working, verb: "Ionizing"} = seen

    other = forwarder()
    assert {:ok, _} = CodingAgentFramework.watch_pane(b, "app-main", other)
    assert_receive {:forwarded, %{agent: "app-main", state: :idle, why: nil}}, scaled(10_000)

    # Each is told only of its own tree's pane.
    refute_received %{event: "pane.activity", state: :idle}
    assert {:ok, :unwatched} = CodingAgentFramework.unwatch_pane(a, "app-main")
    assert {:ok, :unwatched} = CodingAgentFramework.unwatch_pane(b, "app-main", other)
    assert {:ok, :unwatched} = CodingAgentFramework.unwatch_pane(b, "app-main", other)
  end

  # The release a later start would read (a newer one installed) does not change how the running
  # session's pane is read: the row's release does. A release no reading knows reads as such.
  test "locate answers the running session's release from its row", ctx do
    start(ctx.a)
    a = ctx.a.config.instance
    id = agent(ctx.a, "app-main", status: "running", release: "0.0.1")
    pane(ctx, ctx.a, "app-main", "2.1.322", ["--screen", "running"])

    assert {:ok, _} = CodingAgentFramework.watch_pane(a, "app-main")
    assert_receive %{state: :unreadable, why: "unknown_release"}, scaled(10_000)

    {:ok, db} = Table.open(Config.path(ctx.a.config, "caf.db"))
    Table.update(db, id, release: "2.1.322")
    assert_receive %{state: :working, verb: "Ionizing", session: "s-app-main"}, scaled(10_000)
  end

  # The `PaneWatch` keeps its subscriptions in memory: its restart drops them, the `:DOWN` of the
  # pid `watch_pane` answered says so, and a watch again reaches the new one. Only `Settings`,
  # the agents' feed and `Reconnects` come after it (no handover queue in this config), so no
  # other part restarts with it.
  test "a subscriber sees the PaneWatch restart by its pid, and watches again", ctx do
    sup = start(ctx.a)
    a = ctx.a.config.instance
    agent(ctx.a, "app-main", status: "running", release: "2.1.322")
    pane(ctx, ctx.a, "app-main", "2.1.322", ["--screen", "running"])
    parts = CodingAgentFramework.parts(sup)

    assert {:ok, watch} = CodingAgentFramework.watch_pane(a, "app-main")
    assert watch == parts.pane_watch
    assert_receive %{event: "pane.activity", state: :working}, scaled(10_000)

    ref = Process.monitor(watch)
    Process.exit(watch, :kill)
    assert_receive {:DOWN, ^ref, :process, ^watch, :killed}

    # Until the new one is up, the call answers `{:unknown, _}`, and the subscriber tries again.
    assert {:ok, new} = await(fn -> CodingAgentFramework.watch_pane(a, "app-main") end)
    assert new != watch
    assert_receive %{event: "pane.activity", state: :working}, scaled(10_000)

    now = CodingAgentFramework.parts(sup)
    assert now.pane_watch == new
    kept = &Map.drop(&1, [:pane_watch, :settings, :feed_agents, :reconnects])
    assert kept.(now) == kept.(parts)
    assert now.reconnects != parts.reconnects
  end

  test "an agent unknown, ended or not running reads not_located", ctx do
    start(ctx.a)
    a = ctx.a.config.instance
    agent(ctx.a, "app-done", status: "ended", release: "2.1.322")
    agent(ctx.a, "app-new", status: "running")
    # A pane of each, so only the row refuses the read.
    for name <- ~w(app-gone app-done app-new), do: pane(ctx, ctx.a, name, "2.1.322", [])

    for name <- ~w(app-gone app-done app-new) do
      assert {:ok, _} = CodingAgentFramework.watch_pane(a, name)
      assert_receive %{agent: ^name, state: :unreadable, why: "not_located"}, scaled(10_000)
    end

    assert {:refused, :no_instance} = CodingAgentFramework.watch_pane("no-such", "app-main")
    assert {:refused, :no_instance} = CodingAgentFramework.unwatch_pane("no-such", "app-main")
  end

  # F-195: a tree with no agent part has no tmux server, so no `PaneWatch`.
  test "a tree with agents: false has no pane watch", ctx do
    instance = ctx.a.config.instance <> "-lease"

    {:ok, c} =
      Config.new(
        home: Path.join(ctx.dir, instance),
        instance: instance,
        programs: Map.drop(programs().paths, [:gh, :ssh, :ssh_keygen]),
        env: %{path: "/nonexistent"},
        user: user(),
        agents: false,
        pressure: calm_pressure(ctx.dir)
      )

    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, c}))
    refute Map.has_key?(parts, :pane_watch)

    assert {:unknown, {:no_part, :pane_watch}} =
             CodingAgentFramework.watch_pane(instance, "app-main")

    assert {:unknown, {:no_part, :pane_watch}} =
             CodingAgentFramework.unwatch_pane(instance, "app-main")
  end

  # A subscriber of the test's own that hands on each event it gets.
  defp forwarder do
    test = self()

    spawn_link(fn ->
      Stream.repeatedly(fn ->
        receive do
          event -> send(test, {:forwarded, event})
        end
      end)
      |> Stream.run()
    end)
  end
end
