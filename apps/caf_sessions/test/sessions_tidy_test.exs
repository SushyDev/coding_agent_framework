defmodule CodingAgentFramework.SessionsTidyTest do
  @moduledoc """
  The tidy pass (F-689, `Worktree.tla`) and its owed pass (F-809, `TidyOwed.tla`): an ended
  delegate's worktree is removed with no release once it is clean and its head is landed or
  pushed, and a pass over every folder under the worktrees root does the same for a tree whose
  row is gone. On a real git repository with
  a bare remote in this test's own directory, and the interactive stand-in for Claude Code. A
  heavy run's lease is a real `Scheduler`'s. Each test waits on acts settling, never a sleep.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Programs, Scheduler, Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.Table

  setup {SessionsSetup, :sessions}

  setup ctx do
    {remote, repo} = {Path.join(ctx.dir, "remote.git"), Path.join(ctx.dir, "repo")}
    git!(ctx, ["init", "-q", "--bare", "-b", "main", remote])
    git!(ctx, ["init", "-q", "-b", "main", repo])
    File.write!(Path.join(repo, ".gitignore"), "built.log\n")
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\nthree\n")
    git!(ctx, ["-C", repo, "add", "."])
    commit!(ctx, repo, "init")
    git!(ctx, ["-C", repo, "remote", "add", "origin", remote])
    git!(ctx, ["-C", repo, "push", "-q", "origin", "main"])
    {root, 0} = System.cmd(program!(:sh), ["-c", ~S(cd -- "$1" && pwd -P), "sh", ctx.dir])

    acts =
      start_supervised!(
        {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"}
      )

    scheduler =
      start_supervised!(
        {Scheduler,
         db: Path.join(ctx.dir, "leases.db"),
         host: "test",
         resources: %{"slot" => 1},
         holders: %{"work" => each_key(fn _ -> :live end)},
         queue_bound: 4,
         max_wait: scaled(60_000)}
      )

    project = %{repo: repo, trunk: "main", remote: "origin"}

    # A test tagged `tidy_retry:` runs a pass at each sweep asked (F-809), and its `heavy:` is
    # the test's gate: each pass's worker tells the test and answers what the test sends. A
    # retry of 600 s outlasts every scaled wait, so only a test of 100 ms meets the timer.
    test = self()

    {heavy, ends} =
      case ctx[:tidy_retry] do
        nil -> {fn -> heavy_held(scheduler) end, []}
        ms -> {fn -> heavy_gate(test) end, [tidy: :ends, tidy_retry: ms]}
      end

    opts =
      [
        acts: acts,
        uses: fn _ -> {:ok, []} end,
        projects: fn "app" -> {:ok, project} end,
        heavy: heavy,
        programs: tidy_programs(ctx)
      ] ++ ends

    spec = {Sessions, Keyword.merge(ctx.opts, opts)}
    sessions = start_supervised!(Supervisor.child_spec(spec, id: :tidy, restart: :temporary))

    {:ok,
     repo: repo,
     root: Path.join(String.trim(root), "worktrees/app"),
     acts: acts,
     scheduler: scheduler,
     tidy: sessions}
  end

  # A test tagged `lsof:` plays a macOS host, whose working directories `lsof` reads (F-703):
  # `:real` with this host's own `lsof`, `:stand_in` with one that prints `lsof.out` from the
  # test's directory, records its arguments, and exits with the status in `lsof.status`.
  defp tidy_programs(%{lsof: :real} = ctx), do: darwin(ctx, program!(:lsof))

  defp tidy_programs(%{lsof: :stand_in} = ctx) do
    lsof = Path.join(ctx.dir, "lsof")

    File.write!(lsof, """
    #!#{program!(:sh)}
    printf '%s\\n' "$@" > '#{lsof}.args'
    cat '#{lsof}.out'
    exit "$(cat '#{lsof}.status')"
    """)

    File.chmod!(lsof, 0o755)
    darwin(ctx, lsof)
  end

  defp tidy_programs(ctx), do: ctx.opts[:programs]

  defp darwin(ctx, lsof) do
    %Programs{host: host, paths: paths} = ctx.opts[:programs]
    {:ok, programs} = Programs.new(host, Map.put(paths, :lsof, lsof), os: :darwin)
    programs
  end

  # What the stand-in `lsof` prints, and its exit status.
  defp lsof_prints(ctx, out, status) do
    File.write!(Path.join(ctx.dir, "lsof.out"), out)
    File.write!(Path.join(ctx.dir, "lsof.status"), "#{status}\n")
  end

  # The app's read: a heavy run's lease granted and not released refuses the pass.
  defp heavy_held(scheduler) do
    case for(
           %{class: "heavy", outcome: "granted", released_at: nil} = l <-
             Scheduler.leases(scheduler),
           do: l.id
         ) do
      [] -> :ok
      ids -> {:refused, {:held, ids}}
    end
  end

  # The gate: the pass's worker asks the test, and runs the function the test answers. Each
  # tidy removal asks `heavy:` again before it removes (F-689), so it asks the gate too.
  defp heavy_gate(test) do
    send(test, {:heavy_asked, self()})

    receive do
      {:heavy, answer} -> answer.()
    after
      scaled(60_000) -> {:refused, :gate_timeout}
    end
  end

  # The next pass's ask, answered with `answer`; answers the pass's worker.
  defp heavy!(answer) do
    # Before a removal's ask the pass reads the tree with some ten programs, one after the other.
    assert_receive {:heavy_asked, worker}, scaled(20_000)
    send(worker, {:heavy, answer})
    worker
  end

  defp held, do: fn -> {:refused, {:held, ["lease-1"]}} end

  defp free, do: fn -> :ok end

  # `n` asks answered free, by passes or removals in any order; then `n` removals settled.
  defp removed!(ctx, asks, n) do
    for _ <- 1..asks, do: heavy!(free())
    settled(ctx, n)
  end

  # The app's `Ends` ask, at a tree's start or an agent's end.
  defp asked!(ctx, name), do: assert({:ok, _} = Sessions.sweep(ctx.tidy, [name]))

  # The pass under way was refused and has ended: a pass asked before this meets `:running`.
  defp put_off!(ctx) do
    assert {:ok, _} =
             await(fn ->
               case state_of(ctx.tidy).tidy do
                 %{running: nil, timer: timer} when timer != nil -> {:ok, timer}
                 other -> {:not_yet, other}
               end
             end)
  end

  defp passes(ctx) do
    {:ok, rows} = Acts.rows(ctx.acts, act: "tidy_worktrees")
    rows
  end

  @tag tidy_retry: 100
  test "a pass refused for the lease is put off, and runs once the lease is free", ctx do
    path = ended!(ctx, "o1", "unit/o1")
    asked!(ctx, "o1")
    heavy!(held())
    # The timer, not a new end, asks again; a refusal again only waits once more.
    heavy!(held())
    # The pass, then its removal.
    assert {:ok, [%{target: "o1", outcome: "verified"}]} = removed!(ctx, 2, 1)
    refute File.exists?(path)
    assert [_] = passes(ctx)
    # Nothing is owed after the pass that served the end: no pass starts again.
    refute_receive {:heavy_asked, _}, 500
  end

  @tag tidy_retry: 600_000
  test "an end during a pass is owed, and one more pass runs at once after it", ctx do
    first = ended!(ctx, "o2", "unit/o2")
    asked!(ctx, "o2")
    assert_receive {:heavy_asked, running}, scaled(5_000)
    second = ended!(ctx, "o3", "unit/o3")
    asked!(ctx, "o3")
    asked!(ctx, "o3")
    send(running, {:heavy, free()})
    # Both ends came while the first pass ran: one pass more, with no wait for the timer. Its
    # ask and the first removal's come in either order, then the second removal's.
    assert {:ok, [_, _]} = removed!(ctx, 3, 2)
    refute File.exists?(first) or File.exists?(second)
    refute_receive {:heavy_asked, _}, 500
  end

  @tag tidy_retry: 600_000
  test "an operator's pass refused for the lease leaves the owed pass owed", ctx do
    path = ended!(ctx, "o4", "unit/o4")
    asked!(ctx, "o4")
    assert_receive {:heavy_asked, running}, scaled(5_000)
    send(running, {:heavy, held()})
    put_off!(ctx)
    # Put off: the operator's own pass starts, is refused too, and serves nothing.
    task = Task.async(fn -> Sessions.tidy(ctx.tidy, dry: false) end)
    heavy!(held())
    assert {:refused, {:heavy, {:held, ["lease-1"]}}} = Task.await(task, scaled(5_000))
    # A dry pass that answers ok covers nothing either; the end is still owed after it.
    task = Task.async(fn -> Sessions.tidy(ctx.tidy) end)
    heavy!(free())
    assert {:ok, [%{path: ^path}]} = Task.await(task, scaled(5_000))
    # The owed pass at once, then its removal.
    assert {:ok, [_]} = removed!(ctx, 2, 1)
  end

  @tag tidy_retry: 600_000
  test "a pass whose worker dies serves its ends, logged, and Sessions goes on", ctx do
    {path, log} =
      CodingAgentFramework.TestLog.with_log(fn ->
        asked!(ctx, "none")
        heavy!(fn -> exit(:boom) end)
        # The end it covered is served: no pass starts again for it.
        refute_receive {:heavy_asked, _}, 300
        path = ended!(ctx, "o5", "unit/o5")
        asked!(ctx, "o5")
        assert {:ok, [_]} = removed!(ctx, 2, 1)
        path
      end)

    assert log =~ "a tidy pass failed" and log =~ "boom"
    refute File.exists?(path)
  end

  @tag tidy_retry: 600_000
  test "a stop of Sessions ends the pass under way", ctx do
    asked!(ctx, "none")
    assert_receive {:heavy_asked, worker}, scaled(5_000)
    ref = Process.monitor(worker)
    stop_supervised!(:tidy)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, scaled(5_000)
  end

  test "landed and clean: a dry run names it, the pass removes it, its branch stays", ctx do
    path = ended!(ctx, "t1", "unit/one")
    head = commit_in!(ctx, path, "b.txt")
    git!(ctx, ["-C", path, "push", "-q", "origin", "HEAD:main"])

    assert {:ok, [%{path: ^path, verdict: {:remove, :landed}}]} = Sessions.tidy(ctx.tidy)
    assert File.exists?(path)
    assert {:ok, []} = Acts.rows(ctx.acts, act: "remove_worktree")

    assert {:ok, [%{verdict: {:queued, :landed}}]} = Sessions.tidy(ctx.tidy, dry: false)
    assert {:ok, [act]} = settled(ctx, 1)
    assert %{actor: "framework", target: "t1", outcome: "verified"} = act
    # The setup's build output is ignored, and the act names it as removed with the tree.
    assert %{"why" => "nothing to lose", "ignored" => ["built.log"]} = JSON.decode!(act.detail)
    refute File.exists?(path)
    assert String.trim(git!(ctx, ["-C", ctx.repo, "rev-parse", "unit/one"])) == head
    assert {:ok, [%{act: "tidy_worktrees"}]} = Acts.rows(ctx.acts, act: "tidy_worktrees")
  end

  test "squash-landed: trunk holds the branch's changes in another commit, and moved on", ctx do
    path = ended!(ctx, "t2", "unit/two")
    commit_in!(ctx, path, "b.txt")
    commit_in!(ctx, path, "c.txt")

    # The squash merge lands on the remote trunk, then trunk changes a file the branch did not.
    clone = Path.join(ctx.dir, "landing")
    git!(ctx, ["clone", "-q", Path.join(ctx.dir, "remote.git"), clone])
    git!(ctx, ["-C", clone, "fetch", "-q", ctx.repo, "unit/two"])
    git!(ctx, ["-C", clone, "merge", "-q", "--squash", "FETCH_HEAD"])
    commit!(ctx, clone, "squash")
    File.write!(Path.join(clone, "a.txt"), "one\ntwo\nthree\nfour\n")
    commit!(ctx, clone, "later", ["-a"])
    git!(ctx, ["-C", clone, "push", "-q", "origin", "main"])
    git!(ctx, ["-C", ctx.repo, "fetch", "-q", "origin"])

    head = String.trim(git!(ctx, ["-C", path, "rev-parse", "HEAD"]))
    refute git_ok?(ctx, ["-C", ctx.repo, "merge-base", "--is-ancestor", head, "origin/main"])
    assert {:ok, [%{verdict: {:remove, :landed}}]} = Sessions.tidy(ctx.tidy)
  end

  test "pushed and not landed: removed, since the remote and the branch keep it", ctx do
    path = ended!(ctx, "t3", "unit/three")
    commit_in!(ctx, path, "b.txt")
    git!(ctx, ["-C", path, "push", "-q", "origin", "HEAD:refs/heads/unit/three"])

    assert {:ok, [%{verdict: {:queued, :pushed}}]} = Sessions.tidy(ctx.tidy, dry: false)
    assert {:ok, [%{target: "t3", outcome: "verified"}]} = settled(ctx, 1)
    refute File.exists?(path)
  end

  test "unpushed commits and a dirty tree are kept, with the reason", ctx do
    unpushed = ended!(ctx, "t4", "unit/four")
    commit_in!(ctx, unpushed, "b.txt")
    dirty = ended!(ctx, "t5", "unit/five")
    File.write!(Path.join(dirty, "notes.txt"), "not committed\n")

    assert {:ok, read} = Sessions.tidy(ctx.tidy, dry: false)

    assert [%{path: ^unpushed, verdict: {:keep, :unpushed}}, %{verdict: {:keep, :dirty}}] =
             read

    assert File.exists?(unpushed) and File.exists?(dirty)
    assert {:ok, []} = Acts.rows(ctx.acts, act: "remove_worktree")
    assert {:ok, [%{detail: detail}]} = Acts.rows(ctx.acts, act: "tidy_worktrees")
    assert %{"queued" => [], "kept" => [[^unpushed, ":unpushed"], _]} = JSON.decode!(detail)
  end

  test "a live agent's tree, and a stopped one a resume may take, are kept", ctx do
    launch = tree_launch(ctx, "unit/six")
    assert {:ok, _} = Sessions.start(ctx.tidy, "t6", ctx.account, launch)
    stopped = stopped!(ctx, "t7", "unit/seven")
    live = Path.join(ctx.root, "t6")

    assert {:ok, read} = Sessions.tidy(ctx.tidy, scope: :all, dry: false)

    assert [%{path: ^live, verdict: {:keep, {:live, "running"}}}, %{path: ^stopped} = s] = read
    assert s.verdict == {:keep, {:live, "stopped"}}
    assert File.exists?(live) and File.exists?(stopped)
  end

  @tag :linux_proc
  test "a process whose working directory is in the tree keeps it", ctx do
    path = ended!(ctx, "t8", "unit/eight")
    # A run the framework did not start: `cat` in the tree, until its stdin closes.
    port = Port.open({:spawn_executable, program!(:cat)}, [:binary, cd: path])
    {:os_pid, pid} = Port.info(port, :os_pid)

    assert {:ok, [%{verdict: {:keep, {:used, used}}}]} = Sessions.tidy(ctx.tidy)
    assert used == ["process #{pid}"]
    Port.close(port)
  end

  # F-703: macOS has no `/proc`; there `lsof` reads the working directories. This host's own
  # `lsof` prints the same fields, so the read is proven on real output here too.
  @tag lsof: :real
  test "on macOS, lsof's read: a process whose working directory is in the tree keeps it",
       ctx do
    path = ended!(ctx, "t8", "unit/eight")
    port = Port.open({:spawn_executable, program!(:cat)}, [:binary, cd: path])
    {:os_pid, pid} = Port.info(port, :os_pid)

    assert {:ok, [%{verdict: {:keep, {:used, used}}}]} = Sessions.tidy(ctx.tidy)
    assert used == ["process #{pid}"]
    Port.close(port)
  end

  # What macOS's `lsof` prints: an `f` line with each file, which newer versions leave out.
  @tag lsof: :stand_in
  test "on macOS, a process lsof lists in the tree keeps it, and only cwds are asked", ctx do
    path = ended!(ctx, "t8", "unit/eight")
    lsof_prints(ctx, "p4242\nfcwd\nn#{path}/lib\np1\nfcwd\nn/\n", 0)

    assert {:ok, [%{verdict: {:keep, {:used, ["process 4242"]}}}]} = Sessions.tidy(ctx.tidy)
    assert File.read!(Path.join(ctx.dir, "lsof.args")) == "-w\n-a\n-d\ncwd\n-Fn\n"

    # With no process in it, the same tree is removed.
    lsof_prints(ctx, "p1\nfcwd\nn/\n", 0)
    assert {:ok, [%{verdict: {:queued, :landed}}]} = Sessions.tidy(ctx.tidy, dry: false)
    assert {:ok, [%{target: "t8", outcome: "verified"}]} = settled(ctx, 1)
    refute File.exists?(path)
  end

  @tag lsof: :stand_in
  test "on macOS, an lsof that fails is unknown, and the pass removes nothing", ctx do
    path = ended!(ctx, "t8", "unit/eight")
    lsof_prints(ctx, "lsof: cannot read\n", 1)

    assert {:unknown, {:cwds, {:lsof, 1, "lsof: cannot read\n"}}} =
             Sessions.tidy(ctx.tidy, dry: false)

    assert File.exists?(path)
    assert {:ok, []} = Acts.rows(ctx.acts, act: "tidy_worktrees")
  end

  test "a tree whose row is gone: the pass over the root finds it, the ended one not", ctx do
    path = Path.join(ctx.root, "gone")
    File.mkdir_p!(ctx.root)
    git!(ctx, ["-C", ctx.repo, "worktree", "add", "-q", "-b", "unit/gone", path, "origin/main"])

    assert {:ok, []} = Sessions.tidy(ctx.tidy)

    assert {:ok, [%{path: ^path, name: "gone", verdict: {:remove, :landed}}]} =
             Sessions.tidy(ctx.tidy, scope: :all)

    assert {:ok, [_]} = Sessions.tidy(ctx.tidy, scope: :all, dry: false)
    assert {:ok, [%{target: "gone", outcome: "verified"}]} = settled(ctx, 1)
    refute File.exists?(path)
  end

  test "a heavy run's lease refuses the pass", ctx do
    path = ended!(ctx, "t9", "unit/nine")
    req = %{id: "h", class: :heavy, module: "m", account: nil, units: %{"slot" => 1}}

    assert {:ok, %{id: id}} =
             Scheduler.request(ctx.scheduler, Map.put(req, :holder, {"work", "h"}))

    assert {:refused, {:heavy, {:held, [^id]}}} = Sessions.tidy(ctx.tidy, dry: false)
    assert File.exists?(path)
    assert {:ok, []} = Acts.rows(ctx.acts, act: "tidy_worktrees")
  end

  test "the cap bounds a pass, and the next pass goes on after it", ctx do
    a = ended!(ctx, "ta", "unit/a")
    b = ended!(ctx, "tb", "unit/b")

    assert {:ok, [%{path: ^a}]} = Sessions.tidy(ctx.tidy, cap: 1)
    assert {:ok, [%{path: ^b}]} = Sessions.tidy(ctx.tidy, cap: 1)
    assert {:ok, [%{path: ^a}]} = Sessions.tidy(ctx.tidy, cap: 1)
  end

  test "a pass over named trees: dirty and live are refused, pushed is removed", ctx do
    dirty = ended!(ctx, "tc", "unit/c")
    File.write!(Path.join(dirty, "notes.txt"), "not committed\n")
    pushed = ended!(ctx, "td", "unit/d")
    commit_in!(ctx, pushed, "b.txt")
    git!(ctx, ["-C", pushed, "push", "-q", "origin", "HEAD:refs/heads/unit/d"])
    assert {:ok, _} = Sessions.start(ctx.tidy, "te", ctx.account, tree_launch(ctx, "unit/e"))
    live = Path.join(ctx.root, "te")

    named = &Sessions.tidy(ctx.tidy, scope: {:names, [&1]}, dry: false)
    assert {:ok, [%{path: ^dirty, verdict: {:keep, :dirty}}]} = named.("tc")
    assert {:ok, [%{path: ^live, verdict: {:keep, {:live, "running"}}}]} = named.("te")
    assert {:ok, [%{path: ^pushed, verdict: {:queued, :pushed}}]} = named.("td")
    assert {:ok, [%{target: "td", outcome: "verified"}]} = settled(ctx, 1)
    assert File.exists?(dirty) and File.exists?(live)
    refute File.exists?(pushed)
    assert {:refused, {:bad, :scope}} = Sessions.tidy(ctx.tidy, scope: {:names, "td"})
  end

  # A delegate's tree, started, stopped and ended for good, never released (F-640's kept).
  defp ended!(ctx, name, branch) do
    path = stopped!(ctx, name, branch)
    assert {:ok, :ended} = Sessions.ended(ctx.tidy, name)
    assert %{released_at: nil} = Table.get(ctx.table, "test", name)
    path
  end

  defp stopped!(ctx, name, branch) do
    assert {:ok, _} = Sessions.start(ctx.tidy, name, ctx.account, tree_launch(ctx, branch))
    assert {:ok, :stopped} = Sessions.stop(ctx.tidy, name, press: @press)
    Path.join(ctx.root, name)
  end

  # A new file committed in the tree; answers the new head.
  defp commit_in!(ctx, path, file) do
    File.write!(Path.join(path, file), file <> "\n")
    git!(ctx, ["-C", path, "add", file])
    commit!(ctx, path, file)
    String.trim(git!(ctx, ["-C", path, "rev-parse", "HEAD"]))
  end

  defp commit!(ctx, dir, message, args \\ []) do
    id = ["-c", "user.name=t", "-c", "user.email=t@t"]
    git!(ctx, ["-C", dir] ++ id ++ ["commit", "-q"] ++ args ++ ["-m", message])
  end

  defp settled(ctx, n) do
    await(
      fn ->
        {:ok, rows} = Acts.rows(ctx.acts, act: "remove_worktree")
        if length(rows) == n and Enum.all?(rows, &(&1.status == "settled")), do: {:ok, rows}
      end,
      scaled(15_000)
    )
  end

  defp tree_launch(ctx, branch) do
    project = %{
      name: "app",
      repo: ctx.repo,
      trunk: "main",
      remote: "origin",
      setup: [[program!(:sh), "-c", "echo built >> built.log"]],
      setup_timeout: scaled(10_000),
      env: %{"HOME" => ctx.dir}
    }

    SessionsSetup.launch(ctx, :at_start)
    |> Keyword.delete(:cwd)
    |> Keyword.merge(kind: :delegate, parent: "main")
    |> Keyword.put(:worktree, %{project: project, branch: branch})
  end

  defp git_ok?(ctx, args), do: elem(git(ctx, args), 1) == 0

  # git in an empty environment, on this test's own repositories only.
  defp git!(ctx, args) do
    {out, status} = git(ctx, args)
    if status != 0, do: raise("git #{inspect(args)}: #{out}")
    out
  end

  defp git(ctx, args) do
    System.cmd(program!(:env), ["-i", "HOME=#{ctx.dir}", program!(:git) | args],
      stderr_to_stdout: true
    )
  end
end
