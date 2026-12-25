defmodule CodingAgentFramework.NodeTest do
  # F-891, unit 3: one build starts as an instance or as a node. Each tree here has a home, ports
  # and an instance name of its own, all in this one VM. The nodes' links are carried by the test.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Config, HeadlessStandIn, Host, Link, LinkPair, Logins}
  alias CodingAgentFramework.{Accounts, Accounts.Declared, Accounts.LiveKeys, Prompts}
  alias CodingAgentFramework.{Sessions, Stream, Tmux}

  # The order an instance started its parts in before the tree was split in two lists, with
  # `waits` (F-888), added since.
  @before_split ~w(home_keeper home
    reaper names cues acts inlet stream usage logins intake intake_http intake_drain sampler
    registry transcripts sessions
    watch recoveries tracker scheduler scheduler_drain mailbox delegates mover mains refusals
    prompts prompts_reader absent_mains limits stuck_backgrounds hooks_silent interventions
    login_events backgrounds hosts copies jobs runs_follow runs_drain services follows waits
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

  defp node_config(dir, host, home \\ nil) do
    own = [role: :node, instance: name(host), commit: "c1", workstation: host]
    own = own ++ [claude: claude(dir, host), ports: %{intake: free_port()}]
    {:ok, c} = Config.new(fields(dir, home || Path.join(dir, "home-#{host}")) ++ own)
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
    sup = start(c)
    assert order(sup) == [:home_keeper, :home | Config.node_parts()]
    assert Enum.all?(Supervisor.which_children(sup), &match?({_, pid, _, _} when is_pid(pid), &1))

    # Its one database is its own, and the parts an instance would make are not there.
    assert File.exists?(Path.join(c.home, "node.db"))
    for none <- ["caf.db", "tmux.sock", "ws", "parts"], do: refute_file(c, none)
    assert CodingAgentFramework.home_kind(c) == {:ok, :node}

    # The hooks' port answers no one: no listener runs on a node yet.
    assert {:error, :econnrefused} = :gen_tcp.connect(~c"127.0.0.1", c.ports.intake, [], 1_000)
    # What an agent waits for is held by the instance, whose jobs and mailbox it needs (F-888).
    assert CodingAgentFramework.waits(c.instance) == {:unknown, {:no_part, :waits}}
    # A person logs in from a panel, and a node has none.
    parts = CodingAgentFramework.parts(sup)
    assert {:refused, :no_login} = Logins.login_start(parts.logins, "work")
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

  defp delegate(dir, host) do
    c = node_config(dir, host)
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
    assert %{"idleCompaction" => false} = settings |> File.read!() |> JSON.decode!()
  end

  test "an instance's parts start in the order they did before the split", ctx do
    assert order(start(instance_config(ctx.dir, Path.join(ctx.dir, "ws")))) == @before_split
  end

  defp lending(lend, node \\ true) do
    host = Host.ssh("mac", "/nonexistent/ssh", "caf@mac", program!(:kill))
    %{"mac" => %{host: host, dir: "/var/lib/caf/fw", pool: true, node: node, lend: lend}}
  end

  test "an instance that lends a login has one part more, and is refused a loan of none", ctx do
    lend = %{home: "/var/lib/caf/node", accounts: ["work"]}
    pool = %{revision: "abc"}
    c = instance_config(ctx.dir, Path.join(ctx.dir, "ws"), hosts: lending(lend), pool: pool)
    # A node's host is a pool host, which has a beat.
    assert Enum.sort(order(start(c)) -- @before_split) == [:lender, {:beat, "mac"}]

    fields = Map.from_struct(c)

    for bad <- [
          lending(%{lend | accounts: ["other"]}),
          lending(%{lend | accounts: []}),
          lending(%{lend | home: "node"}),
          lending(lend, false)
        ] do
      assert Config.new(%{fields | hosts: bad}) == {:refused, {:bad, :hosts, {"mac", :lend}}}
    end

    assert Config.new(%{fields | lent: ["work"]}) == {:refused, {:bad, :lent}}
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

  # A node, and the instance's end of its link on the instance's own file.
  defp pair(dir, host, ws, c \\ nil) do
    me = self()
    parts = CodingAgentFramework.parts(start(c || node_config(dir, host)))

    opts = [
      path: Path.join(ws.home, "caf.db"),
      commit: "c1",
      host: host,
      apply: &Logins.Hosts.apply_fact(&1, ws.workstation, host, &2),
      lost: fn db, _orders -> Logins.Hosts.lost(db, host) end,
      notify: &send(me, {:link, &1})
    ]

    link = start_supervised!(%{id: {:link, host}, start: {Link, :start_link, [opts]}})
    LinkPair.connect(%{link: link, node: parts.link, parts: parts})
  end

  # Brings lines over until the link's cue came, and hands it to the inbox, as `Cues` would.
  defp told(%{link: link, node: node} = pair, instance) do
    LinkPair.carry_all(pair)

    receive do
      {:link, {:cue, cue}} ->
        Prompts.cue(instance.prompts, cue)

      {:link, _other} ->
        told(pair, instance)

      # The next line is there: `carry_all/1` takes it.
      {:link_out, from, line} when from in [link, node] ->
        send(self(), {:link_out, from, line})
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
      assert Config.new(%{ctx.fields | role: :host}) == {:refused, {:bad, :role}}
      assert Config.new(%{ctx.fields | ports: %{mcp: 1}}) == {:refused, {:bad, :ports}}
    end

    test "refuses by name a key only an instance reads", ctx do
      for {key, value} <- [agents: false, mains: %{}, hosts: %{}, resources: %{}, tidy: %{}] do
        assert Config.new(Map.put(ctx.fields, key, value)) == {:refused, {:bad, key}}
      end
    end
  end
end
