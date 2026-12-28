defmodule CodingAgentFramework.Runs.ElsewhereFetchTest do
  # The files that `caf-run --fetch` brings back to the worktree of an agent on another host. The rules are those of
  # `RunBack.tla`'s header.
  use ExUnit.Case, async: true

  # Files that stay on the instance are logged.
  @moduletag :capture_log

  import CodingAgentFramework.ElsewhereSetup
  import CodingAgentFramework.TestHost

  setup {CodingAgentFramework.ElsewhereSetup, :elsewhere}

  test "the files that a run names are in the agent's worktree before its end is told", c do
    command = "mkdir out; echo new > out/x; echo run > a.txt; exit 3"
    ask(c, "r1", command, %{"fetch" => "a.txt\nout/x"})
    asker!(c)
    assert ended("r1")["line"] =~ ~r/^ended exit 3 fetch done/
    assert File.read!(Path.join(c.tree, "a.txt")) == "run\n"
    assert File.read!(Path.join(c.tree, "out/x")) == "new\n"
  end

  test "an edit that the agent made meanwhile stays, also over a restart", c do
    ask(c, "r1", held(c), %{"fetch" => "a.txt"})
    asker!(c)
    started("r1")
    File.write!(Path.join(c.tree, "a.txt"), "mine\n")
    c = restart(c, fn -> go(c) end)
    # The run left the file as it was sent, and the agent's is another.
    assert ended("r1")["line"] =~ ~r/^ended exit 3 fetch not_fetched conflict/
    assert File.read!(Path.join(c.tree, "a.txt")) == "mine\n"
  end

  test "files that can't come for long are said to be missing, and the exit code stays", c do
    ask(c, "r1", held(c), %{"fetch" => "a.txt"})
    asker!(c)
    started("r1")
    set(c, :back, false)
    go(c)
    assert ended("r1")["line"] =~ ~r/^ended exit 3 fetch not_fetched unknown/
  end
end
