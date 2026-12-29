defmodule CodingAgentFramework.ElsewhereSetup do
  @moduledoc """
  The setup the `Elsewhere…Test` modules share: the instance's side of a run that an agent on a
  host with a node asked for, and that the pool gave another host. The `Scheduler`, `Jobs`,
  `Follow`, git and the pool host "a", a test sshd, are real. The test plays the link and the node
  of "mac", the wrapper's host.

  The tests are in several modules, since the tests of one module run one after another (F-1018).

      setup {CodingAgentFramework.ElsewhereSetup, :elsewhere}
  """

  import CodingAgentFramework.TestHost
  import ExUnit.Assertions

  import ExUnit.Callbacks,
    only: [on_exit: 1, start_supervised!: 1, start_supervised!: 2, stop_supervised!: 1]

  alias CodingAgentFramework.{Copies, Host, Hosts, Jobs, Runs, Scheduler, Store, TestSshd}
  alias CodingAgentFramework.Runs.{Follow, HostAsker, HostRuns, RunLog, RunTree}

  @gb 1_000_000_000
  @subject_late 300

  @doc "How long, in ms, the rest of a log may fail to come after its job's end."
  def late, do: @subject_late

  @doc """
  An ExUnit setup, with the instance started and its asker not. Tags: `other_hosts`, the
  workstation's yes or no to such a run, with no workstation at all when it is not set; `grace`,
  `say`, `start_timeout`, `pool_timeout` and `lost`, the pool's bound, as the parts take them.
  """
  def elsewhere(tags) do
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
      start_supervised!(
        {Agent, fn -> %{on: ["mac", "a"], link: true, fetch: true, back: true} end},
        id: :world
      )

    # One process writes, as a host's `Link` does.
    link = start_supervised!({Agent, fn -> db end}, id: :link)

    boot(%{
      dir: dir,
      repo: repo,
      tree: tree,
      bin: bin,
      a: a,
      hosts: hosts,
      path: path,
      asked: asked,
      work: work,
      world: world,
      link: link,
      tags: tags
    })
  end

  # The parts that a restart of the instance starts again. The link's table and the hosts stay.
  defp boot(%{dir: dir, repo: repo, world: world, tags: tags} = c) do
    %{work: work, asked: asked, link: link} = c

    # What the workstation is to a run of another host: no member, or one with the yes or without.
    workstation =
      if is_map_key(tags, :other_hosts) do
        ws = %{os: "linux", cores: 8, mem: 16 * @gb, has: [], units: %{"slot" => 1}}
        Map.put(ws, :other_hosts, tags.other_hosts)
      end

    scheduler =
      start_supervised!(
        {Scheduler,
         db: Path.join(dir, "leases.db"),
         host: "ws",
         resources: %{"slot" => 2},
         holders: %{
           "job" => &Jobs.Work.states(work, &1),
           "host_run" => &HostRuns.states(asked, &1)
         },
         interval: 100,
         pool: [
           hosts: ["mac", "a"],
           beats: fn -> world |> Agent.get(& &1.on) |> Enum.map(&beat/1) end,
           links: fn -> if up?(world), do: ["mac"], else: [] end,
           lost: Map.get(tags, :lost, scaled(600_000)),
           workstation: workstation
         ]}
      )

    copies =
      start_supervised!(
        {Copies, dir: Path.join(dir, "copies"), programs: programs(), checkouts: %{"p" => repo}}
      )

    ws = %{programs: programs(), dir: Path.join(dir, "ws"), env: [{"PATH", c.bin}]}

    # `pool_lost` grows as `pool_timeout` does: `Jobs` refuses a job whose bound is longer (F-1037).
    jobs =
      start_supervised!(
        {Jobs,
         dir: Path.join(dir, "jobs"),
         copies: copies,
         hosts: %{"a" => %{hosts: c.hosts, dir: c.a.dir}, "ws" => ws},
         on_late_end: fn _ -> :ok end,
         scheduler: scheduler,
         notify: &Scheduler.cue(scheduler, &1),
         interval: 200,
         pool_lost: Map.get(tags, :lost, scaled(600_000))}
      )

    follow =
      start_supervised!(
        {Follow, dir: Path.join(dir, "follow"), jobs: jobs, grace: Map.get(tags, :grace, 60_000)}
      )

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
        pool_timeout: Map.get(tags, :pool_timeout, scaled(60_000)),
        lease_read: 300,
        say: Map.get(tags, :say, 60_000),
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
      trees: fn "mac" ->
        case Agent.get(world, & &1.back) do
          true ->
            {:ok, trees}

          false ->
            {:unknown, :no_link}

          # The files are about to come, and the test says when.
          {:held, test} ->
            send(test, {:bringing, self()})
            receive(do: (:go -> {:ok, trees}))
        end
      end,
      log: fn "mac" -> if up?(world), do: {:ok, log}, else: {:unknown, :no_link} end,
      out: out,
      linked?: fn "mac" -> up?(world) end,
      each: 50,
      late: @subject_late
    }

    asker = [
      path: c.path,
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

    parts = %{asker: asker, jobs: jobs, follow: follow, scheduler: scheduler}
    c |> Map.merge(parts) |> Map.merge(%{trees: trees, logs: logs, out: out})
  end

  @doc """
  Ends the instance, and `down` works before the next one starts.
  """
  def restart(c, down \\ fn -> :ok end) do
    for part <- [:asker, Follow, Jobs, Copies, Scheduler], do: :ok = stop_supervised!(part)
    down.()
    c = boot(c)
    asker!(c)
    c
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

  @doc "Runs git in `dir`, with no config of the user's, and answers what it printed."
  def git(dir, args) do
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

  @doc "Sets `on` (the hosts that beat), `link`, `fetch` or `back` of the test's world."
  def set(c, key, value), do: Agent.update(c.world, &Map.put(&1, key, value))

  @doc "Starts the instance's asker."
  def asker!(c), do: start_supervised!({HostAsker, c.asker}, id: :asker)

  @doc "A fact that the node of \"mac\" tells of `run`."
  def fact(c, kind, run, body \\ %{}) do
    fact = %{agent: "app-fix", kind: kind, fence: 2, age: 0, body: Map.put(body, "run", run)}
    {:ok, _, _} = Agent.get(c.link, &HostRuns.apply_fact(&1, "mac", 2, fact))
  end

  @doc """
  The agent's worktree has a change that no commit has. Its node took a snapshot of it.
  """
  def ask(c, run, command, more \\ %{}) do
    File.write!(Path.join(c.tree, "a.txt"), "changed\n")
    fetch = String.split(more["fetch"] || "", "\n", trim: true)
    {:ok, commit} = RunTree.snap(c.trees, run, c.tree, timeout: scaled(30_000), fetch: fetch)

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

  @doc """
  Prints a line, waits for the test's file `go`, and prints another.
  """
  def held(c), do: "cat a.txt; #{shell_until_file(c.dir <> "/go")}; echo two; exit 3"

  @doc "Makes the file that `held/1` waits for."
  def go(c), do: File.write!(Path.join(c.dir, "go"), "")

  @doc "Waits for the job of `run` to start on `host`, and answers its id."
  def started(c, run, host \\ "a") do
    receive do
      {:order, %{"run" => ^run, "job" => job, "host" => ^host, "line" => nil}} when job != nil ->
        job

      {:order, %{"run" => ^run, "line" => "refused " <> _ = line}} ->
        stuck(c, run, "was refused before its job began: #{line}")
    after
      scaled(45_000) -> stuck(c, run, "has no job on #{host}")
    end
  end

  @doc "Waits for the end of `run`, and answers the order that tells it."
  def ended(c, run) do
    receive do
      {:order, %{"run" => ^run, "line" => "ended " <> _} = body} -> body
      {:order, %{"run" => ^run, "line" => "refused " <> _ = line}} -> stuck(c, run, line)
    after
      scaled(45_000) -> stuck(c, run, "has no end")
    end
  end

  # These waits are shorter than ExUnit's bound of a test, which ends it before it can say anything (F-1037).
  defp stuck(c, run, why) do
    {:messages, all} = Process.info(self(), :messages)
    orders = for {:order, body} <- all, do: body
    last = orders |> Enum.take(-5) |> Enum.map_join("\n", &inspect/1)
    flunk("run #{run} #{why}\nits row: #{inspect(row(c, run))}\nthe last orders:\n#{last}")
  end

  @doc "Waits until the instance is through with `run`, whose wrapper is gone."
  def over(c, run) do
    said = "ended unknown caller_gone"
    said? = fn -> if row(c, run).line == said, do: {:ok, :said}, else: :not_yet end
    assert {:ok, _} = await(said?)
  end

  @doc "The leases on a host that are not released."
  def open(c), do: for(l <- Scheduler.leases(c.scheduler), l.host && !l.released_at, do: l)

  @doc "The log of `job` as the wrapper's host has it."
  def log(c, run, job), do: File.read!(Path.join([c.logs, run, job <> ".log"]))

  @doc "Waits until that log is `text`."
  def logged(c, run, job, text) do
    assert {:ok, _} =
             await(fn -> if log(c, run, job) == text, do: {:ok, text}, else: :not_yet end)
  end

  @doc "The row of `run` in the link's table."
  def row(c, run), do: Agent.get(c.link, &HostRuns.get(&1, "mac", run))
end
