defmodule CodingAgentFramework.EndSessionsTest do
  # F-658: the real and CLI tiers' exit hook (`RealCase.end_run/1`) ends every session in the
  # test's home, even when the tree died first: the held program with its dtach master, and the
  # home's tmux server. It ended agents only through a living tree before, so a test whose tree
  # crashed left both running after the test VM removed the directory of their sockets. This
  # test runs in the gates: the screen stand-in plays Claude Code.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Holder, Mains, RealCase, ScreenStandIn, Tmux}
  alias CodingAgentFramework.Example.Run

  test "the exit hook ends the held main and the tmux server of a tree that died" do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    claude = ScreenStandIn.write!(dir, "2.1.322", stand_in_idle(), transcript: true)
    launch = %{"claude" => claude, "home" => dir, "user" => user()}
    given = %{"home" => Path.join(dir, "home"), "launch" => launch}
    ctx = RealCase.start_tree!(instance_name("ends"), & &1, given)
    mains = Run.parts(ctx.run).mains

    # A start refuses a checkout still cloning.
    assert {:ok, _} =
             await(
               fn ->
                 case Mains.checkout(mains, ctx.project) do
                   {:ok, %{branch: "main"}} = ready -> ready
                   _ -> nil
                 end
               end,
               scaled(30_000)
             )

    assert {:ok, %{name: main}} = Mains.start_main(mains, ctx.project, ctx.main, "Plan.")
    {:ok, procs} = CodingAgentFramework.processes(ctx.config)
    {:ok, tmux} = CodingAgentFramework.server(ctx.config)

    # The main is held under dtach in the home, and the home's tmux server shows it.
    assert {:ok, %{^main => %{socket: :live, process: :live}}} =
             Holder.Process.read(procs, [main])

    assert {:ok, [%{session: ^main} | _]} = Tmux.list_panes(tmux)

    # The tree dies, as a crashed test's tree does, and nothing ends through it any more.
    ref = Process.monitor(ctx.run)
    Process.exit(ctx.run, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}

    RealCase.end_run(ctx)

    assert {:ok, %{^main => reading}} = Holder.Process.read(procs, [main])
    assert Holder.Process.dead?(reading), "still held: #{inspect(reading)}"
    assert {:refused, :no_server} = Tmux.list_panes(tmux)
  end
end
