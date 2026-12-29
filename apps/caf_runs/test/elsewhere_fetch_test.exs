defmodule CodingAgentFramework.Runs.ElsewhereFetchTest do
  # The files that `caf-run --fetch` brings back to the worktree of an agent on another host. The rules are those of
  # `RunBack.tla`'s header.
  use ExUnit.Case, async: true

  # Files that stay on the instance are logged.
  @moduletag :capture_log

  import CodingAgentFramework.ElsewhereSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Runs.{HostAsker, RunTree}

  setup {CodingAgentFramework.ElsewhereSetup, :elsewhere}

  test "the files that a run names are in the agent's worktree before its end is told", c do
    command = "mkdir out; echo new > out/x; echo run > a.txt; exit 3"
    ask(c, "r1", command, %{"fetch" => "a.txt\nout/x"})
    asker!(c)
    assert ended(c, "r1")["line"] =~ ~r/^ended exit 3 fetch done/
    assert File.read!(Path.join(c.tree, "a.txt")) == "run\n"
    assert File.read!(Path.join(c.tree, "out/x")) == "new\n"
  end

  test "an edit that the agent made meanwhile stays, also over a restart", c do
    ask(c, "r1", held(c), %{"fetch" => "a.txt"})
    asker!(c)
    started(c, "r1")
    File.write!(Path.join(c.tree, "a.txt"), "mine\n")
    c = restart(c, fn -> go(c) end)
    # The run left the file as it was sent, and the agent's is another.
    assert ended(c, "r1")["line"] =~ ~r/^ended exit 3 fetch not_fetched conflict/
    assert File.read!(Path.join(c.tree, "a.txt")) == "mine\n"
  end

  # HostLog.tla's rule 9 at its last stage: the node removed the run's folder, and what comes after it writes nothing.
  test "a stop while the files come back leaves the agent's file, and no folder", c do
    ask(c, "r1", "echo run > a.txt", %{"fetch" => "a.txt"})
    set(c, :back, {:held, self()})
    asker = asker!(c)
    assert_receive {:bringing, bringer}, scaled(45_000)
    fact(c, "run_over", "r1")
    HostAsker.cue(asker)
    :ok = RunTree.remove(c.trees, "r1", timeout: scaled(10_000))
    set(c, :back, true)
    send(bringer, :go)
    over(c, "r1")
    assert File.read!(Path.join(c.tree, "a.txt")) == "changed\n"
    assert Enum.sort(File.ls!(c.tree)) == [".git", "a.txt"]
    refute File.exists?(Path.join(c.trees.dir, "r1"))
    refute_received {:order, %{"line" => "ended" <> _}}
  end

  test "files that can't come for long are said to be missing, and the exit code stays", c do
    ask(c, "r1", held(c), %{"fetch" => "a.txt"})
    asker!(c)
    started(c, "r1")
    set(c, :back, false)
    go(c)
    assert ended(c, "r1")["line"] =~ ~r/^ended exit 3 fetch not_fetched unknown/
  end
end
