defmodule CodingAgentFramework.HostStartTest do
  # F-891, unit 7f: a delegate on another host from the tool that starts it to the one that ends it. The instance
  # and the node are whole trees in this VM, each with a home of its own. Only two things are played: Claude Code,
  # and the ssh between the two homes. That one runs each command here. It puts the host's fixed folders under the
  # test's own, so nothing outside the test's folder is read or written as the host's.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  @subject_stay_bound 1_000

  alias CodingAgentFramework.{
    Acts,
    Config,
    Delegates,
    HeadlessStandIn,
    Holder,
    Host,
    HostActs,
    HostGit,
    HostSeats,
    Link
  }

  alias CodingAgentFramework.{Logins, Mailbox, Mains, MCP, Scheduler, Store, SystemdUser, Tmux}

  setup ctx do
    dir = test_dir()
    on_exit(fn -> HeadlessStandIn.kill_all(Path.join(dir, "agent")) end)
    origin = Path.join(dir, "app.git")
    git(dir, ["init", "-q", "-b", "main", origin])
    git(origin, author() ++ ["commit", "-q", "--allow-empty", "-m", "first"])
    more = if ctx[:systemd_user], do: scopes(dir), else: []
    Map.merge(%{dir: dir, origin: origin}, world(dir, origin, more, bounds(ctx[:stays])))
  end

  defp bounds(nil), do: []

  defp bounds(true),
    do: [parts: %{delegates: %{end_bound: scaled(3_000), stay_bound: @subject_stay_bound}}]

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

  defp world(dir, origin, more, bounds) do
    there = %{setup: [], setup_timeout: scaled(20_000), env: %{}}
    of_node = [role: :node, workstation: "mac", claude: agent(dir), projects: %{"app" => there}]
    node = config(dir, "node", of_node ++ more)
    start(node)

    here = Map.merge(there, %{origin: origin, trunk: "main", branches: ~r{^unit/}, cap: 2})
    entry = %{host: ssh(dir, Link.Listener.path(node.home)), dir: "/var/lib/caf/fw", pool: true}
    entry = Map.merge(entry, %{lend: ["work"], node: %{home: node.home, cap: 2}})
    never = HeadlessStandIn.write!(Path.join(dir, "agent"))
    of_ws = [hosts: %{"mac" => entry}, projects: %{"app" => here}, mains: %{"app-main" => "app"}]

    of_ws =
      of_ws ++ [claude: never, pool: %{revision: "abc"}, pressure: calm_pressure(dir)] ++ bounds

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

  # Its first own end comes this long after its last turn. The parent is told at the second refusal.
  @tag stays: true
  test "a login lost after the report keeps the agent there, and its parent is told", c do
    assert {:ok, %{delegate: "app-unit-one"}} = begun(c)
    reported(c)
    # No own end goes out before the later message is in.
    :ok = :sys.suspend(c.parts.host_reports)
    File.write!(Path.join(c.dir, "agent/logged_out"), "logged_out stays")
    {:ok, {:queued, id}} = Mailbox.message(c.parts.mailbox, "app-main", "app-unit-one", "Go on.")
    %{uuid: uuid} = Mailbox.Table.get(c.db, id)
    lost = fn -> {:ok, Mailbox.Table.answer(c.db, uuid)} end
    assert {:ok, %{text: "Not logged in" <> _}} = await(lost, &(&1 != nil), scaled(30_000))
    :ok = :sys.resume(c.parts.host_reports)

    sql = "SELECT text FROM messages WHERE to_agent = 'app-main' AND from_agent = 'framework'"

    # Each ask begins a look, which else comes every half minute.
    said = fn ->
      Delegates.HostReports.look(c.parts.host_reports)
      {:ok, List.flatten(Store.query(c.db, sql, []))}
    end

    {:ok, notices} = await(said, &(&1 != []), scaled(30_000))
    assert [text] = notices
    assert text =~ "its last turn found its account's login there lost"

    signs = fn ->
      {:ok, for(%{kind: "host_busy"} = s <- HostSeats.Symptoms.read(c.db), do: s.evidence.why)}
    end

    assert {:ok, _} = await(signs, &(&1 == [["login"]]), scaled(5_000))
    assert %{state: "ordered"} = row(c)
  end

  # The acts of a person on the host, each with its outcome.
  defp acts(c) do
    {:ok, rows} = Acts.rows(c.parts.acts, target: "host:mac")
    for %{actor: "sam"} = row <- rows, do: {row.act, row.outcome}
  end

  defp stuck(c) do
    case row(c) do
      %{stuck: nil} -> nil
      %{stuck: stuck} -> JSON.decode!(stuck)
    end
  end

  test "a person chooses the end where the branch moved after it, and has the host asked again",
       c do
    a = c.ws.instance
    assert {:ok, _} = begun(c)
    reported(c)
    tree = Path.join(c.node.home, "worktrees/app/app-unit-one")
    told = git(tree, ["rev-parse", "HEAD"])
    %{id: id} = row(c)
    assert CodingAgentFramework.host_start(a, id, :ask_again, "sam") == {:refused, :not_stuck}

    # The branch moves after the end was told, and before its tree is removed.
    :ok = :sys.suspend(c.parts.host_moves)
    assert {:ok, _} = operate(c, "end", %{"agent" => "app-unit-one"})
    # Its commit is told once all of its processes are gone, after its seat is free.
    ended = fn -> {:ok, HostGit.Starts.get(c.db, id).ended} end
    {:ok, ^told} = await(ended, &(&1 != nil), scaled(30_000))
    git(tree, author() ++ ["commit", "-q", "--allow-empty", "-m", "late"])
    late = git(tree, ["rev-parse", "HEAD"])
    :ok = :sys.resume(c.parts.host_moves)
    moved = fn -> {:ok, stuck(c)} end

    # The end is here since the report, so nothing was fetched, and the tree stays. Asked again, the host has more.
    {:ok, _} = await(moved, &(&1 == ["kept", ["moved", late]]), scaled(20_000))
    assert CodingAgentFramework.host_start(a, id, :ask_again, "sam") == {:ok, :done}
    {:ok, _} = await(moved, &(&1 == ["moved", told, late]), scaled(20_000))

    choose = &{:choose, %{told: told, fetched: late, take: &1}}
    other = String.duplicate("a", 40)

    assert CodingAgentFramework.host_start(a, id, choose.(other), "sam") ==
             {:refused, {:not_offered, other}}

    assert CodingAgentFramework.host_start(a, id, choose.(told), "sam") ==
             {:ok, %{end: told, other: late, without: 1}}

    # The step after it begins at once. The later commit has a ref here, so the tree goes with nothing lost.
    {:ok, _} = await(fn -> {:ok, File.dir?(tree)} end, &(&1 == false), scaled(20_000))
    kept = "refs/caf/kept/mac/#{id}/fetched/#{late}"
    assert git(Path.join(c.ws.home, "checkouts/app"), ["rev-parse", kept]) == late
    assert CodingAgentFramework.host_start(a, id, :seen, "sam") == {:refused, :not_shown}
    assert {:refused, {:no_start, 99}} = CodingAgentFramework.host_start(a, 99, :word, "sam")

    assert acts(c) == [
             {"ask_again", "failed"},
             {"ask_again", "verified"},
             {"choose", "failed"},
             {"choose", "verified"},
             {"seen", "failed"}
           ]
  end

  test "a person's word and their give-up each free a start whose host does not answer for it",
       c do
    a = c.ws.instance
    assert {:ok, _} = begun(c)
    reported(c)
    %{id: id} = row(c)
    assert CodingAgentFramework.host_start(a, id, :word, "sam") == {:refused, :not_unsure}
    # As the hello of a node that has lost its store leaves the row.
    Store.query(c.db, "UPDATE host_seats SET lost = 1 WHERE id = ?1", [id])

    # `Moves` is held, and the cue comes to this process, so that each can only be of the act.
    :ok = :sys.suspend(c.parts.host_moves)
    on = %{path: Path.join(c.ws.home, "caf.db"), acts: c.parts.acts, cues: self()}
    on = Map.merge(on, %{links: c.parts.links, moves: c.parts.host_moves})
    assert HostActs.start(on, id, :word, "sam") == {:ok, :done}
    assert %{state: "over"} = row(c)
    cue = %{topic: "host_agents:mac", ids: ["app-unit-one"]}
    assert_receive {:"$gen_cast", {:cue, ^cue}}, scaled(5_000)
    {:messages, waits} = Process.info(c.parts.host_moves, :messages)
    assert {:"$gen_cast", {:look, "mac"}} in waits
    :ok = :sys.resume(c.parts.host_moves)

    assert {:ok, _} = begun(c, %{"branch" => "unit/two"})
    two = fn -> {:ok, HostSeats.newest(c.db, "mac", "app-unit-two")} end
    {:ok, %{id: id}} = await(two, &(&1.state == "ordered"), scaled(30_000))
    assert CodingAgentFramework.host_start(a, id, :give_up, "sam") == {:ok, :done}
    assert {:ok, %{state: "given_up"}} = two.()
  end

  test "a person removes a host as they were shown it, takes it back, and its agent ends", c do
    a = c.ws.instance
    assert {:ok, _} = begun(c)
    reported(c)
    %{id: id} = row(c)
    assert CodingAgentFramework.removed_hosts(a) == {:ok, []}
    assert CodingAgentFramework.host_removal(a, "none") == {:refused, :unknown_host}
    assert {:ok, %{starts: [%{id: ^id}]} = closes} = CodingAgentFramework.host_removal(a, "mac")
    assert closes.seats == ["app-unit-one"]
    counts = Map.new(closes, fn {kind, items} -> {kind, length(items)} end)

    assert CodingAgentFramework.remove_host(a, "mac", %{counts | starts: 2}, "sam") ==
             {:refused, {:changed, closes}}

    assert CodingAgentFramework.remove_host(a, "mac", counts, "sam") == {:ok, closes}

    assert {:ok, [%{host: "mac", who: "sam", noted: [noted]}]} =
             CodingAgentFramework.removed_hosts(a)

    assert %{agent: "app-unit-one", cleared: nil} = noted

    assert CodingAgentFramework.host_start(a, id, :ask_again, "sam") ==
             {:refused, {:removed, "mac"}}

    assert {:ok, %{told: nil}} = CodingAgentFramework.host_start(a, id, :give_up, "sam")
    assert CodingAgentFramework.close_removed_host(a, "mac", "sam") == {:ok, :done}
    assert CodingAgentFramework.close_removed_host(a, "mac", "sam") == {:refused, :not_shown}
    assert CodingAgentFramework.removed_hosts(a) == {:ok, []}

    assert CodingAgentFramework.take_back_host(a, "mac", "sam") ==
             {:ok, %{ends: ["app-unit-one"], word: []}}

    # Its list is open again, and says once the agent is over there.
    cleared = fn -> CodingAgentFramework.removed_hosts(a) end

    over =
      &match?([%{returned: at, noted: [%{cleared: over}]}] when at != nil and over != nil, &1)

    {:ok, _} = await(cleared, over, scaled(40_000))

    assert [{"remove", "failed"}, {"remove", "verified"}, {"ask_again", "failed"} | _] = acts(c)
  end

  test "a removed host is read, closed and its start given up also once it left the config", c do
    a = c.ws.instance
    assert {:ok, _} = begun(c)
    reported(c)
    %{id: id} = row(c)
    {:ok, closes} = CodingAgentFramework.host_removal(a, "mac")
    counts = Map.new(closes, fn {kind, items} -> {kind, length(items)} end)
    {:ok, _} = CodingAgentFramework.remove_host(a, "mac", counts, "sam")
    stop_supervised!(a)
    start(%{c.ws | hosts: %{}})

    assert {:ok, [%{host: "mac", noted: [_]}]} = CodingAgentFramework.removed_hosts(a)
    assert CodingAgentFramework.host_removal(a, "mac") == {:refused, {:no_node, "mac"}}
    assert {:ok, %{told: nil}} = CodingAgentFramework.host_start(a, id, :give_up, "sam")
    assert CodingAgentFramework.close_removed_host(a, "mac", "sam") == {:ok, :done}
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
