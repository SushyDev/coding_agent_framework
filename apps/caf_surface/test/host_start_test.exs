defmodule CodingAgentFramework.HostStartTest do
  # F-891, unit 7f: a delegate on another host from the tool that starts it to the one that ends it. The instance
  # and the node are whole trees in this VM, each with a home of its own. Only two things are played: Claude Code,
  # and the ssh between the two homes. That one runs each command here. It puts the host's fixed folders under the
  # test's own, so nothing outside the test's folder is read or written as the host's.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Config, Delegates, HeadlessStandIn, Holder, Host, HostSeats, Link}
  alias CodingAgentFramework.{Logins, Mailbox, Mains, MCP, Scheduler, Store, SystemdUser, Tmux}

  setup ctx do
    dir = test_dir()
    on_exit(fn -> HeadlessStandIn.kill_all(Path.join(dir, "agent")) end)
    origin = Path.join(dir, "app.git")
    git(dir, ["init", "-q", "-b", "main", origin])
    git(origin, author() ++ ["commit", "-q", "--allow-empty", "-m", "first"])
    more = if ctx[:systemd_user], do: scopes(dir), else: []
    Map.merge(%{dir: dir, origin: origin}, world(dir, origin, more))
  end

  defp author, do: ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]

  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {out, 0} = System.cmd(program!(:git), ["-C", dir | args], env: env, stderr_to_stdout: true)
    String.trim(out)
  end

  defp script(path, body) do
    File.write!(path, "#!#{program!(:bash)}\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  # An agent that commits once in its worktree, and then answers its brief.
  defp agent(dir) do
    claude = HeadlessStandIn.write!(Path.join(dir, "agent"))
    commit = Enum.join([program!(:git) | author()] ++ ~w(commit -q --allow-empty -m work), " ")

    script(Path.join(dir, "claude-mac"), """
    if [ "$1" = auth ]; then printf '%s\\n' '{"loggedIn": true, "authMethod": "claude.ai"}'; exit; fi
    #{commit} || exit 9
    if [ -e "#{dir}/before" ]; then . "#{dir}/before"; fi
    exec #{claude} "$@"
    """)
  end

  defp config(dir, name, own) do
    id = "#{name}-#{System.unique_integer([:positive])}"
    env = %{home: dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"}
    ports = %{intake: free_port(), mcp: free_port()}
    same = [home: Path.join(dir, name), instance: id, programs: programs().paths, env: env]
    same = same ++ [accounts: ["work"], user: user(), ports: ports, commit: "c1"]
    {:ok, c} = Config.new(Keyword.merge(same ++ [undeclared_cues: :raise], own))
    File.mkdir_p!(c.home)
    {:ok, server} = CodingAgentFramework.server(c)
    on_exit(fn -> Tmux.kill_server(server) end)
    c
  end

  defp start(c), do: start_supervised!({CodingAgentFramework, c}, id: c.instance)

  # What the host's module publishes there. Its netcat says what LibreSSL's does.
  defp facts(dir) do
    facts = Path.join(dir, "caf-host")
    File.mkdir_p!(Path.join(facts, "profile"))
    nc = script(Path.join(dir, "nc"), "echo 'usage: nc [-C certfile]' >&2\n")
    locale = script(Path.join(dir, "locale"), "echo UTF-8\n")
    paths = Map.merge(programs().paths, %{nc: nc, locale: locale})
    line = fn {name, path} -> "#{String.replace(to_string(name), "_", "-")}\t#{path}\n" end
    File.write!(Path.join(facts, "programs"), ["os\tLinux\n" | Enum.map(paths, line)])
    File.write!(Path.join(facts, "locale"), "C.UTF-8\n")
    facts
  end

  defp ssh(dir, socket) do
    path =
      script(Path.join(dir, "ssh"), """
      for word; do last=$word; done
      case $last in *#{socket}*) exec #{program!(:nc)} -N -U #{socket} ;; esac
      while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
      shift
      line="$*"
      line=${line//\\/etc\\/caf-host/#{facts(dir)}}
      line=${line//\\/var\\/lib\\/caf/#{dir}/caf}
      exec #{program!(:sh)} -c "$line"
      """)

    Host.ssh("mac", path, "caf@mac", program!(:kill))
  end

  # The host's own user systemd, so that each agent has a scope.
  defp scopes(dir) do
    {:ok, systemd} = SystemdUser.find()
    env = "#{program!(:env)} XDG_RUNTIME_DIR=#{systemd.runtime}"
    bus = fn name, path -> script(Path.join(dir, name), "exec #{env} #{path} \"$@\"\n") end

    paths = %{
      systemd_run: bus.("user-run", systemd.run),
      systemctl: bus.("user-ctl", systemd.ctl)
    }

    programs = Map.merge(programs().paths, Map.put(paths, :busctl, systemd.bus))
    own = Host.local("mac", program!(:kill), scope: :systemd_user)
    {:ok, holder} = Holder.new(programs(own, paths), Path.join([dir, "node", "d"]))

    on_exit(fn ->
      units = [Holder.run_scopes(holder), Holder.unit(holder, "app-unit-one") <> ".scope"]
      SystemdUser.run(systemd, systemd.ctl, ["--user", "stop", "--" | units])
    end)

    [scope: :systemd_user, programs: programs]
  end

  defp world(dir, origin, more) do
    there = %{setup: [], setup_timeout: scaled(20_000), env: %{}}
    of_node = [role: :node, workstation: "mac", claude: agent(dir), projects: %{"app" => there}]
    node = config(dir, "node", of_node ++ more)
    start(node)

    here = Map.merge(there, %{origin: origin, trunk: "main", branches: ~r{^unit/}, cap: 2})
    entry = %{host: ssh(dir, Link.Listener.path(node.home)), dir: "/var/lib/caf/fw", pool: true}
    entry = Map.merge(entry, %{lend: ["work"], node: %{home: node.home, cap: 2}})
    never = HeadlessStandIn.write!(Path.join(dir, "agent"))
    of_ws = [hosts: %{"mac" => entry}, projects: %{"app" => here}, mains: %{"app-main" => "app"}]
    of_ws = of_ws ++ [claude: never, pool: %{revision: "abc"}, pressure: calm_pressure(dir)]
    ws = config(dir, "ws", of_ws)
    parts = CodingAgentFramework.parts(start(ws))
    {:ok, db} = Delegates.HostReports.open(Path.join(ws.home, "caf.db"))

    up = fn ->
      with {:ok, link} <- Link.Hosts.part(parts.links, "mac", :link), do: Link.status(link)
    end

    {:ok, _} = await(up, &match?(%{state: :up}, &1), scaled(20_000))
    ready = fn -> {:ok, Logins.Hosts.rows(db)[{"mac", "work"}]} end
    {:ok, _} = await(ready, &match?(%{state: "logged_in"}, &1), scaled(20_000))
    made = fn -> {:ok, Mains.checkout(parts.mains, "app")} end
    {:ok, _} = await(made, &match?({:ok, %{state: "ready"}}, &1), scaled(20_000))
    %{node: node, ws: ws, parts: parts, db: db}
  end

  defp operate(c, tool, args), do: MCP.operate(c.parts.mcp, tool, args)

  defp begun(c, more \\ %{}) do
    args = %{"project" => "app", "branch" => "unit/one", "model" => "opus", "brief" => "Go."}

    operate(
      c,
      "start_delegate",
      Map.merge(args, Map.merge(%{"parent" => "app-main", "host" => "mac"}, more))
    )
  end

  defp row(c), do: HostSeats.newest(c.db, "mac", "app-unit-one")

  defp row_when(c, ready), do: await(fn -> {:ok, row(c)} end, ready, scaled(30_000))

  defp reported(c) do
    %{"uuid" => brief} = HostSeats.first(c.db, row(c).id)
    told = fn -> {:ok, Mailbox.Table.answer(c.db, brief)} end
    {:ok, report} = await(told, &(&1 != nil), scaled(30_000))
    assert %{to_agent: "app-main", kind: "reply", text: text} = report

    assert text =~
             ~r/\Adone #{brief}\n\nIts commit (is still on host mac|[0-9a-f]{12} is on this host)/
  end

  test "the tool starts it, its parent gets the report, and its end brings the commit home", c do
    assert {:ok, %{delegate: "app-unit-one", host: "mac"} = answer} = begun(c)
    refute is_map_key(answer, :waits)
    {:ok, _} = row_when(c, &(&1.state == "ordered"))
    reported(c)

    # A second start of it is answered with the first.
    assert {:ok, %{already: true, delegate: "app-unit-one"}} = begun(c)

    tree = Path.join(c.node.home, "worktrees/app/app-unit-one")
    commit = git(tree, ["rev-parse", "HEAD"])
    assert git(tree, ["log", "-1", "--format=%s"]) == "work"

    assert {:ok, %{done: %{end: :ordered, host: "mac"}}} =
             operate(c, "end", %{"agent" => "app-unit-one"})

    {:ok, _} = row_when(c, &(&1.state == "over"))
    gone = fn -> {:ok, File.dir?(tree)} end
    {:ok, _} = await(gone, &(&1 == false), scaled(30_000))
    checkout = Path.join(c.ws.home, "checkouts/app")
    # Its branch there is no branch here: the commit has a ref of its own.
    ref = "refs/caf/hosts/mac/#{row(c).id}/unit/one"
    assert git(checkout, ["rev-parse", ref]) == commit
    assert {:ok, %{commit: said}} = operate(c, "look", %{"agent" => "app-unit-one"})
    assert said == "Its commit #{String.slice(commit, 0, 12)} is on this host, at #{ref}."
  end

  test "a call that wants the report gets it from there, or the name alone at its timeout", c do
    args = %{"project" => "app", "model" => "opus", "brief" => "Go.", "parent" => "app-main"}

    run = fn branch, timeout ->
      more = %{"host" => "mac", "branch" => branch, "timeout" => timeout}
      operate(c, "run_delegate", Map.merge(args, more))
    end

    assert {:ok, %{delegate: "app-unit-two", report: "done " <> _}} =
             run.("unit/two", scaled(30_000))

    # Its turn stays open. The answer says nothing of open work: that is read there, by `look`.
    File.write!(Path.join(c.dir, "agent/hold"), "")

    assert run.("unit/three", scaled(5_000)) ==
             {:unknown, %{delegate: "app-unit-three", reason: :timeout}}
  end

  test "on a held host it waits and says why, is taken back by its end, and begins at the release",
       c do
    {:ok, :held} = Scheduler.hold_host(c.parts.scheduler, "mac", "power off")

    assert {:ok, %{delegate: "app-unit-one", waits: "A person holds this host: power off." <> _}} =
             begun(c)

    {:ok, %{id: first}} = row_when(c, &(&1.reason == ~s(["held","power off"])))

    assert {:ok, %{waits: "A person holds this host: power off." <> _, brief: "Go."}} =
             operate(c, "look", %{"agent" => "app-unit-one"})

    # A call that wants the report does not wait for a person.
    run = %{"branch" => "unit/two", "timeout" => 60_000}
    args = %{"project" => "app", "model" => "opus", "brief" => "Go.", "parent" => "app-main"}
    args = Map.merge(args, Map.put(run, "host", "mac"))
    assert {:ok, %{delegate: "app-unit-two", waits: _}} = operate(c, "run_delegate", args)

    for agent <- ~w(app-unit-one app-unit-two),
        do: assert({:ok, _} = operate(c, "end", %{"agent" => agent}))

    assert %{state: "over", id: ^first} = row(c)
    refute File.exists?(Path.join(c.node.home, "worktrees/app"))

    assert {:ok, %{waits: _}} = begun(c)
    {:ok, _} = Scheduler.release_host(c.parts.scheduler, "mac")
    {:ok, %{id: second}} = row_when(c, &(&1.state == "ordered"))
    assert second > first
    reported(c)
  end

  # The first line names another agent. A node with scopes reads whose process the wrapper is.
  @tag :systemd_user
  test "on a node with scopes a heavy command is its agent's, and no other name is taken", c do
    run = fn id, name -> "'#{c.node.home}/bin/caf-run' heavy #{id} #{name} -- true" end
    log = Path.join(c.dir, "run.log")
    both = "#{run.("tu-1", "app-unit-two")}; #{run.("tu-2", "app-unit-one")}"
    File.write!(Path.join(c.dir, "before"), "{ #{both}; } >'#{log}' 2>&1 </dev/null &\n")
    assert {:ok, %{delegate: "app-unit-one"}} = begun(c)

    runs = fn -> {:ok, Store.query(c.db, "SELECT host, run, agent, owner FROM host_runs", [])} end
    {:ok, rows} = await(runs, &(&1 != []), scaled(30_000))
    assert [["mac", _run, "app-unit-one", "proven"]] = rows
    assert File.read!(log) =~ "not_your_name"
  end
end
