defmodule CodingAgentFramework.MailboxReconnectTest do
  @moduledoc """
  The operator's reconnect of an MCP server (F-781, `Mailbox.reconnect_mcp/4`) over a real
  `Sessions`, `Registry`, `Transcripts` and `Inlet`, real dtach and tmux in this test's own
  directory, and `ScreenStandIn` in place of Claude Code 2.1.354, the release whose result lines
  were measured. The stand-in draws the line a test wrote for the server it is asked for, as
  2.1.354 draws it, and runs no turn. Its checks and its hold are the reload's (`Reload.tla`),
  which `MailboxTypedTest` and `MailboxReloadTest` check.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Grants, Inlet, Mailbox, ScreenStandIn, Sessions}
  alias CodingAgentFramework.{SessionsSetup, Transcripts}

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end, operator: "operator"),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      inlet: start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)}),
      registry: ctx.registry,
      transcripts: transcripts,
      accounts: accounts,
      home: ctx.dir
    ]

    {:ok, mailbox: start_supervised!({Mailbox, mopts})}
  end

  test "each measured line answers its outcome, by name and for all", ctx do
    main(ctx, "2.1.354")

    lines = %{
      "docs" => "Reconnected to docs",
      "down" => "Couldn't reconnect to down",
      "nosuch" => ~s(MCP server "nosuch" not found)
    }

    for {server, line} <- lines, do: answers(ctx, server, line)

    assert {:ok, %{done: :reconnected, server: "docs"}} = reconnect(ctx, "docs")
    assert {:ok, %{done: :failed, server: "down"}} = reconnect(ctx, "down")
    assert {:refused, {:no_server, "nosuch"}} = reconnect(ctx, "nosuch")

    for {line, done} <- [
          {"Reconnected 2 of 2 MCP servers", %{done: :reconnected}},
          {"No MCP servers need reconnecting", %{done: :none_needed}},
          {"Reconnected 1 of 3 MCP servers (2 still not connected · run /mcp to check)",
           %{done: :failed, connected: 1, of: 3}}
        ] do
      answers(ctx, "all", line)
      assert {:ok, ^done} = reconnect(ctx, :all)
    end

    assert ScreenStandIn.submitted(ctx.dir) ==
             ~w(docs down nosuch all all all) |> Enum.map(&("/mcp reconnect " <> &1))
  end

  # A late line of an earlier reconnect, or one the wording does not know, is never this one's.
  test "a line that names another server, or that no wording knows, is unknown", ctx do
    main(ctx, "2.1.354")
    answers(ctx, "docs", "Reconnected to other")
    answers(ctx, "all", "Reconnected some MCP servers")

    assert {:unknown, {:line, line}} = reconnect(ctx, "docs", result: scaled(300))
    assert line =~ "Reconnected to other"
    assert {:unknown, {:line, line}} = reconnect(ctx, :all, result: scaled(300))
    assert line =~ "Reconnected some MCP servers"

    # No line at all within the bound.
    assert {:unknown, {:no_result, _}} = reconnect(ctx, "quiet", result: scaled(300))
  end

  test "a bad name, an old release, or no session to type into, types nothing", ctx do
    main(ctx, "2.1.354")

    for name <- ["two words", "tab\there", "line\nbreak", "", String.duplicate("x", 400)] do
      assert {:refused, {:bad_server, ^name}} = reconnect(ctx, name)
    end

    assert {:refused, {:bad_server, "all", :use_all}} = reconnect(ctx, "all")
    assert ScreenStandIn.submitted(ctx.dir) == []

    assert {:refused, {:no_agent, "d9"}} = Mailbox.reconnect_mcp(ctx.mailbox, "d9", "docs")

    d1 = %{host: "test", name: "d1", socket: "d1", account: "work", cwd: ctx.dir}
    Sessions.Table.starting(ctx.table, Map.merge(d1, %{role: "delegate", resume: nil}))
    assert {:refused, :headless} = Mailbox.reconnect_mcp(ctx.mailbox, "d1", "docs")
  end

  test "a release with no measured wording is refused as too old, with nothing typed", ctx do
    main(ctx, "2.1.322")

    assert {:refused, {:unknown_command, "/mcp reconnect"}} = reconnect(ctx, "docs")
    assert ScreenStandIn.submitted(ctx.dir) == []
  end

  # F-781d: `calls:` is read where the keys would go, so a refusal there types nothing.
  test "a call check that refuses types nothing, and one that passes lets it be typed", ctx do
    main(ctx, "2.1.354")
    answers(ctx, "caf", "Reconnected to caf")
    open = fn -> {:refused, {:open_calls, ["message"]}} end

    assert {:refused, {:open_calls, ["message"]}} = reconnect(ctx, "caf", calls: open)
    assert ScreenStandIn.submitted(ctx.dir) == []

    assert {:ok, %{done: :reconnected, server: "caf"}} =
             reconnect(ctx, "caf", calls: fn -> :ok end)

    assert ScreenStandIn.submitted(ctx.dir) == ["/mcp reconnect caf"]
  end

  # An ask answers its id at once, and its answer comes as a message, which Mailbox types: no
  # part of it goes over caf's connection, so a reconnect of caf between the two loses nothing.
  test "an ask open across a reconnect of caf has its answer delivered after it", ctx do
    main(ctx, "2.1.354")
    answers(ctx, "caf", "Reconnected to caf")

    question = %{
      "header" => "Base",
      "question" => "Which way?",
      "multiSelect" => false,
      "options" => [
        %{"label" => "Rebase", "description" => "a straight history"},
        %{"label" => "Merge", "description" => "keeps the merge commit"}
      ]
    }

    assert {:ok, {:asked, ask, _push}} = Mailbox.ask(ctx.mailbox, "main", [question])
    assert {:ok, %{done: :reconnected, server: "caf"}} = reconnect(ctx, "caf")
    assert ScreenStandIn.submitted(ctx.dir) == ["/mcp reconnect caf"]

    answer = [%{"labels" => ["Rebase"], "text" => ""}]
    assert {:ok, {:queued, _}} = Mailbox.answer(ctx.mailbox, ask, answer)

    assert {:ok, [_, line]} =
             await(
               fn ->
                 case ScreenStandIn.submitted(ctx.dir) do
                   [_, _] = lines -> {:ok, lines}
                   lines -> lines
                 end
               end,
               scaled(10_000)
             )

    assert line =~ "Rebase" and line =~ "[answer #{ask} "
  end

  defp reconnect(ctx, server, opts \\ []),
    do: Mailbox.reconnect_mcp(ctx.mailbox, "main", server, opts)

  # The line the stand-in draws under the next `/mcp reconnect <server>`.
  defp answers(ctx, server, line) do
    File.mkdir_p!(Path.join(ctx.dir, "reconnect"))
    File.write!(Path.join([ctx.dir, "reconnect", server]), line)
  end

  defp main(ctx, release) do
    claude = ScreenStandIn.write!(ctx.dir, release, stand_in_idle())
    launch = Keyword.put(SessionsSetup.launch(ctx, :at_start), :claude, claude)
    {:ok, %{pid: pid}} = Sessions.start(ctx.sessions, "main", ctx.account, launch)
    # Nothing is typed while the turn of the start's prompt still runs.
    SessionsSetup.stored_idle(ctx, pid)
    :ok
  end
end
