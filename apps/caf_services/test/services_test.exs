defmodule CodingAgentFramework.ServicesTest do
  # Each test is named for the Copy.tla or Team.tla property it checks. No remote machine: the
  # ssh host's ssh is a stand-in that drops ssh's own arguments and runs the command here, or,
  # while the test's `down` file exists, exits 255 as a dropped connection does. It cannot
  # forward: given `-L`, it becomes an nc that listens on the local port itself (its pid, the
  # one the forward's wrapper wrote) and relays nothing; with the `no-forward` file, it runs and
  # holds no port. That is what `OpenByPort` needs: whose process listens, not what it relays.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Services
  doctest CodingAgentFramework.Services.Table

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Copies.Held, Grants, Host, Programs, ScopeStandIn, Services}

  @subject_stop 500
  @subject_forward_open 1_000

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: env)
    File.write!(Path.join(wt, "a.txt"), "one\n")
    File.mkdir_p!(Path.join(dir, "pids"))
    bash = program!(:bash)

    # The service: it records its pid, says what the copy's a.txt holds, and waits for input
    # (bounded by stand_in_idle/0), until it is ended.
    File.write!(Path.join(dir, "svc"), """
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    echo "up in $(#{program!(:cat)} a.txt)"
    exec #{bash} -c 'read -r -t #{stand_in_idle()} l; exit 0' "$0"
    """)

    # The same, ignoring TERM (an ignored signal stays ignored across exec).
    File.write!(Path.join(dir, "stubborn"), """
    trap '' TERM
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    echo "up in $(#{program!(:cat)} a.txt)"
    exec #{bash} -c 'read -r -t #{stand_in_idle()} l; exit 0' "$0"
    """)

    # The same, with a child in its group that ignores TERM and the terminal's hang-up.
    {_, 0} = System.cmd(program!(:mkfifo), [Path.join(dir, "fifo")])

    File.write!(Path.join(dir, "nanny"), """
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    #{bash} -c 'trap "" HUP TERM; : > "$0/pids/$$"; echo $$ > "$0/child"; read -r -t #{stand_in_idle()} l <> "$0/fifo"' "#{dir}" &
    exec #{bash} -c 'read -r -t #{stand_in_idle()} l; exit 0' "$0"
    """)

    # A service that echoes each line it reads, prefixed; and one that listens on the port its
    # argument names until one connection ends (nc stays a child, so the recorded pid's command
    # line names this test's directory).
    File.write!(Path.join(dir, "echo"), """
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    echo up
    exec #{bash} -c 'while IFS= read -r -t #{stand_in_idle()} l; do echo "got $l"; done' "$0"
    """)

    File.write!(Path.join(dir, "listen"), """
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    exec #{bash} -c '"$1" -l 127.0.0.1 "$2"; exit 0' "$0" #{program!(:nc)} "$1"
    """)

    # A service that, at TERM, writes whether its forward's local port (its argument) still
    # listens.
    File.write!(Path.join(dir, "watch"), """
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    trap '#{program!(:nc)} -z 127.0.0.1 "$1" && r=live || r=dead; echo $r > "#{dir}/at-term"; exit 0' TERM
    echo up
    i=0; while [ $i -lt #{stand_in_idle() * 10} ]; do #{program!(:sleep)} 0.1; i=$((i+1)); done
    """)

    # A forward writes whether db's pid file was there when it began (`ForwardEarly`). Its nc
    # takes a name under this test's directory, so `end_recorded/1` can end it; a sleep ends it
    # after the stand-in's idle time.
    File.write!(Path.join(dir, "ssh"), """
    #!#{bash}
    [ -e "#{dir}/down" ] && exit 255
    f=
    while :; do case $1 in -L) f=$2; shift 2 ;; -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    [ -z "$f" ] && exec #{program!(:sh)} -c "$*"
    : > "#{dir}/pids/$$"
    [ -s "#{dir}/box/services/#{Services.socket_key("db")}.pid" ] && echo after > "#{dir}/fwd-saw" || echo before > "#{dir}/fwd-saw"
    [ -e "#{dir}/no-forward" ] && exec #{bash} -c 'read -r -t #{stand_in_idle()} l' "#{dir}/fwd"
    (#{program!(:sleep)} #{stand_in_idle()}; #{program!(:kill)} $$) 2>/dev/null &
    l=${f#127.0.0.1:}
    exec -a "#{dir}/fwd" #{program!(:nc)} -k -l 127.0.0.1 "${l%%:*}"
    """)

    File.chmod!(Path.join(dir, "ssh"), 0o755)
    box = Host.ssh("box", Path.join(dir, "ssh"), "box", program!(:kill))
    {:ok, remote} = Programs.new(box, programs().paths)

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"), programs: programs(), checkouts: %{"web" => "/src/web"}}
      )

    hosts = %{
      "test" => %{programs: programs(), dir: Path.join(dir, "ws")},
      "box" => %{programs: remote, dir: Path.join(dir, "box")}
    }

    # web-main's delegates web-a and web-b; web-a's child web-a1 (a delegate of a delegate
    # stands in for any child here: Grants reads only the parent links).
    tree = [
      %{name: "web-main", project: "web", parent: nil},
      %{name: "web-a", project: "web", parent: "web-main"},
      %{name: "web-b", project: "web", parent: "web-main"},
      %{name: "web-a1", project: "web", parent: "web-a"}
    ]

    opts = [dir: Path.join(dir, "services"), copies: copies, hosts: hosts, workstation: "test"]
    # An agent has ended once the test writes its file.
    ended = fn agent -> File.exists?(Path.join(dir, "ended-" <> agent)) end
    opts = opts ++ [grants: Grants.new(fn -> tree end), ended: ended]
    %{dir: dir, wt: wt, bash: bash, opts: opts, services: start_supervised!({Services, opts})}
  end

  defp start(c, owner, name, host, opts \\ []) do
    where = [host: host, project: "web", copy: "w", worktree: c.wt, start_timeout: scaled(2_000)]
    {script, opts} = Keyword.pop(opts, :script, "svc")
    {args, opts} = Keyword.pop(opts, :args, [])
    argv = [c.bash, Path.join(c.dir, script) | args]
    Services.start(c.services, owner, name, argv, Keyword.merge(where, opts))
  end

  defp row(c, name), do: Enum.find(Services.list(c.services), &(&1.name == name))

  # F-1016: only an agent's scope has a stop bound. A service's words stay what they were, and
  # its unit is named by the hash of its name in its own directory, never as an agent's.
  test "a service runs in a scope of its own, with no stop bound", c do
    stop_supervised!(Services)
    hosts = %{"test" => %{programs: ScopeStandIn.programs(c.dir), dir: Path.join(c.dir, "ws")}}
    c = %{c | services: start_supervised!({Services, Keyword.put(c.opts, :hosts, hosts)})}
    assert {:ok, _} = start(c, "web-a", "db", "test")
    assert [options] = ScopeStandIn.options(c.dir)

    assert ["--user", "--scope", "--collect", "--quiet", "--expand-environment=no", unit] =
             options

    assert unit =~ ~r/^--unit=caf-[0-9a-f]+-#{Services.socket_key("db")}$/
    assert {:ok, %{state: "ended"}} = Services.stop(c.services, "web-a", "db")
  end

  # F-760, `Copy.tla`'s `GiveBackKept`: at its start, once its rows are settled, `Services`
  # gives back a turn kept `starting` for a service whose row is ended or refused, and leaves a
  # live row's, one with no row, and a job's. The live row's host is not one of `hosts`, so
  # its settle cannot end it.
  test "GiveBackKept: at its start Services gives back a kept turn whose row owes nothing", c do
    stop_supervised!(Services)
    {:ok, db} = Services.Table.open(Path.join(c.opts[:dir], "services.db"))
    {:ok, copies_db} = Copies.Table.open(Path.join([c.dir, "copies", "copies.db"]))

    for {name, state, host} <- [
          {"a", "ended", "box"},
          {"b", "refused", "box"},
          {"c", "running", "gone"}
        ],
        do: :ok = Services.Table.put(db, service_row(name, state, host))

    for {name, holder} <- [
          {"w1", "service:a"},
          {"w2", "service:b"},
          {"w3", "service:c"},
          {"w4", "service:d"},
          {"w5", "j1"}
        ] do
      :ok =
        Copies.Table.put(copies_db, {"box", "web", name}, %{holder: holder, state: "starting"})
    end

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        state_of(start_supervised!({Services, c.opts}))
      end)

    turns = Map.new(Copies.turns(c.opts[:copies]), &{&1.name, &1})
    assert %{state: "free"} = turns["w1"]
    assert %{state: "free"} = turns["w2"]
    assert %{state: "starting", holder: "service:c"} = turns["w3"]
    assert %{state: "starting", holder: "service:d"} = turns["w4"]
    assert %{state: "starting", holder: "j1"} = turns["w5"]
    assert log =~ "Services: gave back the turn of box:web/w1 kept for service:a, settled"

    assert log =~
             ~s(Services: left the starting turn of box:web/w3 for service:c: {:owed, "running"})

    assert log =~ "Services: left the starting turn of box:web/w4 for service:d: :no_row"
    refute log =~ "box:web/w5"
  end

  defp service_row(name, state, host) do
    %{name: name, host: host, project: "web", copy: "w", worktree: "/wt", argv: ["true"]}
    |> Map.merge(%{env: [], owner: nil, keep: false, pid: nil, started: nil, restarts: 0})
    |> Map.merge(%{state: state, start_until: nil, end_until: nil, log_from: nil, port: nil})
    |> Map.merge(%{local: nil, fwd: nil, opens: 0, follow: nil, source: nil, prepare: nil})
    |> Map.merge(%{bound: nil, served: nil, slot: nil, claim: nil, failed: nil})
  end

  # The service's log on the host, read here: the hosts' directories are this test's.
  defp log(c, host, name, text \\ "up"),
    do: read_when(Path.join([c.dir, host, "services", name <> ".log"]), text)

  defp gone(pid), do: await(fn -> if alive?(pid), do: :alive, else: {:ok, :gone} end)

  # A file `Holder.Process` keeps for the service, named by its key (`ext`: ".sock" or ".pid"),
  # in the services directory of the test's host directory `host` (`ws` or `box`).
  defp held(c, host, name, ext),
    do: Path.join([c.dir, host, "services", Services.socket_key(name) <> ext])

  for host <- ["test", "box"] do
    test "StartsOnSyncedCopy: a service on #{host} starts on a whole sync, held with its pid",
         c do
      assert {:ok, %{state: "running", pid: pid, started: started, owner: "web-a"}} =
               start(c, "web-a", "db", unquote(host))

      assert is_integer(pid) and started =~ ~r/\d\d:\d\d:\d\d \d{4}$/
      dir = if unquote(host) == "test", do: "ws", else: "box"
      assert {:ok, "up in one\n"} = log(c, dir, "db")
      assert alive?(pid)
      assert {:refused, {:service_exists, "db"}} = start(c, "web-a", "db", unquote(host))
      assert Copies.turns(c.opts[:copies]) |> Enum.all?(&(&1.state == "free"))
    end
  end

  # F-923: a service may keep data in its copy that git does not track. Neither a second service
  # nor a run of the same worktree, which share the copy, may remove it for a changed link.
  for next <- [:service, :run] do
    test "a service's data stays when a link changes and a #{next} starts in its copy", c do
      link = Path.join(c.wt, "link")
      File.ln_s!("a.txt", link)
      assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box")
      tree = Path.join([c.dir, "box", "copies", "web", "w", "web"])
      data = Path.join(tree, "data/rows")
      File.mkdir_p!(Path.dirname(data))
      File.write!(data, "rows")

      File.rm!(link)
      File.ln_s!("b.txt", link)
      begin(c, unquote(next))
      assert File.read_link!(Path.join(tree, "link")) == "b.txt"
      assert File.read!(data) == "rows"
      assert alive?(pid)
    end
  end

  defp begin(c, :service), do: assert({:ok, _} = start(c, "web-a", "web", "box"))

  # As `Jobs` makes its copy ready.
  defp begin(c, :run) do
    where = %{host: "box", project: "web", copy: "w", kind: "jobs", name: "j1", run: "j1"}
    config = %{hosts: c.opts[:hosts], copies: c.opts[:copies]}
    assert {:ok, ctx} = Held.context(config, where, scaled(2_000))
    opts = [sync_timeout: scaled(10_000), lock_wait: scaled(5_000)]
    assert {:ok, _} = Held.ready(ctx, c.wt, opts, fn _ -> :ok end)
    assert {:ok, :given} = Copies.give_back(c.opts[:copies], ctx.copy, "j1")
  end

  # F-312: a service starts at the niceness `Services` is given, here and through the ssh
  # host; the VM keeps its own.
  @tag :linux_proc
  test "a service runs at its niceness, under the pid its row records", c do
    vm = niceness(System.pid())
    stop_supervised!(Services)
    c = %{c | services: start_supervised!({Services, c.opts ++ [nice: 9]})}

    for {name, host} <- [{"db", "test"}, {"cache", "box"}] do
      assert {:ok, %{pid: pid}} = start(c, "web-a", name, host)
      assert niceness(pid) == launched_nice(9)

      {:ok, [own]} =
        await(fn -> with [_] = p <- File.ls!(Path.join(c.dir, "pids")), do: {:ok, p} end)

      assert niceness(own) == launched_nice(9)
      File.rm!(Path.join([c.dir, "pids", own]))
      assert {:ok, %{state: "ended"}} = Services.stop(c.services, "web-a", name)
    end

    assert niceness(System.pid()) == vm
  end

  test "OneOwner: only an agent the tree holds starts a service, and owns it alone", c do
    assert {:refused, {:unknown_agent, "nobody"}} = start(c, "nobody", "db", "test")
    assert {:ok, %{owner: "web-main"}} = start(c, "web-main", "db", "test")
    assert {:ok, %{state: "ended", owner: nil}} = Services.stop(c.services, "web-main", "db")
  end

  test "ServiceFixedByOwnerOrParent, EndedIsEnded: a stop by the owner's parent is done on a dead socket",
       c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box")

    for other <- ["web-b", "web-a1"] do
      assert {:refused, :service_fixed_by_owner_or_parent} =
               Services.stop(c.services, other, "db")
    end

    assert {:ok, %{state: "ended", pid: nil}} = Services.stop(c.services, "web-main", "db")
    refute File.exists?(held(c, "box", "db", ".sock"))
    assert {:ok, :gone} = gone(pid)
    assert {:refused, {:state, "ended"}} = Services.stop(c.services, "web-a", "db")
  end

  test "EndedIsEnded: an end the connection cut stays written, and is done once the socket reads dead",
       c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box")
    File.write!(Path.join(c.dir, "down"), "")

    assert {:unknown, {:end, _}} =
             Services.stop(c.services, "web-a", "db", timeout: @subject_stop)

    assert %{state: "ending", owner: "web-a"} = row(c, "db")
    assert alive?(pid)
    File.rm!(Path.join(c.dir, "down"))
    stop_supervised!(Services)
    services = start_supervised!({Services, c.opts})

    assert {:ok, %{state: "ended"}} =
             await_cued(
               services,
               fn -> Services.cue(services, %{topic: :host}) end,
               fn ->
                 with %{state: "ended"} = r <- row(%{c | services: services}, "db"), do: {:ok, r}
               end,
               scaled(10_000)
             )

    assert {:ok, :gone} = gone(pid)
  end

  test "ServiceEndsWithOwner: an owner's end ends its services, and hands a kept one to its parent",
       c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box")
    assert {:ok, _} = start(c, "web-a", "web", "box", keep: true)
    assert {:ok, _} = start(c, "web-b", "cache", "box")

    assert {:ok, %{"db" => {:ok, :ended}, "web" => {:ok, {:handed, "web-main"}}} = ends} =
             Services.owner_ended(c.services, "web-a")

    assert map_size(ends) == 2
    assert {:ok, :gone} = gone(pid)
    assert %{state: "running", owner: "web-main", keep: true} = row(c, "web")
    assert %{state: "running", owner: "web-b"} = row(c, "cache")
  end

  test "ServiceEndsWithOwner: keep stays with a handed service, so each owner's end hands it on",
       c do
    assert {:ok, %{pid: pid}} = start(c, "web-a1", "web", "test", keep: true)

    assert {:ok, %{"web" => {:ok, {:handed, "web-a"}}}} =
             Services.owner_ended(c.services, "web-a1")

    assert {:ok, %{"web" => {:ok, {:handed, "web-main"}}}} =
             Services.owner_ended(c.services, "web-a")

    assert %{state: "running", owner: "web-main", keep: true, pid: ^pid} = row(c, "web")

    # F-143, Team.tla's Kept: a main session has no parent, and the operator owns nothing, so
    # what it kept ends with it.
    assert {:ok, %{"web" => {:ok, :ended}}} = Services.owner_ended(c.services, "web-main")
    assert {:ok, :gone} = gone(pid)
  end

  # F-752: what the settle writes, waited on through its cue.
  defp settled(c, name, check) do
    await_cued(
      c.services,
      fn -> Services.cue(c.services, %{topic: :host}) end,
      fn -> with %{} = r <- row(c, name), true <- check.(r), do: {:ok, r} end
    )
  end

  # The row as a past fault left it, written as Services writes a row: running, with no owner.
  defp orphan(c, name),
    do: {:ok, _} = GenServer.call(c.services, {:put, name, %{owner: nil}, %{state: "running"}})

  test "GoneSaid: a process that ends on its own reads gone, and its owner restarts or stops it",
       c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box")
    {_, 0} = System.cmd(program!(:kill), [to_string(pid)])
    assert {:ok, %{owner: "web-a", restarts: 0}} = settled(c, "db", &(&1.state == "gone"))

    assert {:refused, :service_fixed_by_owner_or_parent} =
             Services.restart(c.services, "web-b", "db")

    assert {:ok, %{state: "running", pid: new, restarts: 1, owner: "web-a"}} =
             Services.restart(c.services, "web-a", "db")

    {_, 0} = System.cmd(program!(:kill), [to_string(new)])
    assert {:ok, _} = settled(c, "db", &(&1.state == "gone"))
    assert {:ok, %{state: "ended", owner: nil}} = Services.stop(c.services, "web-main", "db")
    refute File.exists?(held(c, "box", "db", ".sock"))
  end

  test "OneOwner (RestartRevives): a restart whose row the settle ended stays ended, with no owner",
       c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box", script: "stubborn")

    restart =
      Task.async(fn -> Services.restart(c.services, "web-a", "db", timeout: scaled(1_000)) end)

    assert {:ok, _} = await(fn -> if row(c, "db").state == "restarting", do: {:ok, :seen} end)
    # The settle's end of a restarting row it takes for one a restart cut.
    ended = %{state: "ended", pid: nil, started: nil, owner: nil}
    {:ok, _} = GenServer.call(c.services, {:put, "db", ended, %{state: "restarting"}})
    assert {:refused, {:cut, %{state: "ended"}}} = Task.await(restart, scaled(30_000))
    assert %{state: "ended", owner: nil} = row(c, "db")
    assert {:ok, :gone} = gone(pid)
  end

  test "OneOwner: a service with no owner goes to its project's main session, or ends with it",
       c do
    assert {:ok, _} = start(c, "web-a", "db", "box")
    orphan(c, "db")

    assert {:refused, :service_fixed_by_owner_or_parent} =
             Services.restart(c.services, "web-main", "db")

    assert {:ok, %{state: "running"}} = settled(c, "db", &(&1.owner == "web-main"))

    assert {:ok, %{state: "running", owner: "web-main", restarts: 1, pid: pid}} =
             Services.restart(c.services, "web-main", "db")

    File.write!(Path.join(c.dir, "ended-web-main"), "")
    orphan(c, "db")
    assert {:ok, %{owner: nil}} = settled(c, "db", &(&1.state == "ended"))
    assert {:ok, :gone} = gone(pid)
  end

  test "StartsOnSyncedCopy, OneProcess: a restart ends the service, syncs again and counts", c do
    assert {:ok, %{pid: pid, restarts: 0}} = start(c, "web-a", "db", "box")
    # Another size: rsync's quick check skips a same-size edit made in the same second.
    File.write!(Path.join(c.wt, "a.txt"), "three\n")

    assert {:refused, :service_fixed_by_owner_or_parent} =
             Services.restart(c.services, "web-b", "db")

    assert {:ok, %{state: "running", pid: new, restarts: 1, owner: "web-a"}} =
             Services.restart(c.services, "web-main", "db")

    assert new != pid
    assert {:ok, :gone} = gone(pid)
    assert {:ok, "up in one\nup in three\n"} = log(c, "box", "db", "up in one\nup in three\n")
    assert {:ok, %{restarts: 2}} = Services.restart(c.services, "web-a", "db")
    assert Copies.turns(c.opts[:copies]) |> Enum.all?(&(&1.state == "free"))
  end

  test "HandedAlongEdge, OneOwner: the owner alone hands a service, along an edge, and keep stays with it",
       c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "web", "test", keep: true)
    assert {:refused, :handed_by_owner} = Services.hand(c.services, "web-main", "web", "web-b")
    assert {:refused, :handed_along_edge} = Services.hand(c.services, "web-a", "web", "web-b")

    assert {:ok, %{owner: "web-a1", keep: true, pid: ^pid}} =
             Services.hand(c.services, "web-a", "web", "web-a1")

    assert {:refused, :handed_by_owner} = Services.hand(c.services, "web-a", "web", "web-main")
    assert {:ok, %{owner: "web-a"}} = Services.hand(c.services, "web-a1", "web", "web-a")
  end

  test "Logs (no property of its own): a service's log is read from an offset", c do
    assert {:ok, _} = start(c, "web-a", "db", "box")
    assert {:ok, _} = log(c, "box", "db", "up in one\n")
    assert {:ok, %{text: "up in one\n", next: 10}} = Services.logs(c.services, "db", 0)
    assert {:ok, %{text: "in one\n", next: 10}} = Services.logs(c.services, "db", 3)
    assert {:ok, %{text: "", next: 10}} = Services.logs(c.services, "db", 10)
    assert {:refused, {:no_service, "web"}} = Services.logs(c.services, "web", 0)
  end

  test "BoundedRead: a log read from an offset answers at most the bound, and the next offset",
       c do
    assert {:ok, _} = start(c, "web-a", "db", "box")
    assert {:ok, _} = log(c, "box", "db", "up in one\n")
    path = Path.join([c.dir, "box", "services", "db.log"])
    File.write!(path, String.duplicate("0123456789", 100_000), [:append])

    assert {:ok, %{text: text, next: 110}} = Services.logs(c.services, "db", 10, max: 100)
    assert text == String.duplicate("0123456789", 10)
    assert {:ok, %{text: text, next: next}} = Services.logs(c.services, "db", 10)
    assert byte_size(text) == 16_384 and next == 10 + 16_384

    assert {:ok, %{text: "", next: 1_000_010}} =
             Services.logs(c.services, "db", 1_000_010, max: 100)

    # The log's end (F-436): its last bytes, and the offset they start at.
    size = File.stat!(path).size

    assert {:ok, %{text: "3456789", from: from, next: ^size}} =
             Services.logs(c.services, "db", :last, max: 7)

    assert from == size - 7
    assert {:ok, %{from: 0, next: ^size}} = Services.logs(c.services, "db", :last, max: size + 1)
    assert {:ok, %{text: ^text, from: 10}} = Services.logs(c.services, "db", 10)
  end

  test "EndedIsEnded: a program that ignores TERM is ended by KILL after the grace", c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box", script: "stubborn")
    assert {:ok, _} = log(c, "box", "db")
    began = System.monotonic_time(:millisecond)

    assert {:ok, %{state: "ended"}} =
             Services.stop(c.services, "web-a", "db", timeout: @subject_stop)

    assert System.monotonic_time(:millisecond) - began >= @subject_stop
    assert {:ok, :gone} = gone(pid)
  end

  test "EndedIsGone: a stop ends a child of the service that ignores TERM too", c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box", script: "nanny")
    child = child!(c)

    assert {:ok, %{state: "ended"}} =
             Services.stop(c.services, "web-a", "db", timeout: @subject_stop)

    refute alive?(pid)
    assert {:ok, :gone} = gone(child)
  end

  test "EndedIsGone: a stop of a service that ended on its own ends the child it left", c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box", script: "nanny")
    child = child!(c)
    {_, 0} = System.cmd(program!(:kill), ["-KILL", to_string(pid)])
    assert {:ok, _} = settled(c, "db", &(&1.state == "gone"))
    assert alive?(child)

    assert {:ok, %{state: "ended"}} =
             Services.stop(c.services, "web-a", "db", timeout: @subject_stop)

    assert {:ok, :gone} = gone(child)
  end

  test "Ends: an end the connection cut ends the child that ignores TERM at a later settle", c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box", script: "nanny")
    child = child!(c)
    File.write!(Path.join(c.dir, "down"), "")

    assert {:unknown, {:end, _}} =
             Services.stop(c.services, "web-a", "db", timeout: @subject_stop)

    File.rm!(Path.join(c.dir, "down"))
    assert {:ok, _} = settled(c, "db", &(&1.state == "ended"))
    refute alive?(pid)
    assert {:ok, :gone} = gone(child)
  end

  defp child!(c) do
    {:ok, text} = read_when(Path.join(c.dir, "child"), ~r/\A\d+\n/)
    text |> String.trim() |> String.to_integer()
  end

  test "ServiceEndsWithOwner: a start that settles after its owner's end does not stay running",
       c do
    File.write!(Path.join(c.dir, "ended-web-a"), "")
    assert {:refused, {:start, :owner_ended}} = start(c, "web-a", "db", "box")
    assert %{state: "ended", owner: nil} = row(c, "db")
    # The wrapper wrote the program's pid before the settle read the owner's end.
    {:ok, pid} = File.read(held(c, "box", "db", ".pid"))
    assert {:ok, :gone} = gone(pid |> String.split() |> hd())

    assert {:ok, %{state: "running", owner: "web-main", keep: true}} =
             start(c, "web-a", "web", "box", keep: true)
  end

  # Send and wait are not in the models: a send's pid check is the end's, and a wait only reads.
  for host <- ["test", "box"] do
    test "Send, Wait: on #{host}, input from the owner or its parent reaches the terminal, and a wait finds its line",
         c do
      assert {:ok, _} = start(c, "web-a", "repl", unquote(host), script: "echo")
      assert {:ok, {:line, "up", 3}} = Services.wait(c.services, "repl", {:line, "^up$"}, 5_000)
      assert {:ok, :sent} = Services.send(c.services, "web-a", "repl", "one\n")
      assert {:ok, :sent} = Services.send(c.services, "web-main", "repl", "it's two\n")

      assert {:refused, :service_fixed_by_owner_or_parent} =
               Services.send(c.services, "web-b", "repl", "x\n")

      assert {:ok, {:line, "got it's two", 24}} =
               Services.wait(c.services, "repl", {:line, ~r/two/, 3}, 5_000)

      assert {:unknown, :timeout} = Services.wait(c.services, "repl", {:line, "three", 24}, 300)
      assert {:ok, _} = Services.stop(c.services, "web-a", "repl")
      assert {:refused, {:state, "ended"}} = Services.send(c.services, "web-a", "repl", "x\n")
    end
  end

  test "Send, Wait: the exit ends a wait, after a last read of the log; a program not the row's gets no input",
       c do
    assert {:ok, %{pid: pid}} = start(c, "web-a", "db", "box")
    # The stand-in reads one line, then exits.
    assert {:ok, :sent} = Services.send(c.services, "web-a", "db", "\n")
    assert {:ok, :exited} = Services.wait(c.services, "db", :exit, 5_000)
    assert {:ok, :exited} = Services.wait(c.services, "db", {:line, "never"}, 5_000)
    assert {:ok, {:line, "up in one", 10}} = Services.wait(c.services, "db", {:line, "up"}, 5_000)
    assert {:ok, :gone} = gone(pid)
    assert {:refused, :not_held} = Services.send(c.services, "web-a", "db", "x\n")
  end

  test "Send, Wait: a drop answers a send unknown and a wait dropped; bad input is refused", c do
    assert {:ok, _} = start(c, "web-a", "repl", "box", script: "echo")
    assert {:refused, :bad_input} = Services.send(c.services, "web-a", "repl", "a\0b")

    assert {:refused, {:bad_until, {:port, 0}}} =
             Services.wait(c.services, "repl", {:port, 0}, 100)

    assert {:refused, {:bad_pattern, "("}} = Services.wait(c.services, "repl", {:line, "("}, 100)
    File.write!(Path.join(c.dir, "down"), "")
    assert {:unknown, {:send, _}} = Services.send(c.services, "web-a", "repl", "x\n")
    assert {:unknown, :dropped} = Services.wait(c.services, "repl", {:line, "up"}, scaled(5_000))
    File.rm!(Path.join(c.dir, "down"))
    assert {:ok, _} = Services.stop(c.services, "web-a", "repl")
  end

  # F-888: a held wait looks, and comes back.
  test "Look: each look goes on from the last, and ends with the start it began with", c do
    look = &Services.look(c.services, "repl", &1, &2, scaled(5_000))
    assert look.(:exit, nil) == {:refused, {:no_service, "repl"}}
    assert {:ok, %{pid: pid}} = start(c, "web-a", "repl", "box", script: "echo")
    # The service has written its first line.
    assert {:ok, {:line, "up", 3}} = Services.wait(c.services, "repl", {:line, "^up$"}, 5_000)
    assert {:ok, {:line, "up", 3}} = look.({:line, "^up$"}, nil)

    assert {:open, %{pid: ^pid, log_from: 0, from: 3} = since} = look.({:line, "two"}, nil)
    assert {:open, exit} = look.(:exit, nil)
    assert {:open, ^exit} = look.(:exit, exit)
    assert look.({:line, "("}, nil) == {:refused, {:bad_pattern, "("}}

    File.write!(Path.join(c.dir, "down"), "")
    assert {:unknown, _} = look.({:line, "two"}, since)
    File.rm!(Path.join(c.dir, "down"))

    assert {:ok, :sent} = Services.send(c.services, "web-a", "repl", "two\n")
    met = fn -> with {:open, _} = open <- look.({:line, "two"}, since), do: {:not_yet, open} end
    assert {:ok, {:line, "got two", _}} = await(met)

    # Another start runs, so the one waited on has ended.
    assert {:ok, %{state: "running"}} = Services.restart(c.services, "web-a", "repl")
    assert look.(:exit, exit) == {:ok, :exited}
    assert look.({:line, "never"}, since) == {:ok, :exited}
    assert {:open, _} = look.(:exit, nil)
    assert {:ok, _} = Services.stop(c.services, "web-a", "repl")
    assert look.(:exit, nil) == {:ok, :exited}
  end

  test "Wait, Look: a pattern that reaches the match limit has no answer, and does not raise",
       c do
    assert {:ok, _} = start(c, "web-a", "repl", "box", script: "echo")
    long = String.duplicate("a", 200) <> "b"
    assert {:ok, :sent} = Services.send(c.services, "web-a", "repl", long <> "\n")
    slow = {:line, "^got (a|aa)+$"}
    unknown = {:unknown, {:pattern, :match_limit}}
    assert Services.wait(c.services, "repl", slow, scaled(5_000)) == unknown
    assert Services.look(c.services, "repl", slow, nil, scaled(5_000)) == unknown
    # Another pattern still reads that line.
    assert {:ok, {:line, "got aaa" <> _, _}} =
             Services.wait(c.services, "repl", {:line, "b$"}, scaled(5_000))

    assert {:ok, _} = Services.stop(c.services, "web-a", "repl")
  end

  test "Wait: a port that listens on the host ends a port wait", c do
    # A port free a moment ago; the service takes it.
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    assert {:ok, _} = start(c, "web-a", "web", "box", script: "listen", args: ["#{port}"])
    assert {:ok, {:port, ^port}} = Services.wait(c.services, "web", {:port, port}, 5_000)
    assert {:ok, _} = Services.stop(c.services, "web-a", "web")
  end

  test "Wait: a line wait looks from the current start's log offset, or from one the caller names",
       c do
    assert {:ok, %{log_from: 0}} = start(c, "web-a", "db", "box")
    File.write!(Path.join(c.wt, "a.txt"), "three\n")
    assert {:ok, %{log_from: 10}} = Services.restart(c.services, "web-a", "db")

    assert {:ok, {:line, "up in three", 22}} =
             Services.wait(c.services, "db", {:line, "up"}, 5_000)

    assert {:unknown, :timeout} = Services.wait(c.services, "db", {:line, "one"}, 300)

    assert {:ok, {:line, "up in one", 10}} =
             Services.wait(c.services, "db", {:line, "one", 0}, scaled(5_000))
  end

  test "Table (no property of its own): a file made before the forward's columns opens with them",
       c do
    path = Path.join(c.dir, "old.db")
    {:ok, db} = Exqlite.Sqlite3.open(path)

    old =
      "CREATE TABLE services (name TEXT PRIMARY KEY, host TEXT NOT NULL, project TEXT NOT NULL,
      copy TEXT NOT NULL, worktree TEXT NOT NULL, argv TEXT NOT NULL, env TEXT NOT NULL,
      owner TEXT, keep INTEGER NOT NULL, pid INTEGER, started TEXT, restarts INTEGER NOT NULL,
      state TEXT NOT NULL, start_until INTEGER, end_until INTEGER)"

    :ok = Exqlite.Sqlite3.execute(db, old)
    empty = Base.encode64(:erlang.term_to_binary([]))

    :ok =
      Exqlite.Sqlite3.execute(db, """
      INSERT INTO services VALUES ('db', 'box', 'web', 'w', '/wt', '#{empty}', '#{empty}', NULL,
        0, NULL, NULL, 0, 'ended', NULL, NULL)
      """)

    :ok = Exqlite.Sqlite3.close(db)
    assert {:ok, db} = Services.Table.open(path)

    assert %{state: "ended", log_from: nil, port: nil, fwd: nil, opens: 0} =
             Services.Table.get(db, "db")

    assert {:ok, ^db} = {Services.Table.open(path) |> elem(0), db}

    # F-978: a name this VM never saw, as a later build may store one.
    {bytes, name} = unseen([{"A", :later}], :later)
    sql = "UPDATE services SET env = '#{Base.encode64(bytes)}'"
    :ok = Exqlite.Sqlite3.execute(db, sql)
    assert %{env: [{"A", value}]} = Services.Table.get(db, "db")
    assert Atom.to_string(value) == name
  end

  defp listens?(port) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [], 1_000) do
      {:ok, socket} -> :gen_tcp.close(socket) || true
      _ -> false
    end
  end

  defp fwd_sock(c), do: held(c, "ws", "db", ".sock")

  defp fwd_pid(c), do: c |> held("ws", "db", ".pid") |> File.read!() |> String.split() |> hd()

  defp start_forwarded(c, opts \\ []) do
    {port, local} = {free_port(), free_port()}
    opts = Keyword.merge([forward: {port, local}, forward_timeout: scaled(2_000)], opts)
    {start(c, "web-a", "db", "box", opts), port, local}
  end

  test "ForwardEarly, OpenByPort: the forward is held once the service runs, and the start answers once its own ssh holds the local port",
       c do
    assert {{:ok, row}, port, local} = start_forwarded(c)
    assert %{state: "running", port: ^port, local: ^local, fwd: "open", opens: 1} = row
    assert {:ok, "after\n"} = read_when(Path.join(c.dir, "fwd-saw"), "after\n")
    assert listens?(local)
    assert {:ok, %{state: "ended"}} = Services.stop(c.services, "web-a", "db")
    refute listens?(local)

    assert {:refused, {:bad_forward, {80, 81}}} =
             start(c, "web-a", "web", "test", forward: {80, 81})
  end

  test "OpenByPort, FailKeepsService: a forward whose ssh does not hold the port, or exits, fails and ends the service",
       c do
    # Another program holds the local port; the stand-in runs and holds none.
    {:ok, other} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, local} = :inet.port(other)
    File.write!(Path.join(c.dir, "no-forward"), "")
    port = free_port()

    assert {:refused, {:forward, :not_open}} =
             start(c, "web-a", "db", "box",
               forward: {port, local},
               forward_timeout: @subject_forward_open
             )

    assert %{state: "ended", fwd: "failed", owner: nil} = row(c, "db")
    refute File.exists?(fwd_sock(c))
    # Without the file, its nc cannot bind the port and exits, as ssh with ExitOnForwardFailure.
    File.rm!(Path.join(c.dir, "no-forward"))

    assert {:refused, {:forward, :exited}} =
             start(c, "web-a", "db", "box",
               forward: {port, local},
               forward_timeout: scaled(2_000)
             )

    assert %{state: "ended", fwd: "failed"} = row(c, "db")
    {:ok, pid} = File.read(held(c, "box", "db", ".pid"))
    assert {:ok, :gone} = gone(pid |> String.split() |> hd())
    :gen_tcp.close(other)
  end

  test "a service never starts in a numbered copy (F-923)", c do
    opts = [host: "box", project: "p", copy: "+copy-1", worktree: "/nowhere"]
    answer = Services.start(c.services, "web-a", "db", ["/bin/true"], opts)
    assert answer == {:refused, {:numbered_copy, "+copy-1"}}
  end

  test "a name is a file name on the host: 1 to 64 letters, digits, - or _, checked before anything starts",
       c do
    for name <- ["", "../db", "a b", "db.x", String.duplicate("a", 65), 5] do
      assert {:refused, {:name, ^name}} = start(c, "web-a", name, "test")
    end

    assert Services.list(c.services) == []
    assert {:ok, %{state: "running"}} = start(c, "web-a", String.duplicate("a", 64), "test")
  end

  test "a socket is named by the name's key, whatever the name; the name stays in the row and the log",
       c do
    long = String.duplicate("a", 64)

    for name <- ["db", long] do
      assert {:ok, %{name: ^name}} = start(c, "web-a", name, "box")
      key = Services.socket_key(name)
      assert key =~ ~r/\A[0-9a-f]{16}\z/
      assert File.exists?(held(c, "box", name, ".sock"))
      refute File.exists?(Path.join([c.dir, "box", "services", name <> ".sock"]))
      assert {:ok, "up in one\n"} = log(c, "box", name)
    end

    assert Services.socket_key("db") != Services.socket_key(long)
  end

  test "the longest allowed name starts under the longest host directory a socket fits, and a longer directory is refused",
       c do
    name = String.duplicate("n", 64)
    # `<dir>/services/<key>.sock` is 103 bytes, the most `Holder` allows, at 72 bytes of `dir`.
    # Named by the name, it would be 151 (72 + `/services/` + 64 + `.sock`).
    fits = host_dir(c, "fits", 72)
    too_long = host_dir(c, "too-long", 73)
    assert byte_size(Path.join([fits, "services", name <> ".sock"])) > 103

    on_fits = services_in(c, :fits, fits)
    on_too_long = services_in(c, :too_long, too_long)
    where = [host: "test", project: "web", start_timeout: scaled(2_000), worktree: c.wt]
    argv = [c.bash, Path.join(c.dir, "svc")]

    assert {:ok, %{state: "running", name: ^name}} =
             Services.start(on_fits, "web-a", name, argv, [copy: "fits"] ++ where)

    sock = Path.join([fits, "services", Services.socket_key(name) <> ".sock"])
    assert byte_size(sock) == 103
    assert File.exists?(sock)

    assert {:refused, {:start, {:socket_path_too_long, path}}} =
             Services.start(on_too_long, "web-a", name, argv, [copy: "too-long"] ++ where)

    assert byte_size(path) == 104
    assert %{state: "refused"} = Enum.find(Services.list(on_too_long), &(&1.name == name))
  end

  # A host directory of exactly `size` bytes inside the test's own.
  defp host_dir(c, label, size) do
    pad = size - byte_size(c.dir) - 1 - byte_size(label) - 1
    assert pad >= 0, "the test's directory #{c.dir} leaves no room for a #{size}-byte directory"
    dir = Path.join([c.dir, String.duplicate("d", pad) <> "-" <> label])
    assert byte_size(dir) == size
    dir
  end

  # A second `Services` of this test, on the one host `test` at `dir`.
  defp services_in(c, id, dir) do
    hosts = %{"test" => %{programs: programs(), dir: dir}}
    opts = Keyword.merge(c.opts, hosts: hosts, dir: Path.join(c.dir, "services-#{id}"))
    start_supervised!(Supervisor.child_spec({Services, opts}, id: id))
  end

  test "a local port another live forward holds is refused, naming its service, before anything starts",
       c do
    assert {{:ok, _}, _port, local} = start_forwarded(c)
    other = free_port()

    assert {:refused, {:local_taken, "db"}} =
             start(c, "web-a", "web", "box", forward: {other, local})

    assert row(c, "web") == nil
    assert {:ok, %{state: "ended"}} = Services.stop(c.services, "web-a", "db")
    assert {:ok, %{local: ^local}} = start(c, "web-a", "web", "box", forward: {other, local})
  end

  test "a timeout bounds the whole start, the forward's wait included", c do
    File.write!(Path.join(c.dir, "no-forward"), "")
    {port, local} = {free_port(), free_port()}
    from = System.monotonic_time(:millisecond)

    assert {:refused, {:forward, :not_open}} =
             start(c, "web-a", "db", "box",
               forward: {port, local},
               forward_timeout: scaled(60_000),
               timeout: scaled(4_000)
             )

    assert System.monotonic_time(:millisecond) - from < scaled(15_000)
    assert %{state: "ended", fwd: "failed"} = row(c, "db")
  end

  test "ServiceEndFirst: an end ends the forward first, and is done once both sockets read dead",
       c do
    {port, local} = {free_port(), free_port()}

    assert {:ok, %{pid: pid}} =
             start(c, "web-a", "db", "box",
               script: "watch",
               args: ["#{local}"],
               forward: {port, local}
             )

    assert {:ok, _} = log(c, "box", "db")
    assert {:ok, %{state: "ended"}} = Services.stop(c.services, "web-a", "db")
    assert {:ok, "dead\n"} = read_when(Path.join(c.dir, "at-term"), "dead\n")
    refute File.exists?(fwd_sock(c))
    assert {:ok, :gone} = gone(pid)
  end

  test "ForwardReopened once per Key: a lost forward reopens once per claimed state; a failed reopen stays failed until the next start",
       c do
    assert {{:ok, %{pid: pid, started: started}}, _port, local} = start_forwarded(c)
    claim = %{pid: pid, started: started, opens: 1}
    assert {:refused, :forward_live} = Services.reopen(c.services, "db", claim)

    lose = fn ->
      kill(fwd_pid(c))
      await(fn -> if File.exists?(fwd_sock(c)), do: :live, else: {:ok, :dead} end)
    end

    assert {:ok, :dead} = lose.()
    assert {:ok, %{fwd: "open", opens: 2}} = Services.reopen(c.services, "db", claim)
    assert listens?(local)
    assert {:ok, :dead} = lose.()
    assert {:refused, {:changed, _}} = Services.reopen(c.services, "db", claim)
    File.write!(Path.join(c.dir, "down"), "")
    claim = %{claim | opens: 2}
    assert {:refused, {:forward, :exited}} = Services.reopen(c.services, "db", claim)
    assert %{state: "running", fwd: "failed", pid: ^pid} = row(c, "db")
    assert {:refused, {:changed, _}} = Services.reopen(c.services, "db", claim)
    File.rm!(Path.join(c.dir, "down"))
    assert {:ok, %{fwd: "open", opens: 1}} = Services.restart(c.services, "web-a", "db")
    assert {:refused, {:changed, _}} = Services.reopen(c.services, "db", %{claim | opens: 1})
  end

  describe "a busy store (F-469)" do
    # Another connection holds the services file's write lock past `Store.busy_bound/0`: a cue's
    # settle and an interval's tick are skipped and counted, `Services` lives on, a call answers
    # `store_busy`, and the next cue settles as usual.
    test "a cue's settle and a tick are skipped, a call answers store_busy, the next cue settles",
         c do
      stop_supervised!(Services)
      c = %{c | services: start_supervised!({Services, c.opts ++ [interval: 60_000]})}
      pid = c.services
      # An end the connection cut: the row stays `ending`, which a settle writes ended.
      assert {:ok, %{pid: service}} = start(c, "web-a", "db", "box")
      File.write!(Path.join(c.dir, "down"), "")

      assert {:unknown, {:end, _}} =
               Services.stop(c.services, "web-a", "db", timeout: @subject_stop)

      # A settle reads the process right after its signal, and writes only when that finds it dead.
      {_, 0} = System.cmd(program!(:kill), ["-KILL", "#{service}"])
      assert {:ok, :gone} = gone(service)
      File.rm!(Path.join(c.dir, "down"))

      {:ok, held} =
        await(fn -> CodingAgentFramework.Store.hold(Path.join(c.opts[:dir], "services.db")) end)

      skips =
        skips_of(pid, "Services", fn ->
          Services.cue(pid, %{topic: :host})
          assert %{busy: %{skipped: 1, streak: 1}} = :sys.get_state(pid, scaled(30_000))
          send(pid, :tick)
          assert %{busy: %{skipped: 2, streak: 2}} = :sys.get_state(pid, scaled(30_000))
        end)

      assert skips == 1
      assert {:unknown, :store_busy} = start(c, "web-a", "cache", "test")

      :ok = CodingAgentFramework.Store.let_go(held)
      Services.cue(pid, %{topic: :host})
      assert %{busy: %{skipped: 2, streak: 0}} = :sys.get_state(pid, scaled(30_000))
      assert Process.alive?(pid)
      # A read of the host may be late on a loaded one, so the next cue settles too.
      ended = fn ->
        Services.cue(pid, %{topic: :host})
        with %{state: "ended"} = row <- row(c, "db"), do: {:ok, row}
      end

      assert {:ok, _} = await(ended, scaled(10_000))
    end
  end
end
