defmodule CodingAgentFramework.Runs.RemotePoolStartTest do
  # A granted run that ends before its command ran, at its setup, its sync or its start.
  # The setup is `RemotePoolSetup`'s. Each test is named for the step or rule of
  # `RemotePlace.tla`'s `PoolSpec` it checks, or of the model it names.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemotePoolSetup
  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Scheduler}

  @subject_start_timeout 2_000

  setup {CodingAgentFramework.RemotePoolSetup, :pool}

  @tag :no_reply
  test "PoolFence: a start with no reply never ran, and the run asks again and goes to the other host",
       c do
    beat(c, "b", free_cores: 8)
    command = ": suite; echo ran >> '#{c.dir}/ran'; echo \"on $PWD\""

    # b keeps its fresh beat: only the mark keeps the second grant off it.
    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_n1", command)
    assert out =~ "caf-run: run-toolu_n1-1 on b: start failed (start); wait\n"
    assert out =~ "caf-run: run-toolu_n1-1 start not_held; asking the pool again\n"
    assert out =~ "caf-run: started on a (job run-toolu_n1-2)\n"
    refute out =~ " last b "
    assert File.read!(Path.join(c.dir, "ran")) == "ran\n"
    assert %{host: "b", state: "refused", lease: one} = row(c, "run-toolu_n1-1")
    assert %{host: "a", state: "exited", lease: two} = row(c, "run-toolu_n1-2")
    # KeepsTime: both asks carry the time of the run's first one.
    leases = Map.new(Scheduler.leases(c.scheduler), &{&1.id, &1.asked_at})
    assert leases[one] == leases[two]
  end

  # Only b is granted, and its start is never answered, so no other start goes under this bound.
  @tag no_reply: true, start_timeout: @subject_start_timeout
  test "a run whose last grant never started says so when its wait is over", c do
    no_beat(c, "a")
    wait = "CAF_RUN_WAIT=#{div(scaled(6_000), 1000)}"

    # b takes no grant after the first, since it has no newer beat, so the `Scheduler` ends the wait.
    assert {:ok, %{status: 75, output: out}} = wrapped(c, "toolu_n2", ": suite; echo no", wait)
    assert out =~ "caf-run: run-toolu_n2-1 start not_held; asking the pool again\n"
    assert out =~ ~r/^caf-run: run-toolu_n2-2 last b not started within \d+ ms$/m
    assert out =~ "caf-run: not run: the lease was refused (caller_gone)"
  end

  # No host takes a copy with such a name, and only the placement reads it.
  @tag copy_name: "fix/1"
  test "RefusedIsLast: a run that every host would refuse ends after one grant, not run", c do
    assert {:ok, %{status: 75, output: out}} = wrapped(c, "toolu_x2", ": suite; echo no")
    assert out =~ "failed (placement:bad_name); final\n"
    assert out =~ ~r/^caf-run: not run.*bad_name/m
    refute out =~ "asking the pool again"
    assert [_] = Scheduler.leases(c.scheduler)
  end

  # Another host may take what one refuses, so the run waits. Neither host has a newer beat.
  @tag :no_facts
  test "a run that every host refuses asks each once per beat, and its end names each reason",
       c do
    beat(c, "b", free_cores: 8)
    wait = "CAF_RUN_WAIT=#{div(scaled(10_000), 1000)}"

    assert {:ok, %{status: 75, output: out}} = wrapped(c, "toolu_x1", ": suite; echo no", wait)
    assert out =~ "caf-run: run-toolu_x1-1 on b: placement failed (placement:no_facts); wait\n"
    assert out =~ "caf-run: run-toolu_x1-2 on a: placement failed (placement:no_facts); wait\n"
    assert out =~ "caf-run: run-toolu_x1-3 last a no_facts, b no_facts\n"
    assert out =~ "caf-run: not run: the lease was refused (caller_gone)"
    # The third ask was granted no host: its row is the wait's end.
    hosts = for %{host: host} <- Scheduler.leases(c.scheduler), host != nil, do: host
    assert Enum.sort(hosts) == ["a", "b"]
  end

  # F-629, `RemotePlace.tla`'s `StatedEnd`: a job granted host b that ends before its command
  # ran there says at which stage, on which host, and how what that stage printed ends, before
  # the wrapper's own end line. Its row keeps the reason with that tail.
  for {stage, file, reason, tail} <- [
        {"setup", "fail-exit", "setup:app_alpha:exit_3", "npm error 404 Not Found"},
        {"setup", "fail-status", "setup:app_alpha:status_137", "Killed: out of memory"}
      ] do
    test "StatedEnd: #{file} in the setup step ends the run refused #{reason}, its tail said",
         c do
      File.write!(Path.join(c.wt, unquote(file)), "")
      stated(c, "toolu_f_#{unquote(file)}", unquote(stage), unquote(reason), unquote(tail))
    end
  end

  test "StatedEnd: a sync that fails on the granted host says its stage and tail", c do
    # The own tree's folder is a file on b, so the reset there cannot make it.
    group = Path.join([c.dir, "b", "copies", "p", "+copy-1"])
    File.mkdir_p!(group)
    File.write!(Path.join(group, "app_alpha"), "")
    stated(c, "toolu_f_sync", "sync", "sync:git_reset", "app_alpha")
  end

  test "StatedEnd: a start whose job folder cannot be made says its stage and tail", c do
    File.mkdir_p!(Path.join(c.dir, "b"))
    File.write!(Path.join([c.dir, "b", "jobs"]), "")
    stated(c, "toolu_f_start", "start", "host", "jobs")
  end
end
