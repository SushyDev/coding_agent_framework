defmodule CodingAgentFramework.Jobs.PoolLostTest do
  # A lost job's end: given late, stopped by a newer job, or no loss at all.
  # `CodingAgentFramework.Jobs.PoolSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.Jobs.PoolSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Jobs

  setup {CodingAgentFramework.Jobs.PoolSetup, :pool_hosts}

  describe "a lost job that comes back" do
    @tag :postgres
    test "LostIsGiven: an older job read lost is the run's end once the newer one ended unsent",
         c do
      dies_on_a(c)
      assert {:ok, :withdrawn} = Jobs.withdraw(c.jobs, "cb-2")

      told = fn ->
        Jobs.cue(c.jobs, %{topic: "jobs"})
        with %{late: "told"} = row <- row(c, "wait-cb-1"), do: {:ok, row}
      end

      assert {:ok, %{state: "lost", stale: nil}} = await(told, scaled(5_000))
      assert {:ok, %{id: "wait-cb-1"}} = Jobs.result(c.jobs, "cb")
      File.write!(Path.join(c.dir, "go-migrate"), "")
      assert_receive {:new, {:refused, _}}, scaled(20_000)
      refute ran?(c, "cb-2")
    end

    @tag :postgres
    test "OldStops: once the newer job is sent, it is not withdrawn, and the older one is stopped",
         c do
      granted_on_b(c)
      assert %{state: "running", cancel: nil} = row(c, "wait-cb-1")

      File.write!(Path.join(c.dir, "go-migrate"), "")
      assert_receive {:new, {:ok, %{exit: 0}}}, scaled(20_000)
      %{lease: newer} = row(c, "cb-2")
      assert {:refused, {:sent, "exited"}} = Jobs.withdraw(c.jobs, "cb-2")

      assert %{state: "canceled", stale: ^newer} = settled(c, "wait-cb-1")
      assert {:ok, _} = released(c, "wait-cb-1")
      refute ran?(c, "wait-cb-1")
      assert {:ok, %{id: "cb-2"}} = Jobs.result(c.jobs, "cb")
      assert {:refused, {:no_job, "cb-3"}} = Jobs.withdraw(c.jobs, "cb-3")
    end

    # A host that answers reads while its beats fail: the lease is marked, and the run stays.
    test "a job whose host answers is not lost by its lease's mark, which a good beat clears",
         c do
      me = self()
      Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
      spawn_link(fn -> send(me, {:answer, run(c, "wait-m1", pool(lease_read: 200))}) end)
      {:ok, _} = running(c, "wait-m1")

      Agent.update(c.world, &%{&1 | now: &1.now + 200_000})
      marked = fn -> if lease_of(c, "wait-m1").lost_at, do: {:ok, :marked} end
      assert {:ok, _} = await(marked, scaled(5_000))
      # Several slices read the job live under the marked lease.
      refute_receive {:answer, _}, 1_000
      assert lease_of(c, "wait-m1").lost_at
      assert %{state: "running", late: nil} = row(c, "wait-m1")

      beat(c, "a")
      cleared = fn -> if lease_of(c, "wait-m1").lost_at == nil, do: {:ok, :cleared} end
      assert {:ok, _} = await(cleared, scaled(5_000))
      File.write!(Path.join(c.dir, "go"), "")
      assert_receive {:answer, {:ok, %{exit: 0}}}, scaled(10_000)
    end
  end
end
