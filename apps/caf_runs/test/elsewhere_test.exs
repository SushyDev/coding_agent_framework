defmodule CodingAgentFramework.Runs.ElsewhereTest do
  # The instance's side of a run that an agent on a host with a node asked for, and that the pool gave another
  # host. The rules are those of `HostLog.tla`'s header. The `Scheduler`, `Jobs`, `Follow`, git and the pool host "a",
  # a test sshd, are real. The test plays the link and the node of "mac", the wrapper's host.
  use ExUnit.Case, async: true

  # A run that is asked for again is logged.
  @moduletag :capture_log

  import CodingAgentFramework.TestHost
  import ExUnit.CaptureLog

  alias CodingAgentFramework.{Copies, Host, Hosts, Jobs, Runs, Scheduler, Store, TestSshd}
  alias CodingAgentFramework.Runs.{Follow, HostAsker, HostRuns, RunLog, RunTree}

  @gb 1_000_000_000
  # How long the rest of a log may fail to come after its job's end.
  @subject_late 300

  setup tags do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    [repo, tree, bin] = for name <- ~w(repo agent bin), do: Path.join(dir, name)
    File.mkdir!(repo)
    git(repo, ["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git(repo, ["add", "-A"])
    git(repo, ["commit", "-qm", "first"])
    git(repo, ["worktree", "add", "-q", "-b", "app/fix", tree])

    File.mkdir_p!(bin)

    # With what the commands of these tests run.
    for name <- Enum.uniq([:cat | Hosts.needs(Host.local("x", "/bin/kill"))]),
        do: File.ln_s!(program!(name), Path.join(bin, Atom.to_string(name)))

    File.ln_s!(Path.join(Path.dirname(program!(:kill)), "uname"), Path.join(bin, "uname"))
    sshd = TestSshd.start(Path.join(dir, "sshd-a"), name: "a")
    a = %{host: sshd.host, dir: Path.join(dir, "a"), env: [{"PATH", bin}], pool: true}

    hosts =
      start_supervised!(
        {Hosts,
         hosts: %{"a" => a}, dir: Path.join(dir, "hosts"), pool: %{revision: "r1"}, retry: 200}
      )

    path = Path.join(dir, "ws.db")
    {:ok, db} = HostRuns.open(path)
    {:ok, asked} = HostRuns.open(path)
    {:ok, work} = Jobs.Work.open(Path.join(dir, "jobs"))

    world =
      start_supervised!({Agent, fn -> %{on: ["mac", "a"], link: true, fetch: true} end},
        id: :world
      )

    # One process writes, as a host's `Link` does.
    link = start_supervised!({Agent, fn -> db end}, id: :link)

    scheduler =
      start_supervised!(
        {Scheduler,
         db: Path.join(dir, "leases.db"),
         host: "ws",
         resources: %{"slot" => 1},
         holders: %{
           "job" => &Jobs.Work.states(work, &1),
           "host_run" => &HostRuns.states(asked, &1)
         },
         interval: 100,
         pool: [
           hosts: ["mac", "a"],
           beats: fn -> world |> Agent.get(& &1.on) |> Enum.map(&beat/1) end,
           links: fn -> if up?(world), do: ["mac"], else: [] end,
           lost: 600_000
         ]}
      )

    copies =
      start_supervised!(
        {Copies, dir: Path.join(dir, "copies"), programs: programs(), checkouts: %{"p" => repo}}
      )

    jobs =
      start_supervised!(
        {Jobs,
         dir: Path.join(dir, "jobs"),
         copies: copies,
         hosts: %{"a" => %{hosts: hosts, dir: a.dir}},
         on_late_end: fn _ -> :ok end,
         scheduler: scheduler,
         notify: &Scheduler.cue(scheduler, &1),
         interval: 200,
         pool_lost: 600_000}
      )

    follow = start_supervised!({Follow, dir: Path.join(dir, "follow"), jobs: jobs})

    heavy = [
      %{match: ~r/^: suite\b/, class: :heavy, pool: true},
      %{match: ~r/^: named\b/, class: :heavy, pool: true, needs: %{host: "a"}},
      %{match: ~r/^: labeled\b/, class: :heavy, pool: true, needs: %{has: ["tool"]}}
    ]

    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)

    remote =
      Runs.Plug.init(
        scheduler: fn -> scheduler end,
        units: fn _, _, _ -> {:refused, :not_here} end,
        secret: runs_secret(),
        host: "ws",
        policy: runs,
        jobs: fn -> jobs end,
        follow: fn -> follow end,
        away: 300,
        poll: 50,
        beat: 200,
        pool_timeout: scaled(60_000),
        lease_read: 300,
        # A find of the host past it reads as a host that is away.
        start_timeout: Map.get(tags, :start_timeout, scaled(5_000))
      )

    trees = %{dir: Path.join(dir, "run-trees"), programs: programs()}
    logs = Path.join(dir, "run-logs")
    out = Path.join(dir, "out")
    log = %{dir: logs, programs: programs(), here: programs(), out: out}

    away = %{
      remote: remote,
      place: fn _row -> {:ok, %{project: "p", repo: repo}} end,
      source: fn row ->
        git = "#{program!(:git)} upload-pack"
        # A fetch that can't work, as when the way there is cut in the middle.
        git =
          if Agent.get(world, & &1.fetch), do: git, else: "echo >> #{dir}/failed; exit 1; #{git}"

        {:ok, %{url: RunTree.repo(trees, row.run), upload_pack: git, env: []}}
      end,
      trees: fn "mac" -> {:ok, trees} end,
      log: fn "mac" -> if up?(world), do: {:ok, log}, else: {:unknown, :no_link} end,
      out: out,
      linked?: fn "mac" -> up?(world) end,
      each: 50,
      late: @subject_late
    }

    c = %{dir: dir, repo: repo, tree: tree, trees: trees, logs: logs, out: out, world: world}

    asker = [
      path: path,
      hosts: ["mac"],
      scheduler: fn -> scheduler end,
      entry: fn row ->
        with {:ok, app} <- Runs.entry(runs, row.command), do: {:ok, Map.put(app, :units, %{})}
      end,
      write: writer(self(), link, logs),
      again_after: 50,
      away: away,
      folders: %{
        at: %{dir: Path.join(dir, "run-folders"), programs: programs()},
        over: fn -> {:ok, fn _agent -> false end} end
      }
    ]

    Map.merge(c, %{link: link, asker: asker, jobs: jobs, follow: follow, scheduler: scheduler})
  end

  # The orders reach the node: it makes a job's file, and its answer comes back.
  defp writer(test, link, logs) do
    fn "mac", fun ->
      Agent.get(link, fn db ->
        {:ok, orders} = Store.transaction(db, fn -> {:ok, fun.(db)} end)

        for order <- orders do
          with job when job != nil <- order.body["job"] do
            if order.body["line"] == nil, do: :ok = RunLog.make(logs, order.body["run"], job)
          end

          HostRuns.settle(db, "mac", order)
          send(test, {:order, order.body})
        end

        {:ok, orders}
      end)
    end
  end

  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    who = ["-c", "user.name=t", "-c", "user.email=t@t"]

    {out, 0} =
      System.cmd(program!(:git), ["-C", dir | who ++ args], env: env, stderr_to_stdout: true)

    String.trim_trailing(out)
  end

  defp beat(host) do
    now = System.os_time(:millisecond)

    %{
      host: host,
      os: :linux,
      cores: 8,
      memory: 16 * @gb,
      free_cores: 4,
      free_memory: 16 * @gb,
      veto: [],
      beat_at: now,
      late_at: now + 60_000,
      expires_at: now + 120_000
    }
  end

  defp up?(world), do: Agent.get(world, & &1.link)
  defp set(c, key, value), do: Agent.update(c.world, &Map.put(&1, key, value))
  defp asker!(c), do: start_supervised!({HostAsker, c.asker}, id: :asker)

  defp fact(c, kind, run, body \\ %{}) do
    fact = %{agent: "app-fix", kind: kind, fence: 2, age: 0, body: Map.put(body, "run", run)}
    {:ok, _, _} = Agent.get(c.link, &HostRuns.apply_fact(&1, "mac", 2, fact))
  end

  # The agent's worktree has a change that no commit has. Its node took a snapshot of it.
  defp ask(c, run, command, more \\ %{}) do
    File.write!(Path.join(c.tree, "a.txt"), "changed\n")
    {:ok, commit} = RunTree.snap(c.trees, run, c.tree, timeout: scaled(30_000))

    body = %{
      "pid" => "42",
      "start" => "Mon Dec 28 01:00:00 2026",
      "class" => "heavy",
      "command" => ": suite; " <> command,
      "place" => nil,
      "wait" => 600_000,
      "commit" => commit
    }

    fact(c, "run", run, Map.merge(body, more))
  end

  # Prints a line, waits for the test's file `go`, and prints another.
  defp held(c), do: "cat a.txt; #{shell_until_file(c.dir <> "/go")}; echo two; exit 3"
  defp go(c), do: File.write!(Path.join(c.dir, "go"), "")

  defp started(run) do
    assert_receive {:order, %{"run" => ^run, "job" => job, "host" => "a", "line" => nil}}
                   when job != nil,
                   scaled(60_000)

    job
  end

  defp ended(run) do
    assert_receive {:order, %{"run" => ^run, "line" => "ended " <> _} = body}, scaled(60_000)
    body
  end

  defp gone(c, run), do: :ok = RunTree.remove(c.trees, run, timeout: scaled(30_000))
  defp open(c), do: for(l <- Scheduler.leases(c.scheduler), l.host && !l.released_at, do: l)

  defp log(c, run, job), do: File.read!(Path.join([c.logs, run, job <> ".log"]))

  defp logged(c, run, job, text) do
    assert {:ok, _} =
             await(fn -> if log(c, run, job) == text, do: {:ok, text}, else: :not_yet end)
  end

  defp row(c, run), do: Agent.get(c.link, &HostRuns.get(&1, "mac", run))

  test "a run works on the agent's own files on another host, and its log and its end come back",
       c do
    ask(c, "r1", "cat a.txt; echo two; exit 3")
    asker!(c)
    job = started("r1")
    body = ended("r1")
    assert %{"job" => ^job, "host" => "a", "gap" => nil, "size" => 12} = body
    assert body["line"] =~ "3"
    assert log(c, "r1", job) == "changed\ntwo\n"
    assert git(c.repo, ["status", "--porcelain"]) == ""
  end

  # Rule 2.
  test "an instance that starts again copies on from the file's length, and the job ran once",
       c do
    ask(c, "r1", held(c))
    asker!(c)
    job = started("r1")
    logged(c, "r1", job, "changed\n")

    stop_supervised!(:asker)
    go(c)
    asker!(c)
    assert %{"job" => ^job, "size" => 12, "gap" => nil} = ended("r1")
    assert log(c, "r1", job) == "changed\ntwo\n"
  end

  # Rule 5, and OnlyOver.
  test "a link that is down ends neither the job nor the run, however long", c do
    ask(c, "r1", held(c))
    asker!(c)
    job = started("r1")
    logged(c, "r1", job, "changed\n")
    set(c, :link, false)
    go(c)
    assert {:ok, %{state: "ended"}} = Follow.wait(c.follow, "run-r1", scaled(30_000))
    refute_receive {:order, %{"line" => "ended" <> _}}, 3 * @subject_late

    set(c, :link, true)
    assert %{"size" => 12, "gap" => nil} = body = ended("r1")
    assert body["line"] =~ "3"
    assert log(c, "r1", job) == "changed\ntwo\n"
  end

  # Rule 3.
  test "a file that is gone ends the run with a word of the gap", c do
    ask(c, "r1", held(c))
    asker!(c)
    job = started("r1")
    logged(c, "r1", job, "changed\n")
    :ok = RunLog.remove(c.logs, "r1")
    go(c)
    assert %{"gap" => "cut", "size" => 0} = ended("r1")
  end

  test "a host that refuses the log ends the run with a word of the gap, and why is logged once",
       c do
    {:ok, log} = c.asker[:away].log.("mac")
    {_, log} = pop_in(log.programs.paths[:cat])
    away = %{c.asker[:away] | log: fn "mac" -> {:ok, log} end}

    said =
      capture_log(fn ->
        ask(c, "refuses", "cat a.txt")
        start_supervised!({HostAsker, Keyword.put(c.asker, :away, away)}, id: :asker)
        assert %{"gap" => "cut", "size" => 0} = ended("refuses")
      end)

    assert [line] = for(l <- String.split(said, "\n"), l =~ "the log of run refuses", do: l)
    assert line =~ "mac refuses"
    assert line =~ "{:no_program, [:cat]}"
  end

  # Rule 8, with JobGoes.
  test "the job of a wrapper that is gone is ended, also when the instance was down then", c do
    ask(c, "r1", held(c))
    asker!(c)
    started("r1")
    stop_supervised!(:asker)
    fact(c, "run_over", "r1")
    asker!(c)

    assert {:ok, %{state: "ended"}} = Follow.wait(c.follow, "run-r1", scaled(60_000))
    refute File.exists?(Path.join(c.dir, "go"))
    refute_received {:order, %{"line" => "ended" <> _}}

    assert {:ok, _} =
             await(fn ->
               if row(c, "r1").line == "ended unknown caller_gone",
                 do: {:ok, :said},
                 else: :not_yet
             end)

    # The other host's lease goes once the job reads ended there.
    assert {:ok, _} =
             await(fn ->
               if open(c) == [], do: {:ok, :free}, else: :not_yet
             end)
  end

  test "a host that a person removed has its runs' jobs ended", c do
    ask(c, "r1", held(c))
    asker = asker!(c)
    started("r1")
    Agent.get(c.link, &HostRuns.removed(&1, "mac"))
    HostAsker.cue(asker)
    assert {:ok, %{state: "ended"}} = Follow.wait(c.follow, "run-r1", scaled(60_000))
  end

  # No find ends within 1 ms. Each beat here is newer than the mark the find leaves, so the host is granted again.
  @tag start_timeout: 1
  test "a host whose find is too slow each time is asked for again until the run's wait is over",
       c do
    ask(c, "r1", "", %{"command" => ": named; echo one", "wait" => scaled(10_000)})
    asker!(c)

    slow = "note run-r1-1 on a: ssh failed (placement:host_away); wait"
    again = "note run-r1-1 placement host_away; asking the pool again"
    assert_receive {:order, %{"run" => "r1", "line" => ^slow}}, scaled(60_000)
    assert_receive {:order, %{"run" => "r1", "line" => ^again}}, scaled(60_000)

    assert_receive {:order, %{"run" => "r1", "line" => "note run-r1-2 on a: ssh" <> _}},
                   scaled(60_000)

    assert_receive {:order, %{"run" => "r1", "line" => "refused " <> why}}, scaled(60_000)

    # The wait ends between two grants, or in the queue. Then the word of it is a note of its own.
    last = "last a not found within 1 ms"

    if why =~ ~r/^caller_gone / do
      assert_received {:order, %{"line" => "note run-r1-" <> note}}
                      when binary_part(note, byte_size(note), -byte_size(last)) == last
    else
      assert why == "pool_deadline - " <> last
    end

    refute_received {:order, %{"run" => "r1", "host" => "a"}}
    assert {:ok, _} = await(fn -> open(c) == [] && {:ok, 1} end, scaled(30_000))
  end

  test "the wrapper's own host is granted by the same ask, and nothing is sent", c do
    set(c, :on, ["mac"])
    ask(c, "r1", "echo one")
    asker!(c)
    assert_receive {:order, %{"run" => "r1", "line" => "granted " <> id}}, scaled(60_000)
    id = String.to_integer(id)
    assert [%{id: ^id, host: "mac"}] = Scheduler.leases(c.scheduler)
    assert row(c, "r1").job == nil
  end

  test "a run whose snapshot is gone waits for its own host alone, and says so once", c do
    set(c, :on, [])
    ask(c, "r1", "echo one")
    gone(c, "r1")
    asker!(c)
    line = "note here only (the copy of the worktree is gone)"
    assert_receive {:order, %{"line" => ^line}}, scaled(60_000)
    assert_receive {:order, %{"line" => "queued" <> _}}, scaled(60_000)
    stop_supervised!(:asker)
    asker!(c)
    assert_receive {:order, %{"line" => "queued" <> _}}, scaled(60_000)
    set(c, :on, ["mac", "a"])
    assert_receive {:order, %{"line" => "granted " <> _}}, scaled(60_000)
    assert [%{host: "mac", released_at: nil}] = open(c)
    refute_received {:order, %{"line" => ^line}}
  end

  # Else it waits to its end for a host that never takes it.
  test "without its tree a run that its own host can't take is refused at once", c do
    named = %{"command" => ": named; echo one"}
    labeled = %{"command" => ": labeled; echo one"}

    for {run, more} <- [{"r1", named}, {"r2", labeled}] do
      ask(c, run, "", more)
      gone(c, run)
    end

    # The node could make no snapshot.
    for {run, more} <- [{"r3", named}, {"r4", labeled}],
        do: ask(c, run, "", Map.put(more, "commit", nil))

    asker!(c)

    for run <- ~w(r1 r2 r3 r4),
        do:
          assert_receive(
            {:order, %{"run" => ^run, "line" => "refused tree_gone -"}},
            scaled(60_000)
          )

    assert open(c) == []
  end

  test "a fetch that fails while the snapshot is there is tried again, and the run goes elsewhere",
       c do
    set(c, :fetch, false)
    ask(c, "r1", "cat a.txt")
    asker!(c)

    assert {:ok, _} =
             await(fn ->
               case File.read(Path.join(c.dir, "failed")) do
                 {:ok, "\n\n" <> _} -> {:ok, :twice}
                 _ -> :not_yet
               end
             end)

    refute_received {:order, %{"run" => "r1"}}
    set(c, :fetch, true)
    job = started("r1")
    ended("r1")
    assert log(c, "r1", job) == "changed\n"
  end

  test "the start removes what an append left, and no other file", c do
    File.mkdir_p!(c.out)
    left = Path.join(c.out, String.duplicate("0A", 32))
    others = [Path.join(c.out, "notes"), Path.join(c.out, String.duplicate("0A", 33))]
    for path <- [left | others], do: File.write!(path, "text")
    asker!(c)
    refute File.exists?(left)
    assert Enum.all?(others, &File.exists?/1)
  end
end
