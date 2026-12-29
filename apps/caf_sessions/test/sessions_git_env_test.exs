defmodule CodingAgentFramework.SessionsGitEnvTest do
  @moduledoc """
  F-339: the VM's environment names another repository for git (`GIT_DIR` and
  `GIT_INDEX_FILE`, as inside a git hook), and a start's worktree is still added to its own
  project's repository, since its git runs under `env -i`. It sets the VM's environment, which
  every test of this VM would see, so it runs alone.
  """
  use ExUnit.Case, async: false

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Sessions, SessionsSetup}

  setup {SessionsSetup, :sessions}

  setup ctx do
    {root, 0} = System.cmd(program!(:sh), ["-c", ~S(cd -- "$1" && pwd -P), "sh", ctx.dir])
    repos = for name <- ["repo", "other"], into: %{}, do: {name, repository(ctx, name)}

    for name <- ["GIT_DIR", "GIT_INDEX_FILE"] do
      before = System.get_env(name)

      on_exit(fn ->
        if before, do: System.put_env(name, before), else: System.delete_env(name)
      end)
    end

    System.put_env("GIT_DIR", Path.join(repos["other"], ".git"))
    System.put_env("GIT_INDEX_FILE", Path.join([repos["other"], ".git", "index"]))

    {:ok,
     repo: repos["repo"],
     other: repos["other"],
     root: Path.join(String.trim(root), "worktrees/app")}
  end

  test "a worktree is added to its project's repository, not the VM's GIT_DIR", ctx do
    before = state(ctx, ctx.other)
    assert {:ok, _} = Sessions.start(ctx.sessions, "g1", ctx.account, launch(ctx, "unit/g1"))
    path = Path.join(ctx.root, "g1")

    assert git!(ctx, ["-C", ctx.repo, "worktree", "list", "--porcelain"]) =~ "worktree #{path}\n"
    assert git!(ctx, ["-C", path, "rev-parse", "--abbrev-ref", "HEAD"]) == "unit/g1\n"
    assert File.exists?(Path.join(path, "repo.txt"))
    assert state(ctx, ctx.other) == before
  end

  defp launch(ctx, branch) do
    project = %{
      name: "app",
      repo: ctx.repo,
      trunk: "main",
      remote: nil,
      setup: [],
      setup_timeout: scaled(10_000),
      env: %{"HOME" => ctx.dir}
    }

    SessionsSetup.launch(ctx, :at_start)
    |> Keyword.delete(:cwd)
    |> Keyword.put(:worktree, %{project: project, branch: branch})
  end

  defp repository(ctx, name) do
    repo = Path.join(ctx.dir, name)
    git!(ctx, ["init", "-q", "-b", "main", repo])
    File.write!(Path.join(repo, name <> ".txt"), name <> "\n")
    git!(ctx, ["-C", repo, "add", "."])
    git!(ctx, ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", name])
    repo
  end

  # What a git acting on the other repository would change: its refs, worktrees and index.
  defp state(ctx, repo) do
    {git!(ctx, ["-C", repo, "show-ref", "--head"]),
     git!(ctx, ["-C", repo, "worktree", "list", "--porcelain"]),
     File.read!(Path.join([repo, ".git", "index"]))}
  end

  # git in an empty environment, on this test's own repositories only.
  defp git!(ctx, args) do
    {out, status} =
      System.cmd(program!(:env), ["-i", "HOME=#{ctx.dir}", program!(:git) | args],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("git #{inspect(args)}: #{out}")
    out
  end
end
