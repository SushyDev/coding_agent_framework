defmodule CodingAgentFramework.Jobs.PoolBackTest do
  # A lost job that comes back while the run's newer job is not sent.
  # `CodingAgentFramework.Jobs.PoolSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.Jobs.PoolSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Jobs

  setup {CodingAgentFramework.Jobs.PoolSetup, :pool_hosts}

  describe "a lost job that comes back" do
    @tag :postgres
    test "Back, Found: the newer job is withdrawn, and the older one's end is waited for", c do
      granted_on_b(c)
      assert {:ok, :withdrawn} = Jobs.withdraw(c.jobs, "cb-2")
      assert {:ok, :withdrawn} = Jobs.withdraw(c.jobs, "cb-2")
      assert %{state: "refused", reason: "withdrawn", late: nil} = row(c, "cb-2")
      assert {:ok, %{host: "b"}} = released(c, "cb-2")
      assert {:refused, {:not_sent, "cb-2"}} = Jobs.await(c.jobs, "cb-2", [])

      # Its send comes too late: refused by the row, and nothing runs on b.
      File.write!(Path.join(c.dir, "go-migrate"), "")
      assert_receive {:new, {:refused, _}}, scaled(20_000)

      # The older one was held all along, its mark cleared by its host's good beat.
      cleared = fn -> if lease_of(c, "wait-cb-1").lost_at == nil, do: {:ok, :cleared} end
      assert {:ok, _} = await(cleared, scaled(5_000))
      assert lease_of(c, "wait-cb-1").released_at == nil

      me = self()
      spawn_link(fn -> send(me, {:old, Jobs.await(c.jobs, "wait-cb-1", lease_read: 300)}) end)
      waited = fn -> if row(c, "wait-cb-1").late == nil, do: {:ok, :waited} end
      {:ok, _} = await(waited, scaled(5_000))
      assert {:refused, {:awaited, "wait-cb-1"}} = Jobs.await(c.jobs, "wait-cb-1", [])
      File.write!(Path.join(c.dir, "go"), "")
      assert_receive {:old, {:ok, %{exit: 0, log: log}}}, scaled(20_000)
      assert String.starts_with?(log, Path.join(c.dir, "a") <> "/")

      assert %{state: "exited", late: nil, stale: nil} = row(c, "wait-cb-1")
      assert {:ok, %{id: "wait-cb-1"}} = Jobs.result(c.jobs, "cb")
      assert {:ok, %{released_by: by}} = released(c, "wait-cb-1")
      assert by != "host_lost"
      refute ran?(c, "cb-2")

      # A row that holds its end answers from it.
      assert {:ok, %{exit: 0, log: ^log}} = Jobs.await(c.jobs, "wait-cb-1", [])
    end

    @tag :postgres
    test "FenceAtGrant, SendAfterEnd: the older job's end is the run's while the newer is not sent, and the send is refused",
         c do
      granted_on_b(c)
      File.write!(Path.join(c.dir, "go"), "")
      assert %{state: "exited", stale: nil} = settled(c, "wait-cb-1")

      File.write!(Path.join(c.dir, "go-migrate"), "")
      assert_receive {:new, {:refused, {:run_ended, "wait-cb-1"}}}, scaled(20_000)
      assert %{state: "refused", reason: "run_ended", began: nil} = row(c, "cb-2")
      assert {:ok, _} = released(c, "cb-2")
      refute ran?(c, "cb-2")
      assert {:ok, %{id: "wait-cb-1"}} = Jobs.result(c.jobs, "cb")
    end

    @tag :postgres
    test "LostWaits: an older job read lost is no end of the run while the newer is not sent, and is stale from its send",
         c do
      dies_on_a(c)
      # Further settles hand nothing on.
      :ok = Jobs.cue(c.jobs, %{topic: "jobs"})
      assert %{late: "owed"} = row(c, "wait-cb-1")

      File.write!(Path.join(c.dir, "go-migrate"), "")
      assert_receive {:new, {:ok, %{exit: 0}}}, scaled(20_000)
      %{lease: newer} = row(c, "cb-2")
      assert %{state: "lost", late: "stale", stale: ^newer} = row(c, "wait-cb-1")
      assert {:ok, %{id: "cb-2"}} = Jobs.result(c.jobs, "cb")
      refute ran?(c, "wait-cb-1")
    end
  end
end
