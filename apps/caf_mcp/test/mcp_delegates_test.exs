defmodule CodingAgentFramework.MCPDelegatesTest do
  # `start_delegate`, `run_delegate`, `agents`, `look` and `transcript` over a real `Delegates`,
  # `Sessions`, `Stream`, `Transcripts` and `Tracker`, real dtach and tmux, a git repository in
  # this test's own directory (two projects share it), and the headless stand-in for Claude Code.
  # The test is the MCP client, with a token, and cues as the embedding app's wiring would.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Delegates, Grants, Mailbox, MCP, Sessions, SessionsSetup}
  alias CodingAgentFramework.Stream
  alias CodingAgentFramework.{Tracker, TrackerSetup, Transcripts, Usage}
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Acts
  alias CodingAgentFramework.{HeadlessStandIn, Operator}

  # This app does not use `caf_cli`, so the list is the test's own.
  @efforts ~w(low medium high xhigh max)

  setup {SessionsSetup, :sessions}

  setup ctx do
    repo = Path.join(ctx.dir, "repo")
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {_, 0} = System.cmd(program!(:git), ["init", "-q", "-b", "main", repo], env: git)
    commit = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "i"]
    {_, 0} = System.cmd(program!(:git), commit ++ ["--allow-empty"], env: git)

    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    {:ok, file} = Accounts.usage_file(accounts, "work")
    File.mkdir_p!(Path.dirname(file))
    week = %{"seven_day" => %{"used_percentage" => 25, "resets_at" => 4_000_000_000}}
    File.write!(file, JSON.encode!(%{"rate_limits" => week}))
    db = Path.join(ctx.dir, "caf.db")
    usage = start_supervised!({Usage, accounts: accounts, host: "test", db: db})
    {:ok, _} = Usage.read(usage)

    transcripts =
      start_supervised!(
        {Transcripts, programs: programs(), accounts: ["work"], db: db, interval: 3_600_000}
      )

    project = %{
      name: "app",
      repo: repo,
      trunk: "main",
      remote: nil,
      setup: [],
      setup_timeout: scaled(10_000)
    }

    project = Map.merge(project, %{env: %{"HOME" => ctx.dir}, branches: ~r/\Aunit\//, cap: 2})

    # F-708: `slow`'s setup reads one byte from the fifo, so it holds the launch until the test
    # writes it. The test keeps the fifo open read-write, so no open blocks, and a byte written
    # before the setup opens it waits in the pipe. `broken`'s setup fails.
    fifo = Path.join(ctx.dir, "setup.fifo")
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])
    {:ok, hold} = :file.open(String.to_charlist(fifo), [:read, :write, :raw])
    slow = %{project | name: "slow", setup: [[program!(:head), "-c", "1", fifo]]}
    broken = %{project | name: "broken", setup: [[program!(:cat), Path.join(ctx.dir, "none")]]}

    {:ok, dtable} = Table.open(db)
    {:ok, mtable} = Mailbox.Table.open(db)

    # The main sessions are agent rows, declared as the embedding app declares them until
    # `Mains`; `app-old` and `lib-old` stand for earlier delegates of `main` and `lmain`.
    for {name, project} <- [{"main", "app"}, {"lmain", "lib"}],
        do: Sessions.Table.declare(ctx.table, "test", name, project)

    {:ok, agents} = Sessions.Agents.open(db, "test")
    old = [%{name: "app-old", parent: "main"}, %{name: "lib-old", parent: "lmain"}]
    tree = fn -> old ++ Sessions.Agents.read_tree(agents) end

    grants = Grants.new(tree, operator: "op")

    mailbox =
      start_supervised!(
        {Mailbox, db: db, grants: grants, stream: ctx.stream, sessions_db: db, host: "test"}
      )

    delegates =
      start_supervised!(
        {Delegates,
         host: "test",
         db: db,
         sessions_db: db,
         sessions: ctx.sessions,
         stream: ctx.stream,
         usage: usage,
         accounts: accounts,
         transcripts: transcripts,
         mailbox: mailbox,
         launch:
           SessionsSetup.headless(ctx, :on_message)
           |> Keyword.take([:claude, :env, :tool_timeout]),
         projects: %{
           "app" => project,
           "lib" => %{project | name: "lib"},
           "slow" => slow,
           "broken" => broken
         },
         press: ctx.press}
      )

    sources = [
      {Tracker.TableSource, table: Transcripts.Table, db: db, host: "test", account: "work"},
      # An account no reader reads, so its source stays unread.
      {Tracker.TableSource, table: Transcripts.Table, db: db, host: "test", account: "spare"},
      {Tracker.TableSource, table: Sessions.Table, db: db, host: "test"},
      {Tracker.TableSource, table: Stream.Table, db: db, host: "test"}
    ]

    tracker =
      TrackerSetup.loaded([sources: sources, timer: false], &start_supervised!({Tracker, &1}))

    acts =
      start_supervised!(
        {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "s1", host: "test", instance: "d"}
      )

    mcp =
      start_supervised!(
        {MCP,
         dir: Path.join(ctx.dir, "mcp"),
         port: 4791,
         grants: grants,
         acts: acts,
         mailbox: {Mailbox, mailbox},
         delegates: {Delegates, delegates},
         services: {__MODULE__, :unused},
         workstation: "ws",
         tracker: {Tracker, tracker},
         stream: {Stream, ctx.stream},
         transcripts: {Transcripts, transcripts},
         place: fn _ -> {:refused, :none} end,
         live: fn _ -> :ok end,
         last_run: fn _ -> nil end,
         tool_timeout: 600_000,
         margin: 60_000,
         efforts: @efforts,
         widget_rules: {__MODULE__, version: 1}}
      )

    tokens =
      for a <- ~w(main lmain app-old app-unit-one stray), into: %{} do
        {:ok, path} = MCP.issue(mcp, a)
        {a, JSON.decode!(File.read!(path))["mcpServers"]["caf"]["headers"]["x-caf-token"]}
      end

    %{mcp: mcp, tokens: tokens, delegates: delegates, dtable: dtable, mailbox: mailbox}
    |> Map.put(:table, ctx.table)
    |> Map.merge(%{tracker: tracker, transcripts: transcripts})
    |> Map.merge(%{acts: acts, mtable: mtable, hold: hold})
  end

  defmodule BrokenSocket do
    @moduledoc false
    # A connection whose client is gone: the request reads as in `Plug.Test`, and the answer's
    # write raises, as Bandit's does when the socket refuses it.
    defdelegate read_req_body(payload, opts), to: Plug.Adapters.Test.Conn
    def send_resp(_payload, _status, _headers, _body), do: raise(ArgumentError, "closed")
  end

  # A line to the stand-in is written whole to its input before the act settles; the stand-in
  # records it once it reads it, a little later. So a test waits for the record.
  defp took(ctx, record) do
    await(fn -> if record in HeadlessStandIn.taken(ctx.dir), do: {:ok, record} end)
  end

  defp request(ctx, agent, name, args) do
    body = %{jsonrpc: "2.0", id: 1, method: "tools/call", params: %{name: name, arguments: args}}

    Plug.Test.conn(:post, "/mcp", JSON.encode!(body))
    |> Plug.Conn.put_req_header("x-caf-token", ctx.tokens[agent])
  end

  # The answer as the client reads it, each raw text item (F-435) put back in the field that
  # names it.
  defp tool(ctx, agent, name, args) do
    [%{"text" => text} | items] = content(ctx, agent, name, args)

    case JSON.decode!(text) do
      %{"ok" => ok} when is_map(ok) ->
        %{
          "ok" =>
            Map.new(ok, fn
              {k, %{"text_item" => n}} -> {k, Enum.at(items, n - 2)["text"]}
              kv -> kv
            end)
        }

      other ->
        other
    end
  end

  defp content(ctx, agent, name, args) do
    conn = request(ctx, agent, name, args) |> MCP.Plug.call(MCP.Plug.init(mcp: ctx.mcp))
    %{"result" => %{"content" => content}} = JSON.decode!(conn.resp_body)
    content
  end

  defp start_args(branch),
    do: %{"project" => "app", "branch" => branch, "model" => "opus", "brief" => "Review it."}

  test "start_delegate takes the delegate's own launch options, which Delegates checks", ctx do
    args = &Map.put(start_args("unit/one"), "options", &1)
    bad = %{"refused" => ["bad_option", "env", ["reserved", "HOME"]]}
    assert started(ctx, "main", args.(%{"env" => %{"HOME" => "/x"}})) == bad
    options = %{"add_dirs" => ["/srv/docs"], "allowed_tools" => ["Read"]}
    assert %{"ok" => _} = started(ctx, "main", args.(options))
    assert [%{name: name}] = Table.with_status(ctx.dtable, "test", ~w(running finished))
    assert JSON.decode!(agent(ctx, name).options) == options
  end

  test "a host goes to Delegates, and one with no node is refused by its name", ctx do
    args = Map.put(start_args("unit/one"), "host", "mac")
    refused = %{"refused" => ["no_node", "mac"]}
    assert started(ctx, "main", args) == refused
    assert tool(ctx, "main", "run_delegate", Map.put(args, "timeout", 60_000)) == refused
    assert started(ctx, "main", Map.put(args, "host", 7)) == %{"refused" => ["bad", "args"]}
    assert Table.rows(ctx.dtable, "test") == []
  end

  # F-200: both tools take `effort`, which `Delegates` checks before any row.
  test "start_delegate and run_delegate take an effort, which Delegates checks", ctx do
    for tool <- ~w(start_delegate run_delegate) do
      [%{inputSchema: %{properties: properties, required: required}}] =
        Enum.filter(MCP.tools(ctx.mcp, "main"), &(&1.name == tool))

      # The levels are the `enum`'s: the app's list, which `ClaudeCLI.efforts/0` is in the
      # surface (its test checks that), and the real `Delegates` refuses any other below.
      assert %{type: "string", enum: @efforts} = properties.effort
      refute "effort" in required
    end

    args = &Map.put(start_args("unit/one"), "effort", &1)

    assert started(ctx, "main", args.("ultra")) == %{
             "refused" => ["effort", "ultra"]
           }

    assert started(ctx, "main", args.(3)) == %{"refused" => ["effort", 3]}
    assert Table.rows(ctx.dtable, "test") == []

    assert %{"ok" => %{"delegate" => "app-unit-one"}} =
             started(ctx, "main", args.("high"))

    assert [%{name: name, effort: "high"}] = Table.rows(ctx.dtable, "test")
    assert {:ok, launch} = Delegates.launch(ctx.delegates, name)
    assert launch[:effort] == "high"

    # A null effort is none named: the delegate takes the default, medium (F-508).
    none = Map.put(start_args("unit/two"), "effort", nil)
    assert %{"ok" => %{"delegate" => "app-unit-two"}} = started(ctx, "main", none)

    assert %{effort: "medium"} =
             Enum.find(Table.rows(ctx.dtable, "test"), &(&1.name == "app-unit-two"))
  end

  test "run_delegate's effort is on its delegate's row", ctx do
    args = Map.merge(start_args("unit/one"), %{"timeout" => 60_000, "effort" => "low"})
    call = Task.async(fn -> tool(ctx, "main", "run_delegate", args) end)
    {:ok, %{effort: "low"}} = cue_until(ctx, &(&1.report == "taken"))

    assert %{"ok" => %{"delegate" => "app-unit-one", "status" => "finished"}} =
             Task.await(call, scaled(5_000))
  end

  test "start_delegate is the main session's, by its token, and answers the name at once", ctx do
    args = Map.put(start_args("unit/one"), "parent", "app-old")
    assert started(ctx, "main", args) == %{"ok" => %{"delegate" => "app-unit-one"}}

    assert [%{name: "app-unit-one"}] = Table.with_status(ctx.dtable, "test", ~w(running finished))
    assert %{parent: "main"} = agent(ctx, "app-unit-one")

    assert started(ctx, "app-old", start_args("unit/two")) ==
             %{"refused" => "main_session_only"}

    assert tool(ctx, "stray", "run_delegate", Map.put(start_args("unit/two"), "timeout", 1000)) ==
             %{"refused" => ["unknown_agent", "stray"]}

    assert started(ctx, "main", %{start_args("x") | "brief" => 1}) ==
             %{"refused" => ["bad", "args"]}

    assert started(ctx, "main", start_args("main")) ==
             %{"refused" => ["bad", "branch"]}

    assert tool(
             ctx,
             "main",
             "run_delegate",
             Map.put(start_args("unit/two"), "timeout", 86_400_001)
           ) ==
             %{"refused" => ["bad", "args"]}

    assert length(Table.with_status(ctx.dtable, "test", ~w(starting running finished))) == 1
    assert [%{agent: "main", state: "answered"} | _] = MCP.calls(ctx.mcp)
  end

  # F-708 (`Later.tla`): the answer comes once the row claims the name, while the project's
  # setup still holds the launch; the outcome then comes as the call's one message.
  test "start_delegate answers at its claim, before its launch ends; started is its message",
       ctx do
    args = %{start_args("unit/slow") | "project" => "slow"}

    assert %{"ok" => %{"delegate" => "slow-unit-slow", "act" => act, "call" => call}} =
             early = tool(ctx, "main", "start_delegate", args)

    assert %{status: "starting", name: "slow-unit-slow"} = Table.get(ctx.dtable, act)
    assert %{state: "later"} = Enum.find(MCP.calls(ctx.mcp), &(&1.id == call))
    assert outcomes(ctx, call) == []

    :ok = :file.write(ctx.hold, "g")
    assert told(ctx, early) == %{"ok" => %{"delegate" => "slow-unit-slow"}}
    assert Table.get(ctx.dtable, act).status in ~w(running finished)
    # F-1083: a good start is news.
    assert [%{wake: 2}] = outcomes(ctx, call)
  end

  test "start_delegate refused after its claim tells the refusal as its message", ctx do
    args = %{start_args("unit/broken") | "project" => "broken"}

    assert %{"ok" => %{"delegate" => "broken-unit-broken", "act" => act}} =
             early = tool(ctx, "main", "start_delegate", args)

    assert %{"refused" => _reason} = told(ctx, early)
    assert [%{wake: 1}] = outcomes(ctx, early["ok"]["call"])
    assert %{status: "refused"} = Table.get(ctx.dtable, act)
  end

  test "run_delegate answers the report, which is then never held for a message", ctx do
    args = Map.put(start_args("unit/one"), "timeout", 60_000)
    call = Task.async(fn -> tool(ctx, "main", "run_delegate", args) end)

    {:ok, row} = cue_until(ctx, &(&1.report == "taken"))

    assert %{"ok" => %{"delegate" => "app-unit-one", "status" => "finished", "report" => text}} =
             Task.await(call, scaled(5_000))

    assert text == "done #{row.brief_uuid}" and text == row.text

    assert {:ok, %{status: "delivered", via: "call"}} =
             Mailbox.answer_to(ctx.mailbox, row.brief_uuid)
  end

  test "a run_delegate answer whose write fails makes the report due again, first", ctx do
    args = Map.put(start_args("unit/one"), "timeout", 60_000)
    conn = request(ctx, "main", "run_delegate", args)
    conn = %{conn | adapter: {BrokenSocket, elem(conn.adapter, 1)}}

    call =
      Task.async(fn ->
        try do
          MCP.Plug.call(conn, MCP.Plug.init(mcp: ctx.mcp))
        rescue
          e -> e
        end
      end)

    {:ok, _} = cue_until(ctx, &(&1.status == "finished"))
    assert %ArgumentError{message: "closed"} = Task.await(call, scaled(20_000))

    assert %{report: "taken", brief_uuid: u} =
             List.first(Table.with_status(ctx.dtable, "test", ~w(finished)))

    # Due again, for its parent's next transport, which is a later unit's.
    assert {:ok, %{status: "queued", via: nil, kind: "reply"}} = Mailbox.answer_to(ctx.mailbox, u)
  end

  test "run_delegate at its timeout answers unknown with the name; the report stays due", ctx do
    # While the file is there, the stand-in's turn waits on a permission request.
    File.write!(Path.join(ctx.dir, "hold"), "")
    args = Map.put(start_args("unit/one"), "timeout", 10_000)

    assert tool(ctx, "main", "run_delegate", args) ==
             %{"unknown" => %{"delegate" => "app-unit-one", "reason" => "timeout"}}

    [%{name: name, brief_uuid: u}] = Table.with_status(ctx.dtable, "test", ~w(running finished))
    %{session_id: sid} = agent(ctx, name)

    {:ok, _} = await(fn -> requested(ctx, sid, "req-" <> u) end, scaled(10_000))
    {:ok, _} = Stream.write(ctx.stream, sid, {:answer, "req-" <> u, :allow})

    {:ok, _} = cue_until(ctx, &(&1.status == "finished" and &1.report == "taken"))
    assert {:ok, %{status: "queued", from: "app-unit-one"}} = Mailbox.answer_to(ctx.mailbox, u)
  end

  # F-943: with a command of the delegate open, the answer holds the last reply and names it. The
  # wait has to hold the start and the brief's result, so it grows with the host's load.
  test "run_delegate at its timeout answers the last reply and the work still open", ctx do
    {_, 0} = System.cmd(program!(:mkfifo), [Path.join(ctx.dir, "bg.fifo")])
    args = Map.merge(start_args("unit/one"), %{"brief" => "bg go", "timeout" => scaled(10_000)})
    answer = tool(ctx, "main", "run_delegate", args)
    [%{brief_uuid: u, report: "none"}] = Table.with_status(ctx.dtable, "test", ["running"])

    assert answer == %{
             "unknown" => %{
               "delegate" => "app-unit-one",
               "reason" => "timeout",
               "open" => ["wait"],
               "last_reply" => "done #{u}"
             }
           }
  end

  # F-981: nothing cues `Delegates` here, so no settle reads the end before the timeout.
  test "run_delegate at its timeout says the process is gone and what to do then", ctx do
    {_, 0} = System.cmd(program!(:mkfifo), [Path.join(ctx.dir, "bg.fifo")])
    args = Map.merge(start_args("unit/one"), %{"brief" => "bg go", "timeout" => scaled(10_000)})
    call = Task.async(fn -> tool(ctx, "main", "run_delegate", args) end)

    {:ok, reply} =
      await(fn ->
        case Delegates.open_work(ctx.delegates, "main", "app-unit-one") do
          {:ok, %{open: ["wait"], reply: "done " <> _ = reply, gone: false}} -> {:ok, reply}
          other -> {:waiting, other}
        end
      end)

    # The stand-in's background command has a pid file too, so the pid is the agent row's.
    kill(agent(ctx, "app-unit-one").pid)

    assert %{"unknown" => %{"next" => next} = said} = Task.await(call, scaled(30_000))

    assert Map.delete(said, "next") == %{
             "delegate" => "app-unit-one",
             "reason" => "timeout",
             "open" => ["wait"],
             "last_reply" => reply,
             "gone" => true
           }

    assert next =~ "The process of app-unit-one is gone before it reported"
    assert next =~ "start a delegate for it"
  end

  test "a fix is the parent's, once per state, and never acts on a state that moved", ctx do
    File.write!(Path.join(ctx.dir, "hold"), "")
    {req_one, _} = stuck(ctx, "unit/one")
    {req_two, _} = stuck(ctx, "unit/two")
    one = %{"agent" => "app-unit-one"}
    two = %{"agent" => "app-unit-two"}

    assert tool(ctx, "app-old", "interrupt", one) == %{"refused" => "only_parent_fixes"}

    # A main session's end is the operator's grant (F-519): no agent ends one.
    assert tool(ctx, "app-old", "end", %{"agent" => "main"}) == %{"refused" => "operator_only"}

    assert tool(ctx, "stray", "resume", one) == %{"refused" => ["unknown_agent", "stray"]}
    answer = Map.merge(one, %{"request" => req_one, "label" => "maybe"})
    assert tool(ctx, "main", "answer", answer) == %{"refused" => ["bad", "args"]}

    # The old key `dialog` is refused with its new name (F-557), with no alias, even beside
    # `request`, and the answer's last item says what to call next.
    old = Map.merge(one, %{"dialog" => req_one, "label" => "allow"})
    renamed = %{"refused" => ["renamed_argument", "answer", "dialog", "request"]}

    hint =
      "The `answer` argument `dialog` is now `request`. " <>
        "Call `reload_tools` to read your tools again, then call `answer` with `request`."

    for args <- [old, Map.put(old, "request", req_one)] do
      assert [%{"text" => text}, %{"type" => "text", "text" => ^hint}] =
               content(ctx, "main", "answer", args)

      assert JSON.decode!(text) == renamed
    end

    assert {:ok, []} = Acts.rows(ctx.acts)

    # The act reads the state again: one that moved since the claim is not acted on.
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", "app-unit-one")
    stored = CodingAgentFramework.Store.text(state)
    stale = %{state | offset: state.offset - 1}

    assert {:refused, {:moved, ^state}} =
             Delegates.fix(ctx.delegates, "main", "app-unit-one", :interrupt, stale)

    # What a fix needs of the state is checked before the claim (F-149): a fix the state refuses
    # takes no claim, so the next fix of that state is taken.
    assert tool(ctx, "main", "resume", one) == %{"refused" => "live"}
    assert tool(ctx, "main", "end", one) == %{"refused" => ["report", "none"]}
    assert {:ok, []} = Acts.rows(ctx.acts)

    # An answer moves the state at once: its request is no longer held.
    for {agent, req} <- [{one, req_one}, {two, req_two}] do
      assert %{"ok" => %{"settled" => %{"ok" => "verified"}}} =
               tool(
                 ctx,
                 "main",
                 "answer",
                 Map.merge(agent, %{"request" => req, "label" => "allow"})
               )
    end

    # A claim still open on a state refuses a second fix as claimed.
    {:ok, _} = cue_until(ctx, &(&1.name == "app-unit-two" and &1.status == "finished"))
    {:ok, now} = Delegates.fix_state(ctx.delegates, "main", "app-unit-two")
    {:ok, id} = Acts.claim(ctx.acts, "main", "app-unit-two", now, :end)
    assert tool(ctx, "main", "end", two) == %{"refused" => ["claimed", "main"]}

    assert {:ok, [%{state: ^stored} = r1, %{target: "app-unit-two"} = r2, %{id: ^id} = r3]} =
             Acts.rows(ctx.acts)

    assert {r1.outcome, r2.outcome, r3.status} == {"verified", "verified", "claimed"}
    refute "interrupt" in HeadlessStandIn.taken(ctx.dir)
    assert {:ok, _} = took(ctx, "answer #{req_one}")
    assert {:ok, _} = took(ctx, "answer #{req_two}")
  end

  # F-147's new-1: a claim settled refused kept its state, so the answer with the right id
  # waited for the state to move. The id is now checked before the claim, as the label is.
  test "an answer's request is checked before its claim, so a wrong id takes nothing", ctx do
    File.write!(Path.join(ctx.dir, "hold"), "")
    {req, _} = stuck(ctx, "unit/one")
    answer = &%{"agent" => "app-unit-one", "request" => &1, "label" => "allow"}
    unheld = req <> "-nope"

    assert tool(ctx, "main", "answer", answer.(unheld)) == %{"refused" => ["not_held", unheld]}
    assert tool(ctx, "main", "answer", answer.("")) == %{"refused" => ["not_held", ""]}
    assert {:ok, []} = Acts.rows(ctx.acts)

    # The state was never claimed: the answer with the right id is taken, and moves it.
    assert %{"ok" => %{"claim" => claim, "settled" => %{"ok" => "verified"}}} =
             tool(ctx, "main", "answer", answer.(req))

    assert {:ok, [%{id: ^claim, act: "answer", outcome: "verified"}]} = Acts.rows(ctx.acts)
    assert {:ok, _} = took(ctx, "answer #{req}")

    # The request is answered, so it is held no more: refused again, with no second claim.
    assert tool(ctx, "main", "answer", answer.(req)) == %{"refused" => ["not_held", req]}
    assert {:ok, [_]} = Acts.rows(ctx.acts)

    # Each call is written and answered, a refused one too.
    assert for(%{tool: "answer", state: state} <- MCP.calls(ctx.mcp), do: state) ==
             List.duplicate("answered", 4)
  end

  # F-996: Escape over a screen no reading knows may refuse a call only a person may answer.
  # This delegate is headless and has no such prompt, so an answer that reaches `Sessions` is
  # refused there, `settled`.
  test "an unreadable screen's prompt: a parent may redraw, only the operator interrupts", ctx do
    File.write!(Path.join(ctx.dir, "hold"), "")
    {_req, _} = stuck(ctx, "unit/one")
    id = "unreadable:app-unit-one:7"
    args = &%{"agent" => "app-unit-one", "request" => id, "label" => &1}

    assert tool(ctx, "main", "answer", args.("interrupt")) ==
             %{"refused" => ["operator_only", "interrupt"]}

    assert {:ok, []} = Acts.rows(ctx.acts)

    # The refusal frees the state each time, so the next answer is not refused as claimed.
    assert tool(ctx, "main", "answer", args.("redraw")) == %{"refused" => "settled"}
    assert Operator.answer(ctx.mcp, "app-unit-one", id, "interrupt") == {:refused, :settled}
    assert tool(ctx, "main", "answer", args.("redraw")) == %{"refused" => "settled"}
  end

  test "an interrupt goes in under a claim; a stop only once the report is delivered", ctx do
    args = Map.put(start_args("unit/one"), "timeout", 60_000)
    call = Task.async(fn -> tool(ctx, "main", "run_delegate", args) end)
    {:ok, _} = cue_until(ctx, &(&1.report == "taken"))
    assert %{"ok" => %{"status" => "finished"}} = Task.await(call, scaled(5_000))

    File.write!(Path.join(ctx.dir, "hold"), "")
    {req, _} = stuck(ctx, "unit/two")
    two = %{"agent" => "app-unit-two"}

    # Whether its result is read before the state is read again is the stand-in's timing.
    assert %{"ok" => %{"settled" => %{"ok" => settled}}} = tool(ctx, "main", "interrupt", two)
    assert settled in ~w(verified not_verified)

    {:ok, row} = cue_until(ctx, &(&1.name == "app-unit-two" and &1.status == "finished"))
    assert {:ok, %{held: []}} = Delegates.fix_state(ctx.delegates, "main", "app-unit-two")
    refute "answer #{req}" in HeadlessStandIn.taken(ctx.dir)

    # run_delegate's report reached its caller; the other one is on its way to its parent.
    assert row.report == "taken"
    {:ok, _} = Mailbox.take_report(ctx.mailbox, "main", "app-unit-two")
    assert told(ctx, tool(ctx, "main", "end", two)) == %{"refused" => ["report", "sending"]}

    # Its report handed but not delivered is what the stop meets when it acts, after its claim:
    # the claim settles not verified, and since the stop acted on nothing its state is free
    # (F-231's new-6): a second stop of the same state is taken, and meets the same refusal.
    # Each answers once its claim is taken, and its outcome comes as a message (F-709).
    assert told(ctx, tool(ctx, "main", "end", two)) == %{"refused" => ["report", "sending"]}

    assert %{"ok" => %{"done" => "stopped", "settled" => %{"ok" => "verified"}}} =
             told(ctx, tool(ctx, "main", "end", %{"agent" => "app-unit-one"}))

    assert {:ok,
            [
              _,
              %{outcome: "not_verified", state: nil, acted_at: nil},
              %{outcome: "not_verified", state: nil, acted_at: nil},
              %{target: "app-unit-one", outcome: "verified"}
            ]} = Acts.rows(ctx.acts)

    # F-461: a stop is idempotent. Stopped once, the delegate's next stop answers ok, and takes
    # no claim.
    {:ok, rows} = Acts.rows(ctx.acts)
    one = %{"agent" => "app-unit-one"}
    assert tool(ctx, "main", "end", one) == %{"ok" => "already_stopped"}
    assert Acts.rows(ctx.acts) == {:ok, rows}

    # The operator's forced stop answers the same, with no claim and no rows settled.
    assert Operator.end(ctx.mcp, "app-unit-one", force: true) == {:ok, :already_stopped}
    assert Acts.rows(ctx.acts) == {:ok, rows}

    assert {:ok, _} = took(ctx, "interrupt")
    assert {:ok, _} = took(ctx, "end")
  end

  # F-1076 (`StopClaim.tla`'s EndTakes): the parent mostly knows the report, which waits as news.
  describe "an end of a delegate whose report waits as news" do
    setup ctx do
      %{"ok" => _} = started(ctx, "main", start_args("unit/one"))
      {:ok, row} = cue_until(ctx, &(&1.status == "finished" and &1.report == "taken"))
      {:ok, %{id: id, status: "queued"}} = Mailbox.answer_to(ctx.mailbox, row.brief_uuid)
      :ok = Mailbox.Table.update(ctx.mtable, id, wake: 2)
      %{report: id, text: row.text}
    end

    test "answers its text, once, and ends it", ctx do
      %{text: text} = ctx
      assert %{"ok" => %{"report" => ^text, "outcome" => "message"}} = early = ends(ctx)
      assert %{"ok" => %{"done" => "stopped"}} = told(ctx, early)
      # F-1083: the parent read the report in the first answer, so the good outcome is news.
      assert [%{wake: 2}] = outcomes(ctx, early["ok"]["call"])
      assert %{status: "delivered", via: "call"} = report(ctx)
      assert Mailbox.take_report(ctx.mailbox, "main", "app-unit-one") == {:refused, :not_due}
    end

    test "leaves a report that another delivery has, and is refused by it", ctx do
      # Another call has the row: this process, until it says how its write went.
      {:ok, %{id: id}} = Mailbox.take_report(ctx.mailbox, "main", "app-unit-one")
      assert %{"ok" => ok} = early = ends(ctx)
      refute Map.has_key?(ok, "report")
      assert told(ctx, early) == %{"refused" => ["report", "sending"]}
      assert [%{wake: 1}] = outcomes(ctx, ok["call"])
      assert %{status: "sending"} = report(ctx)
      assert Mailbox.told(ctx.mailbox, id, :written) == {:ok, :delivered}
    end

    test "keeps the report from any other delivery until its answer is written", ctx do
      answer =
        ends(ctx, fn answer ->
          :ok = Mailbox.Table.update(ctx.mtable, ctx.report, created_at: 0)
          Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})
          assert Mailbox.take_report(ctx.mailbox, "main", "app-unit-one") == {:refused, :not_due}
          assert %{status: "sending", via: "call"} = report(ctx)
          # The stop waits for the write: the delegate runs still.
          assert agent(ctx, "app-unit-one").status == "running"
          answer
        end)

      assert %{"ok" => %{"done" => "stopped"}} = told(ctx, MCP.json(answer))
      assert %{status: "delivered"} = report(ctx)
    end

    test "is refused when its answer is not written, and the report is due again", ctx do
      %{text: text} = ctx
      assert {:error, {:ok, %{report: ^text}} = lost} = ends(ctx, &{:error, &1})
      assert told(ctx, MCP.json(lost)) == %{"refused" => ["report", "queued"]}
      assert %{status: "queued", via: nil} = report(ctx)
      assert %{"ok" => %{"report" => ^text}} = again = ends(ctx)
      assert %{"ok" => %{"done" => "stopped"}} = told(ctx, again)
    end

    test "is refused when the process that writes its answer ends first", ctx do
      test = self()

      write = fn answer ->
        send(test, {:lost, answer})
        exit(:closed)
      end

      {pid, ref} = spawn_monitor(fn -> ends(ctx, write) end)

      assert_receive {:lost, lost}, scaled(10_000)
      assert_receive {:DOWN, ^ref, :process, ^pid, :closed}, scaled(5_000)
      assert told(ctx, MCP.json(lost)) == %{"refused" => ["report", "queued"]}
      assert %{status: "queued"} = report(ctx)
    end

    test "that is refused after the take leaves the parent the text and says so", ctx do
      %{text: text} = ctx

      # A message to the delegate comes while the answer is written.
      answer =
        ends(ctx, fn answer ->
          {:ok, _} = Mailbox.message(ctx.mailbox, "main", "app-unit-one", "One more.")
          answer
        end)

      assert {:ok, %{report: ^text}} = answer
      assert %{"refused" => _} = told(ctx, MCP.json(answer))
      assert %{status: "delivered"} = report(ctx)
      assert agent(ctx, "app-unit-one").status == "running"
    end
  end

  defp ends(ctx), do: tool(ctx, "main", "end", %{"agent" => "app-unit-one"})

  defp ends(ctx, write),
    do: MCP.answer(ctx.mcp, "main", "end", %{"agent" => "app-unit-one"}, write, nil)

  defp report(ctx), do: Mailbox.Table.get(ctx.mtable, ctx.report)

  test "resume starts a dead delegate again through Delegates' resume path, once", ctx do
    File.write!(Path.join(ctx.dir, "hold"), "")
    stuck(ctx, "unit/one")
    one = %{"agent" => "app-unit-one"}
    [pid] = File.ls!(Path.join(ctx.dir, "pids"))
    kill(pid)

    # Nothing cues Delegates here, so its own resume does not come first. Sessions sees the
    # exit at its cues; a read of it after each cue answers once the cue is handled. Only a
    # state that reads it gone and ended ends the wait, as `await/2` ends on any `{:ok, _}`:
    # the kill's exit comes later on a loaded host (F-320).
    {:ok, _} =
      await(
        fn ->
          Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
          Sessions.viewer_argv(ctx.sessions, "app-unit-one")

          case Delegates.fix_state(ctx.delegates, "main", "app-unit-one") do
            {:ok, %{gone: true, ended: true}} = ok -> ok
            other -> {:waiting, other}
          end
        end,
        scaled(10_000)
      )

    File.rm!(Path.join(ctx.dir, "hold"))

    assert %{"ok" => %{"done" => "resuming", "settled" => %{"ok" => "verified"}}} =
             tool(ctx, "main", "resume", one)

    # Once the resumed process has finished, its state holds still for the next claim.
    assert {:ok, %{resumes: 1}} = cue_until(ctx, &(&1.status == "finished"))
    # A second resume is refused by the state it would claim, so it takes no claim (F-149).
    assert tool(ctx, "main", "resume", one) == %{"refused" => "resumed_once"}
    assert {:ok, [%{outcome: "verified"}]} = Acts.rows(ctx.acts)
  end

  test "the operator acts as a parent of every main session, under its own name", ctx do
    File.write!(Path.join(ctx.dir, "hold"), "")
    start = &Operator.start_delegate(ctx.mcp, &1, "app", "unit/one", "opus", "Review it.")

    # It starts a delegate under a main session it names, which must be one.
    assert {:refused, :main_session_only} = start.("app-old")
    assert {:ok, %{delegate: "app-unit-one"}} = start.("main")
    {:ok, %{session_id: sid, brief_uuid: u}} = await(fn -> running(ctx, "app-unit-one") end)
    {:ok, _} = await(fn -> requested(ctx, sid, "req-" <> u) end, scaled(10_000))

    # Its fix acts as the delegate's parent would, and the claim is under its own name.
    assert {:ok, %{claim: claim, settled: {:ok, _}}} =
             Operator.answer(ctx.mcp, "app-unit-one", "req-" <> u, "deny")

    assert {:ok, %{actor: "op", target: "app-unit-one", act: "answer"}} =
             Acts.get(ctx.acts, claim)

    assert {:ok, _} = took(ctx, "answer req-#{u}")

    # A main session's own fixes wait for `Mains`, and no agent fixes one. A service's fix goes
    # to `Services` as the operator's. No token calls as the operator.
    assert Operator.interrupt(ctx.mcp, "main") == {:refused, {:not_built, :main_fix}}

    assert tool(ctx, "lmain", "interrupt", %{"agent" => "main"}) == %{
             "refused" => "main_fixed_by_operator_only"
           }

    assert Operator.service_restart(ctx.mcp, "web") == {:unknown, {:unused, "op", "web"}}
    assert MCP.issue(ctx.mcp, "op") == {:refused, {:reserved, "op"}}

    assert for(%{agent: "op", tool: t} <- MCP.calls(ctx.mcp), do: t) ==
             ~w(start_delegate start_delegate answer interrupt service_restart)
  end

  # `Services`, which this test does not run: it says who asked.
  def restart(:unused, caller, name, _opts), do: {:unknown, {:unused, caller, name}}

  defp running(ctx, name) do
    case Enum.find(Table.with_status(ctx.dtable, "test", ~w(running)), &(&1.name == name)) do
      nil -> nil
      row -> {:ok, Map.put(row, :session_id, agent(ctx, name).session_id)}
    end
  end

  # Has `Transcripts` read the file at `path`. A slow disk makes the store busy past a write's
  # bound, and the read answers so: it is asked again, as any caller would (F-984).
  defp read_transcript(ctx, sid, path) do
    read = fn -> Transcripts.read(ctx.transcripts, [{"work", sid, path}]) end
    assert {:ok, %{failed: []}} = await(read, scaled(10_000))
  end

  # The delegate's agent row, `Sessions`' own.
  defp agent(ctx, name), do: Sessions.Table.get(ctx.table, "test", name)

  # Starts a delegate whose brief waits on a permission request, and answers the request's id
  # once Stream has read it.
  defp stuck(ctx, branch) do
    %{"ok" => _} = started(ctx, "main", start_args(branch))
    name = "app-" <> String.replace(branch, "/", "-")
    rows = Table.with_status(ctx.dtable, "test", ~w(running))
    %{brief_uuid: u} = Enum.find(rows, &(&1.name == name))
    %{session_id: sid} = agent(ctx, name)
    {:ok, _} = await(fn -> requested(ctx, sid, "req-" <> u) end, scaled(10_000))
    {"req-" <> u, sid}
  end

  # Mailbox is cued too: the brief is its row.
  defp requested(ctx, sid, req) do
    {:ok, _} = Stream.read(ctx.stream)
    Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})
    Mailbox.status(ctx.mailbox, 0)
    {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
    row = Enum.find(rows, &(&1.session == sid))
    if row && row.requests[req], do: {:ok, row}
  end

  # Reads Stream and cues Delegates until a delegate's row satisfies `ready?`, and answers it.
  # An end that answered at once (F-709): the outcome its message to the caller carries, the one
  # row `Mailbox` stores under the call's key.
  # A start that answered at once (F-708) reads the same way; an answer that is not early, a
  # refusal before the claim, is the outcome itself.
  defp told(ctx, answer, to \\ "main")

  defp told(ctx, %{"ok" => %{"call" => call, "outcome" => "message"}}, to) do
    key = "key:mcp-call:#{call}"
    stored = fn -> Enum.filter(Mailbox.Table.rows(ctx.mtable), &(&1.reply_to == key)) end
    {:ok, [%{to_agent: ^to, text: text}]} = await(fn -> {:ok, stored.()} end, &(&1 != []))
    assert text =~ ~r/\AOutcome of your (end|start_delegate) call #{call}: /
    [_, json] = String.split(text, ": ", parts: 2)
    JSON.decode!(json)
  end

  defp told(_ctx, answer, _to), do: answer

  # The messages `Mailbox` stores under call `call`'s key.
  defp outcomes(ctx, call),
    do: Enum.filter(Mailbox.Table.rows(ctx.mtable), &(&1.reply_to == "key:mcp-call:#{call}"))

  defp started(ctx, agent, args), do: told(ctx, tool(ctx, agent, "start_delegate", args), agent)

  defp cue_until(ctx, ready?) do
    await(
      fn ->
        {:ok, _} = Stream.read(ctx.stream)
        Delegates.cue(ctx.delegates, %{topic: "stream:test", ids: []})
        Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})
        Mailbox.status(ctx.mailbox, 0)
        state_of(ctx.delegates)
        row = Enum.find(Table.with_status(ctx.dtable, "test", ~w(running finished)), ready?)
        if row, do: {:ok, row}
      end,
      scaled(20_000)
    )
  end

  defp start(ctx, main, project, branch) do
    args = %{"project" => project, "branch" => branch, "model" => "opus", "brief" => "Go."}
    %{"ok" => %{"delegate" => name}} = started(ctx, main, args)
    name
  end

  # Reads `Stream`, cues `Delegates` and the `Tracker` (every topic, as a cue with no ids) until
  # the tree's delegates all satisfy `ready?`.
  defp settle(ctx, count, ready?) do
    await(
      fn ->
        {:ok, _} = Stream.read(ctx.stream)
        Delegates.cue(ctx.delegates, %{topic: "stream:test", ids: []})
        Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})
        Mailbox.status(ctx.mailbox, 0)
        state_of(ctx.delegates)

        for t <- ~w(sessions:test stream:test transcripts:test:work),
            do: Tracker.cue(ctx.tracker, %{topic: t})

        {:ok, tree} = Tracker.agents(ctx.tracker)
        delegates = Enum.filter(tree.agents, &(&1.kind == "delegate"))
        if length(delegates) == count and Enum.all?(delegates, ready?), do: {:ok, tree}
      end,
      scaled(20_000)
    )
  end

  test "agents() is the Tracker's tree, for two projects; transcript reads from an offset", ctx do
    # The two projects share one repository, so each delegate has a branch of its own.
    for {main, project, branches} <- [
          {"main", "app", ~w(one two)},
          {"lmain", "lib", ~w(three four)}
        ],
        branch <- branches,
        do: start(ctx, main, project, "unit/" <> branch)

    {:ok, tree} = settle(ctx, 4, &(&1.state == "idle"))

    # `full: true` is the panel's map, for the operator only: the same tree; only the sources'
    # ages move between reads.
    full = JSON.decode!(JSON.encode!(MCP.json(MCP.operate(ctx.mcp, "agents", %{"full" => true}))))

    # The reports to each main wait, since a main here has no transport: `held` says so (F-503b).
    {held, agents} =
      Enum.map_reduce(full["ok"]["agents"], %{}, fn a, held ->
        {Map.delete(a, "held"), Map.put(held, a["name"], a["held"]["why"])}
      end)
      |> then(fn {agents, held} -> {held, agents} end)

    assert %{"main" => "its last try was refused: no_delivery"} = held
    assert %{"lmain" => "its last try was refused: no_delivery", "app-unit-one" => nil} = held
    full = put_in(full["ok"]["agents"], agents)

    expected =
      MCP.json(%{tree | agents: Enum.map(tree.agents, &Map.drop(&1, [:session_id, :host]))})

    assert Map.delete(full["ok"], "sources") == Map.delete(expected, "sources")
    assert Map.keys(full["ok"]["sources"]) == Map.keys(expected["sources"])

    # By default one short line per agent, in name order (F-489): the same agents the panel's
    # map holds for this caller, so the scoping is the full answer's.
    [%{"text" => text}] = content(ctx, "app-unit-one", "agents", %{})
    assert %{"ok" => %{"agents" => lines} = answer} = JSON.decode!(text)
    # Only the sources not read are named: here the account no reader reads.
    unread = for {topic, "unread"} <- full["ok"]["sources"], into: %{}, do: {topic, "unread"}
    assert unread != %{} and Map.keys(full["ok"]["sources"]) -- Map.keys(unread) != []
    assert answer == %{"agents" => lines, "stale" => unread}

    names = for line <- lines, do: line |> String.split(" ") |> hd()
    assert names == Enum.sort(for a <- full["ok"]["agents"], do: a["name"])

    assert [
             "app-unit-one delegate idle parent=main project=app" <> _,
             "app-unit-two delegate idle parent=main project=app" <> _,
             "lib-unit-four delegate idle parent=lmain project=lib" <> _,
             "lib-unit-three delegate idle parent=lmain project=lib" <> _,
             # A main session's state is its session file's (R9 part 2); this one has no process.
             "lmain main gone project=lib" <> _,
             "main main gone project=app" <> _
           ] = lines

    # The filters, over the tool: one main's children in one project.
    assert %{"ok" => %{"agents" => ["lib-unit-four " <> _, "lib-unit-three " <> _]}} =
             tool(ctx, "app-unit-one", "agents", %{"parent" => "lmain", "project" => "lib"})

    # `detail: true` with a name is that agent as the F-436 view shows it.
    assert %{"ok" => %{"agents" => [one]}} =
             tool(ctx, "app-unit-one", "agents", %{"detail" => true, "name" => "app-unit-one"})

    always = ~w(account kind name parent project state)
    assert always -- Map.keys(one) == []
    assert Map.keys(one) -- (always ++ ~w(last bg)) == []
    assert %{"account" => "work", "state" => "idle", "parent" => "main"} = one

    report(:agents, byte_size(JSON.encode!(full)), byte_size(text))
    assert byte_size(text) * 2 < byte_size(JSON.encode!(full))

    # The transcript, written as Claude Code would, with a last line not yet whole.
    {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
    %{session_id: sid} = Enum.at(tree.agents, 1)
    %{transcript: path} = Enum.find(rows, &(&1.session == sid))
    [one, two] = for p <- ~w(p1 p2), do: ~s({"type":"user","promptId":"#{p}","message":{}}\n)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, one <> two <> ~s({"type":"us))
    read_transcript(ctx, sid, path)

    {args, size} =
      {%{"agent" => "app-unit-one", "from" => 0, "raw" => true}, byte_size(one <> two)}

    assert tool(ctx, "main", "transcript", args) ==
             %{"ok" => %{"text" => one <> two, "from" => 0, "next" => size}}

    assert tool(ctx, "main", "transcript", %{args | "from" => byte_size(one)}) ==
             %{"ok" => %{"text" => two, "from" => byte_size(one), "next" => size}}

    # The bytes come as their own text item, unescaped, which the field names (F-435).
    assert [%{"text" => json}, %{"type" => "text", "text" => ^two}] =
             content(ctx, "main", "transcript", %{args | "from" => byte_size(one)})

    assert %{"ok" => %{"text" => %{"text_item" => 2}}} = JSON.decode!(json)

    assert %{"ok" => %{"transcript" => text}} =
             tool(ctx, "main", "look", %{"agent" => "app-unit-one", "raw" => true})

    assert text == one <> two

    assert tool(ctx, "lmain", "transcript", %{args | "agent" => "main"}) == %{
             "refused" => "no_session"
           }

    assert tool(ctx, "main", "transcript", %{args | "from" => "x"}) == %{
             "refused" => ["bad", "from"]
           }

    assert tool(ctx, "main", "transcript", %{"agent" => "app-unit-one", "limit" => 0}) ==
             %{"refused" => ["bad", "limit"]}
  end

  # Lines in Claude Code's envelope, as `Transcripts.Fold`'s tests read it: from turn `first`
  # to `last`, a Bash call, its result (`lines` lines of output) and a reply each.
  defp claude_lines(sid, first, last, lines \\ fn _ -> 20 end) do
    usage = %{"input_tokens" => 3, "output_tokens" => 120, "cache_read_input_tokens" => 40_211}

    env = fn type, uuid, extra ->
      Map.merge(
        %{
          "type" => type,
          "uuid" => "#{uuid}-5b1c2e7a-9d3f-4c1e-8a6b-0f2d4e6a8c1b",
          "parentUuid" => "p-#{uuid}-5b1c2e7a-9d3f-4c1e-8a6b-0f2d4e6a8c1b",
          "sessionId" => sid,
          "cwd" => "/home/user/work/app/.worktrees/unit-one",
          "version" => "2.1.322",
          "gitBranch" => "unit/one",
          "userType" => "external",
          "isSidechain" => false,
          "timestamp" => "2026-12-04T10:00:00.000Z"
        },
        extra
      )
    end

    message = fn id, stop, content ->
      %{
        "id" => "msg_#{id}",
        "model" => "claude-opus",
        "role" => "assistant",
        "stop_reason" => stop,
        "usage" => usage,
        "content" => content
      }
    end

    turns =
      for i <- first..last do
        out = Enum.map_join(1..lines.(i), "\n", &"file-#{i}-#{&1}.txt")
        input = %{"command" => "ls dir#{i}", "description" => "List dir #{i}"}

        [
          env.("assistant", "a#{i}", %{
            "requestId" => "req_#{i}",
            "message" =>
              message.("c#{i}", "tool_use", [
                %{"type" => "tool_use", "id" => "tu-#{i}", "name" => "Bash", "input" => input}
              ])
          }),
          env.("user", "r#{i}", %{
            "toolUseResult" => %{"stdout" => out, "stderr" => "", "interrupted" => false},
            "message" => %{
              "role" => "user",
              "content" => [
                %{"type" => "tool_result", "tool_use_id" => "tu-#{i}", "content" => out}
              ]
            }
          }),
          env.("assistant", "t#{i}", %{
            "requestId" => "req_t#{i}",
            "message" =>
              message.("t#{i}", "end_turn", [%{"type" => "text", "text" => "Listed dir #{i}."}])
          })
        ]
      end

    prompt =
      if first == 1,
        do: [env.("user", "u0", %{"message" => %{"role" => "user", "content" => "Go."}})],
        else: []

    Enum.map_join(prompt ++ List.flatten(turns), &(JSON.encode!(&1) <> "\n"))
  end

  defp replies(entries), do: for(%{"kind" => "assistant", "text" => t} <- entries, do: t)

  # F-503b, facts 2, 3 and 7 of 8 Dec: a delegate's held mailbox shows its cause and age in
  # `agents` and `look`; past two minutes the short line's state says a message waits.
  test "agents and look show what holds a delegate's mailbox, and since when", ctx do
    name = start(ctx, "main", "app", "unit/one")
    {:ok, _} = settle(ctx, 1, &(&1.state == "idle"))

    until = System.os_time(:second) + 3_600
    iso = until |> DateTime.from_unix!() |> DateTime.to_iso8601()
    limit = %{"until" => until, "window" => "five_hour", "step" => "idle"}
    {:ok, _} = Sessions.put_limit(ctx.sessions, name, limit)
    assert %{"ok" => _} = tool(ctx, "main", "message", %{"to" => name, "text" => "Go on."})

    why = "its session's usage limit until #{iso}"

    assert %{"ok" => %{"agents" => [one]}} =
             tool(ctx, "main", "agents", %{"detail" => true, "name" => name})

    assert %{"held" => %{"why" => ^why, "since" => _}} = one

    assert %{"ok" => %{"held" => %{"why" => ^why}}} =
             tool(ctx, "main", "look", %{"agent" => name})

    # Young, the short line keeps its state; three minutes old, it names the wait.
    [line] = lines(ctx, name)
    assert line =~ ~r/\A#{name} delegate idle parent=main/

    [row] = Enum.filter(Mailbox.Table.open_rows(ctx.mtable), &(&1.to_agent == name))
    old = System.os_time(:millisecond) - 180_000
    :ok = Mailbox.Table.update(ctx.mtable, row.id, created_at: old)
    [line] = lines(ctx, name)
    assert line =~ "#{name} delegate idle · message waiting 3m: #{why} parent=main"
  end

  defp lines(ctx, name) do
    %{"ok" => %{"agents" => lines}} = tool(ctx, "main", "agents", %{"name" => name})
    lines
  end

  test "look answers conversation entries, the event log and the bytes on request; transcript pages",
       ctx do
    start(ctx, "main", "app", "unit/one")
    {:ok, tree} = settle(ctx, 1, &(&1.state == "idle"))
    [%{session_id: sid}] = Enum.filter(tree.agents, &(&1.kind == "delegate"))
    {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
    %{transcript: path} = Enum.find(rows, &(&1.session == sid))
    File.mkdir_p!(Path.dirname(path))
    # The last turn's output is long, so its result is cut.
    File.write!(path, claude_lines(sid, 1, 20, &if(&1 == 20, do: 300, else: 20)))
    read_transcript(ctx, sid, path)
    {:ok, _} = settle(ctx, 1, &is_binary(&1.transcript))
    look = %{"agent" => "app-unit-one"}

    # By default: the state, the requests and the newest entries, newest last, within 4 KB.
    [%{"text" => text}] = content(ctx, "main", "look", look)

    assert %{"ok" => %{"state" => "idle", "requests" => [], "entries" => entries} = answer} =
             JSON.decode!(text)

    # The transcript's path is here, not in `agents` (F-436). F-673 (`Watchdog.tla`'s
    # PullIsCurrent): `last`, the age of its last event, read at the call.
    assert Map.keys(answer) == ~w(entries last path requests state)
    assert answer["last"] =~ ~r/\A\d+[smhd]\z/
    assert answer["path"] == path
    assert length(entries) in 2..10
    assert byte_size(JSON.encode!(entries)) <= 4_096
    assert List.last(entries) == %{"kind" => "assistant", "text" => "Listed dir 20."}

    assert %{"name" => "Bash", "input" => %{"command" => "ls dir20"}, "result" => cut} =
             call = Enum.find(entries, &(&1["input"]["command"] == "ls dir20"))

    assert String.starts_with?(cut, "file-20-1.txt\nfile-20-2.txt")
    assert cut =~ ~r/…\[\+\d+ chars\]\z/
    refute Enum.any?(entries, &Map.has_key?(&1, "uuid"))

    # Only a cut entry has its `offset`, where its line starts: the raw read from there holds
    # the call's line and its result's, whole (F-436).
    assert [^call] = Enum.filter(entries, &Map.has_key?(&1, "offset"))
    raw = %{"agent" => "app-unit-one", "from" => call["offset"], "raw" => true}
    assert %{"ok" => %{"text" => lines}} = tool(ctx, "main", "transcript", raw)
    [line, result | _] = String.split(lines, "\n")
    assert %{"message" => %{"content" => [%{"id" => "tu-20"}]}} = JSON.decode!(line)
    assert %{"toolUseResult" => %{"stdout" => whole}} = JSON.decode!(result)
    assert String.ends_with?(whole, "file-20-300.txt")

    # `events: true` adds the event log's end, `raw: true` the transcript's last bytes: whole
    # lines, at most 16 KB, each its own text item.
    assert %{"ok" => %{"events" => events} = with_events} =
             tool(ctx, "main", "look", Map.put(look, "events", true))

    assert events =~ ~s("type")
    refute Map.has_key?(with_events, "transcript")

    assert %{"ok" => %{"transcript" => bytes} = with_raw} =
             tool(ctx, "main", "look", Map.put(look, "raw", true))

    refute Map.has_key?(with_raw, "events")
    assert byte_size(bytes) <= 16_384
    assert String.ends_with?(File.read!(path), bytes)

    # The answer before F-435 was the state, the requests, the event log and the bytes, as one
    # JSON text.
    old = tool(ctx, "main", "look", Map.merge(look, %{"events" => true, "raw" => true}))
    before = byte_size(JSON.encode!(%{"ok" => Map.delete(old["ok"], "entries")}))
    report(:look, before, byte_size(text))
    assert byte_size(text) * 5 < before

    # `transcript`: the newest page, then older ones by `before` until the file's start.
    pages = %{"agent" => "app-unit-one"}
    [%{"text" => text}] = content(ctx, "main", "transcript", pages)
    assert %{"ok" => %{"entries" => page, "next" => next, "older" => older}} = JSON.decode!(text)
    assert length(page) == 8
    assert List.last(replies(page)) == "Listed dir 20."

    raw =
      tool(ctx, "main", "transcript", %{"agent" => "app-unit-one", "from" => 0, "raw" => true})

    assert byte_size(text) * 2 < byte_size(JSON.encode!(raw))

    # With nothing said it is short; a named limit is what it was, and was the default.
    assert byte_size(text) <= 4_100
    [%{"text" => long}] = content(ctx, "main", "transcript", Map.put(pages, "limit", 20))
    assert %{"ok" => %{"entries" => twenty}} = JSON.decode!(long)
    assert length(twenty) == 20
    report(:transcript, byte_size(long), byte_size(text))

    assert older_pages(ctx, pages, older, replies(page)) ==
             for(i <- 1..20, do: "Listed dir #{i}.")

    # Forward from `next`: only what came since.
    File.write!(path, claude_lines(sid, 21, 21), [:append])

    assert %{"ok" => %{"entries" => later, "next" => _}} =
             tool(ctx, "main", "transcript", Map.put(pages, "from", next))

    assert [%{"kind" => "tool_call", "name" => "Bash", "result" => "file-21-1.txt" <> _}, reply] =
             later

    assert reply == %{"kind" => "assistant", "text" => "Listed dir 21."}
  end

  # The replies of every page before `cursor`, oldest first, ahead of `got`.
  defp older_pages(_ctx, _args, nil, got), do: got

  defp older_pages(ctx, args, cursor, got) do
    assert %{"ok" => %{"entries" => es} = p} =
             tool(ctx, "main", "transcript", Map.put(args, "before", cursor))

    refute Map.has_key?(p, "next")
    older_pages(ctx, args, p["older"], replies(es) ++ got)
  end

  # The sizes the build notes report (F-435, F-436), printed only when asked for.
  defp report(what, before, now) do
    if System.get_env("CAF_F435_SIZES") || System.get_env("CAF_F436_SIZES"),
      do: IO.puts("#{what}: before #{before} bytes, now #{now} bytes")
  end

  # The app's show tool (F-478): its call is shown as an image.
  # The app's widget rules (`CodingAgentFramework.WidgetRules`): an image per show call, with
  # the context the rules read.
  def version(opts), do: opts[:version]

  def rules(%{tool: "mcp__app__show_image", input: input}, context, _opts) do
    seen = Map.take(context, [:agent, :project, :cwd, :rules_version])
    {:ok, [%{kind: "show.image", data: Map.put(seen, :path, input["path"])}]}
  end

  def rules(_pair, _context, _opts), do: {:ok, []}

  # F-1069: the operator's word may be news; an agent's `message` takes a boolean alone.
  test "the operator may call a message news, and an agent is refused", ctx do
    start(ctx, "main", "app", "unit/one")
    args = %{"to" => "app-unit-one", "text" => "FYI.", "wake" => "news"}
    assert tool(ctx, "main", "message", args) == %{"refused" => ["bad", "wake"]}
    assert {:ok, {:queued, id}} = Operator.message(ctx.mcp, "app-unit-one", "FYI.", wake: "news")
    assert %{wake: 2} = Mailbox.Table.get(ctx.mtable, id)
  end

  # F-488: `wake: false` stores a quiet row, which starts no turn; `look` shows it pending, and
  # it goes in with the next waking row, ahead of it.
  test "message with wake false wakes no one, shows pending in look, and rides the next", ctx do
    start(ctx, "main", "app", "unit/one")
    {:ok, _tree} = settle(ctx, 1, &(&1.state == "idle"))

    send =
      &tool(ctx, "main", "message", Map.merge(%{"to" => "app-unit-one", "text" => "FYI."}, &1))

    assert send.(%{"wake" => "no"}) == %{"refused" => ["bad", "wake"]}
    assert %{"ok" => ["queued", q]} = send.(%{"wake" => false})
    Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})
    assert {:ok, %{status: "queued"}} = Mailbox.status(ctx.mailbox, q)

    assert %{"ok" => %{"pending" => [%{"id" => ^q, "wake" => false, "status" => "queued"}]}} =
             tool(ctx, "main", "look", %{"agent" => "app-unit-one"})

    # F-798: the agent's detail names the same row, without its text.
    detail = %{"detail" => true, "name" => "app-unit-one"}
    assert %{"ok" => %{"agents" => [%{"pending" => [row]}]}} = tool(ctx, "main", "agents", detail)
    assert %{"id" => ^q, "kind" => "msg", "status" => "queued", "wake" => false} = row
    refute Map.has_key?(row, "text")

    assert %{"ok" => ["queued", go]} = send.(%{"text" => "Go."})

    {:ok, _} =
      await(fn ->
        Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})

        if Enum.all?(
             [q, go],
             &match?({:ok, %{status: "delivered"}}, Mailbox.status(ctx.mailbox, &1))
           ),
           do: {:ok, :delivered}
      end)

    assert %{via: "ride", at: ^go} = Mailbox.Table.get(ctx.mtable, q)
    refute Map.has_key?(tool(ctx, "main", "look", %{"agent" => "app-unit-one"})["ok"], "pending")
  end

  test "message stores a ref and quiet, refused by name; transcript shows the widgets", ctx do
    start(ctx, "main", "app", "unit/one")
    {:ok, tree} = settle(ctx, 1, &(&1.state == "idle"))
    [%{session_id: sid}] = Enum.filter(tree.agents, &(&1.kind == "delegate"))

    send =
      &tool(ctx, "main", "message", Map.merge(%{"to" => "app-unit-one", "text" => "Go."}, &1))

    assert send.(%{"ref" => "not a key"}) == %{"refused" => ["bad", "ref"]}
    assert send.(%{"quiet" => "yes"}) == %{"refused" => ["bad", "quiet"]}
    # F-458: a mode other than now or next_turn is refused by name, and no row is stored.
    assert send.(%{"mode" => "later"}) == %{"refused" => ["bad", "mode"]}
    assert send.(%{"mode" => 1}) == %{"refused" => ["bad", "mode"]}
    assert send.(%{"mode" => "queue"}) == %{"refused" => ["bad", "mode"]}
    # F-518: the old name of `now` has no alias; it is refused as any unknown mode is.
    assert send.(%{"mode" => "steer"}) == %{"refused" => ["bad", "mode"]}
    assert %{"ok" => ["queued", now]} = send.(%{"mode" => "now", "text" => "Now."})
    assert %{mode: "now"} = Mailbox.Table.get(ctx.mtable, now)
    assert %{"ok" => ["queued", next]} = send.(%{"mode" => "next_turn", "text" => "Later."})
    assert %{mode: "next_turn"} = Mailbox.Table.get(ctx.mtable, next)
    # A null mode, as a client sends an unset argument, is the default, now.
    assert %{"ok" => ["queued", null]} = send.(%{"mode" => nil, "text" => "Null."})
    assert %{mode: "now"} = Mailbox.Table.get(ctx.mtable, null)
    assert %{"ok" => ["queued", id]} = send.(%{"ref" => "F-12", "quiet" => true})
    assert %{ref: "F-12", quiet: 1, uuid: uuid, mode: "now"} = Mailbox.Table.get(ctx.mtable, id)
    # A row to another agent: its mark in this agent's transcript gives no widget.
    {:ok, {:queued, up}} = Mailbox.message(ctx.mailbox, "app-unit-one", "main", "Up.")
    other = Mailbox.Table.get(ctx.mtable, up).uuid

    # The delegate's transcript as Claude Code writes it: the delivered message, a prompt with a
    # reminder in it, and a prompt marked with the other row.
    {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
    %{transcript: path} = Enum.find(rows, &(&1.session == sid))
    File.mkdir_p!(Path.dirname(path))

    lines =
      for {u, text} <- [
            {"u1", "From main (message): Go.\n\n[delivery #{uuid}]"},
            {"u2", "Ship it.\n<system-reminder>\nA note.\n</system-reminder>"},
            {"u3", "Quoted.\n\n[delivery #{other}]"}
          ],
          do: JSON.encode!(%{type: "user", uuid: u, message: %{role: "user", content: text}})

    # And a call of the app's show tool with its result.
    use = %{type: "tool_use", id: "tu-1", name: "mcp__app__show_image", input: %{path: "a.png"}}
    done = %{type: "tool_result", tool_use_id: "tu-1", content: "shown"}

    lines =
      lines ++
        [
          JSON.encode!(%{type: "assistant", uuid: "a1", message: %{id: "m1", content: [use]}}),
          JSON.encode!(%{type: "user", uuid: "r1", message: %{content: [done]}})
        ]

    File.write!(path, Enum.map_join(lines, &(&1 <> "\n")))
    read_transcript(ctx, sid, path)
    {:ok, _} = settle(ctx, 1, &is_binary(&1.transcript))

    assert %{"ok" => %{"entries" => [delivered, mixed, quoted, shown]}} =
             tool(ctx, "main", "transcript", %{"agent" => "app-unit-one"})

    image = %{"kind" => "show.image", "ref" => "tu-1:0", "source" => "app"}
    assert %{"kind" => "tool_call", "widgets" => [w]} = shown
    assert Map.take(w, Map.keys(image)) == image

    # The rules read the agent's row as their context, and the rules' version.
    assert %{"path" => "a.png", "agent" => "app-unit-one", "project" => "app"} = w["data"]
    assert {is_binary(w["data"]["cwd"]), w["data"]["rules_version"]} == {true, 1}

    # `look` carries it as it carries the other widgets.
    assert %{"ok" => %{"entries" => looked}} =
             tool(ctx, "main", "look", %{"agent" => "app-unit-one"})

    assert %{"widgets" => [^w]} = List.last(looked)

    assert %{"kind" => "prompt", "widget" => widget} = delivered
    refute Map.has_key?(delivered, "typed")

    assert %{"v" => 1, "kind" => "delivery.msg", "ref" => "F-12", "source" => "framework"} =
             widget

    assert %{"uuid" => ^uuid, "from" => "main", "body" => "Go.", "quiet" => true} =
             widget["data"]

    assert %{"typed" => "Ship it.", "injected" => [%{"kind" => "injected.system_reminder"}]} =
             mixed

    refute Map.has_key?(quoted, "widget")
  end

  # F-893: the stand-in's turn writes one retry of the API and stays open.
  test "look and agents show a delegate that retries the API, and since when", ctx do
    args = %{"project" => "app", "branch" => "unit/one", "model" => "opus", "brief" => "retry"}
    %{"ok" => %{"delegate" => name}} = started(ctx, "main", args)
    {:ok, _} = settle(ctx, 1, &is_map(&1.retrying))

    assert %{"ok" => %{"state" => "working", "retrying" => retrying}} =
             tool(ctx, "main", "look", %{"agent" => name})

    assert %{"error" => "overloaded", "status" => 529, "attempt" => 1, "max" => 10} = retrying
    assert retrying["since"] =~ ~r/\A\d+[smhd]\z/

    assert %{"ok" => %{"agents" => [line]}} = tool(ctx, "main", "agents", %{"name" => name})
    assert line =~ ~r/ retrying=overloaded\(1\/10,\d+s\)/
  end

  # F-893: the test appends an init that names a server and a plugin that did not load.
  test "look and agents show what a delegate's start failed to load, with no message", ctx do
    args = %{"project" => "app", "branch" => "unit/one", "model" => "opus", "brief" => "retry"}
    %{"ok" => %{"delegate" => name}} = started(ctx, "main", args)
    # The retry comes after the stand-in's own init, which would clear the appended one's errors.
    {:ok, %{agents: agents}} = settle(ctx, 1, &is_map(&1.retrying))
    %{session_id: sid, start_errors: []} = Enum.find(agents, &(&1.name == name))

    init = %{
      type: "system",
      subtype: "init",
      session_id: sid,
      mcp_servers: [%{name: "tools", status: "failed"}, %{name: "up", status: "connected"}],
      plugin_errors: [%{plugin: "lint@market", type: "x", message: "key=s3cret"}]
    }

    log = Path.join(Stream.dir(ctx.dir, sid), "events.jsonl")
    File.write!(log, JSON.encode!(init) <> "\n", [:append])
    {:ok, _} = settle(ctx, 1, &(&1.start_errors != []))

    assert %{"ok" => %{"start_errors" => errors} = answer} =
             tool(ctx, "main", "look", %{"agent" => name})

    assert errors == [
             %{"kind" => "mcp", "name" => "tools", "reason" => "failed"},
             %{"kind" => "plugin", "name" => "lint@market", "reason" => "x"}
           ]

    refute inspect(answer, limit: :infinity, printable_limit: :infinity) =~ "s3cret"
    assert %{"ok" => %{"agents" => [line]}} = tool(ctx, "main", "agents", %{"name" => name})
    assert line =~ " start_errors=2"
  end

  test "look shows a held request and the log's end; a close read is refused off the edges",
       ctx do
    # While the file is there, the stand-in's turn waits on a permission request.
    File.write!(Path.join(ctx.dir, "hold"), "")
    start(ctx, "main", "app", "unit/one")
    {:ok, _} = settle(ctx, 1, &(&1.state == "waiting"))

    args = %{"agent" => "app-unit-one", "events" => true, "raw" => true}
    assert %{"ok" => look} = tool(ctx, "main", "look", args)
    assert %{"state" => "waiting", "requests" => [%{"request" => "req-" <> _}]} = look
    assert look["events"] =~ ~s("control_request")
    assert look["transcript"] == %{"refused" => "unknown_session"}
    assert look["entries"] == %{"refused" => "unknown_session"}

    assert tool(ctx, "main", "look", %{args | "events" => "yes"}) == %{
             "refused" => ["bad", "args"]
           }

    assert {:ok, _} = MCP.call(ctx.mcp, "app-unit-one", "look", %{"agent" => "app-unit-one"})

    refused = %{"refused" => "close_read_along_edges"}
    assert tool(ctx, "lmain", "look", %{"agent" => "app-unit-one"}) == refused

    assert tool(ctx, "app-old", "transcript", %{"agent" => "app-unit-one", "from" => 0}) ==
             refused

    assert tool(ctx, "lmain", "look", %{"agent" => "main"}) == %{"refused" => "no_screen"}
    assert tool(ctx, "app-unit-one", "look", %{"agent" => "main"}) == %{"refused" => "no_screen"}
  end
end
