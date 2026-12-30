defmodule CodingAgentFramework.NodeTest do
  # F-891, unit 3: one build starts as an instance or as a node. Each tree here has a home, ports
  # and an instance name of its own, all in this one VM. The nodes' links are carried by the test.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  doctest CodingAgentFramework.HostLinks
  doctest CodingAgentFramework.NodeRules
  doctest CodingAgentFramework.ToolHooks

  alias CodingAgentFramework.{
    Config,
    HeadlessStandIn,
    Host,
    HostGit,
    HostLinks,
    HostSeats,
    Hosts,
    Link,
    LinkPair,
    Logins
  }

  alias CodingAgentFramework.{
    Accounts,
    Accounts.Declared,
    Acts,
    Accounts.LiveKeys,
    Delegates,
    Prompts
  }

  alias CodingAgentFramework.{Intake, LoginEvents, Sessions, Store, Stream, Tmux, Transcripts}
  alias CodingAgentFramework.{Mailbox, Mains, MCP, Operator, Runs, Scheduler}
  alias CodingAgentFramework.{TestDbs, Tracker, Watch}

  # The project of `start_order/2`, as a node's config names it.
  @app %{"app" => %{setup: [], setup_timeout: scaled(10_000), env: %{}}}

  # The app's rules, as a node's config names them. `hold` asks the test, by its registered name.
  defmodule Rules do
    @behaviour CodingAgentFramework.ToolHooks

    @impl true
    def reads_instance(event, _opts), do: event.tool_input["command"] =~ ~r/^land/

    @impl true
    def pre_tool_use(%{tool_input: %{"command" => command}} = event, opts, _part) do
      case command do
        "no" -> {:deny, "not here, #{event.agent}"}
        "crash" -> raise "a text"
        "fix" -> {:allow, updated_input: %{"command" => "make it"}}
        "hold" -> hold(opts[:tell])
        "land it" -> {:deny, "#{opts[:at]} says no to #{event.agent}"}
        "land all" -> {:allow, updated_input: %{"command" => "make it"}}
        "land one" -> {:pass, updated_input: %{"command" => "make it"}}
        "land two" -> {:ask, updated_input: %{"command" => "make it"}}
        "land crash" -> raise "a text"
        _ -> :pass
      end
    end

    defp hold(test) do
      send(test, {:asked, self()})

      receive do
        {:answer, answer} -> answer
      end
    end
  end

  # The order an instance started its parts in before the tree was split in two lists, with
  # `waits`, `let_go` and `runs_results` (F-888), added since.
  @before_split ~w(home_keeper home
    reaper names let_go cues acts inlet stream usage logins intake intake_http intake_drain sampler
    registry transcripts sessions
    watch recoveries tracker scheduler scheduler_drain mailbox delegates mover mains refusals
    prompts prompts_reader absent_mains limits stuck_backgrounds hooks_silent interventions
    login_events backgrounds hosts copies jobs runs_follow runs_drain runs_results services follows waits
    records mcp mcp_http ends pane_watch settings feed_agents reconnects)a

  setup do
    %{dir: test_dir()}
  end

  defp name(label), do: "node-#{label}-#{System.unique_integer([:positive])}"

  # Claude Code's `auth status`, which reads each host's login from a file of the test's.
  defp claude(dir, host) do
    path = Path.join(dir, "claude-#{host}")
    File.write!(login(dir, host), ~s({"loggedIn": false, "authMethod": "none"}))

    File.write!(path, """
    #!#{program!(:sh)}
    read -r line < #{login(dir, host)}
    printf '%s\\n' "$line"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp login(dir, host), do: Path.join(dir, "login-#{host}")

  defp fields(dir, home) do
    [
      home: home,
      programs: programs().paths,
      accounts: ["work"],
      env: %{home: dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"},
      user: user(),
      undeclared_cues: :raise
    ]
  end

  defp node_config(dir, host, home \\ nil, more \\ []) do
    own = [role: :node, instance: name(host), commit: "c1", workstation: host]
    own = own ++ [claude: claude(dir, host), ports: %{intake: free_port(), mcp: free_port()}]
    {:ok, c} = Config.new(fields(dir, home || Path.join(dir, "home-#{host}")) ++ own ++ more)
    # A delegate's viewer starts the server of this home; with none it is not there to end.
    {:ok, server} = CodingAgentFramework.server(c)
    on_exit(fn -> Tmux.kill_server(server) end)
    c
  end

  defp instance_config(dir, home, more \\ []) do
    own = [instance: name("ws"), claude: HeadlessStandIn.write!(dir, :on_message), interval: 200]
    own = own ++ [ports: %{intake: free_port(), mcp: free_port()}, pressure: calm_pressure(dir)]
    {:ok, c} = Config.new(fields(dir, home) ++ own ++ more)
    File.mkdir_p!(home)
    {:ok, server} = CodingAgentFramework.server(c)
    on_exit(fn -> Tmux.kill_server(server) end)
    c
  end

  # The keys a node's config is made of here.
  defp kept,
    do: ~w(role commit home instance workstation programs env user accounts claude ports)a

  defp start(c), do: start_supervised!({CodingAgentFramework, c})
  defp stop(c), do: stop_supervised!({CodingAgentFramework, c.instance})
  defp order(sup), do: for({k, _, _, _} <- Enum.reverse(Supervisor.which_children(sup)), do: k)

  test "a node starts its own parts and nothing of the instance's", ctx do
    c = node_config(ctx.dir, "mac")
    assert CodingAgentFramework.home_kind(c) == {:ok, :new}
    {sup, log} = with_log(fn -> start(c) end)
    assert log =~ "the agent that a heavy command names is not proven"
    assert order(sup) == [:home_keeper, :home | Config.node_parts()]
    assert Enum.all?(Supervisor.which_children(sup), &match?({_, pid, _, _} when is_pid(pid), &1))

    # Its one database is its own, and the parts an instance would make are not there.
    assert File.exists?(Path.join(c.home, "node.db"))
    for none <- ["caf.db", "tmux.sock", "ws"], do: refute_file(c, none)

    assert Path.wildcard(Path.join(c.home, "parts/**")) |> Enum.map(&Path.relative_to(&1, c.home)) ==
             ["parts/jobs", "parts/jobs/instance"]

    assert CodingAgentFramework.home_kind(c) == {:ok, :node}

    # Before any agent has a row there, each tool call is denied.
    assert {"deny", "caf has no row for this session's agent" <> _} = ask(c, "s-0", "ls")
    # What an agent waits for is held by the instance, whose jobs and mailbox it needs (F-888).
    assert CodingAgentFramework.waits(c.instance) == {:unknown, {:no_part, :waits}}
    # A person logs in from a panel, and a node has none.
    parts = CodingAgentFramework.parts(sup)
    assert {:refused, :no_login} = Logins.login_start(parts.logins, "work")
  end

  test "a node tells the keeper that started it that it is open", ctx do
    c = node_config(ctx.dir, "mac")
    File.mkdir_p!(Path.join(c.home, "node"))
    File.write!(Path.join(c.home, "node/began"), "c1 boot-1 0 s0\n")
    start(c)
    assert File.exists?(Path.join(c.home, "node/open"))
  end

  # A release is removed while agents started under it go on (F-891, unit 6a). So nothing an agent was
  # given may lie in one: here the folder of the framework's own compiled code.
  test "an agent and its hook name no file of the node's own code", ctx do
    mac = delegate(ctx.dir, "mac")
    code = Path.dirname(Path.dirname(Path.dirname(to_string(:code.which(CodingAgentFramework)))))
    assert File.dir?(Path.join(code, "caf_surface"))

    {commands, 0} = System.cmd(program!(:ps), ["-A", "-ww", "-o", "args="])
    own = commands |> String.split("\n") |> Enum.filter(&(&1 =~ mac.sid))
    assert own != []

    files = Path.wildcard(Path.join(mac.c.home, "accounts/**/*.json"), match_dot: true)
    settings = Enum.filter(files, &(File.read!(&1) =~ "PreToolUse"))
    assert settings != []
    for text <- own ++ Enum.map(settings, &File.read!/1), do: refute(text =~ code)
  end

  # Two hosts, each with an agent of the same name, whose row has the same id in each `node.db`.
  test "a node runs a delegate on its own file, and keeps it when its tree starts again", ctx do
    [mac, pi] = for host <- ["mac", "pi"], do: delegate(ctx.dir, host)
    assert mac.row.id == pi.row.id
    assert mac.row.pid != pi.row.pid
    assert mac.row.viewer == "open"

    before = say(mac, mac.parts, "go on")
    stop(mac.c)
    parts = CodingAgentFramework.parts(start(mac.c))
    # The same process, found by its row and its record, reads the next message.
    later = say(mac, parts, "and now")
    assert row(mac.c).pid == mac.row.pid
    assert row(mac.c).status == "running"

    # Each message went in once, and none to the other host's agent.
    taken = for u <- [mac.first, before, later], do: "message " <> u
    assert Enum.filter(HeadlessStandIn.taken(mac.dir), &(&1 =~ "message")) == taken

    assert Enum.filter(HeadlessStandIn.taken(pi.dir), &(&1 =~ "message")) == [
             "message " <> pi.first
           ]

    idle(mac, parts)
    # Every stop names the bound of a press, though a delegate has no pane to press in.
    assert {:ok, _} = Sessions.stop(parts.sessions, "d1", press: 60_000)
    assert row(mac.c).status == "stopped"
    assert row(pi.c).status == "running"
    # What only an instance can tell a sweep is not there, so none is made.
    assert Sessions.sweep(parts.sessions, ["d1"]) == {:refused, :no_uses}
    for c <- [mac.c, pi.c], do: refute_file(c, "caf.db")
  end

  # F-891, unit 7c. No instance is there: the node has no link while it does this.
  test "a node ends an orphan's process by itself once it starts again", ctx do
    mac = delegate(ctx.dir, "mac")
    idle(mac, mac.parts)
    stop(mac.c)
    {:ok, table} = Sessions.Table.open(Path.join(mac.c.home, "node.db"))
    Sessions.Table.update(table, mac.row.id, status: "orphan", start_order: "5f:1:1")
    assert alive?(mac.row.pid)

    start(mac.c)

    assert {:ok, _} =
             await(
               fn -> if row(mac.c).status == "stopped", do: {:ok, :stopped} end,
               scaled(20_000)
             )

    refute alive?(mac.row.pid)
  end

  # F-891, unit 5: the hook the account's settings name, run as Claude Code runs it.
  test "a node answers its agents' tool calls by the app's rules, and fails closed", ctx do
    rules = [tool_hooks: {Rules, []}, heavy: [%{match: "^make", class: :heavy, pool: true}]]
    rules = put_in(rules[:heavy], rules[:heavy] ++ [%{match: "^ship", class: :landing}])
    rules = rules ++ [refused_models: ["fable"], replaced_models: %{"m-1" => "m-2"}]
    %{c: c, sid: sid, parts: parts} = delegate(ctx.dir, "mac", rules)

    # F-915: a subagent's model is judged on the node as on the instance.
    agent = %{"tool" => "Agent", "model" => "fable"}
    assert {"deny", "The model fable" <> _} = ask(c, sid, "ls", agent)

    assert {"deny", "The model m-1 is replaced here by m-2" <> _} =
             ask(c, sid, "ls", %{agent | "model" => "m-1"})

    assert ask(c, sid, "ls", %{agent | "model" => "opus"}) == %{}

    # A pass: Claude Code's own rules decide.
    assert ask(c, sid, "ls") == %{}
    assert ask(c, sid, "no") == {"deny", "not here, d1"}
    assert {"deny", "caf has no row" <> _} = ask(c, "another", "ls")
    # Each of these would run on the workstation, or be let go on.
    assert {"deny", "caf gave no answer in time" <> _} = ask(c, sid, "crash")

    # A heavy command goes through this node's wrapper, for this host. One of another class has no lease.
    wrapper = "'#{c.home}/bin/caf-run' heavy 'toolu_"

    for command <- ["make it", "fix"],
        do: assert({"allow", %{"command" => ^wrapper <> _}} = ask(c, sid, command))

    assert {"deny", "This command takes no lease" <> _} = ask(c, sid, "ship it")
    assert {"deny", "This rule reads" <> _} = ask(c, sid, "land it")

    assert {"deny", "Send exactly this command: exec </dev/null; ls" <> _} =
             ask(c, sid, "ls", %{"run_in_background" => true})

    # A turn's end still goes on as on the workstation.
    stop = JSON.encode!(%{hook_event_name: "Stop", session_id: sid})
    assert {:ok, :stored} = Intake.post(parts.intake, "work", stop)
  end

  test "a one-time allow on a node is settled by the call's line, and told when none comes",
       ctx do
    %{c: c, sid: sid, parts: parts, dir: cwd} = agent = delegate(ctx.dir, "mac")
    {:ok, accounts} = Accounts.new(c.home, c.accounts)
    {:ok, config} = Accounts.config_dir(accounts, "work")
    {:ok, file} = Transcripts.path(config, cwd, sid)
    File.mkdir_p!(Path.dirname(file))
    {:ok, db} = Intake.Table.open(Path.join(c.home, "node.db"))
    call = %{account: "work", session: sid, subagent: nil, tool: "Bash"}
    until = System.os_time(:millisecond) + 3_600_000
    {:ok, id} = Intake.give_once(parts.intake, Map.put(call, :input, %{"command" => "ls"}), until)

    # Claude Code's own rule refused the first call after the hook let it go.
    assert {"allow", "The operator allowed" <> _} = ask(c, sid, "ls")
    assert [%{id: ^id, call: first}] = Intake.Once.held(db)
    block = %{type: "tool_result", tool_use_id: first, is_error: true, content: "no"}
    line = %{type: "user", toolDenialKind: "permission-rule", message: %{content: [block]}}
    File.write!(file, JSON.encode!(line) <> "\n")
    assert {:ok, []} = await(fn -> if Intake.Once.held(db) == [], do: {:ok, []} end)
    told = "SELECT agent, body FROM node_facts WHERE kind = 'allow_unknown'"
    assert Store.query(db, told, []) == []

    # The next call takes it, and its process ends with no line.
    idle(agent, parts)
    assert {"allow", _} = ask(c, sid, "ls")
    assert [%{id: ^id, call: second}] = Intake.Once.held(db)
    assert {:ok, _} = Sessions.stop(parts.sessions, "d1", press: 60_000)

    assert {:ok, [["d1", body]]} =
             await(fn -> with [_] = rows <- Store.query(db, told, []), do: {:ok, rows} end)

    assert %{"grant" => ^id, "call" => ^second, "tool" => "Bash"} = JSON.decode!(body)
    refute body =~ "command"
  end

  test "a call held while its node stops runs only by the next node's word", ctx do
    tell = :"node-hooks-#{System.unique_integer([:positive])}"
    Process.register(self(), tell)
    %{c: c, sid: sid} = delegate(ctx.dir, "mac", tool_hooks: {Rules, tell: tell})
    call = Task.async(fn -> ask(c, sid, "hold") end)
    assert_receive {:asked, _first}, scaled(10_000)
    stop(c)
    start(c)

    # On a slow host the start takes longer than the hook holds a call. Then the call is refused,
    # and is made again, as its text says.
    {asked, call} =
      receive do
        {:asked, pid} ->
          {pid, call}

        {ref, answer} when ref == call.ref ->
          Process.demonitor(ref, [:flush])
          assert {:refused, "caf gave no answer in time" <> _} = answer
          again = Task.async(fn -> ask(c, sid, "hold") end)
          assert_receive {:asked, pid}, scaled(10_000)
          {pid, again}
      end

    send(asked, {:answer, :allow})
    assert Task.await(call, scaled(20_000)) == {"allow", nil}
  end

  @gap Path.expand("../../../nix/host/node/caf-hook-gap.sh", __DIR__)

  test "the measurement's program tells how long the hooks had no answer", ctx do
    c = node_config(ctx.dir, "mac")
    start(c)
    input = Path.join(ctx.dir, "input")

    File.write!(
      input,
      JSON.encode!(%{
        hook_event_name: "PreToolUse",
        session_id: "nobody",
        tool_name: "Bash",
        tool_use_id: "toolu_gap",
        tool_input: %{command: "true"}
      })
    )

    # It plays the node's process, since the node of this test is a part of the test's own.
    node = Port.open({:spawn_executable, program!(:cat)}, [:binary])
    {:os_pid, pid} = Port.info(node, :os_pid)
    url = "http://127.0.0.1:#{c.ports.intake}/hooks/work"
    args = [@gap, "#{pid}", url, c.secret_file, input]
    opts = [:binary, :exit_status, :stderr_to_stdout, line: 1000, args: args]
    gap = Port.open({:spawn_executable, program!(:sh)}, opts)

    assert_receive {^gap, {:data, {:eol, said}}}, scaled(10_000)
    assert said == "caf-hook-gap: the hook answers; switch the node now"

    stop(c)
    ended = System.monotonic_time(:millisecond)
    Port.close(node)
    start(c)
    assert_receive {^gap, {:data, {:eol, ms}}}, scaled(20_000)
    assert_receive {^gap, {:exit_status, 0}}, scaled(10_000)
    assert String.to_integer(ms) in 0..(System.monotonic_time(:millisecond) - ended)

    # A secret it cannot use is not shown.
    File.write!(Path.join(ctx.dir, "bad"), "not a secret\n")
    bad = [@gap, "#{pid}", url, Path.join(ctx.dir, "bad"), input]
    {out, 2} = System.cmd(program!(:sh), bad, stderr_to_stdout: true)
    assert out == "caf-hook-gap: the secret's file cannot be used\n"
  end

  test "on a node a failed turn alone marks a lent account, with no prompt", ctx do
    c = node_config(ctx.dir, "mac", nil, lent: ["work"])
    File.write!(login(ctx.dir, "mac"), ~s({"loggedIn": true, "authMethod": "claude.ai"}))
    parts = CodingAgentFramework.parts(start(c))
    assert Logins.recheck(parts.logins, "work") == :ok

    assert Logins.lost(parts.logins, "work", :expired) == {:refused, {:lent, "work"}}
    assert Logins.check(parts.logins, "work") == :ok

    # A failure in the same millisecond as the check above is stale, so it may take another.
    marked = fn ->
      failed = %{
        hook_event_name: "StopFailure",
        session_id: "s-1",
        error: "authentication_failed"
      }

      {:ok, :stored} = Intake.post(parts.intake, "work", JSON.encode!(failed))
      {:ok, %{owed: false}} = LoginEvents.check(parts.login_events)
      if Logins.marked(parts.logins, "work") == {:ok, true}, do: {:ok, :marked}
    end

    assert {:ok, :marked} = await(marked, scaled(10_000))
    assert Logins.check(parts.logins, "work") == {:refused, {:login, :waiting}}
  end

  test "a hook that only a person answers is held at the instance, and never on a node", ctx do
    node = CodingAgentFramework.parts(start(node_config(ctx.dir, "mac")))
    ws = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    instance = CodingAgentFramework.parts(start(ws))

    for event <- ["PermissionRequest", "PermissionDenied"] do
      post = %{hook_event_name: event, session_id: "s-1", tool_use_id: event, tool_name: "Bash"}
      body = JSON.encode!(Map.put(post, :tool_input, %{command: "true"}))
      assert {:ok, :stored} = Intake.post(node.intake, "work", body)
      assert {:ok, {:held, _id, _ref, _wait}} = Intake.post(instance.intake, "work", body)
    end
  end

  # What the PreToolUse hook of the account's settings answers a Bash call, or one of `more`'s
  # `tool`: the decision and its reason, `%{}` for no objection, or the program's own refusal.
  defp ask(c, session, command, more \\ %{}) do
    {tool, more} = Map.pop(more, "tool", "Bash")
    {:ok, accounts} = Accounts.new(c.home, c.accounts)
    {:ok, account} = Accounts.ready(accounts, "work")
    hooks = JSON.decode!(File.read!(account.settings[:delegate]))["hooks"]

    assert [%{"hooks" => [%{"type" => "command", "onFailure" => "block"} = hook]}] =
             hooks["PreToolUse"]

    n = System.unique_integer([:positive])
    [input, err] = for kind <- ~w(input err), do: Path.join(c.home, "#{kind}-#{n}")

    File.write!(
      input,
      JSON.encode!(%{
        hook_event_name: "PreToolUse",
        session_id: session,
        tool_name: tool,
        tool_use_id: "toolu_#{n}",
        tool_input: Map.put(more, "command", command)
      })
    )

    args = ["-c", ~s(eval "$1" < "$2" 2> "$3"), "sh", hook["command"], input, err]

    case System.cmd(program!(:sh), args) do
      {out, 0} -> decision(JSON.decode!(out))
      {"", 2} -> {:refused, File.read!(err)}
    end
  end

  defp decision(%{"hookSpecificOutput" => %{"updatedInput" => input} = out}),
    do: {out["permissionDecision"], input}

  defp decision(%{"hookSpecificOutput" => out}),
    do: {out["permissionDecision"], out["permissionDecisionReason"]}

  defp decision(none), do: none

  defp delegate(dir, host, more \\ []) do
    c = node_config(dir, host, nil, more)
    own = Path.join(dir, "agent-#{host}")
    claude = HeadlessStandIn.write!(own)
    on_exit(fn -> HeadlessStandIn.kill_all(own) end)
    parts = CodingAgentFramework.parts(start(c))
    {:ok, accounts} = Accounts.new(c.home, c.accounts)
    {:ok, account} = Accounts.ready(accounts, "work")
    first = %{uuid: Stream.uuid(), text: "begin"}

    launch = [role: :delegate, parent: "main", cwd: own, claude: claude, model: "opus"]
    launch = launch ++ [env: c.env, tool_timeout: 3_600_000, first: first]
    assert {:ok, %{session_id: sid}} = Sessions.start(parts.sessions, "d1", account, launch)
    %{c: c, dir: own, parts: parts, sid: sid, first: first.uuid, row: row(c)}
  end

  defp row(c) do
    {:ok, agents} = Sessions.Agents.open(Path.join(c.home, "node.db"), c.workstation)
    Sessions.Agents.get(agents, "d1")
  end

  # Waits until the agent is between two turns, as its `Stream` read it.
  defp idle(agent, parts) do
    assert {:ok, _} =
             await(fn ->
               with {:ok, %{rows: rows}} <- Stream.rows(parts.stream),
                    %{idle: true} = row <- Enum.find(rows, &(&1.session == agent.sid)),
                    do: {:ok, row},
                    else: (other -> {:not_yet, other})
             end)
  end

  # Sends `text` between two turns, and answers its uuid once the agent took it.
  defp say(agent, parts, text) do
    idle(agent, parts)
    assert {:ok, %{uuid: uuid}} = Stream.write(parts.stream, agent.sid, {:message, text})

    assert {:ok, _} =
             await(fn ->
               taken = HeadlessStandIn.taken(agent.dir)
               if "message #{uuid}" in taken, do: {:ok, taken}, else: {:not_yet, taken}
             end)

    uuid
  end

  defp refute_file(c, name), do: refute(File.exists?(Path.join(c.home, name)))

  # F-895: its prepare runs before any part, so before `node.db` is made.
  test "a node writes the live keys into its account and keeps their rows in its one file", ctx do
    fields = Map.take(Map.from_struct(node_config(ctx.dir, "mac")), kept())
    {:ok, c} = Config.new(Map.put(fields, :claude_settings, %{"idleCompaction" => false}))
    at = %{db: Path.join(c.home, "node.db"), host: "mac", account: "work"}

    for _ <- 1..2 do
      start(c)
      assert {:ok, %{"idleCompaction" => %{state: :written, rev: 1}}} = LiveKeys.read(at)
      # The same config again is the same declaration.
      assert {:ok, %{rev: 1, by: "config", settings: declared}} = Declared.newest(at)
      assert declared == c.claude_settings
      # No session runs on a node yet.
      assert {:ok, %{declared: %{rev: 1}, agents: none}} = CodingAgentFramework.settings_state(c)
      assert none == %{}
      refute_file(c, "caf.db")
      stop(c)
    end

    settings = Path.join(c.home, "accounts/work/claude/settings.json")
    # F-1053: how long chats are kept is a default, so a node's account has it too.
    assert %{"idleCompaction" => false, "cleanupPeriodDays" => 3650} =
             settings |> File.read!() |> JSON.decode!()
  end

  test "an instance's parts start in the order they did before the split", ctx do
    assert order(start(instance_config(ctx.dir, Path.join(ctx.dir, "ws")))) == @before_split
  end

  @node %{home: "/var/lib/caf/node"}

  defp lending(lend, node \\ @node) do
    host = Host.ssh("mac", "/nonexistent/ssh", "caf@mac", program!(:kill))
    %{"mac" => %{host: host, dir: "/var/lib/caf/fw", pool: true, node: node, lend: lend}}
  end

  # What an instance needs beside its hosts, once one of them has a node.
  defp noded(hosts), do: [hosts: hosts, pool: %{revision: "abc"}, commit: "c1"]

  test "an instance that lends a login has seven parts more, and is refused a loan of none",
       ctx do
    lend = ["work"]
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), noded(lending(lend)))
    parts = order(start(c))
    # A node's host is a pool host, which has a beat.
    more = [
      :host_asker,
      :host_caller,
      :host_moves,
      :host_reports,
      :lender,
      :links,
      :stuck_links,
      {:beat, "mac"}
    ]

    assert Enum.sort(parts -- @before_split) == more
    # Last but for what makes their calls and their detector, so their end restarts no other part.
    assert Enum.take(parts, -6) == [
             :links,
             :host_caller,
             :host_asker,
             :host_reports,
             :stuck_links,
             :host_moves
           ]

    fields = Map.from_struct(c)

    no_node = update_in(lending(lend)["mac"], &Map.delete(&1, :node))
    # A loan that names a home of its own is of an older build.
    old = lending(%{home: "/var/lib/caf/node", accounts: lend})

    for bad <- [lending(["other"]), lending([]), old, no_node] do
      assert Config.new(%{fields | hosts: bad}) == {:refused, {:bad, :hosts, {"mac", :lend}}}
    end

    assert Config.new(%{fields | lent: ["work"]}) == {:refused, {:bad, :lent}}
  end

  test "a host's entry names its node's home, in one form", ctx do
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), noded(%{}))
    with_hosts = &Config.new(%{Map.from_struct(c) | hosts: &1})
    longest = "/" <> String.duplicate("n", 68)
    assert {:ok, _} = with_hosts.(lending(["work"], %{home: longest}))

    for bad <- [true, false, nil, %{}, %{home: "node"}, Map.put(@node, :port, 1)] do
      assert {bad, with_hosts.(lending(["work"], bad))} ==
               {bad, {:refused, {:bad, :hosts, {"mac", :node}}}}
    end

    assert with_hosts.(lending(["work"], %{home: longest <> "n"})) ==
             {:refused, {:bad, :hosts, {"mac", {:node, {:longer_than, 69}}}}}

    # How many agents it takes.
    assert {:ok, %{hosts: %{"mac" => %{node: %{cap: 2}}}}} =
             with_hosts.(lending(["work"], Map.put(@node, :cap, 2)))

    for cap <- [0, -1, nil, "2"] do
      assert with_hosts.(lending(["work"], Map.put(@node, :cap, cap))) ==
               {:refused, {:bad, :hosts, {"mac", {:node, :cap}}}}
    end

    # The two ends of a link compare their builds.
    none = %{Map.from_struct(c) | hosts: lending(["work"]), commit: nil}
    assert Config.new(none) == {:refused, {:bad, :commit}}

    # A host that is not the module's has no node.
    other = put_in(lending(["work"])["mac"].host, Host.ssh("mac", "/ssh", "me@mac", "/kill"))
    assert with_hosts.(other) == {:refused, {:bad, :hosts, {"mac", :node}}}
  end

  test "a node opens its socket last, for its own user, and takes it away", ctx do
    c = node_config(ctx.dir, "mac", nil, runs_with: "3-aa")
    path = Link.Listener.path(c.home)
    assert List.last(order(start(c))) == :listener

    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :line])
    {:ok, line} = :gen_tcp.recv(socket, 0, scaled(5_000))
    assert {:ok, {:hello, %{"commit" => "c1", "runs_with" => "3-aa"}}} = Link.Wire.decode(line)
    assert {:ok, %{mode: mode}} = File.stat(Path.dirname(path))
    assert Bitwise.band(mode, 0o777) == 0o700

    stop(c)
    refute File.exists?(path)
    File.chmod!(Path.dirname(path), 0o755)
    assert {:error, reason} = start_supervised({CodingAgentFramework, c})
    assert inspect(reason) =~ ~s({:folder_open, "#{Path.dirname(path)}", "755"})
  end

  test "a node whose login is lent waits for it, and tells so with no prompt", ctx do
    ws = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    instance = CodingAgentFramework.parts(start(ws))

    {:ok, c} =
      Config.new(
        %{Map.from_struct(node_config(ctx.dir, "mac")) | lent: ["work"]}
        |> Map.take(kept() ++ [:lent])
      )

    pair = pair(ctx.dir, "mac", ws, c)
    assert Logins.check(pair.parts.logins, "work") == {:refused, {:login, :waiting}}
    told(pair, instance)
    assert {:ok, []} = Prompts.read(instance.prompts, kind: "login")

    assert Config.new(%{Map.take(Map.from_struct(c), kept() ++ [:lent]) | lent: ["x"]}) ==
             {:refused, {:bad, :lent}}
  end

  # The account is logged out on two hosts, each a node with its own home, and on neither does it
  # touch the instance's own login.
  test "two nodes that lose one account are two prompts of the instance", ctx do
    ws = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    instance = CodingAgentFramework.parts(start(ws))
    pairs = for host <- ["mac", "pi"], do: {host, pair(ctx.dir, host, ws)}

    for {_host, pair} <- pairs do
      assert Logins.check(pair.parts.logins, "work") == {:refused, {:login, :logged_out}}
      told(pair, instance)
    end

    {:ok, prompts} = Prompts.read(instance.prompts, kind: "login")
    assert [mac, pi] = Enum.sort_by(prompts, & &1.id)
    assert "login:mac:work:" <> _ = mac.id
    assert "login:pi:work:" <> _ = pi.id

    # One host's login comes back: its prompt closes, and the other's stays.
    {_, pair} = hd(pairs)
    File.write!(login(ctx.dir, "mac"), ~s({"loggedIn": true, "authMethod": "claude.ai"}))
    assert Logins.recheck(pair.parts.logins, "work") == :ok
    told(pair, instance)
    assert {:ok, [%{id: "login:pi:work:" <> _}]} = Prompts.read(instance.prompts, kind: "login")
  end

  test "a node checks its logins once it is connected, and its rows go with its host", ctx do
    ws = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    instance = CodingAgentFramework.parts(start(ws))
    # Nobody asks for the check here.
    told(pair(ctx.dir, "mac", ws), instance)
    assert {:ok, [%{id: "login:mac:work:" <> _}]} = Prompts.read(instance.prompts, kind: "login")

    # The config names no node on that host, as after its entry was taken out.
    stop_supervised!({:link, "mac"})
    stop(ws)
    again = CodingAgentFramework.parts(start(ws))
    assert {:ok, []} = Prompts.read(again.prompts, kind: "login")
    {:ok, db} = Logins.Table.open(Path.join(ws.home, "caf.db"))
    assert Logins.Hosts.rows(db) == %{}
  end

  # An ssh that runs `line`, a line of the shell, for the link's netcat, and answers every other
  # command as a host that is away.
  defp ssh(dir, host, line) do
    path = Path.join(dir, "ssh-#{host}")

    File.write!(path, """
    #!#{program!(:sh)}
    for word; do last=$word; done
    case $last in *#{Host.caf_path()}/nc*) #{line} ;; esac
    exit 255
    """)

    File.chmod!(path, 0o755)
    Host.ssh(host, path, "caf@#{host}", program!(:kill))
  end

  # The processes of one host.
  defp four(links, host) do
    for part <- [:heard, :link, :reads, :carrier] do
      {:ok, pid} = Link.Hosts.part(links, host, part)
      pid
    end
  end

  # The row of `host`, once it is as `ready` says. Each change of it is cued.
  defp row_when(c, host, ready) do
    {:ok, rows} = CodingAgentFramework.host_links(c.instance)
    row = Enum.find(rows, &(&1.host == host))

    if ready.(row), do: row, else: cued(c, host, ready, row)
  end

  # The same, but a cue comes first.
  defp cued(c, host, ready, row \\ nil) do
    receive do
      {:caf_cue, %{topic: "links"}} -> row_when(c, host, ready)
    after
      scaled(10_000) -> flunk("no more cue of the links, and the row was #{inspect(row)}")
    end
  end

  # Ends the host's `Link` again and again, until its processes stay down.
  defp spend(links, host) do
    # Just after a start the parts are not all known yet.
    there = fn -> {:ok, Link.Hosts.part(links, host, :link)} end
    {:ok, part} = await(there, &(&1 != {:refused, :starting}))

    case part do
      {:ok, pid} ->
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, _, _, _}, scaled(5_000)

        await(fn ->
          case Link.Hosts.part(links, host, :link) do
            {:ok, ^pid} -> :not_yet
            {:refused, :starting} -> :not_yet
            {:ok, next} -> {:ok, next}
            {:refused, {:ended, _, _}} -> {:ok, :ended}
          end
        end)

        spend(links, host)

      {:refused, {:ended, _, _}} ->
        :ok
    end
  end

  test "a host whose link ends for good leaves every other process, until a person starts it",
       ctx do
    away = fn name, more ->
      host = ssh(ctx.dir, name, "exit 255")
      {name, Map.merge(%{host: host, dir: "/var/lib/caf/fw"}, more)}
    end

    node = %{pool: true, node: @node}
    hosts = Map.new([away.("linux", node), away.("mac", node), away.("old", %{})])
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), noded(hosts))
    sup = start(c)
    {:ok, _} = CodingAgentFramework.subscribe(c.instance, ["links"])
    # Its ssh ended, and the row says so.
    dialed = &match?(%{state: :running, dial: {:ok, %{last: why}}} when why != nil, &1)
    for host <- ["linux", "mac"], do: row_when(c, host, dialed)

    parts = CodingAgentFramework.parts(sup)
    linux = four(parts.links, "linux")
    log = capture_log(fn -> spend(parts.links, "mac") end)
    assert log =~ "link: mac is down"

    ended = &match?(%{state: {:ended, _last, _at}, heard: nil, link: nil, dial: nil}, &1)
    row_when(c, "mac", ended)
    assert CodingAgentFramework.parts(sup) == parts
    assert four(parts.links, "linux") == linux

    start = &CodingAgentFramework.start_host_link(c.instance, &1, "sam")
    assert start.("mac") == {:ok, :running}
    assert %{link: {:ok, %{state: _}}} = row_when(c, "mac", dialed)
    assert CodingAgentFramework.parts(sup) == parts

    assert {:ok, [%{actor: "sam", act: "start_link", outcome: "verified"}]} =
             Acts.rows(parts.acts, target: "host:mac")

    # Each of these is refused, and starts nothing.
    assert start.("mac") == {:refused, :running}
    assert start.("old") == {:refused, :no_node}
    assert start.("box") == {:refused, :unknown_host}
    assert {:ok, [_]} = Acts.rows(parts.acts, target: "host:mac")
  end

  # F-958. The app's own list of remedies has no `host_down`, and the prompt is there all the same.
  test "a person is asked once for each time a host is down, and never for one that is off",
       ctx do
    hosts =
      for name <- ["linux", "mac"], into: %{} do
        host = ssh(ctx.dir, name, "exit 255")
        {name, %{host: host, dir: "/var/lib/caf/fw", pool: true, node: @node}}
      end

    own = Map.take(Watch.default_remedies(), ["end_owed"])
    more = [remedies: own] ++ noded(hosts)
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), more)
    parts = CodingAgentFramework.parts(start(c))
    {:ok, _} = CodingAgentFramework.subscribe(c.instance, ["links", "prompts"])
    answer = &CodingAgentFramework.answer(c.instance, &1.id, "start", "sam")

    # Started from the page: the prompt closes, and its late answer starts nothing.
    capture_log(fn -> spend(parts.links, "mac") end)
    first = asked(c, &match?([_], &1)) |> hd()
    assert %{kind: "restarts", options: ["start"], agent: nil, id: "restarts:mac:" <> _} = first
    assert first.text =~ "host mac is down" and first.text =~ "(last: link, :killed)"
    assert CodingAgentFramework.start_host_link(c.instance, "mac", "sam") == {:ok, :running}
    asked(c, &(&1 == []))
    assert answer.(first) == {:refused, :settled}

    # Down again: another prompt, whose answer is the same act.
    capture_log(fn -> spend(parts.links, "mac") end)
    second = asked(c, &match?([_], &1)) |> hd()
    assert second.id != first.id
    assert answer.(first) == {:refused, :settled}
    assert {:ok, %{"mac" => {:ended, _, at}, "linux" => :running}} = Link.Hosts.read(parts.links)
    assert second.id == "restarts:mac:#{at}"

    # An answer for another end, as one that was read before this end, starts nothing.
    stale = HostLinks.start(parts.links, parts.acts, "mac", at - 1, "sam")
    assert {:refused, {:ended, _, ^at}} = stale
    assert answer.(second) == {:ok, :running}
    asked(c, &(&1 == []))

    acts = for _ <- 1..2, do: %{actor: "sam", act: "start_link", outcome: "verified"}
    assert {:ok, rows} = Acts.rows(parts.acts, target: "host:mac", act: "start_link")
    assert Enum.map(rows, &Map.take(&1, [:actor, :act, :outcome])) == acts
  end

  # The app's own list says what the framework may do, and hides nothing that is only shown.
  test "an own list of remedies shows each kind with no remedy, and allows no other act", ctx do
    own = Map.take(Watch.default_remedies(), ["end_owed"])
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), remedies: own)
    watch = CodingAgentFramework.parts(start(c)).watch

    symptom = fn kind ->
      %{kind: kind, target: "host:mac", state: "#{kind}:1", source: "test", since: 1}
    end

    assert {:ok, _} = Watch.record(watch, symptom.("stuck_link"))

    assert {:ok, [%{status: "open"}]} =
             CodingAgentFramework.symptoms(c.instance, kind: "stuck_link")

    assert Watch.record(watch, symptom.("lost_viewer")) ==
             {:refused, {:unknown_kind, "lost_viewer"}}

    # Every kind that was added has no act.
    {:ok, list} = CodingAgentFramework.remedies(c.instance, :list)
    assert for({kind, %{remedy: r}} when r != nil <- list, do: kind) == ["end_owed"]
  end

  test "an own entry for a kind that is only shown is kept", ctx do
    own = %{"host_down" => %{remedy: "mine", cap: 3}}
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), remedies: own)
    start(c)

    assert {:ok, %{"host_down" => %{remedy: "mine", cap: 3}, "stuck_link" => %{remedy: nil}}} =
             CodingAgentFramework.remedies(c.instance, :list)
  end

  # The open `restarts` prompts, once they are as `ready` says. Each change of them is cued.
  defp asked(c, ready) do
    {:ok, prompts} = CodingAgentFramework.prompts(c.instance, kind: "restarts")

    if ready.(prompts) do
      prompts
    else
      receive do
        {:caf_cue, %{topic: "prompts"}} -> asked(c, ready)
      after
        scaled(10_000) -> flunk("no more cue of the prompts, which were #{inspect(prompts)}")
      end
    end
  end

  test "an instance whose hosts have no node has no links", ctx do
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    start(c)
    assert CodingAgentFramework.host_links(c.instance) == {:ok, []}

    assert CodingAgentFramework.start_host_link(c.instance, "mac", "sam") ==
             {:refused, :unknown_host}
  end

  # Both homes are here, and only the ssh between them is a stand-in: it runs the real netcat on
  # the socket that the node opened.
  defp linked(ctx, of_node \\ [], of_instance \\ [], of_host \\ %{}) do
    node = node_config(ctx.dir, "mac", nil, of_node)
    tree = start(node)
    socket = Link.Listener.path(node.home)
    # The command that ssh was given names the same socket.
    line = "case $last in *#{socket}*) exec #{program!(:nc)} -N -U #{socket} ;; esac"
    entry = %{host: ssh(ctx.dir, "mac", line), dir: "/var/lib/caf/fw", pool: true}
    own = Map.merge(%{home: node.home}, Map.take(of_host, [:cap]))
    entry = Map.merge(entry, Map.take(of_host, [:lend]))
    hosts = %{"mac" => Map.put(entry, :node, own)}
    more = Keyword.merge(noded(hosts), of_instance)
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), more)
    parts = CodingAgentFramework.parts(start(c))
    {:ok, %{ref: ref}} = CodingAgentFramework.subscribe(c.instance, ["links", "host_agents"])
    row_when(c, "mac", &up?/1)
    %{node: node, tree: tree, c: c, parts: parts, ref: ref}
  end

  defp up?(row),
    do: match?(%{heard: {:ok, %{state: :heard}}, link: {:ok, %{state: :up}}}, row)

  test "the end of a connection is cued, and so are a dial that fails and the next hello", ctx do
    %{node: node, c: c, ref: ref} = linked(ctx)
    # From here on only what is new is heard: `Cues` has sent every cue of the first hello by the
    # time it answers this.
    :ok = CodingAgentFramework.unsubscribe(c.instance, ref)
    old_cues()
    {:ok, _} = CodingAgentFramework.subscribe(c.instance, ["links"])

    # That the host is unheard is cued as well, 15 s after the cut. So each row here must still say
    # that it is heard, or that cue could stand in for the one that is missing.
    stop(node)
    cut = &match?(%{heard: {:ok, %{state: :heard}}, dial: {:ok, %{cuts: 1}}}, &1)
    cued(c, "mac", cut)
    failed = &(cut.(&1) and match?(%{dial: {:ok, %{last: {:no_node, _}}}}, &1))
    row_when(c, "mac", failed)
    start(node)
    cued(c, "mac", &up?/1)
  end

  defp old_cues do
    receive do
      {:caf_cue, _} -> old_cues()
    after
      0 -> :ok
    end
  end

  test "what a person reads of a link is cued, and a row on its way is not" do
    changed = %{topic: "links", ids: ["mac"]}
    own = %{topic: "logins:mac"}

    for event <- [
          :running,
          :ended,
          {:heard, {:unheard, 5}},
          {:heard, {:heard, 5}},
          {:link, {:state, :up}},
          {:link, :removed},
          {:link, :returned},
          {:link, {:state, {:stuck, 3, :bad_login}}},
          {:carrier, {:cut, 1, {:no_node, ""}, 500}}
        ],
        do: assert({event, HostLinks.cue({"mac", event})} == {event, changed})

    assert HostLinks.cue({"mac", {:link, {:cue, own}}}) == own

    # A `Link` that starts says to read its host's agents again, and no other part's start says anything.
    assert HostLinks.cue({"mac", {:link, :started}}) == %{topic: "host_agents:mac"}

    # The end of a connection reaches the carrier too, which says why.
    for event <- [
          {:heard, :started},
          {:reads, :started},
          {:carrier, :started},
          {:link, {:took, 3}},
          {:link, {:said, 3}},
          {:link, {:cut, :no_answer}},
          {:carrier, {:hello, 1}}
        ],
        do: assert({event, HostLinks.cue({"mac", event})} == {event, nil})
  end

  test "a node's facts reach the instance's tables over its ssh, and one it refuses is in sight",
       ctx do
    %{c: c, parts: parts} = linked(ctx)

    # The node checks its login once the link is up, and the inbox asks for it.
    await(fn ->
      case Prompts.read(parts.prompts, kind: "login") do
        {:ok, [%{id: "login:mac:work:" <> _}]} = asked -> asked
        other -> {:not_yet, other}
      end
    end)

    {:ok, link} = Link.Hosts.part(parts.links, "mac", :link)
    order = start_order("d1")
    assert {:ok, [1]} = Link.write(link, &Sessions.Hosts.orders(&1, "mac", [order]))
    assert_receive {:caf_cue, %{topic: "host_agents:mac", ids: ["d1"]}}, scaled(10_000)
    {:ok, db} = Sessions.Hosts.open(Path.join(c.home, "caf.db"))
    assert %{start_outcome: "refused"} = Sessions.Hosts.agent(db, "mac", "d1")

    # An order that went past `Sessions.Hosts`, so its outcome is of an agent nobody knows.
    assert {:ok, [2]} = Link.write(link, [start_order("d2")])
    stuck = &match?(%{link: {:ok, %{state: {:stuck, _, {:not_ordered, "d2", 1}}}}}, &1)
    assert %{state: :running, heard: {:ok, %{state: :heard}}} = row_when(c, "mac", stuck)

    # A person reads it and passes over it. The link comes up again and takes what is behind it.
    {:ok, fact} = CodingAgentFramework.refused_fact(c.instance, "mac")
    symptom = shown(parts, "open")
    assert symptom.state == "stuck_link:mac:#{fact.node}:#{fact.n}"
    assert %{reason: {:not_ordered, "d2", 1}, row: %{"agent" => "d2", "about" => 2}} = fact
    pass = &CodingAgentFramework.pass_fact(c.instance, "mac", &1, "sam")
    at = Map.take(fact, [:node, :n])
    assert pass.(%{at | n: fact.n + 1}) == {:refused, {:stuck_at, at}}
    assert pass.(at) == {:ok, fact.n}
    row_when(c, "mac", &up?/1)
    assert CodingAgentFramework.refused_fact(c.instance, "mac") == {:ok, nil}
    assert shown(parts, "passed").id == symptom.id
    assert pass.(%{at | n: fact.n + 1}) == {:refused, :not_stuck}
    # Asked again, it is the same act.
    assert pass.(at) == {:ok, fact.n}

    assert {:ok, [%{who: "sam", n: n, fact: row, reads: reads}]} =
             CodingAgentFramework.passed_facts(c.instance, "mac", 10)

    assert {n, row} == {fact.n, fact.row}
    assert %{"agent" => nil, "order" => %{"n" => 2, "outcome" => "unknown"}} = reads

    assert {:ok, [_]} = Link.write(link, &Sessions.Hosts.orders(&1, "mac", [start_order("d3")]))
    assert_receive {:caf_cue, %{topic: "host_agents:mac", ids: ["d3"]}}, scaled(10_000)

    no = {:refused, :unknown_host}
    assert CodingAgentFramework.refused_fact(c.instance, "box") == no
    assert CodingAgentFramework.passed_facts(c.instance, "box", 1) == no
    assert CodingAgentFramework.pass_fact(c.instance, "box", at, "sam") == no
  end

  test "a tool call of an agent on a node is made by the instance, and its answer comes back",
       ctx do
    loaded = [loaded: %{delegate: ["message"]}]
    %{node: node, tree: tree, c: c, parts: parts} = world = linked(ctx, loaded)
    {path, _session} = ordered(ctx, world)
    there = CodingAgentFramework.parts(tree)

    # F-1082: the node lists its agents' tools itself, so its own config marks them.
    assert for(%{_meta: _, name: n} <- MCP.tools(there.mcp, "d1"), do: n) == ["message"]

    # No start through the instance asked for it, so it has no place in the instance's tree.
    assert tool_call(path, "agents", %{}) == %{"refused" => ["unknown_agent", "d1"]}
    assert [%{agent: "d1", tool: "agents", state: "answered"}] = MCP.calls(parts.mcp)

    # Its edges come from the seat that a start wrote. No tool on it goes to its host yet, but its mail does.
    seat(c, "d1")
    assert %{"ok" => _} = tool_call(path, "agents", %{})
    assert [json, words] = tool_texts(path, "screen", %{"agent" => "d1"})
    assert JSON.decode!(json) == %{"refused" => ["on_host", "mac"]}
    assert words == MCP.text({:refused, {:on_host, "mac"}})

    assert {:ok, {:queued, _}} =
             Mailbox.notify(parts.mailbox, "d1", "a late end", mode: :next_turn)

    assert [_, _, _] = MCP.calls(parts.mcp)

    refute_file(node, "mcp/mcp.db")

    # What the node does itself makes no call there.
    assert %{"ok" => %{"tools" => tools}} = tool_call(path, "reload_tools", %{})
    assert "message" in tools
    assert [_, _, _] = MCP.calls(parts.mcp)
    assert CodingAgentFramework.refused_fact(c.instance, "mac") == {:ok, nil}

    # F-988: once it is stopped, by the node's own row, its token goes, and its files with it.
    %{"mcpServers" => %{"caf" => server}} = path |> File.read!() |> JSON.decode!()
    token = server["headers"]["x-caf-token"]
    assert MCP.who(there.mcp, token) == {:ok, "d1"}
    # A stop is refused while a turn runs: its first one, or one that the mail above begins.
    stop = fn -> Sessions.stop(there.sessions, "d1", press: 60_000) end
    busy = [{:refused, :turn_running}, {:refused, :message_waiting}]
    assert {:ok, {:ok, _}} = await(fn -> if((s = stop.()) in busy, do: s, else: {:ok, s}) end)
    files = [path, MCP.header(Path.join(node.home, "mcp"), "d1")]
    gone = fn -> if Enum.any?(files, &File.exists?/1), do: nil, else: {:ok, :gone} end
    assert {:ok, :gone} = await(gone, scaled(20_000))
    assert MCP.who(there.mcp, token) == {:refused, :unknown_token}
    assert [_, _, _] = MCP.calls(parts.mcp)
  end

  # F-891, unit 11.
  test "the instance's tree has a node's agent, moves on its host's cues, and says when it is unheard",
       ctx do
    %{c: c, parts: parts} = world = linked(ctx)
    ordered(ctx, world, nil, fn -> send(self(), {:seat, seat(c, "d1")}) end)
    assert_received {:seat, id}

    there = fn state ->
      await(
        fn ->
          {:ok, %{agents: agents}} = Tracker.agents(parts.tracker)
          one = Enum.find(agents, &(&1.name == "d1"))
          if one && one.state == state, do: {:ok, one}, else: {:not_yet, one}
        end,
        scaled(10_000)
      )
    end

    # Its node says that it runs, and nothing but the cue makes the tree read it.
    assert {:ok, %{host: "mac", kind: "delegate", parent: "main"} = one} = there.("idle")
    assert %{why: nil} = one.host_state

    # A run of the name that ended here is not in the tree, and its own row still has its turn.
    {:ok, table} = Sessions.Table.open(Path.join(c.home, "caf.db"))
    old = %{host: c.workstation, name: "d1", role: "delegate", parent: "main", project: "app"}
    old = Map.put(old, :socket, "none")
    row = Sessions.Table.starting(table, Map.merge(old, %{account: "work", session_id: "s-old"}))
    Sessions.Table.update(table, row, status: "ended")
    Tracker.cue(parts.tracker, %{topic: "sessions:#{c.workstation}", ids: [row]})
    assert {:ok, [old]} = CodingAgentFramework.agent_rows(c.instance, session_id: "s-old")
    assert old.turn == "ended"
    assert {:ok, %{host: "mac"}} = there.("idle")

    # A write whose cue was lost with its process: the link's next start says to read the host's rows.
    {:ok, db} = HostSeats.open(Path.join(c.home, "caf.db"))
    :ok = Store.update(db, "host_seats", id, lost: 1)
    assert {:ok, %{agents: agents}} = Tracker.agents(parts.tracker)
    assert "idle" in for(a <- agents, a.name == "d1", do: a.state)
    {:ok, link} = Link.Hosts.part(parts.links, "mac", :link)
    capture_log(fn -> Process.exit(link, :kill) && there.("unread") end)
    assert {:ok, %{host_state: %{why: "store_lost"}}} = there.("unread")

    :ok = Store.update(db, "host_seats", id, lost: 0)
    row_when(c, "mac", &up?/1)
    {:ok, link} = Link.Hosts.part(parts.links, "mac", :link)
    capture_log(fn -> Process.exit(link, :kill) && there.("idle") end)

    capture_log(fn -> spend(parts.links, "mac") end)
    assert {:ok, %{host_state: %{last: "idle", since: nil}}} = there.("unheard")
  end

  test "an agent on a node is ended by the tool of the instance, and its node tells the end",
       ctx do
    %{c: c, parts: parts} = world = linked(ctx)
    # The tool starts none there yet, so the test writes the seat.
    ordered(ctx, world, nil, fn -> send(self(), {:seat, seat(c, "d1")}) end)
    assert_received {:seat, id}
    {:ok, db} = HostSeats.open(Path.join(c.home, "caf.db"))
    running = fn -> Sessions.Hosts.agent(db, "mac", "d1") end
    {:ok, _} = await(fn -> {:ok, running.()} end, &(&1.status == "running"))
    ask = fn -> MCP.operate(parts.mcp, "end", %{"agent" => "d1", "force" => true}) end
    assert {:ok, %{done: %{end: :ordered, host: "mac"}, settled: {:ok, :verified}}} = ask.()

    {:ok, _} =
      await(fn -> {:ok, HostSeats.get(db, id)} end, &(&1.state == "over"), scaled(20_000))

    # The order's word ends the seat. That the agent stopped is a fact of its own, which comes after it.
    {:ok, _} = await(fn -> {:ok, running.()} end, &(&1.status == "stopped"))

    assert {:ok, %{agents: [line]}} =
             MCP.operate(parts.mcp, "agents", %{"name" => "d1", "all" => true})

    assert line =~ "d1 delegate ended"
    assert ask.() == {:ok, :already_stopped}
  end

  # F-891, unit 11.
  test "a start on a held host waits in the instance's own parts, and goes on at the release",
       ctx do
    git = fn args ->
      {out, 0} = System.cmd(program!(:git), args, cd: ctx.dir, stderr_to_stdout: true)
      String.trim(out)
    end

    origin = Path.join(ctx.dir, "app.git")
    git.(["init", "-q", "-b", "main", origin])
    author = ["-c", "user.name=t", "-c", "user.email=t@t"]
    commit = ["-C", origin] ++ author ++ ["commit", "-q", "--allow-empty", "-m"]
    git.(commit ++ ["first"])
    app = %{origin: origin, trunk: "main", setup: [], setup_timeout: scaled(10_000), env: %{}}
    app = Map.merge(app, %{branches: ~r{^unit/}, cap: 2})
    logged_in = Path.join(ctx.dir, "claude-in")
    word = ~s({"loggedIn": true, "authMethod": "claude.ai"})
    File.write!(logged_in, "#!#{program!(:sh)}\nprintf '%s\\n' '#{word}'\n")
    File.chmod!(logged_in, 0o755)

    more = [projects: %{"app" => app}]
    of_host = %{cap: 2, lend: ["work"]}
    %{c: c, parts: parts} = linked(ctx, [claude: logged_in], more, of_host)
    {:ok, db} = Delegates.HostReports.open(Path.join(c.home, "caf.db"))
    ready = fn -> {:ok, Logins.Hosts.rows(db)[{"mac", "work"}]} end
    {:ok, _} = await(ready, &match?(%{state: "logged_in"}, &1), scaled(20_000))
    made = fn -> {:ok, Mains.checkout(parts.mains, "app")} end
    {:ok, _} = await(made, &match?({:ok, %{clean: "true"}}, &1), scaled(20_000))

    # The trunk went on after the clone.
    git.(commit ++ ["second"])
    {:ok, :held} = Scheduler.hold_host(parts.scheduler, "mac", "power off")
    start = [parts.delegates, "main", "app", "unit/one", "opus", "Go.", [host: "mac"]]

    assert {:ok, %{start_id: id, waits: {:held, "power off"}}} =
             apply(Delegates, :start_delegate, start)

    row = fn -> {:ok, HostSeats.get(db, id)} end
    held = ~s(["held","power off"])
    {:ok, _} = await(row, &(&1.reason == held), scaled(20_000))
    base = git.(["-C", origin, "rev-parse", "HEAD"])
    assert %{base: ^base} = HostGit.Starts.get(db, id)

    # The commit of a call from there is asked for, and nothing was fetched yet.
    look = state_of(parts.host_caller).commit
    assert {:waits, _, true} = look.("mac", "app-unit-one", base, false)
    assert look.("mac", "none", base, false) == {:waits, :no_start, false}

    {:ok, _} = Scheduler.release_host(parts.scheduler, "mac")
    # Its host answers no read of its programs here, so that is what it waits for now.
    {:ok, %{reason: next}} = await(row, &(&1.reason != held), scaled(20_000))
    assert ["host", _, _] = JSON.decode!(next)
  end

  test "an instance reads the hosts' starts only once there were any, also with no host left",
       ctx do
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    db = Path.join(c.home, "caf.db")

    said = fn sup ->
      Mailbox.notify(CodingAgentFramework.parts(sup).mailbox, "d1", "a late end",
        mode: :next_turn
      )
    end

    assert said.(start(c)) == {:refused, {:unknown_agent, "d1"}}
    assert Store.read_only(db, "host_seats", :none, fn _ -> :there end) == {:ok, :none}
    stop(c)

    seat(c, "d1")
    assert said.(start(c)) == {:refused, {:on_host, "mac"}}
  end

  test "an instance tells a parent the report of an agent on a host, and sends that agent its mail",
       ctx do
    more = noded(lending(["work"]))
    more = [parts: %{delegates: %{end_bound: 1_234_000, stay_bound: 2_345_000}}] ++ more
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), more)
    {:ok, db} = HostSeats.open(Path.join(c.home, "caf.db"))
    seat(c, "d1")
    # The fence that the start's order brings.
    :ok = Sessions.Hosts.fence(db, "mac", "d1", 1)

    fact = fn kind, body ->
      fact = %{n: 1, agent: "d1", kind: kind, fence: 1, body: body, order: nil}
      {:ok, _, _} = Store.transaction(db, fn -> HostSeats.apply_fact(db, "ws", "mac", fact) end)
    end

    fact.("agent", %{"status" => "running", "run" => "5f:1:1", "session" => "s1"})
    parts = CodingAgentFramework.parts(start(c))
    {:ok, _} = CodingAgentFramework.subscribe(c.instance, ["mailbox"])
    turn = %{"id" => "t1", "messages" => ["m1"], "turn" => 1, "report" => "It is done."}
    turn = Map.merge(turn, %{"subtype" => "success", "is_error" => false, "cut" => false})
    fact.("turn", turn)
    %{given: given} = state_of(parts.host_reports)
    # Its bounds are those of an agent here, and it finds the link that its orders go by.
    assert %{end_bound: 1_234_000, stay_bound: 2_345_000, open_bound: open} = given
    assert open == Delegates.bounds().open_bound
    # `Link.Hosts` answers before its hosts have started, so the first ask may find no link yet.
    link = fn -> if pid = given.link.("mac"), do: {:ok, pid} end
    assert {:ok, pid} = await(link)
    assert {is_pid(pid), given.link.("none")} == {true, nil}
    Delegates.HostReports.look(parts.host_reports)

    texts = fn to ->
      {:ok, table} = Mailbox.Table.open(Path.join(c.home, "caf.db"))
      sql = "SELECT text FROM messages WHERE to_agent = ?1 ORDER BY id"
      List.flatten(Store.query(table, sql, [to]))
    end

    {:ok, _} = await(fn -> if texts.("main") != [], do: {:ok, texts.("main")} end)
    assert [report] = texts.("main")
    assert report =~ "It is done."

    assert {:ok, _} = Mailbox.notify(parts.mailbox, "d1", "One more thing.", mode: :next_turn)
    sent = fn -> Store.query(db, "SELECT kind FROM link_orders WHERE agent = 'd1'", []) end

    {:ok, _} =
      await(fn -> if ["message"] in sent.(), do: {:ok, sent.()}, else: {:not_yet, sent.()} end)
  end

  # `host_interrupts_test.exs` has the rules. `acts` starts before `host_reports`, so its restart restarts both.
  test "an instance settles the rows of interrupts on a host that no call waits for", ctx do
    more = noded(lending(["work"]))
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), more)
    {:ok, db} = HostSeats.open(Path.join(c.home, "caf.db"))
    seat(c, "d1")
    :ok = Sessions.Hosts.fence(db, "mac", "d1", 1)
    parts = CodingAgentFramework.parts(start(c))
    {:ok, link} = await(fn -> Link.Hosts.part(parts.links, "mac", :link) end)

    # Two calls that were cut, one after its order and one before it.
    asked = fn turn, within ->
      until = System.os_time(:millisecond) + within
      asked = %{"host" => "mac", "fence" => 1, "turn" => turn, "after" => 0, "until" => until}
      {:ok, id} = Acts.claim(parts.acts, "main", "d1", nil, "interrupt", detail: asked)
      {:ok, :acted} = Acts.acted(parts.acts, id)
      asked
    end

    sent = asked.("m1", scaled(60_000))
    write = &HostSeats.Interrupts.order(&1, "d1", sent, "c")
    assert {:ok, [_]} = await(fn -> Link.write(link, write) end)
    asked.("m2", -1)

    settled = fn ->
      {:ok, rows} = Acts.rows(parts.acts, act: "interrupt")
      for r <- rows, do: r.outcome && {to_string(r.outcome), r.reason}
    end

    is = fn wanted ->
      Delegates.HostReports.look(parts.host_reports)
      await(fn -> if settled.() == wanted, do: {:ok, :so}, else: {:not_yet, settled.()} end)
    end

    not_sent = {"failed", ~s(["interrupt","mac","not_sent"])}
    assert {:ok, :so} = is.([nil, not_sent])
    # A give-up of the agent.
    :ok = Sessions.Hosts.fence(db, "mac", "d1", 2)
    assert {:ok, :so} = is.([{"unknown", ~s(["interrupt","mac","given_up"])}, not_sent])
  end

  test "an instance knows an agent of a host as ended, and lets none start under a name there",
       ctx do
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    id = seat(c, "d1")
    parts = CodingAgentFramework.parts(start(c))
    {:ok, accounts} = Accounts.new(c.home, c.accounts)
    {:ok, account} = Accounts.ready(accounts, "work")
    own = Path.join(ctx.dir, "agent-ws")
    claude = HeadlessStandIn.write!(own)
    on_exit(fn -> HeadlessStandIn.kill_all(own) end)
    launch = [role: :delegate, parent: "main", project: "app", cwd: own, claude: claude]
    launch = launch ++ [model: "opus", env: c.env, tool_timeout: 3_600_000]
    launch = launch ++ [first: %{uuid: Stream.uuid(), text: "begin"}]
    begin = fn -> Sessions.start(parts.sessions, "d1", account, launch) end
    assert begin.() == {:refused, {:taken, "mac"}}

    asks = fn ->
      {state_of(parts.waits).ended.(["d1"]), state_of(parts.services).config.ended.("d1")}
    end

    assert asks.() == {{:ok, []}, false}
    {:ok, db} = HostSeats.open(Path.join(c.home, "caf.db"))
    :ok = Store.update(db, "host_seats", id, state: "over")
    assert asks.() == {{:ok, ["d1"]}, true}
    assert state_of(parts.ends).ended.(:all) == ["d1"]

    # It starts here now, and the parts that show the hosts' agents are told so.
    {:ok, _} = CodingAgentFramework.subscribe(c.instance, ["host_agents"])
    assert {:ok, _} = begin.()
    assert_receive {:caf_cue, %{topic: "host_agents:mac", ids: ["d1"]}}, scaled(10_000)
    assert HostSeats.home(db, "d1") == :here
    assert asks.() == {{:ok, []}, false}
  end

  # An agent `d1` on the node, that the instance knows with its fence. The instance orders its start. The node
  # refuses that one, since it has no such project, and the test starts the agent under the order's key itself.
  # `seated` writes the seat. A real start writes it with its order, but the node refuses this order, since it has
  # no such project, and a refusal ends its seat. So the seat goes in between that and the start by hand.
  defp ordered(ctx, %{node: node, tree: tree, parts: parts}, cwd \\ nil, seated \\ fn -> nil end) do
    {:ok, link} = Link.Hosts.part(parts.links, "mac", :link)
    assert {:ok, [1]} = Link.write(link, &Sessions.Hosts.orders(&1, "mac", [start_order("d1")]))
    assert_receive {:caf_cue, %{topic: "host_agents:mac", ids: ["d1"]}}, scaled(10_000)
    {:ok, _} = await(fn -> Link.open_orders(link) end, &(&1 == []))
    seated.()

    own = Path.join(ctx.dir, "agent-call")
    claude = HeadlessStandIn.write!(own)
    on_exit(fn -> HeadlessStandIn.kill_all(own) end)
    there = CodingAgentFramework.parts(tree)
    {:ok, accounts} = Accounts.new(node.home, node.accounts)
    {:ok, account} = Accounts.ready(accounts, "work")
    key = Sessions.Orders.key("s", %{n: 1, fence: 1})
    {:ok, path} = MCP.issue(there.mcp, "d1", start: key)

    launch = [role: :delegate, parent: "main", project: "app", cwd: cwd || own, claude: claude]
    launch = launch ++ [model: "opus", order: key, mcp: path, env: node.env]
    launch = launch ++ [tool_timeout: 3_600_000, first: %{uuid: Stream.uuid(), text: "begin"}]
    assert {:ok, %{session_id: session}} = Sessions.start(there.sessions, "d1", account, launch)
    {path, session}
  end

  # F-891, unit 10: no half is played. Only the host's beat is the test's, since its ssh reaches the link alone.
  test "an instance's Scheduler grants a node's run, and its lease goes with the command", ctx do
    heavy = [heavy: [%{match: "^echo", class: :heavy, pool: true}]]
    # One beat has to last for the whole test.
    pool = %{revision: "abc", interval: 600_000, expiry: 1_200_000}
    world = linked(ctx, heavy, [pool: pool] ++ heavy)
    %{node: node, c: c, parts: parts} = world
    {_path, session} = ordered(ctx, world)

    beat = %{os: :linux, cores: 8, memory: 64_000_000_000, load: 0.0, free_cores: 8}
    calm = %{pressure: %{cpu: 0.0, memory: 0.0}, revision: "abc", free_memory: 64_000_000_000}
    assert {:ok, %{veto: []}} = Hosts.beat(parts.hosts, "mac", Map.merge(beat, calm))

    # A file and no pipe. While `File.write!` waits for a pipe's reader, no file call of this VM is answered. The
    # node makes such calls before it tells the grant, so the command would never read.
    gate = Path.join(ctx.dir, "gate")
    line = "echo on; #{shell_until_file(gate)}; echo go; exit 3"
    {"allow", %{"command" => command}} = ask(node, session, line)
    run = Task.async(fn -> System.cmd(program!(:sh), ["-c", "exec " <> command]) end)

    # The lease is the host's, and is held for as long as the command runs.
    open = &match?([%{outcome: "granted", released_at: nil}], &1)
    leases = fn -> {:ok, Scheduler.leases(parts.scheduler)} end
    {:ok, [%{id: id, module: "d1", class: "heavy", host: "mac"}]} = await(leases, open)
    File.write!(gate, "")
    assert Task.await(run, scaled(20_000)) == {"on\ngo\n", 3}

    over = &match?([%{id: ^id, released_at: at}] when is_integer(at), &1)
    assert {:ok, [_only]} = await(leases, over)
    assert CodingAgentFramework.refused_fact(c.instance, "mac") == {:ok, nil}
  end

  # F-891, unit 10e. The app's list sends the command to the host `box`, which has no node.
  test "a node's run goes to another host with the agent's changes, and its log and end come back",
       ctx do
    on_exit(fn -> end_recorded(ctx.dir) end)
    checkout = Path.join(ctx.dir, "ws/checkouts/app")
    tree = Path.join(ctx.dir, "worktree")
    File.mkdir_p!(checkout)
    git(checkout, ["init", "-q", "-b", "main"])
    File.write!(Path.join(checkout, "a.txt"), "one\n")
    git(checkout, ["add", "-A"])
    git(checkout, ["commit", "-qm", "first"])
    git(checkout, ["clone", "-q", checkout, tree])
    File.write!(Path.join(tree, "a.txt"), "changed\n")

    hosts = with_commands(ctx.dir, Path.join(ctx.dir, "home-mac"))
    entry = %{match: "^cat", class: :heavy, pool: true}
    project = %{origin: checkout, trunk: "main", dir: "app", branches: ~r/\Afix\//, cap: 2}
    projects = %{"app" => Map.merge(@app["app"], project)}
    there = [heavy: [Map.put(entry, :needs, %{host: "box"})], hosts: hosts, projects: projects]
    pool = [pool: %{revision: "abc", interval: 600_000, expiry: 1_200_000}]
    %{node: node, c: c, parts: parts} = world = linked(ctx, [heavy: [entry]], pool ++ there)
    {_path, session} = ordered(ctx, world, tree)
    seat(c, "d1")

    {"allow", %{"command" => command}} = ask(node, session, "cat a.txt; exit 3")
    sh = ["-c", "exec " <> command]
    run = Task.async(fn -> System.cmd(program!(:sh), sh, cd: tree) end)

    # The host's own first beat, with this machine's load, may come after the test's. So it is given again.
    beat = %{os: :linux, cores: 8, memory: 64_000_000_000, load: 0.0, free_cores: 8}
    calm = %{pressure: %{cpu: 0.0, memory: 0.0}, revision: "abc", free_memory: 64_000_000_000}

    leases = fn ->
      {:ok, _} = Hosts.beat(parts.hosts, "box", Map.merge(beat, calm))
      {:ok, Scheduler.leases(parts.scheduler)}
    end

    {:ok, [%{id: id, module: "d1", class: "heavy"}]} =
      await(leases, &match?([%{outcome: "granted", host: "box"}], &1))

    assert Task.await(run, scaled(60_000)) == {"changed\n", 3}
    over = &match?([%{id: ^id, released_at: at}] when is_integer(at), &1)
    assert {:ok, [_only]} = await(leases, over)
    assert CodingAgentFramework.refused_fact(c.instance, "mac") == {:ok, nil}
  end

  # `mac`, with a node at `home`, and `box`, without one. Their ssh runs each command here, with the programs that
  # a host needs, and one that names the node's netcat reaches the node. What a host publishes of itself, and the
  # profile of its user `caf`, are folders of the test.
  defp with_commands(dir, home) do
    bin = Path.join(dir, "bin")
    ssh = Path.join(dir, "ssh-here")
    socket = Link.Listener.path(home)
    File.mkdir_p!(bin)

    # The host module publishes `cat` too, which the log's append uses.
    names = Enum.uniq([:cat | Hosts.needs(Host.local("x", "/bin/kill"))])

    for name <- names,
        do: File.ln_s!(program!(name), Path.join(bin, Atom.to_string(name)))

    File.ln_s!(Path.join(Path.dirname(program!(:kill)), "uname"), Path.join(bin, "uname"))
    facts = Path.join(dir, "caf-host")
    File.mkdir_p!(facts)
    {os, 0} = System.cmd(Path.join(bin, "uname"), ["-s"])
    lines = for name <- names, do: "#{name}\t#{Path.join(bin, Atom.to_string(name))}\n"
    File.write!(Path.join(facts, "programs"), ["os\t", os | lines])
    mac = Host.ssh("mac", ssh, "caf@mac", program!(:kill))
    File.write!(Path.join(facts, "locale"), mac.locale <> "\n")

    File.write!(ssh, """
    #!#{program!(:bash)}
    for word; do last=$word; done
    case $last in *#{Host.caf_path()}/nc*) exec #{program!(:nc)} -N -U #{socket} ;; esac
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    line="$*" facts=/etc/caf-host profile=#{Host.caf_path()}
    line=${line//"$facts"/#{facts}}
    line=${line//"$profile"/#{bin}}
    LANG= PATH="#{bin}" exec #{program!(:sh)} -c "$line"
    """)

    File.chmod!(ssh, 0o755)
    box = Host.ssh("box", ssh, "me@box", program!(:kill))

    %{
      "mac" => %{host: mac, dir: "/var/lib/caf/fw", pool: true, node: %{home: home}},
      "box" => %{host: box, dir: Path.join(dir, "box"), env: [{"PATH", bin}], pool: true}
    }
  end

  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    who = ["-c", "user.name=t", "-c", "user.email=t@t"]
    {_, 0} = System.cmd(program!(:git), ["-C", dir | who ++ args], env: env)
  end

  test "a rule that reads the instance runs there, for the run that the instance has", ctx do
    heavy = [heavy: [%{match: "^make", class: :heavy, pool: true}]]
    of_node = [tool_hooks: {Rules, at: "mac"}] ++ heavy
    %{node: node, c: c} = world = linked(ctx, of_node, tool_hooks: {Rules, at: "ws"})
    {_path, sid} = ordered(ctx, world)

    assert ask(node, sid, "land it") == {"deny", "ws says no to d1"}
    # A call that the instance corrects to a heavy command takes its lease here. One that a person
    # would be asked about has none, so it is denied.
    wrapper = "'#{node.home}/bin/caf-run' heavy 'toolu_"

    for command <- ["land all", "land one"],
        do: assert({"allow", %{"command" => ^wrapper <> _}} = ask(node, sid, command))

    assert {"deny", "This command takes no lease" <> _} = ask(node, sid, "land two")
    assert ask(node, sid, "land") == %{}
    assert {"deny", "The rule for this call failed" <> _} = ask(node, sid, "land crash")

    large = %{"text" => String.duplicate("x", Link.Reads.longest())}
    assert {"deny", text} = ask(node, sid, "land", large)
    assert text =~ "too large to send there" and text =~ "write it in parts"

    {:ok, db} = Sessions.Hosts.open(Path.join(c.home, "caf.db"))
    Sessions.Hosts.fence(db, "mac", "d1", 2)
    assert {"deny", "A newer run" <> _} = ask(node, sid, "land")
    # A rule that reads nothing of the instance is the node's own still.
    assert ask(node, sid, "ls") == %{}
  end

  # F-891, unit 11.
  test "an agent on a node reads none on a host, and both stores hold only the refusal", ctx do
    %{node: node, c: c, parts: parts} = world = linked(ctx)
    {path, _session} = ordered(ctx, world)
    for agent <- ["d1", "d2"], do: seat(c, agent)
    refused = %{"refused" => ["read_from_host", "mac"]}

    for tool <- ["look", "transcript"], agent <- ["d1", "d2"] do
      assert [json, words] = tool_texts(path, tool, %{"agent" => agent})
      assert {tool, agent, JSON.decode!(json)} == {tool, agent, refused}
      assert words == MCP.text({:refused, {:read_from_host, "mac"}})
    end

    # The node keeps the outcome of a call by the command, so that it can be taken up.
    assert {409, json} = by_command(path, "look", %{"agent" => "d1"})
    assert JSON.decode!(json) == refused

    {:ok, there} = MCP.NodeCalls.open(Path.join(node.home, "node.db"))
    kept = "SELECT outcome FROM node_calls WHERE outcome IS NOT NULL"
    assert [[outcome]] = Store.query(there, kept, [])
    assert JSON.decode!(outcome) == refused

    assert [_, _, _, _, _] = calls = MCP.calls(parts.mcp)
    {:ok, here} = MCP.HostCalls.open(Path.join(c.home, "caf.db"))
    theirs = Store.query(here, "SELECT outcome FROM host_calls WHERE outcome IS NOT NULL", [])

    for outcome <- Enum.map(calls, & &1.outcome) ++ List.flatten(theirs),
        do: assert(JSON.decode!(outcome) == refused)
  end

  test "look and transcript of an agent on a node read it there, and look answers without its host",
       ctx do
    %{node: node, tree: tree, c: c, parts: parts} = world = linked(ctx)
    # The tree reads the seat at a cue of the host.
    {_path, session} = ordered(ctx, world, nil, fn -> seat(c, "d1") end)
    there = CodingAgentFramework.parts(tree)
    idle(%{sid: session}, there)

    own = Path.join(ctx.dir, "agent-call")
    {:ok, accounts} = Accounts.new(node.home, node.accounts)
    row = %{account: "work", cwd: own, session_id: session}
    {:ok, transcript} = Sessions.Agents.transcript(accounts, row)
    File.mkdir_p!(Path.dirname(transcript))
    lines = Enum.map(1..3, &prompt_line/1)
    File.write!(transcript, lines)
    {:ok, _} = Transcripts.read(there.transcripts, [{"work", session, transcript}])

    call = fn tool, args -> MCP.call(parts.mcp, "d1", tool, Map.put(args, "agent", "d1")) end
    all = %{"events" => true, "raw" => true}

    # The tree has it, and its state, once the cues of its host are read.
    assert {:ok, %{host: "mac"} = look} =
             await(fn ->
               case call.("look", all) do
                 {:ok, %{state: "idle"}} = look -> look
                 other -> {:not_yet, other}
               end
             end)

    assert [%{text: "1"}, %{text: "2"}, %{text: "3"}] = look.entries
    assert look.transcript == Enum.join(lines)
    assert look.events =~ ~s("type":"result")
    refute Map.has_key?(look, :path)

    assert {:ok, %{host: "mac", entries: [%{text: "3"}], older: older}} =
             call.("transcript", %{"limit" => 1})

    assert {:ok, %{entries: [%{text: "2"}]}} =
             call.("transcript", %{"limit" => 1, "before" => older})

    [first | rest] = lines
    from = byte_size(first)

    assert {:ok, %{text: text, from: ^from, next: next}} =
             call.("transcript", %{"raw" => true, "from" => from})

    assert {text, next} == {Enum.join(rest), byte_size(Enum.join(lines))}

    # What was read is in no row of the call log.
    refute inspect(MCP.calls(parts.mcp)) =~ "timestamp"

    stop(node)
    row_when(c, "mac", &(not up?(&1)))
    cut = {:refused, {:host_cut, "mac"}}

    assert {:ok, %{host: "mac", entries: ^cut, events: ^cut, transcript: ^cut}} =
             call.("look", all)

    assert call.("transcript", %{}) == cut
  end

  # F-891, unit 11h: no half is played but Claude Code's own lines. `host_interrupts_test.exs` has the other answers.
  test "a person interrupts the turn of an agent on a node, and look tells what a late call did not",
       ctx do
    %{node: node, tree: tree, c: c, parts: parts} = world = linked(ctx)
    seat(c, "d1")
    {_path, session} = ordered(ctx, world)
    there = CodingAgentFramework.parts(tree)
    idle(%{sid: session}, there)
    {:ok, link} = Link.Hosts.part(parts.links, "mac", :link)
    {:ok, db} = HostSeats.open(Path.join(c.home, "caf.db"))
    interrupt = fn -> Operator.interrupt(parts.mcp, "d1") end
    assert interrupt.() == {:refused, {:interrupt, "mac", :no_turn}}

    log = Path.join([node.home, "streams", session, "events.jsonl"])

    writes = fn events ->
      File.write!(log, for(e <- events, do: [JSON.encode!(e), "\n"]), [:append])
      {:ok, _} = Stream.read(there.stream)
    end

    # A turn that stays open, once the instance knows of it. The stand-in writes `init` once for a process, and
    # Claude Code writes one for each turn.
    works = fn ->
      uuid = Stream.uuid()
      body = %{"uuid" => uuid, "text" => "retry"}
      message = %{agent: "d1", kind: "message", fence: 1, body: body}
      assert {:ok, [_]} = Link.write(link, &Sessions.Hosts.orders(&1, "mac", [message]))

      open = fn ->
        turn = Sessions.Hosts.open_turn(db, "mac", "d1")
        if turn == uuid, do: {:ok, uuid}, else: {:not_yet, turn}
      end

      assert {:ok, ^uuid} = await(open, scaled(10_000))
      writes.([%{type: "system", subtype: "init", session_id: session}])
      uuid
    end

    # The id of the interrupt's line, once the agent took the line.
    taken = fn uuid ->
      took = fn ->
        taken = HeadlessStandIn.taken(Path.join(ctx.dir, "agent-call"))
        if List.last(taken) == "interrupt", do: {:ok, taken}, else: {:not_yet, taken}
      end

      assert {:ok, taken} = await(took, scaled(10_000))
      assert Enum.take(taken, -2) == ["message #{uuid}", "interrupt"]
      {:ok, %{rows: rows}} = Stream.rows(there.stream)
      %{interrupt: %{id: id, turn: ^uuid}} = Enum.find(rows, &(&1.session == session))
      id
    end

    # What Claude Code writes for it.
    stops = fn uuid, id ->
      said = %{type: "user", message: %{content: [%{text: "[Request interrupted by user]"}]}}
      result = %{type: "result", result: "", uuid: "r-#{uuid}", user_message_uuids: [uuid]}
      answer = %{type: "control_response", response: %{subtype: "success", request_id: id}}
      writes.([answer, said, result])
    end

    stopped = {:ok, %{interrupted: :turn, host: "mac", subagents: [], count: 0}}
    first = works.()
    asked = Task.async(interrupt)
    stops.(first, taken.(first))
    assert Task.await(asked, scaled(20_000)) == stopped

    # The next one gets no answer within the call's 5 s.
    second = works.()
    late = {:unknown, {:interrupt, "mac", :late}}
    assert interrupt.() == late

    last = fn ->
      assert {:ok, %{interrupt: last}} = MCP.operate(parts.mcp, "look", %{"agent" => "d1"})
      last
    end

    assert last.() == %{outcome: late, text: MCP.text(late)}
    stops.(second, taken.(second))

    told = fn ->
      if last.().outcome == stopped, do: {:ok, last.().text}, else: {:not_yet, last.()}
    end

    assert {:ok, "The agent's turn on the host mac was stopped." <> _} =
             await(told, scaled(10_000))

    # The agent itself lives, and with its host gone nothing more is stored.
    works.()
    stop(node)
    row_when(c, "mac", &(not up?(&1)))
    assert interrupt.() == {:refused, {:interrupt, "mac", :host_cut}}
    assert [_, _] = Link.orders(db, "mac", "d1", "interrupt", 0)
    assert {:ok, [_, _]} = Acts.rows(parts.acts, act: "interrupt")
  end

  test "the conversation and the files of an agent on a node are read there, also once it ended",
       ctx do
    %{node: node, tree: tree, c: c} = world = linked(ctx)
    {_path, session} = ordered(ctx, world)
    there = CodingAgentFramework.parts(tree)
    read = fn opts -> CodingAgentFramework.conversation(c.instance, "d1", opts) end
    file = fn path -> CodingAgentFramework.read_file(c.instance, "d1", path) end
    # No start through the instance gave it a seat, so it is none of its agents.
    assert read.([]) == {:refused, :unknown_agent}
    seat = seat(c, "d1")

    # No line yet, as for an agent here.
    assert {:ok, %{entries: [], file: false, compaction: nil, queued: []}} = read.([])

    own = Path.join(ctx.dir, "agent-call")
    {:ok, accounts} = Accounts.new(node.home, node.accounts)
    row = %{account: "work", cwd: own, session_id: session}
    {:ok, transcript} = Sessions.Agents.transcript(accounts, row)
    File.mkdir_p!(Path.dirname(transcript))
    File.write!(transcript, Enum.map_join(1..3, &prompt_line/1))
    assert {:ok, :posted} = CodingAgentFramework.post_widget(c.instance, "d1", posted())
    File.write!(Path.join(own, "notes.txt"), <<"a note", 255>>)

    all = fn ->
      {:ok, %{entries: [%{text: "3"}, %{kind: "widget"}], older: older} = page} = read.(limit: 1)

      assert {:ok, %{entries: [%{text: "2"}], next: nil, queued: nil}} =
               read.(before: older, limit: 1)

      assert {:ok, %{entries: [], reset: nil}} = read.(from: page.next)
      assert {:ok, %{bytes: <<"a note", 255>>, size: 7, at: at}} = file.("notes.txt")
      assert is_integer(at)
      assert file.("../ssh-mac") == {:refused, :outside_worktree}
    end

    all.()
    assert {:ok, _} = Sessions.stop(there.sessions, "d1", press: 60_000)
    assert row(node).status == "stopped"
    all.()

    # A newer run that this node does not have yet.
    {:ok, db} = HostSeats.open(Path.join(c.home, "caf.db"))
    :ok = Store.update(db, "host_seats", seat, fence: 2)
    assert read.([]) == {:refused, {:old_run, "mac"}}
    assert file.("notes.txt") == {:refused, {:old_run, "mac"}}
    :ok = Store.update(db, "host_seats", seat, fence: 1)

    # The transcript is the account's, so it is there without the worktree.
    HeadlessStandIn.kill_all(own)
    File.rm_rf!(own)
    assert file.("notes.txt") == {:refused, :no_worktree}
    assert {:ok, %{entries: [_, _, _, _]}} = read.([])

    stop(node)
    row_when(c, "mac", &(not up?(&1)))
    assert read.([]) == {:refused, {:host_cut, "mac"}}
    assert file.("notes.txt") == {:refused, {:host_cut, "mac"}}
  end

  # A seat of `d1` under the fence that `ordered/2` gave it, as a start through the instance has one.
  defp seat(c, agent) do
    {:ok, db} = HostSeats.open(Path.join(c.home, "caf.db"))
    first = %{"uuid" => "m1", "text" => "begin"}
    work = %{"account" => "work", "model" => "opus", "permission_mode" => "auto"}
    work = Map.merge(work, %{"viewer" => [200, 50], "first" => first})

    ask = %{
      project: "app",
      agent: agent,
      branch: "fix/#{agent}",
      host: "mac",
      base: String.duplicate("a", 40)
    }

    none = [cap: 9, taken: fn _, _ -> false end, holding: fn _, _ -> [] end]
    {:ok, %{id: id}} = HostSeats.ask(db, Map.merge(ask, %{parent: "main", work: work}), none)
    :ok = Store.update(db, "host_seats", id, state: "ordered", fence: 1)
    id
  end

  defp prompt_line(n) do
    line = %{type: "user", uuid: "p#{n}", timestamp: "2026-12-28T10:00:0#{n}.000Z"}
    JSON.encode!(Map.put(line, :message, %{content: "#{n}"})) <> "\n"
  end

  defp posted do
    {:ok, at, _} = DateTime.from_iso8601("2026-12-28T10:00:05.000Z")
    %{at: DateTime.to_unix(at, :millisecond), kind: "show.event", data: %{"s" => 1}}
  end

  defp tool_call(path, tool, args), do: JSON.decode!(hd(tool_texts(path, tool, args)))

  # Posts a call as the agent's Claude Code does, by the config that its start was given.
  defp tool_texts(path, tool, args) do
    params = %{"name" => tool, "arguments" => args}
    body = %{jsonrpc: "2.0", id: 1, method: "tools/call", params: params}
    {200, answer} = post(path, & &1, body)
    # A tool that changes the list is answered as a stream, whose last message is the result.
    [line] = answer |> String.split("\n") |> Enum.filter(&(&1 =~ ~s("result")))
    answer = line |> String.replace_prefix("data: ", "") |> JSON.decode!()
    for item <- answer["result"]["content"], do: item["text"]
  end

  # The same call by the node's command.
  defp by_command(path, tool, args) do
    ask = "/call/#{tool}?id=#{MCP.NodeCaller.new_id()}&wait=20000"
    post(path, &String.replace_suffix(&1, "/mcp", ask), args)
  end

  defp post(path, url, body) do
    %{"mcpServers" => %{"caf" => server}} = path |> File.read!() |> JSON.decode!()
    headers = for {k, v} <- server["headers"], do: {to_charlist(k), to_charlist(v)}
    Mix.ensure_application!(:inets)
    {:ok, _} = Application.ensure_all_started(:inets)
    url = to_charlist(url.(server["url"]))
    request = {url, headers, ~c"application/json", JSON.encode!(body)}

    {:ok, {{_, status, _}, _, answer}} =
      :httpc.request(:post, request, [timeout: scaled(20_000)], [])

    {status, to_string(answer)}
  end

  # The one symptom of the link, once the `Watch` has it with this status.
  defp shown(parts, status) do
    read = fn -> Watch.read(parts.watch, kind: "stuck_link") end
    {:ok, [symptom]} = await(read, &match?([%{status: ^status}], &1))
    symptom
  end

  # The instance's side of a switch: its hosts, its links' cues and the hello. A stand-in `systemctl` says
  # that it was asked, and the test then does what the service does.
  test "a switch names a node's release and answers at its hello, which makes it good", ctx do
    [a, b] = for letter <- ["a", "b"], do: String.duplicate(letter, 40)
    node = node_config(ctx.dir, "mac", nil, commit: a)
    folder = Path.join(node.home, "node")
    for commit <- [a, b], do: File.mkdir_p!(Path.join(folder, "releases/#{commit}"))
    File.ln_s!("releases/#{a}", Path.join(folder, "current"))
    File.write!(Path.join(folder, "began"), "#{a} boot-1 0 s1\n")
    start(node)

    bin = Path.join(ctx.dir, "host-bin")
    File.mkdir_p!(bin)

    needs = Hosts.needs(Host.local("x", "/bin/kill"))
    for name <- needs, do: File.ln_s!(program!(name), Path.join(bin, Atom.to_string(name)))

    # What the host's module publishes. The stand-in ssh reads it here, and the profile's programs too.
    facts = Path.join(ctx.dir, "caf-host")
    File.mkdir_p!(facts)
    lines = for name <- needs, do: "#{name}\t#{Host.caf_path()}/#{name}\n"
    File.write!(Path.join(facts, "programs"), ["os\tLinux\n" | lines])
    File.write!(Path.join(facts, "locale"), "C.UTF-8\n")

    asked = Path.join(ctx.dir, "asked")

    for {name, text} <- [
          uname: "echo Linux",
          systemctl:
            ~s(case "$*" in *show*\) echo loaded ;; *restart*\) echo x > "#{asked}" ;; esac)
        ] do
      path = Path.join(bin, Atom.to_string(name))
      File.write!(path, "#!#{program!(:sh)}\n#{text}\n")
      File.chmod!(path, 0o755)
    end

    socket = Link.Listener.path(node.home)
    path = Path.join(ctx.dir, "ssh-to-mac")

    File.write!(path, """
    #!#{program!(:bash)}
    for word; do last=$word; done
    case $last in *#{socket}*) exec #{program!(:nc)} -N -U #{socket} ;; esac
    profile=#{Host.caf_path()} facts=/etc/caf-host
    last=${last//"$profile"/#{bin}}
    PATH="#{bin}:$PATH" exec #{program!(:sh)} -c "${last//"$facts"/#{facts}}"
    """)

    File.chmod!(path, 0o755)

    entry = %{
      host: Host.ssh("mac", path, "caf@mac", program!(:kill)),
      dir: "/var/lib/caf/fw",
      pool: true,
      node: %{home: node.home}
    }

    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), noded(%{"mac" => entry}))
    start(c)
    {:ok, _} = CodingAgentFramework.subscribe(c.instance, ["links"])
    row_when(c, "mac", &up?/1)

    # The hello of the release that ran makes it good, just after the instance heard it: it is the way back.
    good = &File.exists?(Path.join(folder, "releases/#{&1}/good"))
    assert await(fn -> if good.(a), do: {:ok, good.(b)}, else: :not_yet end) == {:ok, false}

    assert CodingAgentFramework.switch_node(c.instance, "none", b) ==
             {:refused, {:not_a_node, "none"}}

    switch = Task.async(fn -> CodingAgentFramework.switch_node(c.instance, "mac", b) end)
    await(fn -> File.read(asked) end)
    stop(node)
    start(%{node | commit: b})
    assert Task.await(switch, scaled(60_000)) == {:ok, :running}
    assert await(fn -> if good.(b), do: {:ok, :good}, else: :not_yet end) == {:ok, :good}
    assert File.read_link!(Path.join(folder, "previous")) == "releases/#{a}"
  end

  test "a fact goes to the tables of its kind, and one of no kind is refused", ctx do
    path = Path.join(ctx.dir, "ws.db")
    {:ok, _} = Logins.Table.open(path)
    {:ok, _} = Runs.HostRuns.open(path)
    {:ok, _} = Prompts.Hosts.open(path)
    {:ok, db} = HostSeats.open(path)
    fact = &%{kind: &1, n: 1, agent: "d1", fence: 1, body: &2, order: nil}
    tell = &HostLinks.apply_fact(db, "ws", "mac", &1)

    login = fact.("login", %{"account" => "work", "state" => "logged_in"})
    assert tell.(login) == {:ok, [], [%{topic: "logins:mac"}]}
    assert tell.(fact.("accounts", %{"accounts" => ["work"]})) == {:ok, [], []}
    running = fact.("agent", %{"status" => "running"})
    assert tell.(running) == {:refused, {:not_ordered, "d1", 1}}
    assert tell.(fact.("news", %{})) == {:refused, {:unknown_kind, "news"}}
    # Facts of the workstation itself, of either kind.
    for own <- [login, running],
        do: assert(HostLinks.apply_fact(db, "mac", "mac", own) == {:refused, {:own_host, "mac"}})

    # A node's new store numbers from 1 again: the login takes the next word of it, and an end goes
    # out for the agent.
    [_] = Sessions.Hosts.orders(db, "mac", [start_order("d1")])
    cue = %{topic: "host_agents:mac", ids: ["d1"]}
    assert tell.(running) == {:ok, [], [cue]}
    assert tell.(login) == {:ok, [], []}
    assert {:ok, [%{agent: "d1", kind: "end", fence: 1}], [^cue]} = HostLinks.lost(db, "mac", [])
    assert tell.(login) == {:ok, [], [%{topic: "logins:mac"}]}

    # One that a person passed over goes the same way.
    assert {:ok, [], [%{topic: "logins:mac"}], %{logins: %{"work" => "unknown"}}} =
             HostLinks.passed(db, "mac", login)

    assert {:ok, [], [^cue], %{agent: %{lost: true}}} = HostLinks.passed(db, "mac", running)
    assert %{lost: true} = Sessions.Hosts.agent(db, "mac", "d1")

    # A tool call is asked of the agent's fence, and goes to the table of the calls.
    {:ok, _} = MCP.HostCalls.open(path)
    [id, other] = for _ <- 1..2, do: Stream.uuid()
    body = %{"call" => id, "tool" => "agents", "args" => %{}, "after" => []}
    call = Map.put(fact.("call", body), :age, 0)
    owed = [%{topic: "host_calls:mac"}]
    assert tell.(%{call | fence: 2}) == {:refused, {:not_ordered, "d1", 2}}
    assert HostLinks.apply_fact(db, "mac", "mac", call) == {:refused, {:own_host, "mac"}}
    assert tell.(call) == {:ok, [], owed}
    [row] = MCP.HostCalls.due(db, ["mac"])
    [answer] = MCP.HostCalls.answered(db, row, %{"ok" => []}, false)

    # A store that was lost with its answer open leaves the outcome owed, and no agent's row changes.
    assert {:ok, [_end], cues} = HostLinks.lost(db, "mac", [answer])
    assert List.last(cues) == hd(owed)
    assert [%{call: ^id, state: "mail"}] = MCP.HostCalls.due(db, ["mac"])

    # So does one whose word a person passed over.
    second = put_in(call.body["call"], other)
    assert tell.(second) == {:ok, [], owed}
    [row] = for %{call: ^other} = row <- MCP.HostCalls.due(db, ["mac"]), do: row
    [answer] = MCP.HostCalls.answered(db, row, %{"ok" => []}, false)
    word = %{fact.("refused", %{"reason" => "gone"}) | order: Map.put(answer, :n, 9)}
    assert {:ok, [], ^owed, %{}} = HostLinks.passed(db, "mac", word)
    assert [%{state: "mail"}, %{state: "mail"}] = MCP.HostCalls.due(db, ["mac"])

    # A used allow whose call nobody knows of is a prompt. The session it names may be no agent's.

    body = %{
      "grant" => 1,
      "account" => "work",
      "session" => "s",
      "call" => "t1",
      "tool" => "Bash"
    }

    used = %{fact.("allow_unknown", body) | agent: "", fence: 0}
    asked = [%{topic: "host_prompts:mac"}]
    assert HostLinks.apply_fact(db, "mac", "mac", used) == {:refused, {:own_host, "mac"}}
    assert tell.(used) == {:ok, [], asked}
    assert tell.(used) == {:ok, [], []}

    assert {:ok, [], ^asked, %{prompt: "unknown"}} =
             HostLinks.passed(db, "mac", %{used | body: %{}})

    assert [%{tool: "Bash"}, %{tool: nil}] = Prompts.Hosts.shown(db)

    # A request is asked under the agent's fence, and the outcome of its answer goes to its row.
    body = %{"request" => "r1", "tool" => "Bash", "input" => "{}", "cut" => false}
    ask = fact.("asked", body)
    assert tell.(%{ask | fence: 2}) == {:refused, {:not_ordered, "d1", 2}}
    assert HostLinks.apply_fact(db, "mac", "mac", ask) == {:refused, {:own_host, "mac"}}

    [open, first, second, third] =
      for n <- 1..4 do
        assert tell.(put_in(ask.body["request"], "r#{n}")) == {:ok, [], asked}
        List.last(Prompts.Hosts.shown(db)).id
      end

    [done, passed, lost] =
      for id <- [first, second, third], do: hd(Prompts.Hosts.decide(db, id, :allow, "sam"))

    assert tell.(%{fact.("done", %{}) | order: Map.put(done, :n, 10)}) == {:ok, [], asked}
    word = %{fact.("done", %{}) | order: Map.put(passed, :n, 11)}
    assert {:ok, [], ^asked, %{}} = HostLinks.passed(db, "mac", word)
    states = fn -> for id <- [open, first, second, third], do: Prompts.Hosts.get(db, id).state end
    assert states.() == ~w(open answered unknown answering)

    # No agent's row changes for an order `decide` that was open.
    assert {:ok, [%{kind: "end"}], cues} = HostLinks.lost(db, "mac", [Map.put(lost, :n, 12)])
    assert List.last(cues) == hd(asked)
    assert states.() == ~w(closed answered unknown unknown)
  end

  # A request that `Prompts.Node` was never told of, so its answer is refused.
  test "a request of an agent on a host is a prompt here, and its answer comes back", ctx do
    %{node: node, c: c, parts: parts, tree: tree} = linked(ctx)
    {:ok, link} = Link.Hosts.part(parts.links, "mac", :link)
    assert {:ok, [1]} = Link.write(link, &Sessions.Hosts.orders(&1, "mac", [start_order("d1")]))

    body = %{"request" => "r1", "tool" => "Bash", "input" => ~s({"command":"ls"}), "cut" => false}
    ask = %{agent: "d1", kind: "asked", fence: 1, body: body}
    assert {:ok, [_]} = Link.Node.write(CodingAgentFramework.parts(tree).link, [ask])

    asked = fn status ->
      await(fn ->
        case CodingAgentFramework.prompts(c.instance, kind: "permission") do
          {:ok, [%{status: ^status} = prompt]} -> {:ok, prompt}
          other -> {:not_yet, other}
        end
      end)
    end

    {:ok, prompt} = asked.("open")

    assert %{host: "mac", agent: "d1", text: "on host mac: Bash. " <> input, unheard: nil} =
             prompt

    assert input =~ "\ncommand: ls\n"
    assert {:ok, :stored} = CodingAgentFramework.answer(c.instance, prompt.id, "deny", "sam")
    assert {:ok, %{unheard: nil}} = asked.("stale")
    again = CodingAgentFramework.answer(c.instance, prompt.id, "deny", "sam")
    assert again == {:refused, {:status, "stale"}}

    stop(node)
    gone = &match?(%{heard: {:ok, %{state: :unheard}}}, &1)
    %{heard: {:ok, %{since: since}}} = row_when(c, "mac", gone)
    assert {:ok, %{unheard: %{since: ^since}}} = asked.("stale")
  end

  test "a link moves the seat of an agent: its end told, one passed over, and a store that is lost",
       ctx do
    path = Path.join(ctx.dir, "caf.db")

    for part <- [Logins.Table, MCP.HostCalls, Prompts.Hosts, Runs.HostRuns],
        do: {:ok, _} = part.open(path)

    {:ok, db} = HostSeats.open(path)

    [one, two, three] =
      for {agent, n} <- [{"d1", 1}, {"d2", 2}, {"d3", 3}] do
        id = seat(%{home: ctx.dir}, agent)
        :ok = Sessions.Hosts.fence(db, "mac", agent, 1)
        stop = %{agent: agent, kind: "end", fence: 1, body: %{"how" => "now"}}
        [order] = Sessions.Hosts.orders(db, "mac", [stop])

        done = %{
          n: n,
          agent: agent,
          kind: "done",
          fence: 1,
          body: %{},
          order: Map.put(order, :n, n)
        }

        %{id: id, done: done}
      end

    assert {:ok, [], [_]} = HostLinks.apply_fact(db, "ws", "mac", one.done)
    assert {:ok, [], _, _} = HostLinks.passed(db, "mac", two.done)
    assert {:ok, _, _} = HostLinks.lost(db, "mac", [])
    assert %{state: "over", lost: false} = HostSeats.get(db, one.id)
    assert %{state: "ordered", doubt: ~s(["passed","end"])} = HostSeats.get(db, two.id)
    assert %{state: "ordered", lost: true, doubt: nil} = HostSeats.get(db, three.id)
  end

  # F-891, unit 10.
  test "a run of an agent on a host goes to the table of the runs, and a removal ends it", ctx do
    path = Path.join(ctx.dir, "runs.db")
    parts = [Logins.Table, HostSeats, MCP.HostCalls, Prompts.Hosts]
    for part <- parts, do: {:ok, _} = part.open(path)
    {:ok, db} = Runs.HostRuns.open(path)
    [_] = Sessions.Hosts.orders(db, "mac", [start_order("d1")])

    body = %{"run" => "toolu_1", "pid" => "42", "start" => "Mon", "class" => "heavy"}
    body = Map.merge(body, %{"command" => "mix test", "place" => nil, "wait" => 60_000})
    fact = %{n: 1, agent: "d1", kind: "run", fence: 1, age: 0, body: body, order: nil}
    tell = &HostLinks.apply_fact(db, "ws", "mac", &1)
    cues = [%{topic: "host_runs:mac"}]

    assert tell.(%{fact | fence: 2}) == {:refused, {:not_ordered, "d1", 2}}
    assert tell.(fact) == {:ok, [], cues}
    [row] = Runs.HostRuns.due(db, ["mac"])
    [granted] = Runs.HostRuns.answered(db, row, "granted 7")
    word = %{fact | kind: "refused", body: %{}} |> Map.put(:order, Map.put(granted, :n, 3))
    assert tell.(word) == {:ok, [], []}
    assert HostLinks.passed(db, "mac", word) == {:ok, [], [], %{}}

    # A new store has the run's order again, once, though the first one was open.
    assert {:ok, orders, _} = HostLinks.lost(db, "mac", [Map.put(granted, :n, 3)])
    assert [^granted] = for(%{kind: "run"} = order <- orders, do: order)
    assert %{"mac toolu_1" => :live} = Runs.HostRuns.states(db, ["mac toolu_1"])

    # The removal closes what an agent there asked of a person too.
    body = %{"request" => "r1", "tool" => "Bash", "input" => "{}", "cut" => false}
    prompts = [%{topic: "host_prompts:mac"}]
    assert tell.(%{fact | kind: "asked", body: body}) == {:ok, [], prompts}
    [%{id: id}] = Prompts.Hosts.shown(db)
    assert HostLinks.removed(db, "mac") == [%{topic: "host_calls:mac"} | cues] ++ prompts
    assert %{state: "closed"} = Prompts.Hosts.get(db, id)
    assert %{"mac toolu_1" => :ended} = Runs.HostRuns.states(db, ["mac toolu_1"])
    over = %{fact | kind: "run_over", body: %{"run" => "toolu_1"}}
    assert HostLinks.passed(db, "mac", over) == {:ok, [], cues, %{run: "over"}}
  end

  test "an agent on a node asks a person at the instance, and goes on with the answer", ctx do
    own = Path.join(ctx.dir, "agent")
    on_exit(fn -> HeadlessStandIn.kill_all(own) end)
    of_node = [claude: HeadlessStandIn.write!(own), projects: @app]
    %{node: node, c: c, parts: parts} = linked(ctx, of_node)
    made(ctx.dir, node, 7)
    {:ok, link} = Link.Hosts.part(parts.links, "mac", :link)
    order = put_in(start_order("d1").body["first"]["text"], "ask me")
    uuid = order.body["first"]["uuid"]
    assert {:ok, [1]} = Link.write(link, &Sessions.Hosts.orders(&1, "mac", [order]))

    # A read may be `unknown` on a loaded host, so it is asked again.
    asked = fn wanted ->
      await(
        fn ->
          case CodingAgentFramework.prompts(c.instance, kind: "permission") do
            {:ok, ^wanted} -> {:ok, wanted}
            {:ok, [prompt]} when wanted == :one -> {:ok, prompt}
            other -> {:not_yet, other}
          end
        end,
        scaled(20_000)
      )
    end

    {:ok, prompt} = asked.(:one)
    assert %{status: "open", agent: "d1", text: "on host mac: Bash. " <> input} = prompt
    assert input =~ "command: true\n"
    assert {:ok, :stored} = CodingAgentFramework.answer(c.instance, prompt.id, "allow", "sam")
    {:ok, []} = asked.([])

    # The process there read it, and its turn ended.
    {:ok, closed} =
      await(fn ->
        case CodingAgentFramework.answered(c.instance, []) do
          {:ok, %{prompts: [closed]}} -> {:ok, closed}
          other -> {:not_yet, other}
        end
      end)

    assert %{status: "answered", choice: "allow", by: "sam", host: "mac"} = closed
    assert "answer req-#{uuid}" in HeadlessStandIn.taken(own)
  end

  # No cue comes for it: nothing on the node changed when the order arrived.
  @tag :on_host
  test "a node starts an agent only in the worktree its instance made for that start", ctx do
    me = self()
    own = Path.join(ctx.dir, "agent")
    c = node_config(ctx.dir, "mac", nil, claude: HeadlessStandIn.write!(own), projects: @app)
    on_exit(fn -> HeadlessStandIn.kill_all(own) end)
    ws = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    start(ws)
    # The instance's side of these facts is not built yet: the test hears them.
    hears = fn _db, fact ->
      send(me, {:fact, fact})
      {:ok, [], []}
    end

    pair = pair(ctx.dir, "mac", ws, c, hears)
    LinkPair.carry_all(pair)
    ends = pair.parts.node_ends
    :erlang.trace(ends, true, [:receive])
    assert {:ok, [1]} = Link.write(pair.link, [start_order("d1", 7)])
    assert %{kind: "refused", body: %{"reason" => "not_made"}} = outcome(pair, 1)
    # The outcome changed no row, and yet what ends the runs an outcome leaves was told of it.
    assert_receive {:trace, ^ends, :receive, :look}, scaled(5_000)

    path = made(ctx.dir, c, 7)
    # The tree of start 7 is not the tree of start 8.
    # The node has no server for this project, so the prefix that the order names is not set.
    prefix = %{"CAF_DB_PREFIX" => "caf_other_"}
    orders = for id <- [8, 7], do: put_in(start_order("d1", id).body["variables"], prefix)
    assert {:ok, [2, 3]} = Link.write(pair.link, orders)
    assert %{kind: "refused", body: %{"reason" => "not_made"}} = outcome(pair, 2)
    assert %{kind: "done"} = outcome(pair, 3)
    assert %{cwd: ^path, project: "app", account: "work", status: "running", pid: pid} = row(c)

    # Its environment names the script for its commands, and the file with the token that they read.
    header = MCP.header(Path.join(c.home, "mcp"), "d1")
    assert File.read!(header) =~ ~r/\Ax-caf-token: \S+\n\z/
    {shown, 0} = System.cmd(program!(:ps), ["eww", "-o", "command=", "-p", "#{pid}"])
    assert shown =~ "CAF_CALL_HEADER=#{header}"
    refute shown =~ "caf_other_"
    script = Path.join(c.home, "bin/caf-call")
    assert shown =~ "CAF_CALL=#{script}"
    assert File.exists?(script)
    assert shown =~ "CAF_RUN=#{Path.join(c.home, "bin/caf-run")}"

    # Its end tells the commit that its branch is at, and the branch that it made beside.
    {out, 0} = System.cmd(program!(:git), ["-C", path, "rev-parse", "HEAD"])
    commit = String.trim(out)
    {_, 0} = System.cmd(program!(:git), ["-C", path, "branch", "aside"])
    ends = %{agent: "d1", kind: "end", fence: 1, body: %{"how" => "now"}}
    assert {:ok, [4]} = Link.write(pair.link, [ends])
    assert %{kind: "done"} = outcome(pair, 4)
    head = heard(pair, &(&1.kind == "head"))
    assert %{"commit" => ^commit, "branches" => [["aside", ^commit]], "more" => 0} = head.body
    assert head.body["run"] == row(c).start_order

    # The setup of a project that its config does not have would be left out, so it says so.
    web = put_in(start_order("d2", 9), [:body, "project"], "web")
    assert {:ok, [5]} = Link.write(pair.link, [web])
    assert %{kind: "refused", body: %{"reason" => reason}} = outcome(pair, 5)
    assert reason =~ "unknown_project" and reason =~ "web"
  end

  # F-891, unit 10c. A stand-in plays the host's `psql`: it logs what it is given, and lists one database.
  test "an agent on a node resets its own test databases on that host's server", ctx do
    own = Path.join(ctx.dir, "agent")
    on_exit(fn -> HeadlessStandIn.kill_all(own) end)
    psql = Path.join(ctx.dir, "psql")

    File.write!(psql, """
    #!#{program!(:sh)}
    for a do last=$a; done
    printf '%s\\n' "$*" >> '#{ctx.dir}/psql.log'
    case $last in
      "SELECT datname"*) p=${last#*= \\'}; p=${p%%\\'*}; printf '%sapp_test|UTF8|C|C\\n' "$p" ;;
      "SELECT count"*) echo 0 ;;
    esac
    """)

    File.chmod!(psql, 0o755)
    dbs = %{psql: psql, socket: ctx.dir, port: "5432", timeout: scaled(10_000)}
    app = %{setup: [], setup_timeout: scaled(20_000), env: %{}, test_dbs: dbs}
    more = [claude: HeadlessStandIn.write!(own), projects: %{"app" => app}]
    c = node_config(ctx.dir, "mac", nil, more)
    ws = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    start(ws)
    me = self()

    hears = fn _db, fact ->
      send(me, {:fact, fact})
      {:ok, [], []}
    end

    pair = pair(ctx.dir, "mac", ws, c, hears)
    LinkPair.carry_all(pair)
    made(ctx.dir, c, 7)

    # The instance's word for the prefix is of its own server, so it does not count here.
    order = start_order("d1", 7)
    order = put_in(order.body["variables"], %{"CAF_DB_PREFIX" => "caf_other_"})
    assert {:ok, [1]} = Link.write(pair.link, [order])
    assert %{kind: "done"} = outcome(pair, 1)

    prefix = TestDbs.prefix(c.home |> Path.join("parts/jobs/instance") |> read_line(), "d1")
    %{pid: pid, start_order: key} = row(c)
    {shown, 0} = System.cmd(program!(:ps), ["eww", "-o", "command=", "-p", "#{pid}"])
    assert shown =~ "CAF_DB_PREFIX=#{prefix}"
    refute shown =~ "caf_other_"

    {:ok, path} = MCP.issue(pair.parts.mcp, "d1", start: key)
    name = prefix <> "app_test"

    assert tool_call(path, "test_db_reset", %{"all_own" => true}) ==
             %{"ok" => %{"prefix" => prefix, "reset" => [name]}}

    log = File.read!(Path.join(ctx.dir, "psql.log"))
    assert log =~ ~s(-h #{ctx.dir} -p 5432 -d postgres)
    assert log =~ ~s(DROP DATABASE "#{name}")

    assert %{"refused" => ["not_own", "postgres"]} =
             tool_call(path, "test_db_reset", %{"name" => "postgres"})

    assert File.read!(Path.join(ctx.dir, "psql.log")) == log

    # The server is checked as an instance's is.
    bad = put_in(app.test_dbs.port, 5432)
    fields = c |> Map.from_struct() |> Map.take(kept())

    assert Config.new(Map.put(fields, :projects, %{"app" => bad})) ==
             {:refused, {:bad, :test_dbs, {"app", :port}}}
  end

  # A new name would leave the databases of the agents before it with no owner.
  test "a node that lost its databases' name refuses such a project's starts, and makes no new one",
       ctx do
    own = Path.join(ctx.dir, "agent")
    on_exit(fn -> HeadlessStandIn.kill_all(own) end)
    plain = %{setup: [], setup_timeout: scaled(20_000), env: %{}}
    dbs = %{psql: "/bin/psql", socket: ctx.dir, port: "5432", timeout: scaled(1_000)}
    projects = %{"app" => Map.put(plain, :test_dbs, dbs), "web" => plain}
    more = [claude: HeadlessStandIn.write!(own), projects: projects]
    c = node_config(ctx.dir, "mac", nil, more)
    ws = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    start(ws)
    me = self()

    hears = fn _db, fact ->
      send(me, {:fact, fact})
      {:ok, [], []}
    end

    pair = pair(ctx.dir, "mac", ws, c, hears)
    LinkPair.carry_all(pair)
    made(ctx.dir, c, 7)
    assert {:ok, [1]} = Link.write(pair.link, [start_order("d1", 7)])
    assert %{kind: "done"} = outcome(pair, 1)
    file = Path.join(c.home, "parts/jobs/instance")
    kept = File.read!(file)

    # Each start of an agent is asked of a node that began with the file so.
    for {text, n, why} <- [{nil, 2, "enoent"}, {"no digits\n", 4, "bad"}, {kept, 6, nil}] do
      stop(c)
      stop_supervised!({:link, "mac"})
      File.rm(file)
      if text, do: File.write!(file, text)
      pair = pair(ctx.dir, "mac", ws, c, hears)
      LinkPair.carry_all(pair)
      other = put_in(start_order("d3", 9), [:body, "project"], "web")
      assert {:ok, [^n, _]} = Link.write(pair.link, [start_order("d2", 8), other])

      # The two agents' starts run side by side, so either outcome may be the first.
      either = &match?(%{order: %{n: told}} when told in [n, n + 1], &1)
      told = for _ <- 1..2, fact = heard(pair, either), into: %{}, do: {fact.order.n, fact}

      # With its name, the start goes on to the worktree, which nobody made here.
      assert %{kind: "refused", body: %{"reason" => reason}} = told[n]

      if why,
        do: assert(reason =~ "test_dbs" and reason =~ why),
        else: assert(reason == "not_made")

      # A project with no server needs no name.
      assert %{kind: "refused", body: %{"reason" => "not_made"}} = told[n + 1]
      assert File.read(file) == if(text, do: {:ok, text}, else: {:error, :enoent})
    end
  end

  defp read_line(file), do: file |> File.read!() |> String.trim_trailing("\n")

  # F-891, unit 10: the hook, the wrapper, the node's port and its link. The test says the instance's part.
  test "a heavy command of an agent on a node runs there once the instance grants it", ctx do
    own = Path.join(ctx.dir, "agent")
    on_exit(fn -> HeadlessStandIn.kill_all(own) end)
    more = [claude: HeadlessStandIn.write!(own), heavy: [%{match: "^echo", class: :heavy}]]
    c = node_config(ctx.dir, "mac", nil, [projects: @app] ++ more)
    ws = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    start(ws)
    me = self()

    hears = fn _db, fact ->
      send(me, {:fact, fact})
      {:ok, [], []}
    end

    pair = pair(ctx.dir, "mac", ws, c, hears)
    LinkPair.carry_all(pair)
    made(ctx.dir, c, 7)
    assert {:ok, [1]} = Link.write(pair.link, [start_order("d1", 7)])
    assert %{kind: "done"} = outcome(pair, 1)

    {"allow", %{"command" => command}} = ask(c, row(c).session_id, "echo $$")
    run = Task.async(fn -> System.cmd(program!(:sh), ["-c", "exec " <> command]) end)
    asked = heard(pair, &(&1.kind == "run"))
    assert %{agent: "d1", fence: 1, body: %{"command" => "echo $$", "pid" => pid}} = asked
    assert asked.body["owner"] == "typed"
    body = asked.body |> Map.take(~w(run pid start class)) |> Map.put("line", "granted 7")
    order = %{agent: "d1", kind: "run", fence: 1, body: body}
    assert {:ok, [2]} = Link.write(pair.link, [order])
    assert %{kind: "done"} = outcome(pair, 2)
    assert Task.await(run, scaled(20_000)) == {pid <> "\n", 0}
    assert heard(pair, &(&1.kind == "run_over")).body == %{"run" => body["run"]}

    # An order for a run of an agent that this node never had is taken all the same, and by one part.
    body = %{body | "run" => "toolu_lost"}
    assert {:ok, [3]} = Link.write(pair.link, [%{order | agent: "d9", body: body}])
    assert %{kind: "done", agent: "d9"} = outcome(pair, 3)
    assert heard(pair, &(&1.kind == "run_over")).body == %{"run" => "toolu_lost"}
  end

  test "a node runs its project's setup in the worktree, and one that changes files is refused",
       ctx do
    own = Path.join(ctx.dir, "agent")
    on_exit(fn -> HeadlessStandIn.kill_all(own) end)
    [go, seen] = for name <- ~w(go seen), do: Path.join(ctx.dir, name)
    # The first time it leaves a file that git does not ignore.
    script = "export -p > #{seen}; pwd >> #{seen}; if [ -e #{go} ]; then rm new; else : > new; fi"
    env = %{"PATH" => Path.dirname(program!(:rm))}
    app = %{setup: [[program!(:sh), "-c", script]], setup_timeout: scaled(20_000), env: env}
    more = [claude: HeadlessStandIn.write!(own), projects: %{"app" => app}]
    c = node_config(ctx.dir, "mac", nil, more)
    ws = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    start(ws)
    me = self()

    hears = fn _db, fact ->
      send(me, {:fact, fact})
      {:ok, [], []}
    end

    pair = pair(ctx.dir, "mac", ws, c, hears)
    LinkPair.carry_all(pair)
    path = made(ctx.dir, c, 7)
    assert {:ok, [1]} = Link.write(pair.link, [start_order("d1", 7)])
    assert %{kind: "refused", body: %{"reason" => reason}} = outcome(pair, 1)
    assert reason =~ "dirty" and reason =~ "new"
    # It saw the project's variables, and none of the node's own.
    text = File.read!(seen)
    names = for [_, name] <- Regex.scan(~r/^(?:export|declare -x) (\w+)/m, text), do: name
    assert names -- ~w(PWD OLDPWD SHLVL _) == ["PATH"]
    assert text =~ path

    # With no mark it runs again at the next start.
    File.write!(go, "")
    assert {:ok, [2]} = Link.write(pair.link, [start_order("d1", 7)])
    assert %{kind: "done"} = outcome(pair, 2)
    assert %{cwd: ^path, status: "running"} = row(c)
  end

  test "a node's project with half a setup is refused", ctx do
    own = [role: :node, instance: name("mac"), commit: "c1", workstation: "mac"]
    own = own ++ [claude: claude(ctx.dir, "mac"), ports: %{intake: free_port(), mcp: free_port()}]
    fields = fields(ctx.dir, Path.join(ctx.dir, "home-mac")) ++ own

    assert Config.new(fields ++ [projects: %{"app" => %{setup: [], env: %{}}}]) ==
             {:refused, {:bad, :projects, {"app", {:missing, :project, [:setup_timeout]}}}}
  end

  # F-937, through the link, the node's tree and the hook that the account's settings name.
  test "a now order goes in with the answer to a tool call", ctx do
    own = Path.join(ctx.dir, "agent")
    c = node_config(ctx.dir, "mac", nil, claude: HeadlessStandIn.write!(own), projects: @app)
    on_exit(fn -> HeadlessStandIn.kill_all(own) end)
    ws = instance_config(ctx.dir, Path.join(ctx.dir, "ws"))
    start(ws)
    me = self()

    hears = fn _db, fact ->
      send(me, {:fact, fact})
      {:ok, [], []}
    end

    pair = pair(ctx.dir, "mac", ws, c, hears)
    LinkPair.carry_all(pair)
    made(ctx.dir, c, 7)
    line = &%{agent: "d1", kind: &1, fence: 1, body: %{"uuid" => Stream.uuid(), "text" => &2}}
    assert {:ok, [1, 2]} = Link.write(pair.link, [start_order("d1"), line.("message", "retry")])
    assert %{kind: "done"} = outcome(pair, 2)
    assert after_tool(c) == ""

    assert {:ok, [3]} = Link.write(pair.link, [line.("now", "Stop.")])
    LinkPair.carry_all(pair)
    # A subagent's call names it, and takes nothing.
    {:ok, out} =
      await(fn ->
        assert after_tool(c, %{agent_id: "a1"}) == ""
        with "" <- after_tool(c), do: {:not_yet, nil}, else: (out -> {:ok, JSON.decode!(out)})
      end)

    assert out["hookSpecificOutput"]["additionalContext"] == "Stop."
    assert %{kind: "done", body: %{"way" => "tool_call"}} = outcome(pair, 3)
    assert after_tool(c) == ""
  end

  # Posts a tool call's end as Claude Code's own `http` hook does, and answers the response.
  defp after_tool(c, more \\ %{}) do
    {:ok, accounts} = Accounts.new(c.home, c.accounts)
    {:ok, account} = Accounts.ready(accounts, "work")
    hooks = JSON.decode!(File.read!(account.settings[:delegate]))["hooks"]
    [%{"hooks" => [%{"type" => "http"} = hook]}] = hooks["PostToolUse"]
    event = %{hook_event_name: "PostToolUse", session_id: row(c).session_id, tool_name: "Bash"}
    event = Map.merge(event, %{tool_use_id: Stream.uuid(), tool_input: %{command: "ls"}})
    body = JSON.encode!(event |> Map.put(:tool_response, %{stdout: ""}) |> Map.merge(more))
    headers = for {k, v} <- hook["headers"], arg <- ["-H", "#{k}: #{v}"], do: arg
    args = ["-sS", "-H", "content-type: application/json", "-d", body, hook["url"]]
    {out, 0} = System.cmd(program!(:curl), headers ++ args)
    out
  end

  # What the instance does on a host before it orders a start there, with this machine as the host.
  defp made(dir, c, id) do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git = &System.cmd(program!(:git), ["-C", repo | &1], stderr_to_stdout: true)
    {_, 0} = git.(["init", "-q", "-b", "main"])
    who = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    {_, 0} = git.(who ++ ["commit", "-q", "--allow-empty", "-m", "one"])
    {base, 0} = git.(["rev-parse", "HEAD"])
    project = %{name: "app", repo: repo, trunk: "main", remote: nil}
    at = %{local: programs(), host: programs(), dir: c.home, project: project}
    row = %{id: id, agent: "d1", branch: "app/fix", base: String.trim(base), given: false}
    opts = [timeout: scaled(20_000)]
    {:ok, _} = HostGit.checkout(at, opts)
    {:ok, _} = HostGit.push_base(at, row, opts)
    {:ok, path} = HostGit.make(at, row, opts)
    path
  end

  defp start_order(agent, id \\ 7) do
    body = %{
      "commit" => "c1",
      "start_id" => id,
      "account" => "work",
      "project" => "app",
      "branch" => "app/fix",
      "model" => "opus",
      "parent" => "main",
      "permission_mode" => "auto",
      "viewer" => [200, 50],
      "variables" => %{},
      "first" => %{"uuid" => Stream.uuid(), "text" => "Fix it."}
    }

    %{agent: agent, kind: "start", fence: 1, body: body}
  end

  # Brings lines over until the instance took the outcome of order `n`.
  defp outcome(pair, n), do: heard(pair, &match?(%{order: %{n: ^n}}, &1))

  # Brings lines over until the instance took a fact that is `wanted?`.
  defp heard(%{link: link, node: node} = pair, wanted?) do
    LinkPair.carry_all(pair)

    receive do
      {:fact, fact} ->
        if wanted?.(fact), do: fact, else: heard(pair, wanted?)

      {:link_out, from, line} when from in [link, node] ->
        bring(pair, from, line)
        heard(pair, wanted?)
    after
      scaled(15_000) -> flunk("the node told no such fact")
    end
  end

  # A node, and the instance's end of its link on the instance's own file.
  defp pair(dir, host, ws, c \\ nil, applies \\ nil) do
    me = self()
    parts = CodingAgentFramework.parts(start(c || node_config(dir, host)))

    opts = [
      path: Path.join(ws.home, "caf.db"),
      commit: "c1",
      host: host,
      apply: applies || (&Logins.Hosts.apply_fact(&1, ws.workstation, host, &2)),
      lost: fn db, _orders -> Logins.Hosts.lost(db, host) end,
      passed: fn _db, _fact -> {:ok, [], [], %{}} end,
      notify: &send(me, {:link, &1})
    ]

    link = start_supervised!(%{id: {:link, host}, start: {Link, :start_link, [opts]}})
    LinkPair.connect(%{link: link, node: parts.link, parts: parts})
  end

  # Brings one line over. Put back in the mailbox, it would come behind lines sent after it.
  defp bring(%{link: link, node: node}, from, line),
    do: send(if(from == link, do: node, else: link), {:link_in, self(), line})

  # Brings lines over until the link's cue came, and hands it to the inbox, as `Cues` would.
  defp told(%{link: link, node: node} = pair, instance) do
    LinkPair.carry_all(pair)

    receive do
      {:link, {:cue, cue}} ->
        Prompts.cue(instance.prompts, cue)

      {:link, _other} ->
        told(pair, instance)

      {:link_out, from, line} when from in [link, node] ->
        bring(pair, from, line)
        told(pair, instance)
    after
      scaled(5_000) -> flunk("the node told no login")
    end
  end

  test "a node started again on its home tells nothing twice", ctx do
    c = node_config(ctx.dir, "mac")
    parts = CodingAgentFramework.parts(start(c))
    assert Logins.check(parts.logins, "work") == {:refused, {:login, :logged_out}}
    written = fn parts -> parts.link |> Link.Node.status() |> elem(1) |> Map.fetch!(:written) end
    # The cue went to `Cues` before the check answered, and each hands on in its own process.
    settle(parts)
    # The names of its accounts, and the one login.
    assert written.(parts) == 2

    stop(c)
    again = CodingAgentFramework.parts(start(c))
    settle(again)
    assert written.(again) == 2
  end

  defp settle(parts) do
    for key <- [:cues, :login_facts], do: :sys.get_state(parts[key], scaled(5_000))
  end

  describe "a home is one role's" do
    test "a node is refused on an instance's home, which it leaves as it was", ctx do
      home = Path.join(ctx.dir, "ws")
      ws = instance_config(ctx.dir, home)
      start(ws)
      stop(ws)
      node = node_config(ctx.dir, "mac", home)

      assert CodingAgentFramework.start_link(node) == {:refused, {:home_kind, :agents}}
      refute_file(node, "node.db")
      start(ws)
    end

    test "a file with no kind recorded is an instance's", ctx do
      node = node_config(ctx.dir, "mac")
      File.mkdir_p!(node.home)
      {:ok, _} = Logins.Table.open(Path.join(node.home, "caf.db"))
      assert CodingAgentFramework.start_link(node) == {:refused, {:home_kind, :instance}}
      refute_file(node, "node.db")
    end

    test "an instance is refused on a node's home, which it leaves as it was", ctx do
      node = node_config(ctx.dir, "mac")
      start(node)
      stop(node)
      ws = instance_config(ctx.dir, node.home)

      assert CodingAgentFramework.start_link(ws) == {:refused, {:home_kind, :node}}
      refute_file(ws, "caf.db")
      assert CodingAgentFramework.home_kind(ws) == {:ok, :node}
      start(node)
    end
  end

  describe "a node's config" do
    setup ctx do
      %{fields: Map.from_struct(node_config(ctx.dir, "mac")) |> Map.take(kept())}
    end

    test "needs what a node reads", ctx do
      assert {:ok, _} = Config.new(ctx.fields)

      for key <- kept() -- [:role, :workstation] do
        assert {:refused, {:bad, ^key}} = Config.new(Map.delete(ctx.fields, key))
      end

      assert Config.new(%{ctx.fields | commit: ""}) == {:refused, {:bad, :commit}}

      for bad <- ["", " ", :v3],
          do:
            assert(
              Config.new(Map.put(ctx.fields, :runs_with, bad)) == {:refused, {:bad, :runs_with}}
            )

      assert Config.new(%{ctx.fields | role: :host}) == {:refused, {:bad, :role}}
      assert Config.new(%{ctx.fields | ports: %{mcp: 1}}) == {:refused, {:bad, :ports}}
    end

    test "takes the instance's own rules and heavy list, whose hosts it does not check", ctx do
      heavy = [
        %{match: "^make", class: :heavy, host: "pi"},
        %{match: "^t", class: :heavy, pool: true}
      ]

      given = Map.merge(ctx.fields, %{heavy: heavy, tool_hooks: {Rules, []}})
      assert {:ok, %{heavy: ^heavy}} = Config.new(given)

      assert {:refused, {:bad, :heavy, {:regex, 0}}} =
               Config.new(%{given | heavy: [%{match: "(", class: :heavy}]})
    end

    test "refuses by name a key only an instance reads", ctx do
      for {key, value} <- [agents: false, mains: %{}, hosts: %{}, resources: %{}, tidy: %{}] do
        assert Config.new(Map.put(ctx.fields, key, value)) == {:refused, {:bad, key}}
      end
    end
  end
end
