defmodule CodingAgentFramework.RemoteHostTest do
  # The tree's jobs on another host its config declares, whose programs `Hosts` finds when work
  # goes there (Host.tla, F-280). No remote machine: the host's ssh is a stand-in that drops
  # ssh's own arguments and runs the command here with the host's own PATH, a directory of
  # links the test adds to and removes from; while the test's `down` file exists, it exits 255
  # as ssh does for a host it cannot reach. As a non-interactive ssh does, it starts the command
  # with an empty `LANG` and no `LC_*`, in the `C` locale (F-332).
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  @subject_start_timeout 2_000

  alias CodingAgentFramework.{Config, Copies, Host, Hosts, Jobs, Programs, Runs, Scheduler, Shell}

  # A test tagged `:app_shape` declares the host as an embedding app does (F-303): its programs
  # only on the PATH its `env` names, none on the PATH ssh gives, and an empty `Programs` beside
  # it, which the tree does not read: `Hosts` finds the programs at each placement.
  setup c do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {_, 0} = System.cmd(program!(:git), ["-C", repo, "init", "-q"], env: git)
    File.write!(Path.join(repo, "a.txt"), "one\n")

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for name <- Hosts.needs(Host.local("x", "/bin/kill")),
        do: link(bin, Atom.to_string(name), program!(name))

    # `Programs.find/3` names the kernel with `uname -s`, which coreutils has beside kill.
    link(bin, "uname", Path.join(Path.dirname(program!(:kill)), "uname"))

    # The app's commands name `cat` bare: it is found on the entry's PATH, as `mix` is there.
    if c[:app_shape], do: link(bin, "cat", program!(:cat))
    ssh_path = if c[:app_shape], do: Path.join(dir, "empty"), else: bin
    File.mkdir_p!(ssh_path)

    File.write!(Path.join(dir, "ssh"), """
    #!#{program!(:bash)}
    [ -e "#{dir}/down" ] && exit 255
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    unset LC_ALL LC_CTYPE LC_MESSAGES LC_COLLATE
    LANG= PATH="#{ssh_path}" exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(Path.join(dir, "ssh"), 0o755)
    mac = Host.ssh("mac", Path.join(dir, "ssh"), "mac", program!(:kill))
    programs = Map.drop(programs().paths, [:gh, :ssh, :ssh_keygen])
    entry = %{host: mac, dir: Path.join(dir, "mac")}

    entry =
      if c[:app_shape] do
        {:ok, empty} = Programs.new(mac, %{})
        Map.merge(entry, %{env: [{"PATH", bin}], programs: empty})
      else
        entry
      end

    {:ok, config} =
      Config.new(
        home: Path.join(dir, "home"),
        instance: "remote-#{System.unique_integer([:positive])}",
        programs: programs,
        env: %{path: "/nonexistent"},
        user: user(),
        agents: false,
        # Project `app`: its checkout's folder names its tree in each copy (F-615).
        projects: %{"app" => %{origin: repo, trunk: "main", dir: "app_alpha"}},
        hosts: %{"mac" => entry},
        # The workstation's one heavy slot, and two on the other host (F-292).
        resources: %{"seat" => 4, "slot" => 1, {"slot", "mac"} => 2},
        pressure: calm_pressure(dir)
      )

    File.mkdir_p!(config.home)
    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))
    {:ok, units} = CodingAgentFramework.job_units(config, :heavy, "app")
    lease = %{class: :heavy, module: "app", units: units}

    %{dir: dir, bin: bin, repo: repo, jobs: parts.jobs, scheduler: parts.scheduler, lease: lease}
    |> Map.merge(%{hosts: parts.hosts, mac: mac, config: config, keys: Map.keys(parts)})
  end

  defp link(bin, name, target), do: File.ln_s!(target, Path.join(bin, name))

  defp run(c, id, host \\ "mac", argv \\ [program!(:cat), "a.txt"]) do
    # A copy of its own each, so two jobs at once never wait on one copy's turn.
    where = %{host: host, project: "app", name: "app-" <> id}
    # A held job's bound covers the test's work while it waits on the gate, which load
    # lengthens (F-320). The start's bound stays: NotPlacedAway measures it.
    opts = [timeout: scaled(10_000), start_timeout: @subject_start_timeout, lease: c.lease]
    Jobs.run(c.jobs, id, where, c.repo, argv, opts)
  end

  test "a job runs on a host whose programs are found when it is placed", c do
    assert {:ok, %{exit: 0, log: "one\n"}} = run(c, "j1")
  end

  # F-332: `wc -m` counts characters in the locale it runs in: one for `ü` in UTF-8, two (its
  # bytes) in `C`.
  @probe ~S(printf '[%s] [%s] ' "$LC_ALL" "$LANG"; printf 'ü' | "$0" -m)

  test "UTF-8 locale: a job on a host runs in its locale though ssh gives an empty LANG", c do
    # The stand-in is a non-interactive ssh: a command sent with no locale runs in `C`.
    bare = %{c.mac | locale: nil}
    [sh | args] = [program!(:sh), "-c", @probe, program!(:wc)]

    assert {:ok, %{status: 0, output: "[] [] 2\n"}} =
             Shell.run(bare, sh, args, timeout: scaled(5_000))

    assert {:ok, %{exit: 0, log: "[C.UTF-8] [C.UTF-8] 1\n"}} = run(c, "j1", "mac", [sh | args])
  end

  test "StartsOnCheckout: a job runs in a git checkout of the worktree, its edits on top", c do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    git = program!(:git)
    in_repo = fn args -> {_, 0} = System.cmd(git, ["-C", c.repo | args], env: env) end
    in_repo.(["add", "a.txt"])
    in_repo.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"])
    File.write!(Path.join(c.repo, "a.txt"), "two\n")
    File.write!(Path.join(c.repo, "u.txt"), "u\n")
    {head, 0} = System.cmd(git, ["-C", c.repo, "rev-parse", "HEAD"], env: env)
    {status, 0} = System.cmd(git, ["-C", c.repo, "status", "--porcelain"], env: env)
    assert status == " M a.txt\n?? u.txt\n"

    command = "#{git} rev-parse HEAD && #{git} status --porcelain"
    assert {:ok, %{exit: 0, log: log}} = run(c, "j1", "mac", [program!(:sh), "-c", command])
    assert log == head <> status
  end

  test "StartsOnCheckout: a job runs in a copy with the worktree's index, staged apart (F-343)",
       c do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    git = program!(:git)
    in_repo = fn args -> {_, 0} = System.cmd(git, ["-C", c.repo | args], env: env) end
    File.write!(Path.join(c.repo, "b.txt"), "b\n")
    in_repo.(["add", "a.txt", "b.txt"])
    in_repo.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"])
    File.write!(Path.join(c.repo, "a.txt"), "staged\n")
    in_repo.(["add", "a.txt"])
    File.write!(Path.join(c.repo, "b.txt"), "unstaged\n")
    {status, 0} = System.cmd(git, ["-C", c.repo, "status", "--porcelain"], env: env)
    assert status == "M  a.txt\n M b.txt\n"
    {cached, 0} = System.cmd(git, ["-C", c.repo, "diff", "--cached"], env: env)

    # The job's git reads the test's config too, so the diffs compare as written.
    command =
      "export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1; " <>
        "#{git} status --porcelain && #{git} diff --cached"

    assert {:ok, %{exit: 0, log: log}} = run(c, "j1", "mac", [program!(:sh), "-c", command])
    assert log == status <> cached
  end

  @tag :app_shape
  test "a job on a host declared as an app declares it runs with the programs found there", c do
    # The stand-in's ssh PATH has no program: each is found on the entry's `env` PATH.
    assert {:ok, %{exit: 0, log: "one\n"}} = run(c, "j1", "mac", ["cat", "a.txt"])
    assert %{"mac" => %{state: :ready}} = Hosts.states(c.hosts)
  end

  # F-368: only a pool host has a beat, so a config without one starts what it started before.
  test "a host without pool: true has no beat in the tree, and the panel shows none", c do
    refute Enum.any?(c.keys, &match?({:beat, _}, &1))
    assert {:ok, %{hosts: hosts}} = CodingAgentFramework.holds(c.config.instance)
    refute Enum.any?(Map.values(hosts), &is_map_key(&1, :pool))
    refute File.exists?(Config.path(c.config, "parts/hosts"))
  end

  test "a pool host has its beat beside Hosts, and the panel shows its beat (F-368)", c do
    # `mac`'s dir is the test's, outside caf's home, so it is reached as the test's own user;
    # `box` is reached as caf, its dir in caf's home (F-375). Neither is placed on here.
    {:ssh, ssh, "mac"} = c.mac.reach
    # On Linux a beat reads the load with `cat`: without it `mac` would have no beat.
    link(c.bin, "cat", program!(:cat))

    box = %{
      host: Host.ssh("box", ssh, "box", program!(:kill)),
      dir: "/var/lib/caf/caf",
      pool: true
    }

    entry = %{
      host: %{c.mac | reach: {:ssh, ssh, "me@mac"}},
      dir: Path.join(c.dir, "mac"),
      pool: true
    }

    fields = [
      home: Path.join(c.dir, "pool-home"),
      instance: "pool-#{System.unique_integer([:positive])}",
      programs: c.config.programs,
      env: %{path: "/nonexistent"},
      user: user(),
      agents: false,
      hosts: %{"mac" => entry, "box" => box},
      pool: %{revision: "abc"},
      # A pool host's room is the pool's: the tree's slot on mac is no resource here (F-624).
      resources: Map.delete(c.config.resources, {"slot", "mac"}),
      pressure: c.config.pressure
    ]

    {:ok, config} = Config.new(fields)

    File.mkdir_p!(config.home)

    parts =
      CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}, id: :pool))

    assert is_pid(parts[{:beat, "mac"}]) and is_pid(parts[{:beat, "box"}])

    assert {:ok, %{hosts: %{"mac" => %{pool: pool}, "box" => %{pool: caf_pool}}}} =
             CodingAgentFramework.holds(config.instance)

    assert pool.state in [:none, :fresh] and caf_pool.state in [:none, :fresh]
    assert {:ok, %{host: %{reach: {:ssh, _, "caf@box"}}}} = Hosts.beat_of(parts[:hosts], "box")
    assert {:ok, %{host: %{reach: {:ssh, _, "me@mac"}}}} = Hosts.beat_of(parts[:hosts], "mac")

    # The tree's Scheduler grants from the beats (F-370): no host here runs the revision "abc", so
    # once both beats are in, no member can take a pool request (F-635). Before that it would wait.
    fresh = fn ->
      {:ok, %{hosts: hosts}} = CodingAgentFramework.holds(config.instance)
      states = for name <- ["box", "mac"], do: hosts[name].pool.state
      if states == [:fresh, :fresh], do: {:ok, states}, else: {:not_yet, states}
    end

    assert {:ok, _} = await(fresh, scaled(30_000))

    ask = %{id: "p1", class: :heavy, module: "m", units: %{}, holder: {"job", "p1"}}

    assert {:refused, {:no_member, [{"box", {:vetoed, box}}, {"mac", {:vetoed, mac}}]}} =
             Scheduler.request(parts[:scheduler], Map.merge(ask, %{where: :pool, needs: %{}}))

    assert [{:revision, _, "abc"} | _] = box
    assert [{:revision, _, "abc"} | _] = mac

    # A request naming the pool host is refused.

    assert {:refused, {:pool_host, "mac"}} =
             Scheduler.request(
               parts[:scheduler],
               %{ask | id: "p2", units: %{"slot" => 1}} |> Map.put(:where, %{host: "mac"})
             )

    # A pool host needs the revision its hosts should run.
    assert Config.new(Keyword.delete(fields, :pool)) == {:refused, {:bad, :pool, :revision}}
  end

  test "an entry of empty programs, read as it is outside the tree, refuses with 2 elements" do
    # The refusal the tree never gives for a host of its `hosts:` (F-303): only a part started
    # outside the tree with such an entry reads it.
    {:ok, empty} = Programs.new(Host.ssh("mac", "/bin/ssh", "mac", "/bin/kill"), %{})
    config = %{hosts: %{"mac" => %{programs: empty, dir: "/caf"}}, copies: nil}
    where = %{host: "mac", project: "app", copy: "w", kind: "jobs", name: "j", run: "j"}

    assert {:refused, {:no_program, [:dtach, :sh, :env, :rm]}} =
             Copies.Held.context(config, where, 1_000, :place)
  end

  test "MissingOnlyLacking: a host missing a program refuses the job at once, naming it", c do
    File.rm!(Path.join(c.bin, "dtach"))
    assert {:refused, {:no_program, "mac", [:dtach]}} = run(c, "j1")
    # Refused before its row and its lease: nothing ran, nothing waits.
    assert Jobs.rows(c.jobs) == []

    link(c.bin, "dtach", program!(:dtach))
    assert {:ok, %{exit: 0}} = run(c, "j2")
  end

  test "NotPlacedAway: a host away refuses the job within the start's bound, then joins", c do
    File.write!(Path.join(c.dir, "down"), "")
    begun = System.monotonic_time(:millisecond)
    assert {:refused, {:host_away, "mac"}} = run(c, "j1")
    assert System.monotonic_time(:millisecond) - begun < 2_000
    assert Jobs.rows(c.jobs) == []
    # HostSlots.tla's AwayRefusedAtOnce: it never asked for a slot.
    assert Scheduler.leases(c.scheduler) == []

    File.rm!(Path.join(c.dir, "down"))
    assert {:ok, %{exit: 0}} = run(c, "j2")
  end

  test "HostSlots: two heavy runs on a two-slot host run while a third queues, and the workstation's slot is its own",
       c do
    ids = ~w(m1 m2)
    gate = &Path.join(c.dir, "gate-" <> &1)
    waiting = &Path.join(c.dir, "waiting-" <> &1)
    for id <- ids, do: {_, 0} = System.cmd(program!(:mkfifo), [gate.(id)])

    # F-333: each held job opens its own gate before it says it waits, then reads one line. A
    # FIFO's write reaches only the readers open at that moment, so a job that opened a shared
    # gate after the test's one write waited until its timeout; two jobs reading one pipe also
    # split its bytes, as `read` takes one at a time. Opened read-write, the open does not wait
    # for a writer, and the line stays in the pipe until the job reads it.
    held = fn id ->
      line = "exec 3<>'#{gate.(id)}'; : > '#{waiting.(id)}'; read -r go <&3 && echo \"$go\""
      [program!(:bash), "-c", line]
    end

    runs = for id <- ids, do: Task.async(fn -> run(c, id, "mac", held.(id)) end)

    # The setup (each lease, copy and start) has this bound of its own; the job's timeout, kept
    # on the host from its wrapper's start, covers only its run.
    held? = fn ->
      leases =
        for %{released_at: nil, units: %{"slot@mac" => 1}} = l <- Scheduler.leases(c.scheduler),
            do: l

      case {leases, Enum.filter(ids, &File.exists?(waiting.(&1)))} do
        {[_, _] = two, ^ids} -> {:ok, two}
        other -> {:held, other}
      end
    end

    assert {:ok, _} = await(held?, scaled(10_000))

    third = %{
      id: "m3",
      class: :heavy,
      module: "app",
      units: %{"slot" => 1},
      holder: {"job", "m3"},
      where: %{host: "mac"},
      wait: scaled(60_000)
    }

    assert {:queued, %{position: 1}} = Scheduler.request(c.scheduler, third)

    # The workstation's single slot is free: a job there runs at once.
    assert {:ok, %{exit: 0, log: "one\n"}} = run(c, "w1", "ws")

    for id <- ids, do: File.write!(gate.(id), "go\n")

    for t <- runs,
        do: assert({:ok, %{exit: 0, log: "go\n"}} = Task.await(t, scaled(20_000)))

    assert_receive {:lease, "m3", {:ok, %{units: %{"slot@mac" => 1}}}}, scaled(10_000)
  end

  describe "an agent's heavy command on the other host (F-296, RemoteRun.tla)" do
    # The wrapper and its plug as the tree serves them, on the tree's `Jobs` and `Scheduler`:
    # `mix test` is placed on the other host, `make` stays on the workstation. The agent works
    # in the test's repository.
    setup c do
      secret = runs_secret()

      heavy = [
        %{match: ~r/^mix test\b/, class: :heavy, host: "mac"},
        %{match: ~r/^make\b/, class: :heavy}
      ]

      {:ok, runs} = Runs.new(Path.join(c.dir, "runs"), programs(), heavy)

      opts = [
        scheduler: fn -> c.scheduler end,
        units: fn class, _agent, _place -> {:ok, Map.fetch!(%{heavy: %{"slot" => 1}}, class)} end,
        secret: secret,
        host: "ws",
        policy: runs,
        jobs: fn -> c.jobs end,
        where: fn "fix-1", _cwd -> {:ok, %{project: "app", name: "fix-1", worktree: c.repo}} end,
        away: 1_000,
        poll: 50,
        beat: 200
      ]

      server =
        start_supervised!(
          {Bandit, plug: {Runs.Plug, opts}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      :ok = Runs.prepare(runs, programs(), port, secret)
      %{runs: runs}
    end

    # The call as Claude Code runs it once the policy rewrote it, in `cwd`, its output and its
    # errors kept apart.
    defp wrapped(c, id, command, cwd) do
      pre = Runs.pre_tool_use(c.runs, nil)
      event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: id}

      {:allow, updated_input: %{"command" => line}} =
        pre.(Map.put(event, :tool_input, %{"command" => command}))

      {out, err} = {Path.join(c.dir, id <> ".out"), Path.join(c.dir, id <> ".err")}
      sh = "cd '#{cwd}' && #{line} > '#{out}' 2> '#{err}'"

      run = fn ->
        {:ok, %{status: status}} =
          Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(40_000))

        {status, File.read!(out), File.read!(err)}
      end

      %{line: line, out: out, err: err, run: run}
    end

    # F-338: a wrapper's first line on its output waits on the copy's sync, the lease, the job's
    # start and a log poll over the stand-in's ssh, which load lengthens. The wrapper says
    # `started` once the job's row reads it running: that wait has the setup's bound, as
    # HostSlots' has, and the line after it the command's alone.
    defp begun(w, id) do
      started = "caf-run: started on mac (job run-#{id})\n"
      assert {:ok, ^started} = read_when(w.err, started, scaled(10_000))
      assert {:ok, "begun\n"} = read_when(w.out, "begun\n", scaled(2_000))
    end

    defp job_lease(c, id) do
      Enum.find(Scheduler.leases(c.scheduler), &(&1.holder == {"job", id}))
    end

    test "its output and exit status come back, from its directory in the agent's copy", c do
      sub = Path.join(c.repo, "sub")
      File.mkdir_p!(sub)
      File.write!(Path.join(sub, "b.txt"), "two\n")
      cat = program!(:cat)

      command =
        "mix test 2>/dev/null; #{cat} b.txt; echo err >&2; #{cat} ../a.txt; printf tail; mix test >/dev/null; exit 3"

      # The stand-in host has no `mix`: its complaint is the command's own.
      w = wrapped(c, "toolu_r1", command, sub)
      assert w.line =~ ~r/caf-run' --host 'mac' heavy 'toolu_r1' 'fix-1' -- /

      assert {3, out, err} = w.run.()
      assert out =~ ~r/\Atwo\nerr\none\ntail.*mix.*\n\z/s
      assert err == "caf-run: started on mac (job run-toolu_r1)\n"

      # The job held the other host's slot, its row the holder, and its end released it.
      assert %{units: %{"slot@mac" => 1}} = job_lease(c, "run-toolu_r1")
      assert {:ok, _} = await(fn -> released(c, "run-toolu_r1") end, scaled(10_000))
    end

    test "fresh_copy has the next run build from nothing", c do
      fresh = &CodingAgentFramework.fresh_copy(c.config.instance, &1, "app", nil)
      assert fresh.("mac") == {:refused, :no_copy}
      assert {:refused, {:no_host, "none"}} = fresh.("none")

      keeps = "mix test 2>/dev/null; if [ -e built ]; then echo old; else echo new; fi; : > built"
      run = &wrapped(c, &1, keeps, c.repo).run.()
      assert {0, "new\n", _} = run.("toolu_f1")
      assert {0, "old\n", _} = run.("toolu_f2")
      assert {:ok, _} = await(fn -> released(c, "run-toolu_f2") end, scaled(10_000))
      assert {:ok, "+copy-1"} = await(fn -> fresh.("mac") end, scaled(10_000))
      assert {0, "new\n", _} = run.("toolu_f3")
    end

    @tag :app_shape
    test "on a host declared as an app declares it, it runs with the programs found there", c do
      w = wrapped(c, "toolu_a1", "mix test >/dev/null 2>&1; cat a.txt; exit 5", c.repo)
      assert w.line =~ "--host 'mac'"
      assert {5, "one\n", "caf-run: started on mac (job run-toolu_a1)\n"} = w.run.()
      assert {:ok, %{state: "exited", code: 5}} = Jobs.row(c.jobs, "run-toolu_a1")
    end

    test "a failing command's status comes back, after its last line", c do
      w = wrapped(c, "toolu_r2", "mix test; echo failed; printf 'no newline'; exit 1", c.repo)
      assert {1, out, _err} = w.run.()
      assert out =~ ~r/\n?failed\nno newline\z/
    end

    test "the host away mid-run ends it 69 at once, and its slot is freed once its end is read",
         c do
      gate = Path.join(c.dir, "gate")
      {_, 0} = System.cmd(program!(:mkfifo), [gate])

      w =
        wrapped(
          c,
          "toolu_r3",
          "mix test 2>/dev/null; echo begun; #{program!(:cat)} '#{gate}'",
          c.repo
        )

      task = Task.async(w.run)
      begun(w, "toolu_r3")

      File.write!(Path.join(c.dir, "down"), "")
      assert {69, "begun\n", err} = Task.await(task, scaled(20_000))
      assert err =~ "caf-run: the run on mac has no end (host_away); its job may still run there"

      # The job may still run there: its slot is held until its end is read (NoRunUnleased).
      assert %{released_at: nil} = job_lease(c, "run-toolu_r3")

      # Nobody reads it any more: once the host is back, it is ended there (F-308), and its
      # gate is never written.
      File.rm!(Path.join(c.dir, "down"))
      assert {:ok, _} = await(fn -> settled(c, "run-toolu_r3") end, scaled(15_000))
      assert {:ok, %{state: "canceled", cancel: "asked"}} = Jobs.row(c.jobs, "run-toolu_r3")
    end

    # F-308: the wrapper as Claude Code runs it, in a process group of its own, so the test can
    # end it whole (as Ctrl-C or Claude Code's timeout does): the shell, curl and its reader.
    defp grouped(c, w, cwd) do
      pid = Path.join(c.dir, Path.basename(w.out) <> ".pid")

      sh =
        "cd '#{cwd}' || exit 1; set -m; #{w.line} > '#{w.out}' 2> '#{w.err}' & echo $! > '#{pid}'; wait $!"

      task =
        Task.async(fn ->
          {:ok, %{status: status}} =
            Shell.run(host(), program!(:bash), ["-c", sh], timeout: scaled(40_000))

          status
        end)

      {task, pid}
    end

    defp whole_line(path) do
      case File.read(path) do
        {:ok, text} ->
          if String.ends_with?(text, "\n"), do: {:ok, String.trim(text)}, else: :short

        other ->
          other
      end
    end

    test "the wrapper gone after its job started ends the job on the host and frees its slot",
         c do
      gate = Path.join(c.dir, "gate")
      after_gate = Path.join(c.dir, "after")
      {_, 0} = System.cmd(program!(:mkfifo), [gate])
      cat = program!(:cat)
      command = "mix test 2>/dev/null; echo begun; #{cat} '#{gate}'; echo after > '#{after_gate}'"
      w = wrapped(c, "toolu_g1", command, c.repo)
      {task, pid} = grouped(c, w, c.repo)
      begun(w, "toolu_g1")
      assert {:ok, group} = await(fn -> whole_line(pid) end)

      {:ok, %{status: 0}} =
        Shell.run(host(), program!(:kill), ["-KILL", "--", "-" <> group], timeout: scaled(5_000))

      assert Task.await(task, scaled(20_000)) == 128 + 9

      # Ended on the host, not run to its end: its row reads canceled, its slot is freed, and
      # nothing after its gate ran.
      assert {:ok, _} = await(fn -> settled(c, "run-toolu_g1") end, scaled(15_000))
      assert {:ok, %{state: "canceled", code: nil}} = Jobs.row(c.jobs, "run-toolu_g1")
      refute File.exists?(after_gate)
      assert [%{id: "run-toolu_g1"}] = Jobs.rows(c.jobs)
      assert File.read!(w.err) == "caf-run: started on mac (job run-toolu_g1)\n"
    end

    # F-923: two runs of one worktree and commit, on a host with two slots.
    test "a rerun while the first job runs goes at once, in a copy of its own", c do
      gate = Path.join(c.dir, "gate")
      second = Path.join(c.dir, "second")
      {_, 0} = System.cmd(program!(:mkfifo), [gate])

      first =
        wrapped(
          c,
          "toolu_b1",
          "mix test 2>/dev/null; echo begun; #{program!(:cat)} '#{gate}'",
          c.repo
        )

      task = Task.async(first.run)
      begun(first, "toolu_b1")

      rerun = wrapped(c, "toolu_b2", "mix test 2>/dev/null; echo ran > '#{second}'", c.repo)
      assert {0, "", _} = rerun.run.()
      assert File.read!(second) == "ran\n"

      assert [
               %{id: "run-toolu_b1", state: "running", copy: "+copy-1"},
               %{id: "run-toolu_b2", state: "exited", copy: "+copy-2"}
             ] = Enum.sort_by(Jobs.rows(c.jobs), & &1.id)

      File.write!(gate, "go\n")
      assert {0, "begun\ngo\n", _} = Task.await(task, scaled(20_000))
    end

    test "a command with no host runs on the workstation as before", c do
      w = wrapped(c, "toolu_l1", "make --version >/dev/null 2>&1; echo here; exit 4", c.repo)
      refute w.line =~ "--host"
      assert {4, "here\n", ""} = w.run.()
      # The workstation's slot, held by the wrapper's own process, and no job.
      assert [%{units: %{"slot" => 1}, holder: {"run", _}}] = Scheduler.leases(c.scheduler)
      assert Jobs.rows(c.jobs) == []
    end
  end

  describe "the app's own heavy run, and hosts in order (F-304, RemotePlace.tla)" do
    # The plug as the tree serves it: no agent asks here, so a run is placed by its folder
    # (`Runs.folder/2`), the test's repository standing as project `app`'s checkout; and what
    # `Hosts` keeps of a host is read with no ssh (`Hosts.held/2`). `make` runs on the other
    # host alone; `mix test` there, else on the workstation.
    setup c do
      secret = runs_secret()

      heavy = [
        %{match: ~r/^mix test\b/, class: :heavy, host: ["mac", "ws"]},
        %{match: ~r/^make\b/, class: :heavy, host: "mac"}
      ]

      {:ok, runs} = Runs.new(Path.join(c.dir, "runs"), programs(), heavy)
      root = Path.join(c.dir, "worktrees")
      known = Runs.known(%{c.repo => "app"}, root, ["app"])

      opts = [
        scheduler: fn -> c.scheduler end,
        units: fn class, _agent, _place -> {:ok, Map.fetch!(%{heavy: %{"slot" => 1}}, class)} end,
        secret: secret,
        host: "ws",
        policy: runs,
        jobs: fn -> c.jobs end,
        where: fn _agent, cwd -> Runs.folder(known, cwd) end,
        held: &Hosts.held(c.hosts, &1),
        away: 1_000,
        poll: 50,
        beat: 200
      ]

      server =
        start_supervised!(
          {Bandit, plug: {Runs.Plug, opts}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      :ok = Runs.prepare(runs, programs(), port, secret)
      %{runs: runs, root: root}
    end

    # The wrapper as the app's lander calls it, with no agent: under the name `run-app`, on the
    # host its entry names first, in `cwd`.
    defp own(c, id, command, cwd, flags \\ "") do
      wrapper = "'#{Runs.wrapper(c.runs)}' --host 'mac' #{flags}"
      line = "#{wrapper} heavy '#{id}' 'run-app' -- '#{command}'"
      {out, err} = {Path.join(c.dir, id <> ".out"), Path.join(c.dir, id <> ".err")}
      sh = "cd '#{cwd}' && #{line} > '#{out}' 2> '#{err}'"

      {:ok, %{status: status}} =
        Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(40_000))

      {status, File.read!(out), File.read!(err)}
    end

    defp local_leases(c) do
      for %{units: %{"slot" => 1}, holder: {"run", _}} = l <- Scheduler.leases(c.scheduler),
          do: l
    end

    test "a run no agent asks for, from a project's checkout, runs on the other host", c do
      command = "make --version >/dev/null 2>&1; #{program!(:cat)} a.txt; exit 6"

      assert {6, "one\n", "caf-run: started on mac (job run-o1)\n"} =
               own(c, "o1", command, c.repo)

      assert [%{id: "run-o1", state: "exited", code: 6}] = Jobs.rows(c.jobs)
      assert local_leases(c) == []
    end

    test "from a worktree under the home it runs in that worktree's copy", c do
      tree = Path.join([c.root, "app", "fix-2"])
      File.mkdir_p!(tree)
      git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
      {_, 0} = System.cmd(program!(:git), ["-C", tree, "init", "-q"], env: git)
      File.write!(Path.join(tree, "b.txt"), "two\n")

      assert {0, "two\n", _} =
               own(c, "o2", "make -v >/dev/null 2>&1; #{program!(:cat)} b.txt", tree)

      assert [%{id: "run-o2", state: "exited", code: 0}] = Jobs.rows(c.jobs)
    end

    test "from a folder the framework does not know it is refused no_worktree, and nothing ran",
         c do
      for {id, cwd} <- [{"o3", c.dir}, {"o4", Path.join(c.root, "other")}] do
        File.mkdir_p!(cwd)
        assert {75, "", err} = own(c, id, "make; echo ran", cwd)
        assert err =~ "caf-run: not run (no_worktree)"
      end

      assert Jobs.rows(c.jobs) == []
      assert Scheduler.leases(c.scheduler) == []
    end

    test "from a worktree nested in the checkout it runs in that worktree's own copy", c do
      # A worktree as Claude Code makes its own: a linked worktree inside the checkout's tree.
      git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

      in_repo = fn args ->
        {_, 0} = System.cmd(program!(:git), ["-C", c.repo | args], env: git)
      end

      in_repo.(["add", "a.txt"])
      in_repo.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"])
      nested = Path.join(c.repo, ".claude/worktrees/agent-1")
      in_repo.(["worktree", "add", "-q", "--detach", nested])
      File.write!(Path.join(nested, "a.txt"), "nested\n")

      # The nested tree's own file, not the checkout's `one`: its copy, never `+checkout`.
      assert {0, "nested\n", _} =
               own(c, "o9", "make -v >/dev/null 2>&1; #{program!(:cat)} a.txt", nested)

      assert [%{id: "run-o9", state: "exited", code: 0}] = Jobs.rows(c.jobs)
    end

    test "an entry [mac, ws] with mac held away runs on the workstation, with no find of mac",
         c do
      File.write!(Path.join(c.dir, "down"), "")
      assert {:refused, {:host_away, "mac"}} = Hosts.reach(c.hosts, "mac", :place, 2_000)
      %{"mac" => %{state: :away, at: at}} = Hosts.states(c.hosts)

      assert {4, "here\n", "caf-run: mac away; running on ws\n"} =
               own(c, "o5", "mix test >/dev/null 2>&1; echo here; exit 4", c.repo)

      # Chosen from what `Hosts` keeps: mac was not found again, no job was placed, and the run
      # held the workstation's slot alone.
      assert %{"mac" => %{state: :away, at: ^at}} = Hosts.states(c.hosts)
      assert Jobs.rows(c.jobs) == []
      assert [_one] = local_leases(c)
      assert length(Scheduler.leases(c.scheduler)) == 1
    end

    test "mac found away at its placement runs on the workstation once, with the line", c do
      # Nothing is kept of mac: it is chosen, and its placement finds it away.
      assert Hosts.states(c.hosts) == %{}
      File.write!(Path.join(c.dir, "down"), "")

      assert {4, "here\n", "caf-run: mac away; running on ws\n"} =
               own(c, "o6", "mix test >/dev/null 2>&1; echo here; exit 4", c.repo)

      assert %{"mac" => %{state: :away}} = Hosts.states(c.hosts)
      assert Jobs.rows(c.jobs) == []
      assert [_one] = local_leases(c)
      assert length(Scheduler.leases(c.scheduler)) == 1
    end

    test "a path --fetch names comes back from the copy once the run ends", c do
      command = "make -v >/dev/null 2>&1; #{program!(:mkdir)} -p out; echo done > out/events.json"
      flags = "--fetch out/events.json"

      assert {0, "", "caf-run: started on mac (job run-f1)\ncaf-run: fetch done\n"} =
               own(c, "f1", command, c.repo, flags)

      assert File.read!(Path.join(c.repo, "out/events.json")) == "done\n"
    end

    test "a path to fetch that leaves the worktree is refused before anything runs", c do
      File.ln_s!(c.dir, Path.join(c.repo, "way"))

      for {id, path} <- [{"f2", "../x"}, {"f3", "/etc/passwd"}, {"f4", "way/x"}] do
        assert {75, "", err} = own(c, id, "make; echo ran", c.repo, "--fetch '#{path}'")
        assert err =~ "(bad_fetch)"
      end

      assert Jobs.rows(c.jobs) == []
    end

    test "a host found away with no host after it is refused, and nothing ran", c do
      File.write!(Path.join(c.dir, "down"), "")
      assert {75, "", err} = own(c, "o7", "make; echo ran", c.repo)
      assert err =~ "(host_away)"
      assert Jobs.rows(c.jobs) == []
      assert Scheduler.leases(c.scheduler) == []
    end
  end

  # The job's row holds its end and its lease is released; each try cues `Jobs`.
  defp settled(c, id) do
    Jobs.cue(c.jobs, %{topic: "test"})

    case Jobs.row(c.jobs, id) do
      {:ok, %{state: state}} when state in ~w(exited timedout canceled lost) -> released(c, id)
      other -> {:running, other}
    end
  end

  defp released(c, id) do
    case job_lease(c, id) do
      %{released_at: at} = lease when is_integer(at) -> {:ok, lease}
      other -> {:held, other}
    end
  end
end
