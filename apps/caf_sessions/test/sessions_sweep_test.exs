defmodule CodingAgentFramework.SessionsSweepTest do
  @moduledoc """
  The sweep of a worktree no one needs (F-311, `Start.tla`'s SweepBegins and SweepRemoves), on
  a real git repository in this test's own directory with the interactive stand-in for Claude
  Code. A delegate is stopped, then ended for good (`Sessions.ended/3`, as `Delegates` asks)
  and released by its main (F-640), or only stopped, which a resume may still take. Each test
  waits on an act settling, never a sleep, and counts act rows.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Copies, Host, Programs, Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.Table

  setup {SessionsSetup, :sessions}

  setup ctx do
    repo = Path.join(ctx.dir, "repo")
    git!(ctx, ["init", "-q", "-b", "main", repo])
    File.write!(Path.join(repo, ".gitignore"), "built.log\n")
    git!(ctx, ["-C", repo, "add", ".gitignore"])
    git!(ctx, ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"])
    {root, 0} = System.cmd(program!(:sh), ["-c", ~S(cd -- "$1" && pwd -P), "sh", ctx.dir])
    # The setup's Sessions has neither: the sweep's runs beside it on the same table.
    acts =
      start_supervised!(
        {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"}
      )

    used = start_supervised!(Supervisor.child_spec({Agent, fn -> %{} end}, id: :used))
    me = self()

    uses = fn %{name: name} = place ->
      send(me, {:uses, place})
      {:ok, Agent.get(used, &Map.get(&1, name, []))}
    end

    spec = {Sessions, Keyword.merge(ctx.opts, acts: acts, uses: uses)}
    sessions = start_supervised!(Supervisor.child_spec(spec, id: :sweeper, restart: :temporary))

    {:ok,
     repo: repo,
     root: Path.join(String.trim(root), "worktrees/app"),
     acts: acts,
     used: used,
     sweeper: sessions}
  end

  test "a delegate ended for good: its clean tree is removed, its branch stays, one act", ctx do
    path = ended!(ctx, "d1", "unit/one")
    head = String.trim(git!(ctx, ["-C", path, "rev-parse", "HEAD"]))

    assert {:ok, 1} = Sessions.sweep(ctx.sweeper, ["d1"])
    assert {:ok, [act]} = settled(ctx, 1)
    assert %{actor: "framework", target: "d1", act: "remove_worktree", outcome: "verified"} = act
    assert %{"path" => ^path, "branch" => "unit/one", "head" => ^head} = JSON.decode!(act.detail)

    refute File.exists?(path)
    refute git!(ctx, ["-C", ctx.repo, "worktree", "list"]) =~ path
    assert String.trim(git!(ctx, ["-C", ctx.repo, "rev-parse", "unit/one"])) == head
  end

  test "KeptUntilReleased: an ended delegate's tree stays until its main releases it", ctx do
    path = kept!(ctx, "k1", "unit/k-one")
    File.write!(Path.join(path, "built.log"), "the builder's log\n")
    assert %{worktree: "added; " <> _, released_at: nil} = Table.get(ctx.table, "test", "k1")
    assert Table.get(ctx.table, "test", "k1").worktree =~ ~r/; kept\z/

    # The end's sweep and the tree's start pass it: no act, no read of its uses.
    assert {:ok, 1} = Sessions.sweep(ctx.sweeper, ["k1"])
    assert {:ok, 1} = Sessions.sweep(ctx.sweeper, :all)
    assert {:ok, []} = Acts.rows(ctx.acts, act: "remove_worktree")
    refute_received {:uses, %{name: "k1"}}
    assert File.read!(Path.join(path, "built.log")) == "the builder's log\n"

    # The release lets its sweep take it; the branch stays. A second release asks again.
    head = String.trim(git!(ctx, ["-C", path, "rev-parse", "HEAD"]))
    assert {:ok, :released} = Sessions.release_worktree(ctx.sweeper, "k1")
    assert {:ok, [%{target: "k1", outcome: "verified"}]} = settled(ctx, 1)
    refute File.exists?(path)
    assert String.trim(git!(ctx, ["-C", ctx.repo, "rev-parse", "unit/k-one"])) == head
    assert %{released_at: at} = Table.get(ctx.table, "test", "k1")
    assert is_integer(at)
    assert {:ok, :already} = Sessions.release_worktree(ctx.sweeper, "k1")
  end

  test "a release is refused while the agent has not ended", ctx do
    stopped!(ctx, "k2", "unit/k-two")
    assert {:refused, {:not_ended, "stopped"}} = Sessions.release_worktree(ctx.sweeper, "k2")
    assert {:refused, :no_session} = Sessions.release_worktree(ctx.sweeper, "nobody")
    assert %{released_at: nil} = Table.get(ctx.table, "test", "k2")
  end

  test "a start of the name takes its kept tree as it is, changes and all", ctx do
    path = kept!(ctx, "k3", "unit/k-three")
    File.write!(Path.join(path, "notes.txt"), "not committed\n")

    assert {:ok, _} =
             Sessions.start(ctx.sweeper, "k3", ctx.account, tree_launch(ctx, "unit/k-three"))

    assert File.read!(Path.join(path, "notes.txt")) == "not committed\n"
    assert %{worktree: "reused" <> _, released_at: nil} = Table.get(ctx.table, "test", "k3")

    # Another name on that branch is refused with the kept tree's path, which names its agent.
    other = tree_launch(ctx, "unit/k-three")

    assert {:refused, {:worktree, {:branch_in, ^path}}} =
             Sessions.start(ctx.sweeper, "k4", ctx.account, other)
  end

  test "SweepsOnlyUnusable: a stopped delegate that may be resumed keeps its tree", ctx do
    kept = stopped!(ctx, "d2", "unit/two")
    swept = ended!(ctx, "d3", "unit/three")

    # The kept name's turn comes first; once the other's act settled, it was passed.
    assert {:ok, 2} = Sessions.sweep(ctx.sweeper, ["d2", "d3"])
    assert {:ok, [%{target: "d3", outcome: "verified"}]} = settled(ctx, 1)
    assert File.exists?(kept) and not File.exists?(swept)
    refute_received {:uses, %{name: "d2"}}

    # A resume takes it as it is.
    launch = tree_launch(ctx, "unit/two")
    assert {:ok, _} = Sessions.resume(ctx.sweeper, "d2", ctx.account, "earlier", launch)
  end

  test "RemovedWasClean: an untracked file keeps the tree, and the act reads refused", ctx do
    path = ended!(ctx, "d4", "unit/four")
    File.write!(Path.join(path, "notes.txt"), "not committed\n")

    assert {:ok, 1} = Sessions.sweep(ctx.sweeper, ["d4"])
    assert {:ok, [act]} = settled(ctx, 1)
    assert %{outcome: "failed", answer: answer} = act
    assert JSON.decode!(answer) == ["refused", ["worktree", "dirty"]]
    assert File.read!(Path.join(path, "notes.txt")) == "not committed\n"

    # Clean again, the tree's next start tries it once more: the refusal freed its state.
    File.rm!(Path.join(path, "notes.txt"))
    assert {:ok, 1} = Sessions.sweep(ctx.sweeper, :all)
    assert {:ok, [_, %{outcome: "verified"}]} = settled(ctx, 2)
    refute File.exists?(path)
  end

  test "a job, service or copy that uses the tree keeps it", ctx do
    path = ended!(ctx, "d5", "unit/five")
    Agent.update(ctx.used, &Map.put(&1, "d5", ["service web"]))

    assert {:ok, 1} = Sessions.sweep(ctx.sweeper, ["d5"])
    assert {:ok, [%{outcome: "failed", reason: reason}]} = settled(ctx, 1)
    assert JSON.decode!(reason) == ["used", ["service web"]]
    assert File.exists?(path)
  end

  test "NoSweepHold: a start at a path a sweep has taken is refused until it ends", ctx do
    path = ended!(ctx, "d6", "unit/six")
    me = self()
    gate = start_supervised!(Supervisor.child_spec({Agent, fn -> nil end}, id: :gate))

    # This Sessions' uses waits for the test, so the sweep holds the path meanwhile.
    uses = fn place ->
      send(me, {:holding, place})
      {:ok, _} = await(fn -> Agent.get(gate, & &1) end, scaled(10_000))
      {:ok, []}
    end

    spec = {Sessions, Keyword.merge(ctx.opts, acts: ctx.acts, uses: uses)}
    held = start_supervised!(Supervisor.child_spec(spec, id: :held, restart: :temporary))

    assert {:ok, 1} = Sessions.sweep(held, ["d6"])
    assert_receive {:holding, %{path: ^path}}, scaled(10_000)
    launch = tree_launch(ctx, "unit/six")
    assert {:refused, {:worktree, :removing}} = Sessions.start(held, "d6", ctx.account, launch)

    Agent.update(gate, fn _ -> {:ok, :go} end)
    assert {:ok, [%{outcome: "verified"}]} = settled(ctx, 1)
    refute File.exists?(path)
  end

  test "a path outside the framework's worktrees is never read or touched", ctx do
    # A worktree the framework did not make, as a person's tool makes one in the checkout.
    outside = Path.join([ctx.repo, ".claude", "worktrees", "x"])
    git!(ctx, ["-C", ctx.repo, "worktree", "add", "-q", "-b", "unit/x", outside])

    launch =
      SessionsSetup.launch(ctx, :at_start)
      |> Keyword.merge(delegate())
      |> Keyword.put(:cwd, outside)

    assert {:ok, _} = Sessions.start(ctx.sweeper, "d7", ctx.account, launch)
    assert {:ok, :stopped} = Sessions.stop(ctx.sweeper, "d7", press: @press)
    assert {:ok, :ended} = Sessions.ended(ctx.sweeper, "d7")
    released!(ctx, "d7")
    swept = ended!(ctx, "d8", "unit/eight")

    assert {:ok, 2} = Sessions.sweep(ctx.sweeper, ["d7", "d8"])
    assert {:ok, [%{target: "d8"}]} = settled(ctx, 1)
    refute_received {:uses, %{name: "d7"}}
    assert File.exists?(outside) and not File.exists?(swept)
    assert git!(ctx, ["-C", ctx.repo, "worktree", "list"]) =~ outside
  end

  test "the sweep at the tree's start removes the ended ones and no others", ctx do
    a = ended!(ctx, "d9", "unit/nine")
    b = ended!(ctx, "d10", "unit/ten")
    kept = stopped!(ctx, "d11", "unit/eleven")

    assert {:ok, 2} = Sessions.sweep(ctx.sweeper, :all)
    assert {:ok, acts} = settled(ctx, 2)
    assert Enum.sort(Enum.map(acts, & &1.target)) == ["d10", "d9"]
    assert Enum.all?(acts, &(&1.outcome == "verified"))
    refute File.exists?(a) or File.exists?(b)
    assert File.exists?(kept)

    # Swept already: the next start's sweep finds them unlisted and writes no act for them,
    # only for the one ended since, whose turn comes last.
    c = ended!(ctx, "d12", "unit/twelve")
    assert {:ok, 3} = Sessions.sweep(ctx.sweeper, :all)
    assert {:ok, acts} = settled(ctx, 3)
    assert Enum.count(acts, &(&1.target == "d12")) == 1
    refute File.exists?(c)
  end

  test "CutTreeSwept: a removal a restart cut, the tree still there, is swept again", ctx do
    path = ended!(ctx, "d13", "unit/thirteen")
    {cut, state} = cut!(ctx, "d13", path)

    # Acts keeps the cut row's state claimed, so the next attempt is keyed after it.
    assert {:ok, 1} = Sessions.sweep(ctx.sweeper, ["d13"])
    assert {:ok, [first, again]} = tree_acts(ctx, "d13", 2)
    assert %{id: ^cut, status: "interrupted", state: ^state} = first
    assert %{status: "settled", outcome: "verified"} = again
    assert again.state == "#{state}~#{cut}"
    # The sweep's own claim names Sessions as its healer, so a restart of it closes the claim.
    assert %{"healer" => "sessions:" <> _} = JSON.decode!(again.detail)
    refute File.exists?(path)
  end

  describe "a swept tree's copies on another host (F-323, Start.tla's CopyRemoved)" do
    # No remote machine: the host's ssh is a stand-in that drops ssh's own arguments and runs
    # the command here, as the surface's and Copies' host tests do. The copy is made as a
    # remote job makes it, by a sync of the worktree on the job's turn.
    setup ctx do
      ssh = Path.join(ctx.dir, "ssh")

      File.write!(ssh, """
      #!#{program!(:bash)}
      while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
      shift
      exec #{program!(:sh)} -c "$*"
      """)

      File.chmod!(ssh, 0o755)
      {:ok, mac} = Programs.new(Host.ssh("mac", ssh, "mac", program!(:kill)), programs().paths)
      dir = Path.join(ctx.dir, "copies")
      own = %{"app" => "/src/app_alpha"}
      copies = start_supervised!({Copies, dir: dir, programs: programs(), checkouts: own})

      config = %{
        hosts: %{"mac" => %{programs: mac, dir: Path.join(ctx.dir, "mac")}},
        copies: copies
      }

      # As the surface lists them: the tree's own copies, and its project's nested checkout
      # copies whose folder is gone (F-460).
      checkout = Path.join(ctx.dir, "checkout")

      of = &Copies.Held.swept(config, &1, checkout, 10_000)

      spec =
        {Sessions,
         Keyword.merge(ctx.opts, acts: ctx.acts, uses: fn _ -> {:ok, []} end, copies: of)}

      copier = start_supervised!(Supervisor.child_spec(spec, id: :copier, restart: :temporary))
      {:ok, copier: copier, copies: copies, mac: mac, checkout: checkout}
    end

    test "the sweep removes the tree's nested copies and the checkout's gone ones (F-460)", ctx do
      {path, copy} = copied!(ctx, "c5", "unit/c5")
      File.mkdir_p!(Path.join(ctx.checkout, ".claude/worktrees/kept"))

      [own, vendor, gone, kept] =
        for name <- [
              "c5",
              "c5+vendor",
              "+checkout+.claude+worktrees+gone",
              "+checkout+.claude+worktrees+kept"
            ] do
          nested = %{copy | name: name}
          if name != "c5", do: synced!(ctx, nested, path)
          {:ok, {folder, _lock}} = Copies.place(nested)
          assert File.exists?(Path.join([folder, "app_alpha", ".gitignore"]))
          folder
        end

      assert {:ok, 1} = Sessions.sweep(ctx.copier, ["c5"])
      assert {:ok, [%{outcome: "verified"}]} = settled(ctx, 1)
      # One act per copy, each keyed by the copy's own name, though all are on one host.
      assert {:ok, acts} = settled(ctx, 3, "remove_copy")
      assert Enum.all?(acts, &(&1.outcome == "verified"))
      assert 3 == acts |> Enum.map(& &1.state) |> Enum.uniq() |> length()
      for folder <- [own, vendor, gone], do: refute(File.exists?(folder))
      assert File.exists?(kept)
      assert [%{name: "+checkout+.claude+worktrees+kept"}] = Copies.turns(ctx.copies)
    end

    test "a numbered copy stays and forgets the removed tree, also while a run holds it", ctx do
      {path, copy} = copied!(ctx, "c6", "unit/c6")
      numbered = %{copy | name: "+copy-1"}
      synced!(ctx, numbered, path)
      named = fn -> Copies.numbered(ctx.copies, "mac", copy.project) end
      assert {:ok, [%{worktree: ^path}]} = named.()
      assert {:ok, :taken} = Copies.take(ctx.copies, numbered, "r-6")

      assert {:ok, 1} = Sessions.sweep(ctx.copier, ["c6"])

      # The one act is the named copy's. No copy of a project goes while a run holds one (F-662), so a
      # later sweep removes it.
      assert {:ok, [%{outcome: "failed", reason: why}]} = settled(ctx, 1, "remove_copy")
      assert why == ~s(["project_busy","+copy-1"])
      assert {:ok, [%{name: "+copy-1", worktree: nil}]} = named.()
      turns = Copies.turns(ctx.copies)
      assert %{holder: "r-6"} = Enum.find(turns, &(&1.name == "+copy-1"))
    end

    test "the sweep removes the tree, then its copy on the other host, each an act", ctx do
      {path, copy} = copied!(ctx, "c1", "unit/c1")
      {:ok, {folder, _lock}} = Copies.place(copy)
      assert File.exists?(Path.join([folder, "app_alpha", ".gitignore"]))

      assert {:ok, 1} = Sessions.sweep(ctx.copier, ["c1"])
      assert {:ok, [tree]} = settled(ctx, 1)
      assert %{target: "c1", outcome: "verified"} = tree
      assert {:ok, [act]} = settled(ctx, 1, "remove_copy")
      assert %{actor: "framework", target: "c1", outcome: "verified"} = act
      assert %{"host" => "mac", "path" => ^folder, "worktree" => ^path} = JSON.decode!(act.detail)
      refute File.exists?(path) or File.exists?(folder)
      assert Copies.turns(ctx.copies) == []
    end

    test "a host that refuses keeps the copy, failed; the next sweep removes it", ctx do
      {path, copy} = copied!(ctx, "c2", "unit/c2")
      {:ok, {folder, _lock}} = Copies.place(copy)
      # A project folder the copy cannot be renamed out of: the removal's host step runs and
      # refuses (F-667).
      tree = Path.join(folder, "app_alpha")
      project = Path.dirname(folder)
      File.chmod!(project, 0o555)
      on_exit(fn -> File.chmod(project, 0o755) end)

      assert {:ok, 1} = Sessions.sweep(ctx.copier, ["c2"])
      assert {:ok, [%{outcome: "verified"}]} = settled(ctx, 1)
      assert {:ok, [act]} = settled(ctx, 1, "remove_copy")
      assert %{outcome: "failed", reason: reason} = act
      assert ["rm", 1 | _] = JSON.decode!(reason)
      refute File.exists?(path)
      assert File.exists?(Path.join(tree, ".gitignore"))

      # The cause cleared, the next sweep finds the tree absent and tries the copy again.
      File.chmod!(project, 0o755)
      assert {:ok, 1} = Sessions.sweep(ctx.copier, ["c2"])
      assert {:ok, [_, %{outcome: "verified"}]} = settled(ctx, 2, "remove_copy")
      assert {:ok, [_]} = settled(ctx, 1)
      refute File.exists?(folder)
    end

    test "a removal cut after git removed the tree: recorded verified, then the copy", ctx do
      {path, copy} = copied!(ctx, "c3", "unit/c3")
      {:ok, {folder, _lock}} = Copies.place(copy)
      {cut, state} = cut!(ctx, "c3", path)
      # The cut sweep's removal did run.
      git!(ctx, ["-C", ctx.repo, "worktree", "remove", path])

      assert {:ok, 1} = Sessions.sweep(ctx.copier, ["c3"])
      assert {:ok, [_]} = settled(ctx, 1, "remove_copy")
      assert {:ok, [first, gone]} = tree_acts(ctx, "c3", 2)
      assert %{id: ^cut, status: "interrupted"} = first
      assert %{status: "settled", outcome: "verified", state: gone_state} = gone
      assert gone_state == "#{state}~#{cut}"
      assert %{"cut" => ^cut, "path" => ^path} = JSON.decode!(gone.detail)
      refute File.exists?(folder)

      # Recorded once: the next sweep finds the tree absent and writes no act of it. The sweeps
      # run in turn, so once the other name's act settled, this one's sweep has ended.
      other = ended!(ctx, "c4", "unit/c4")
      assert {:ok, 2} = Sessions.sweep(ctx.copier, ["c3", "c4"])
      assert {:ok, [%{outcome: "verified"}]} = tree_acts(ctx, "c4", 1)
      assert {:ok, [_, _]} = tree_acts(ctx, "c3", 2)
      refute File.exists?(other)
    end

    defp synced!(ctx, copy, path) do
      assert {:ok, :taken} = Copies.take(ctx.copies, copy, "job")

      assert {:ok, _} =
               Copies.sync(ctx.copies, copy, "job", path,
                 timeout: scaled(10_000),
                 lock_wait: scaled(5_000)
               )

      assert {:ok, :given} = Copies.give_back(ctx.copies, copy, "job")
    end

    # A delegate's tree with a copy on the other host, synced while it ran, then ended for good.
    defp copied!(ctx, name, branch) do
      launch = tree_launch(ctx, branch)
      assert {:ok, _} = Sessions.start(ctx.copier, name, ctx.account, launch)
      path = Path.join(ctx.root, name)
      # The copy is a group; the tree synced into it is the checkout's, by its folder name.
      copy = %{programs: ctx.mac, dir: Path.join(ctx.dir, "mac"), project: "app", name: name}
      copy = Map.put(copy, :tree, "app_alpha")
      assert {:ok, :taken} = Copies.take(ctx.copies, copy, "job-" <> name)
      sync = [timeout: scaled(10_000), lock_wait: scaled(5_000)]
      assert {:ok, _} = Copies.sync(ctx.copies, copy, "job-" <> name, path, sync)
      assert {:ok, :given} = Copies.give_back(ctx.copies, copy, "job-" <> name)
      assert {:ok, :stopped} = Sessions.stop(ctx.copier, name, press: @press)
      assert {:ok, :ended} = Sessions.ended(ctx.copier, name)
      released!(ctx, name)
      {path, copy}
    end
  end

  # A delegate's tree, started, stopped, ended for good and released by its main, as
  # `release_worktree/3` writes it, but without the sweep that release asks: each test asks
  # its own.
  # Answers its path.
  defp ended!(ctx, name, branch) do
    path = kept!(ctx, name, branch)
    released!(ctx, name)
    path
  end

  defp released!(ctx, name) do
    %{id: id} = Table.get(ctx.table, "test", name)
    Table.update(ctx.table, id, released_at: System.os_time(:millisecond))
  end

  # A delegate's tree, started, stopped and ended for good: kept for its main (F-640).
  defp kept!(ctx, name, branch) do
    path = stopped!(ctx, name, branch)
    assert {:ok, :ended} = Sessions.ended(ctx.sweeper, name)
    path
  end

  # A delegate's tree, started and stopped: free, and still resumable.
  defp stopped!(ctx, name, branch) do
    launch = tree_launch(ctx, branch)
    assert {:ok, _} = Sessions.start(ctx.sweeper, name, ctx.account, launch)
    assert {:ok, :stopped} = Sessions.stop(ctx.sweeper, name, press: @press)
    Path.join(ctx.root, name)
  end

  defp delegate, do: [kind: :delegate, parent: "main"]

  # A sweep's removal act of the tree at `path`, claimed as the sweep claims it and closed as a
  # restart closes it: interrupted, its state still claimed. Answers its id and state.
  defp cut!(ctx, name, path) do
    head = String.trim(git!(ctx, ["-C", path, "rev-parse", "HEAD"]))
    state = "#{path}@#{head}"
    assert {:ok, id} = Acts.claim(ctx.acts, "framework", name, state, :remove_worktree)
    assert {:ok, [^id]} = Acts.interrupt(ctx.acts, "framework")
    {id, state}
  end

  # The `n` removal acts of `name`'s tree, once the newest has ended.
  defp tree_acts(ctx, name, n) do
    await(
      fn ->
        {:ok, rows} = Acts.rows(ctx.acts, target: name, act: "remove_worktree")
        if length(rows) == n and List.last(rows).status == "settled", do: {:ok, rows}
      end,
      scaled(15_000)
    )
  end

  # The rows of `act` once `n` of them settled.
  defp settled(ctx, n, act \\ "remove_worktree") do
    await(
      fn ->
        {:ok, rows} = Acts.rows(ctx.acts)
        rows = Enum.filter(rows, &(&1.act == act))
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
      remote: nil,
      setup: [[program!(:sh), "-c", "echo built >> built.log"]],
      setup_timeout: scaled(10_000),
      env: %{"HOME" => ctx.dir}
    }

    SessionsSetup.launch(ctx, :at_start)
    |> Keyword.delete(:cwd)
    |> Keyword.merge(delegate())
    |> Keyword.put(:worktree, %{project: project, branch: branch})
  end

  # git in an empty environment, on this test's own repository only.
  defp git!(ctx, args) do
    {out, status} =
      System.cmd(program!(:env), ["-i", "HOME=#{ctx.dir}", program!(:git) | args],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("git #{inspect(args)}: #{out}")
    out
  end
end
