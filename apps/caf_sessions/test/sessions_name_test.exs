defmodule CodingAgentFramework.SessionsNameTest do
  @moduledoc """
  F-427b: a session's name is the one Claude Code gave it. A start whose `--name` another live
  session holds is named another by Claude Code (`nameSource` `collision`); the start is still
  confirmed, by the pid the hold's record names (`Start.tla`'s `RecordFindsFile`), and the row
  takes the file's name, a main session's title with it, so its resume launches under it. Over a
  real `Sessions`, `Registry`, dtach and tmux, with the screen stand-in playing the yield.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Registry, ScreenStandIn, Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.Table

  setup {SessionsSetup, :sessions}

  setup ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), yield: " 2")
    {:ok, launch: SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)}
  end

  test "a start named other than its --name is confirmed, and the row takes that name", ctx do
    launch = Keyword.put(ctx.launch, :title, "App - one")

    # UnknownOnlyWithoutFile: the file names the held process, under the name Claude Code gave.
    assert {:ok, %{pid: pid}} = Sessions.start(ctx.sessions, "m-one", ctx.account, launch)
    assert %{status: "running", pid: ^pid, title: "App - one"} = row(ctx)

    read(ctx)

    assert %{session_name: "App - one 2", name_source: "collision", title: "App - one 2"} =
             row(ctx)

    # The resume launches under the name Claude Code showed, which the row kept.
    %{session_id: sid} = row(ctx)
    # The start may answer inside its prompt's turn, whose `busy` a stop refuses: it waits for
    # the stand-in's announce of that turn's end.
    assert {:ok, _} = await(fn -> ScreenStandIn.settled(ctx.dir, pid) end, scaled(30_000))
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "m-one", press: @press)

    assert {:ok, _} =
             Sessions.resume(ctx.sessions, "m-one", ctx.account, sid, ctx.launch)

    assert Enum.any?(ScreenStandIn.argvs(ctx.dir), &named(&1, "App - one 2"))

    # The resumed process yields again, and the row reads its own file anew.
    read(ctx)
    assert %{session_name: "App - one 2 2", title: "App - one 2 2"} = row(ctx)
  end

  test "a title Claude Code's name does not fit is kept, and the row still shows the name", ctx do
    long = String.duplicate("n", 199)
    launch = Keyword.put(ctx.launch, :title, long)
    assert {:ok, _} = Sessions.start(ctx.sessions, "m-long", ctx.account, launch)
    read(ctx)

    # 201 characters, past `ClaudeCLI.title/1`'s 200 (Claude Code caps a name there; the
    # stand-in does not, so the fold's check of the title is seen).
    assert %{session_name: name, title: ^long} = row(ctx, "m-long")
    assert name == long <> " 2"
  end

  defp named(argv, name), do: ["--name", name] in Enum.chunk_every(argv, 2, 1)

  # The Registry reads, and its cue reaches Sessions; a call after the cue answers once it ran.
  defp read(ctx) do
    assert {:ok, _} = Registry.read(ctx.registry)
    Sessions.cue(ctx.sessions, %{topic: "registry:test:work", ids: []})
    assert %{} = :sys.get_state(ctx.sessions, scaled(10_000))
  end

  defp row(ctx, name \\ "m-one"), do: Table.get(ctx.table, "test", name)
end
