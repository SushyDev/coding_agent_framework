defmodule CodingAgentFramework.Jobs.PoolAloneTest do
  # Two runs of one agent, each alone in the agent's one copy.
  # `CodingAgentFramework.Jobs.PoolSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.Jobs.PoolSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  setup {CodingAgentFramework.Jobs.PoolSetup, :pool_hosts}

  test "NoGrantBesideOwn: a second run of the copy waits with no row on a until the first ends",
       c do
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    first = Task.async(fn -> run(c, "wait-k1", agent("k1")) end)
    {:ok, _} = running(c, "wait-k1")

    # A shared unit makes the queued request visible in `Scheduler.waiting/1`.
    opts = agent("k2", lease: %{pool()[:lease] | units: %{"slot" => 1}})
    me = self()
    spawn_link(fn -> send(me, {:answer, ask(c, "k2", 1, 5, opts)}) end)

    await(
      fn -> if Scheduler.waiting(c.scheduler)["slot"] == 1, do: {:ok, :queued} end,
      scaled(5_000)
    )

    # A check of the Scheduler's grants nothing: a's beat is fresh, but the copy's lease holds it.
    Scheduler.cue(c.scheduler, %{topic: "jobs"})
    assert %{"slot" => 1} = Scheduler.waiting(c.scheduler)
    assert rows_on(c, "a", "k2") == []
    assert lease_of(c, "k2-1") == nil

    # The first ends and its lease is released: the second is granted a and runs, at its first ask.
    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(40_000))
    assert {:ok, _} = released(c, "wait-k1")
    assert_receive {:answer, {{:ok, %{exit: 0}}, 1}}, scaled(20_000)
    assert rows_on(c, "a", "k2") == ["k2-1"]
    assert of_run(c, "a", "k2") == ["k2-1"]
  end

  test "NoGrantBesideOwn: with two hosts, a second run of the copy is granted the other", c do
    # a ranks first (more free cores) and has room; only the copy's lease there keeps it off.
    beat(c, "b", free_cores: 1)
    first = Task.async(fn -> run(c, "wait-m1", agent("m1")) end)
    {:ok, _} = running(c, "wait-m1")
    assert %{host: "a"} = row(c, "wait-m1")

    assert {{:ok, %{exit: 0}}, 1} = ask(c, "m2", 1, 5, agent("m2"))
    assert %{host: "b", state: "exited"} = row(c, "m2-1")
    assert rows_on(c, "a", "m2") == []

    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(40_000))
  end
end
