defmodule CodingAgentFramework.UnitGitTest do
  @moduledoc """
  `unit_git`'s ops (F-696, `UnitPush.tla`) on a real repository whose origin is a bare repo in
  this test's own directory. The agent rows are the test's own maps; `remove_worktree`'s
  checks are F-689's, tested with `Sessions` in `sessions_tidy_test.exs`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [program!: 1, test_dir: 0]

  alias CodingAgentFramework.{Acts, TestHost, UnitGit}

  doctest UnitGit

  setup do
    dir = test_dir()
    {remote, repo} = {Path.join(dir, "remote.git"), Path.join(dir, "repo")}
    git!(dir, ["init", "-q", "--bare", "-b", "main", remote])
    git!(dir, ["init", "-q", "-b", "main", repo])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(dir, ["-C", repo, "add", "."])
    commit!(dir, repo, "init")
    git!(dir, ["-C", repo, "remote", "add", "origin", remote])
    git!(dir, ["-C", repo, "push", "-q", "origin", "main"])
    tree = Path.join(dir, "tree")
    git!(dir, ["-C", repo, "worktree", "add", "-q", "-b", "unit/one", tree, "origin/main"])

    acts =
      start_supervised!(
        {Acts, db: Path.join(dir, "acts.db"), start_id: "s1", host: "ws", instance: "a"}
      )

    rows = %{
      "u1" => %{project: "app", branch: "unit/one", cwd: tree, parent: "m"},
      "u2" => %{project: "app", branch: "unit/two", cwd: tree, parent: "m"},
      "m" => %{project: "app", branch: nil, cwd: repo, parent: nil}
    }

    test = self()

    {:ok, git} =
      UnitGit.new(
        programs: TestHost.programs(),
        env: [
          {"HOME", dir}
          | for(
              k <- ~w(AUTHOR COMMITTER),
              f <- [{"NAME", "t"}, {"EMAIL", "t@t"}],
              do: {"GIT_#{k}_#{elem(f, 0)}", elem(f, 1)}
            )
        ],
        acts: acts,
        row: &rows[&1],
        project: fn "app" -> {:ok, %{trunk: "main", remote: "origin"}} end,
        remove: fn name ->
          send(test, {:remove, name})
          {:ok, [%{path: tree, name: name, verdict: {:keep, :dirty}}]}
        end,
        timeout: TestHost.scaled(30_000)
      )

    {:ok, dir: dir, remote: remote, repo: repo, tree: tree, acts: acts, git: git}
  end

  test "a push, then a force push leased against the recorded sha", ctx do
    first = commit_in!(ctx, "b.txt")
    assert {:ok, %{old: nil, new: ^first, forced: false}} = push(ctx)
    assert remote_head(ctx) == first

    # The agent rewrites its own commit, and the lease names the sha the first push recorded.
    commit!(ctx.dir, ctx.tree, "b again", ["--amend"])
    second = head(ctx)
    assert {:ok, %{old: ^first, new: ^second, forced: true}} = push(ctx, true)
    assert remote_head(ctx) == second

    assert {:ok, [a, b]} = Acts.rows(ctx.acts, act: "unit_git_push")
    assert %{actor: "u1", target: "branch:app/unit/one", outcome: "verified"} = a
    assert %{"old" => ^first, "new" => ^second, "branch" => "unit/one"} = JSON.decode!(b.detail)
  end

  test "a lease is refused once someone else pushed the branch", ctx do
    commit_in!(ctx, "b.txt")
    assert {:ok, _} = push(ctx)

    other = Path.join(ctx.dir, "other")
    git!(ctx.dir, ["clone", "-q", "-b", "unit/one", ctx.remote, other])
    File.write!(Path.join(other, "c.txt"), "theirs\n")
    git!(ctx.dir, ["-C", other, "add", "."])
    commit!(ctx.dir, other, "theirs")
    git!(ctx.dir, ["-C", other, "push", "-q", "origin", "unit/one"])
    theirs = remote_head(ctx)

    # A fetch moves the tracking ref onto their push; the lease is still caf's record.
    git!(ctx.dir, ["-C", ctx.tree, "fetch", "-q", "origin"])
    commit!(ctx.dir, ctx.tree, "mine", ["--amend"])
    assert {:refused, :stale_lease} = push(ctx, true)
    assert remote_head(ctx) == theirs
    assert {:refused, :not_fast_forward} = push(ctx)
    assert remote_head(ctx) == theirs
  end

  test "a first force push leases on an absent branch", ctx do
    commit_in!(ctx, "b.txt")
    git!(ctx.dir, ["-C", ctx.tree, "push", "-q", "origin", "HEAD:refs/heads/unit/one"])
    commit!(ctx.dir, ctx.tree, "again", ["--amend"])
    assert {:refused, :stale_lease} = push(ctx, true)
  end

  test "pushing trunk is refused: a row on trunk, or a worktree on another branch", ctx do
    assert {:refused, :no_branch} = UnitGit.run(ctx.git, "m", %{"op" => "push"})
    git!(ctx.dir, ["-C", ctx.tree, "checkout", "-q", "--detach"])
    assert {:refused, {:not_own_branch, :detached}} = push(ctx)

    git!(ctx.dir, ["-C", ctx.tree, "checkout", "-q", "-b", "main-copy"])
    assert {:refused, {:not_own_branch, "main-copy"}} = push(ctx)
    assert {:ok, []} = Acts.rows(ctx.acts, act: "unit_git_push")
  end

  test "another agent's branch is refused, and no argument names a branch", ctx do
    # u2's row names unit/two, but the tree is on u1's unit/one.
    assert {:refused, {:not_own_branch, "unit/one"}} =
             UnitGit.run(ctx.git, "u2", %{"op" => "push"})

    for bad <- ~w(branch no_verify author hooks_path config) do
      assert {:refused, {:bad, ^bad}} = UnitGit.run(ctx.git, "u1", %{"op" => "push", bad => "x"})
    end
  end

  test "sync rebases onto trunk, and refuses a dirty tree", ctx do
    mine = commit_in!(ctx, "b.txt")
    File.write!(Path.join(ctx.repo, "t.txt"), "trunk\n")
    git!(ctx.dir, ["-C", ctx.repo, "add", "."])
    commit!(ctx.dir, ctx.repo, "trunk")
    git!(ctx.dir, ["-C", ctx.repo, "push", "-q", "origin", "main"])

    File.write!(Path.join(ctx.tree, "notes.txt"), "not committed\n")
    assert {:refused, :dirty} = sync(ctx)
    assert head(ctx) == mine
    assert File.exists?(Path.join(ctx.tree, "notes.txt"))

    File.rm!(Path.join(ctx.tree, "notes.txt"))
    assert {:ok, %{old: ^mine, new: new, onto: "origin/main"}} = sync(ctx)
    assert new != mine and File.exists?(Path.join(ctx.tree, "t.txt"))

    assert {:ok, [%{outcome: "failed"}, %{outcome: "verified"}]} =
             Acts.rows(ctx.acts, act: "unit_git_sync")
  end

  test "sync on a conflict leaves the rebase in progress and names the files", ctx do
    File.write!(Path.join(ctx.tree, "a.txt"), "mine\n")
    commit!(ctx.dir, ctx.tree, "mine", ["-a"])
    File.write!(Path.join(ctx.repo, "a.txt"), "theirs\n")
    commit!(ctx.dir, ctx.repo, "theirs", ["-a"])
    git!(ctx.dir, ["-C", ctx.repo, "push", "-q", "origin", "main"])

    assert {:refused, {:conflict, ["a.txt"]}} = sync(ctx)
    assert {:refused, :rebase_in_progress} = sync(ctx)
    assert {:refused, :rebase_in_progress} = push(ctx)
    git!(ctx.dir, ["-C", ctx.tree, "rebase", "--abort"])
  end

  test "remove_worktree: F-689's refusal, its own or its child's, never another's", ctx do
    assert {:refused, :dirty} = UnitGit.run(ctx.git, "u1", %{"op" => "remove_worktree"})
    assert_received {:remove, "u1"}

    assert {:refused, :dirty} =
             UnitGit.run(ctx.git, "m", %{"op" => "remove_worktree", "agent" => "u1"})

    assert {:refused, :not_your_delegate} =
             UnitGit.run(ctx.git, "u2", %{"op" => "remove_worktree", "agent" => "u1"})

    assert {:ok, [_, _]} = Acts.rows(ctx.acts, act: "unit_git_remove_worktree")
  end

  test "an agent's commit is its branch's, a main session's is its checkout's", ctx do
    commit = commit_in!(ctx, "b.txt")
    assert UnitGit.commit(ctx.git, "u1") == {:ok, commit}

    # The branch counts, and not what the worktree has checked out.
    git!(ctx.dir, ["-C", ctx.tree, "checkout", "-q", "--detach", "HEAD~1"])
    assert head(ctx) != commit
    assert UnitGit.commit(ctx.git, "u1") == {:ok, commit}

    main = String.trim(git!(ctx.dir, ["-C", ctx.repo, "rev-parse", "main"]))
    assert UnitGit.commit(ctx.git, "m") == {:ok, main}
  end

  test "an agent with no commit has none, and a git that fails says so", ctx do
    plain = Path.join(ctx.dir, "plain")
    File.mkdir_p!(plain)
    empty = Path.join(ctx.dir, "empty")
    git!(ctx.dir, ["init", "-q", "-b", "main", empty])

    at = fn row -> UnitGit.commit(%{ctx.git | row: fn _ -> row end}, "a") end
    assert at.(nil) == {:ok, nil}
    assert at.(%{branch: nil, cwd: plain}) == {:ok, nil}
    assert at.(%{branch: nil, cwd: empty}) == {:ok, nil}
    assert at.(%{branch: "unit/none", cwd: ctx.tree}) == {:ok, nil}

    assert {:refused, {:git, "rev-parse", 128, _}} =
             at.(%{branch: nil, cwd: Path.join(ctx.dir, "gone")})
  end

  defp push(ctx, force \\ nil) do
    args = if force, do: %{"op" => "push", "force_with_lease" => true}, else: %{"op" => "push"}
    UnitGit.run(ctx.git, "u1", args)
  end

  defp sync(ctx), do: UnitGit.run(ctx.git, "u1", %{"op" => "sync"})

  defp head(ctx), do: String.trim(git!(ctx.dir, ["-C", ctx.tree, "rev-parse", "HEAD"]))

  defp remote_head(ctx),
    do: String.trim(git!(ctx.dir, ["--git-dir", ctx.remote, "rev-parse", "unit/one"]))

  defp commit_in!(ctx, file) do
    File.write!(Path.join(ctx.tree, file), file <> "\n")
    git!(ctx.dir, ["-C", ctx.tree, "add", file])
    commit!(ctx.dir, ctx.tree, file)
    head(ctx)
  end

  defp commit!(dir, repo, message, args \\ []) do
    id = ["-c", "user.name=t", "-c", "user.email=t@t"]
    git!(dir, ["-C", repo] ++ id ++ ["commit", "-q"] ++ args ++ ["-m", message])
  end

  # git in an empty environment, on this test's own repositories only.
  defp git!(dir, args) do
    {out, status} =
      System.cmd(program!(:env), ["-i", "HOME=#{dir}", program!(:git) | args],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("git #{inspect(args)}: #{out}")
    out
  end
end
