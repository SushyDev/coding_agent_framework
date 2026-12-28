defmodule CodingAgentFramework.MCPScreenTest do
  # `screen` (F-447) on a real tmux server this test owns, in this VM's own directory. Two panes
  # run `ScreenStandIn`, which draws Claude Code 2.1.322's captured screens, and one runs a shell
  # that prints plain lines, so nothing reaches the real Claude Code. The tree is a stand-in.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Grants, MCP, ScreenStandIn, Tmux}
  alias CodingAgentFramework.Tmux.CLI

  @release "2.1.322"
  @efforts ~w(low high)

  # The tree the `Tracker` would answer, and the one `Grants` checks: two main sessions of two
  # projects, two interactive delegates of `main`, a headless one, which has no pane, and a
  # delegate of `app-one`, which has none either.
  @tree [
    %{name: "main", kind: "main", project: "app", parent: nil},
    %{name: "lmain", kind: "main", project: "lib", parent: nil},
    %{name: "app-one", kind: "delegate", project: "app", parent: "main"},
    %{name: "app-plain", kind: "delegate", project: "app", parent: "main"},
    %{name: "app-head", kind: "delegate", project: "app", parent: "main"},
    %{name: "app-sub", kind: "delegate", project: "app", parent: "app-one"}
  ]

  defmodule Tree do
    @moduledoc false
    def agents(tree, _opts), do: {:ok, %{agents: tree}}
  end

  defmodule Silent do
    @moduledoc false
    # A tmux server that never answers: the capture outlasts the step.
    defstruct []
    def list_panes(%__MODULE__{}), do: receive(do: (:never -> {:ok, []}))
  end

  setup do
    dir = test_dir()
    {:ok, server} = CLI.new(programs(), {:socket, Path.join(dir, "tmux.sock")})
    on_exit(fn -> Tmux.kill_server(server) end)
    on_exit(fn -> end_recorded(dir) end)
    {:ok, dir: dir, server: server, mcp: start(dir, server, 5_000)}
  end

  defp start(dir, tmux, step, release \\ &release/1, granted \\ @tree) do
    grants = Grants.new(fn -> granted end, operator: "op")

    start_supervised!(
      {MCP,
       dir: Path.join(dir, "mcp-#{System.unique_integer([:positive])}"),
       port: 4791,
       grants: grants,
       acts: :unused,
       mailbox: {__MODULE__, :unused},
       delegates: {__MODULE__, :unused},
       services: {__MODULE__, :unused},
       workstation: "ws",
       tracker: {Tree, @tree},
       stream: {__MODULE__, :unused},
       transcripts: nil,
       place: fn _ -> {:refused, :none} end,
       live: fn _ -> :ok end,
       last_run: fn _ -> nil end,
       tool_timeout: 600_000,
       margin: 60_000,
       efforts: @efforts,
       tmux: tmux,
       release: release,
       step: step},
      id: make_ref()
    )
  end

  defp release("app-head"), do: nil
  defp release(_name), do: @release

  # A pane tagged with the agent's name, as `Sessions` starts a session, drawn once `ready?`.
  defp open(ctx, name, argv, ready?) do
    {:ok, _} = Tmux.new_session(ctx.server, name, argv, size: {120, 40})

    await(fn ->
      case MCP.call(ctx.mcp, "main", "screen", %{"agent" => name}) do
        {:ok, screen} = ok -> if ready?.(screen), do: ok, else: screen
        other -> other
      end
    end)
  end

  defp stand_in(ctx, args), do: [ScreenStandIn.write!(ctx.dir, @release, stand_in_idle()) | args]

  test "a main and a delegate answer their lines and their reading; nothing is typed", ctx do
    idle = &match?(%{reading: {:ok, %{state: :idle}}}, &1)
    {:ok, main} = open(ctx, "main", stand_in(ctx, []), idle)
    running = &match?(%{reading: {:ok, %{state: :running}}}, &1)
    {:ok, one} = open(ctx, "app-one", stand_in(ctx, ["--screen", "running"]), running)

    for screen <- [main, one] do
      assert %{release: @release, captured_at: at, text: text} = screen
      assert {:ok, _, 0} = DateTime.from_iso8601(at)
      lines = String.split(text, "\n")
      assert length(lines) <= 60 and byte_size(text) <= 8_192
      refute text =~ "\e"
      # The screen's box is drawn; the text's last line is never blank.
      assert text =~ "❯"
      assert List.last(lines) != ""
    end

    # A main is read by another main as any agent is, and a delegate reads its own screen.
    assert {:ok, %{reading: {:ok, %{state: :idle}}}} =
             MCP.call(ctx.mcp, "lmain", "screen", %{"agent" => "main"})

    assert {:ok, %{reading: {:ok, %{state: :running}}}} =
             MCP.call(ctx.mcp, "app-one", "screen", %{"agent" => "app-one"})

    # The operator reads any main session's screen.
    assert {:ok, %{reading: {:ok, %{state: :idle}}}} =
             MCP.operate(ctx.mcp, "screen", %{"agent" => "main"})

    assert ScreenStandIn.submitted(ctx.dir) == []
  end

  test "an unrecognized screen answers its text with the unrecognized reading", ctx do
    shell = [program!(:sh), "-c", "printf 'hello\\nworld\\n'; exec #{program!(:cat)}"]
    {:ok, screen} = open(ctx, "app-plain", shell, &(&1.text =~ "world"))

    assert %{text: "hello\nworld", reading: {:unknown, {:unrecognized, @release}}} = screen

    # As the agent reads it: the outcome as JSON data.
    assert %{"ok" => %{"reading" => %{"unknown" => ["unrecognized", @release]}}} =
             MCP.json({:ok, screen})
  end

  test "a caller the grants refuse is refused; a delegate reads only its own subtree", ctx do
    assert MCP.call(ctx.mcp, "lmain", "screen", %{"agent" => "app-one"}) ==
             {:refused, :close_read_along_edges}

    # `Grants.may_read?/3` lets a delegate read its main; `screen` does not.
    assert MCP.call(ctx.mcp, "app-one", "screen", %{"agent" => "main"}) ==
             {:refused, :own_subtree_only}

    assert MCP.call(ctx.mcp, "main", "screen", %{"agent" => 7}) == {:refused, {:bad, :args}}

    # A delegate's sibling is not its subtree, and the grants refuse it first.
    assert MCP.call(ctx.mcp, "app-one", "screen", %{"agent" => "app-plain"}) ==
             {:refused, :close_read_along_edges}

    # `ghost` is a delegate of `app-one` to the grants, but not in the tree `screen` reads.
    ghost = %{name: "ghost", kind: "delegate", project: "app", parent: "app-one"}
    ghosted = start(ctx.dir, ctx.server, 5_000, &release/1, @tree ++ [ghost])

    assert MCP.call(ghosted, "ghost", "screen", %{"agent" => "app-one"}) ==
             {:refused, :own_subtree_only}
  end

  test "a delegate reads its own delegate's screen; a capture that raises is unknown", ctx do
    {:ok, _} = open(ctx, "main", stand_in(ctx, []), &match?(%{text: _}, &1))

    # Past the grants and the subtree: `app-sub` runs headless, so it has no pane.
    assert MCP.call(ctx.mcp, "app-one", "screen", %{"agent" => "app-sub"}) ==
             {:refused, :no_pane}

    raising = start(ctx.dir, ctx.server, 5_000, fn _name -> raise "no release" end)

    assert {:unknown, {:exit, "an exception was raised:" <> text}} =
             MCP.call(raising, "main", "screen", %{"agent" => "main"})

    assert text =~ "no release"

    # The MCP server outlived the raise and still answers.
    assert {:unknown, {:exit, _}} = MCP.call(raising, "main", "screen", %{"agent" => "main"})
  end

  test "an agent with no pane is refused by name, and a capture past the step is unknown", ctx do
    # No tmux server runs on the socket yet: `Tmux`'s own refusal, by its name.
    assert MCP.call(ctx.mcp, "main", "screen", %{"agent" => "app-one"}) ==
             {:refused, :no_server}

    {:ok, _} = open(ctx, "main", stand_in(ctx, []), &match?(%{text: _}, &1))

    assert MCP.call(ctx.mcp, "main", "screen", %{"agent" => "app-head"}) ==
             {:refused, :no_pane}

    silent = start(ctx.dir, %Silent{}, 100)

    assert MCP.call(silent, "main", "screen", %{"agent" => "main"}) ==
             {:unknown, {:timeout, 100}}
  end
end
