defmodule CodingAgentFramework.Sessions.WorktreeTest do
  @moduledoc "The pure checks of `Sessions.Worktree`, from what git prints."
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Sessions.Worktree

  doctest Worktree
  doctest CodingAgentFramework.Sessions.Tree

  test "a branch name is never read as an option or a revision" do
    for bad <- ["-b", "a..b", "a//b", "a/", ".a", "a.lock", "a b", "a~1", "a^", "a:b", ""],
        do: assert(Worktree.branch(bad) == {:refused, {:bad, :branch}}, bad)
  end

  test "a project names its repository and every program by an absolute path" do
    good = %{name: "app", repo: "/r", trunk: "main", remote: nil, setup: [], setup_timeout: 1}
    good = Map.put(good, :env, %{})
    assert {:ok, _} = Worktree.project(good)
    assert {:ok, _} = Worktree.project(%{good | remote: "origin"})
    assert {:refused, {:bad, :remote}} = Worktree.project(%{good | remote: "-x"})
    assert {:refused, {:bad, :repo}} = Worktree.project(%{good | repo: "r"})
    assert {:refused, {:bad, :setup}} = Worktree.project(%{good | setup: [["make"]]})
    assert {:refused, {:bad, :env}} = Worktree.project(%{good | env: %{"A B" => "1"}})
    assert {:refused, {:missing, :project, [:env]}} = Worktree.project(Map.delete(good, :env))
  end

  test "a kept start takes its name's tree as it is, and adds one when none is listed" do
    for how <- [:new, :resume, :kept] do
      assert Worktree.decide({:branch, "b"}, "", "b", how) == :reuse
      assert Worktree.decide({:branch, "c"}, "", "b", how) == {:refused, {:worktree, {:on, "c"}}}
      assert Worktree.decide(:detached, nil, "b", how) == {:refused, {:worktree, :detached}}
    end

    assert Worktree.decide({:branch, "b"}, "?? log\n", "b", :resume) == :reuse
    assert Worktree.decide({:branch, "b"}, "?? log\n", "b", :kept) == :reuse
    assert Worktree.decide(:absent, nil, "b", :kept) == :add
  end

  test "a branch checked out at another path refuses the start with that path" do
    out = "worktree /r\0HEAD 1\0branch refs/heads/main\0\0worktree /w/a\0HEAD 2\0detached\0\0"
    assert Worktree.branch_free(out, "/w/b", "b") == :ok

    assert Worktree.branch_free(out, "/w/b", "main") ==
             {:refused, {:worktree, {:branch_in, "/r"}}}

    # A prefix of the branch is another branch.
    assert Worktree.branch_free(out, "/w/b", "mai") == :ok
  end
end
