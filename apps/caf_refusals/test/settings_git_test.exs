defmodule CodingAgentFramework.SettingsGitTest do
  @moduledoc """
  `Settings.git/1` on real git checkouts in the test VM's own directory (F-598): a checkout, a
  folder in it, and a linked worktree answer their `info/exclude`; a folder outside any
  checkout, and a worktree's folder that is gone, are refused with the folder and git's own
  message.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Refusals.Settings

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    out
  end

  # A checkout with one commit, so a worktree can be added from it.
  defp checkout(dir) do
    path = Path.join(dir, "app")
    {_, 0} = System.cmd("git", ["init", "-q", path])

    git!(
      path,
      ~w(-c user.name=test -c user.email=test@example.test commit -q --allow-empty -m one)
    )

    path
  end

  setup do
    %{dir: test_dir()}
  end

  test "a checkout, a folder in it and a linked worktree answer the checkout's exclude", c do
    app = checkout(c.dir)
    exclude = Path.join([app, ".git", "info", "exclude"])

    assert {:ok, %{exclude: ^exclude, pattern: "/.claude/settings.local.json"}} =
             Settings.git(app)

    sub = Path.join(app, "lib")
    File.mkdir_p!(sub)

    assert {:ok, %{exclude: ^exclude, pattern: "/lib/.claude/settings.local.json"}} =
             Settings.git(sub)

    tree = Path.join(c.dir, "tree")
    git!(app, ["worktree", "add", "-q", "-b", "unit", tree])

    assert {:ok, %{exclude: ^exclude, pattern: "/.claude/settings.local.json"}} =
             Settings.git(tree)
  end

  test "a folder outside any checkout is refused with its path and git's message", c do
    plain = Path.join(c.dir, "plain")
    File.mkdir_p!(plain)

    assert {:refused, {:not_git, ^plain, why}} = Settings.git(plain)
    assert why =~ "not a git repository"
  end

  test "a worktree's folder that is gone is refused with its path and git's message", c do
    app = checkout(c.dir)
    tree = Path.join(c.dir, "tree")
    git!(app, ["worktree", "add", "-q", "-b", "unit", tree])
    # Removed behind git's back, as a sweep outside the framework would: the row still names it.
    File.rm_rf!(tree)

    assert {:refused, {:not_git, ^tree, why}} = Settings.git(tree)
    assert why =~ "cannot change to"
  end
end
