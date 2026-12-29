defmodule CodingAgentFramework.SessionsTreeTest do
  @moduledoc """
  `Sessions.Tree` (F-901, `StartTree.tla`) on a real git repository in this test's own directory.
  A stand-in for git runs what a test gives it in place of the checkout, and is git otherwise.
  Each test names the spec's step or property it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Host, Sessions, SessionsSetup, Shell}
  alias CodingAgentFramework.Sessions.{Table, Tree}

  setup do
    dir = physical!(test_dir())
    repo = Path.join(dir, "repo")
    ctx = %{dir: dir, repo: repo}
    git!(ctx, ["init", "-q", "-b", "main", repo])
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(ctx, ["-C", repo, "add", "a.txt"])
    git!(ctx, ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"])
    path = Path.join(dir, "trees/app/w")
    File.mkdir_p!(Path.dirname(path))

    tree = %{path: path, branch: "unit/w", aside: Tree.aside(Path.join(dir, "trees"))}
    project = %{name: "app", repo: repo, trunk: "main", remote: nil, env: %{}}

    reaper =
      start_supervised!(Supervisor.child_spec({Shell.Reaper, programs: programs()}, id: :trees))

    {:ok, Map.merge(ctx, %{path: path, tree: tree, project: project, reaper: reaper})}
  end

  test "Drop: a whole tree has its files, its branch and no mark", ctx do
    assert :ok = Tree.add(run(ctx), ctx.project, ctx.tree, false)
    assert File.read!(Path.join(ctx.path, "a.txt")) == "a\n"
    assert git!(ctx, ["-C", ctx.path, "symbolic-ref", "HEAD"]) == "refs/heads/unit/w\n"
    assert git!(ctx, ["-C", ctx.path, "status", "--porcelain"]) == ""
    assert marks(ctx) == ""
  end

  test "the post-checkout hook has the arguments of an add, and its failure refuses nothing",
       ctx do
    hook = Path.join(ctx.repo, ".git/hooks/post-checkout")
    script(hook, ~s(echo "$@" > "#{ctx.dir}/hook"; exit 1))
    assert :ok = Tree.add(run(ctx), ctx.project, ctx.tree, false)

    head = head(ctx, "main")
    null = String.duplicate("0", String.length(head))
    assert File.read!(Path.join(ctx.dir, "hook")) == "#{null} #{head} 1\n"
  end

  test "RefusedIsClean: a checkout past its bound leaves no directory, record or branch", ctx do
    run = run(ctx, "echo half > \"$2/a.txt\"; exec #{program!(:sleep)} 60")
    bound = [checkout: 300]

    assert {:refused, {:worktree, {:add, {:timeout, 300}}}} =
             Tree.add(run, ctx.project, ctx.tree, false, bound)

    assert gone?(ctx)

    # Clear: what was renamed is deleted later, by its place.
    assert [_] = File.ls!(ctx.tree.aside)
    assert :ok = Tree.clear(run, ctx.tree.aside)
    assert File.ls!(ctx.tree.aside) == []
    assert :ok = Tree.add(run(ctx), ctx.project, ctx.tree, false)
  end

  test "OnlyOwnRemoved: a branch that was there before the start stays", ctx do
    git!(ctx, ["-C", ctx.repo, "branch", "unit/w", "main"])

    assert {:refused, {:worktree, {:add, {:git, :checkout, 7, "no room\n"}}}} =
             Tree.add(run(ctx, "echo no room; exit 7"), ctx.project, ctx.tree, true)

    refute File.exists?(ctx.path)
    assert marks(ctx) == ""
    assert head(ctx, "unit/w") == head(ctx, "main")
  end

  test "OnlyOwnRemoved: a branch with a commit of its own stays, and is named", ctx do
    commit = "-c user.name=t -c user.email=t@t commit -q --allow-empty -m own"
    run = run(ctx, ~s("#{program!(:git)}" -C "$2" #{commit}; exit 7))

    assert {:refused, {:worktree, {:add, {:git, :checkout, 7, _}, left: [branch: "unit/w"]}}} =
             Tree.add(run, ctx.project, ctx.tree, false)

    refute File.exists?(ctx.path)
    assert marks(ctx) == ""
    assert head(ctx, "unit/w") != head(ctx, "main")
  end

  test "OnlyOwnRemoved: a directory someone put in the tree's place stays, and is named", ctx do
    path = ctx.path
    swap = ~s("#{program!(:mv)}" "$2" "$2.moved"; "#{program!(:mkdir)}" "$2"; echo x > "$2/mine")

    assert {:refused, {:worktree, {:add, _, left: [path: ^path, branch: "unit/w"]}}} =
             Tree.add(run(ctx, swap <> "; exit 7"), ctx.project, ctx.tree, false)

    assert File.ls!(path) == ["mine"]
    # The next start of the name is told the same, until a person moves it.
    assert {:refused, {:worktree, {:half_made, left: [path: ^path, branch: "unit/w"]}}} =
             Tree.recover(run(ctx), ctx.project, ctx.tree)

    File.rm_rf!(path)
    assert :ok = Tree.recover(run(ctx), ctx.project, ctx.tree)
    assert gone?(ctx)
  end

  test "Gone: nothing is removed while git's group lives, and the next start takes it back",
       ctx do
    # A host whose kill ends nothing, and a wait that ends at its first turn.
    run = run(ctx, "exec #{program!(:sleep)} 60")
    deaf = script(Path.join(ctx.dir, "deaf"), "exit 0")
    no = script(Path.join(ctx.dir, "no"), "exit 1")
    stuck = %{run | host: Host.local("test", deaf), tools: %{run.tools | sleep: no}}
    path = ctx.path

    assert {:refused, {:worktree, {:add, {:timeout, 300}, left: left}}} =
             Tree.add(stuck, ctx.project, ctx.tree, false, checkout: 300)

    assert [git: pgid, path: ^path, branch: "unit/w"] = left
    assert File.exists?(Path.join(path, ".git"))
    assert marks(ctx) != ""

    {_, 0} = System.cmd(program!(:kill), ["-KILL", "--", "-#{pgid}"])
    assert :ok = Tree.recover(run(ctx), ctx.project, ctx.tree)
    assert gone?(ctx)
  end

  describe "in Sessions" do
    setup {SessionsSetup, :sessions}

    test "OwnNeverBlocks: a tree a restart cut is taken back by the name's next start", ctx do
      at = Path.join(ctx.dir, "at")
      git = standin(ctx, ~s(echo > "#{at}"; exec #{program!(:sleep)} 60))
      stop_supervised!(Sessions)
      opts = [programs: programs(host(), %{git: git})] ++ Keyword.delete(ctx.opts, :programs)

      cut =
        start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :cut, restart: :temporary))

      start = Task.async(fn -> Sessions.start(cut, "w", ctx.account, launch(ctx)) end)
      assert {:ok, _} = await(fn -> if File.exists?(at), do: {:ok, at} end, scaled(10_000))

      Process.exit(cut, :kill)
      assert {:unknown, {:exit, :killed}} = Task.await(start, scaled(5_000))
      assert marks(ctx) =~ "/made/unit/w"

      # Past the cut row's deadline.
      Agent.update(ctx.clock, &(&1 + Sessions.start_wait(30_000, launch(ctx)[:worktree])))
      again = start_supervised!(Supervisor.child_spec({Sessions, ctx.opts}, id: :again))

      refused = fn ->
        with %{status: "refused"} = r <- Table.get(ctx.table, "test", "w"), do: {:ok, r}
      end

      assert {:ok, _} = await(refused, scaled(10_000))

      assert {:ok, _} = Sessions.start(again, "w", ctx.account, launch(ctx))
      assert %{worktree: "added" <> _, cwd: path} = Table.get(ctx.table, "test", "w")
      assert File.read!(Path.join(path, "a.txt")) == "a\n"
      assert marks(ctx) == ""
      # What was renamed is deleted with no one waiting for it.
      aside = Tree.aside(Path.join(physical!(ctx.dir), "worktrees"))

      assert {:ok, _} =
               await(fn -> if File.ls(aside) == {:ok, []}, do: {:ok, :empty} end, scaled(10_000))
    end
  end

  defp launch(ctx) do
    project = Map.merge(ctx.project, %{setup: [], setup_timeout: scaled(10_000)})

    SessionsSetup.launch(ctx, :at_start)
    |> Keyword.delete(:cwd)
    |> Keyword.put(:worktree, %{project: project, branch: "unit/w"})
  end

  # What the commands run with; `checkout` is the script run in place of `git -C <path> reset`.
  defp run(ctx, checkout \\ nil) do
    %{
      host: host(),
      env: program!(:env),
      sh: program!(:sh),
      git: if(checkout, do: standin(ctx, checkout), else: program!(:git)),
      tools: Map.new([:mv, :mkdir, :rm, :sleep], &{&1, program!(&1)}),
      reaper: ctx.reaper
    }
  end

  defp standin(ctx, checkout) do
    body = ~s(if [ "$3" = reset ]; then\n#{checkout}\nfi\nexec "#{program!(:git)}" "$@")
    script(Path.join(ctx.dir, "git-#{System.unique_integer([:positive])}"), body)
  end

  defp script(path, body) do
    File.write!(path, "#!#{program!(:sh)}\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  defp gone?(ctx) do
    refute File.exists?(ctx.path)
    refute git!(ctx, ["-C", ctx.repo, "worktree", "list"]) =~ "unit/w"
    assert git!(ctx, ["-C", ctx.repo, "branch", "--list", "unit/w"]) == ""
    marks(ctx) == ""
  end

  defp marks(ctx), do: git!(ctx, ["-C", ctx.repo, "for-each-ref", "refs/caf"])

  defp head(ctx, branch),
    do: String.trim(git!(ctx, ["-C", ctx.repo, "rev-parse", "refs/heads/" <> branch]))

  defp git!(ctx, args) do
    args = ["-i", "HOME=#{ctx.dir}", program!(:git) | args]
    {out, 0} = System.cmd(program!(:env), args, stderr_to_stdout: true)
    out
  end
end
