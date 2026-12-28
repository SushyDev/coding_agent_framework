defmodule CodingAgentFramework.OwnHostPoolTest do
  @moduledoc """
  A run whose wrapper is on a pool host (F-891, `Pool.tla`'s shape "elsewhere"), against a real
  `Scheduler`. The wrapper is on host_a; host_b is the other pool host, and the workstation is a
  member too. The tests set the beats, the links and the clock. Each test is named for the rule of
  the model that it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @gb 1_000_000_000

  setup do
    {:ok, world} =
      Agent.start_link(fn -> %{beats: %{}, links: ["host_a"], now: 1_000_000} end)

    live = each_key(fn _key -> :live end)

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => live, "host_run" => live},
      clock: fn -> Agent.get(world, & &1.now) end,
      max_wait: 60_000,
      pool: [
        hosts: ["host_a", "host_b"],
        beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
        links: fn -> Agent.get(world, & &1.links) end,
        lost: 10_000,
        workstation: %{
          os: "linux",
          cores: 16,
          mem: 64 * @gb,
          has: [],
          units: %{"slot" => 1}
        }
      ]
    ]

    %{s: start_supervised!({Scheduler, opts}), world: world}
  end

  # A fresh beat of `host` with `cores` free.
  defp beat(ctx, host, cores) do
    Agent.update(ctx.world, fn w ->
      row = %{
        host: host,
        os: :linux,
        cores: cores,
        memory: cores * 4 * @gb,
        free_cores: cores,
        free_memory: cores * 4 * @gb,
        veto: [],
        beat_at: w.now,
        late_at: w.now + 1_000,
        expires_at: w.now + 2_000
      }

      put_in(w.beats[host], row)
    end)
  end

  defp links(ctx, links), do: Agent.update(ctx.world, &%{&1 | links: links})

  # One request of a wrapper on host_a, held elsewhere by its job's row.
  defp run(id, needs \\ %{}) do
    %{
      id: id,
      class: :heavy,
      module: "m",
      units: %{},
      holder: {"work", "job-" <> id},
      where: :pool,
      needs: needs,
      key: nil,
      local: %{host: "host_a", holder: {"host_run", "host_a " <> id}}
    }
  end

  test "OwnIsHome: the wrapper holds its own host's lease, and a job any other's", ctx do
    beat(ctx, "host_a", 8)
    beat(ctx, "host_b", 4)

    assert {:ok, %{host: "host_a", holder: {"host_run", "host_a r1"}}} =
             Scheduler.request(ctx.s, run("r1", %{cores: 8}))

    # Its own host is full, so the next run goes to host_b, as a job.
    assert {:ok, %{host: "host_b", holder: {"work", "job-r2"}}} =
             Scheduler.request(ctx.s, run("r2"))

    assert [_, _] = Scheduler.leases(ctx.s)
  end

  test "the workstation is never granted to a wrapper on another host", ctx do
    assert {:queued, %{members: members}} = Scheduler.request(ctx.s, run("r1"))

    assert Map.new(members) ==
             %{"host_a" => :no_beat, "host_b" => :no_beat, "ws" => {:lacks, [:local]}}
  end

  test "OwnNeedsLink: with its link down the own host is passed over, whatever its beat", ctx do
    links(ctx, [])
    beat(ctx, "host_a", 8)

    # It waits, as a link comes back, and says why.
    assert {:queued, %{members: members}} = Scheduler.request(ctx.s, run("r1"))
    assert {"host_a", :no_link} in members
    assert Scheduler.Pool.line([{"host_a", :no_link}]) == "host_a no link"

    # A job goes there all the same: it needs no link.
    assert {:ok, %{host: "host_a", holder: {"work", "job-r2"}}} =
             Scheduler.request(ctx.s, %{run("r2") | local: nil})

    # The other host takes a run while its wrapper's host has no link.
    beat(ctx, "host_b", 4)
    Scheduler.cue(ctx.s, %{topic: "beats"})
    assert_receive {:lease, "r1", {:ok, %{host: "host_b", holder: {"work", "job-r1"}}}}
  end

  test "the own host takes the waiting run once its link is back", ctx do
    links(ctx, [])
    beat(ctx, "host_a", 8)
    assert {:queued, _} = Scheduler.request(ctx.s, run("r1"))

    # A check with the same facts grants nothing.
    Scheduler.cue(ctx.s, %{topic: "links"})
    assert Scheduler.leases(ctx.s) == []

    links(ctx, ["host_a"])
    Scheduler.cue(ctx.s, %{topic: "links"})
    assert_receive {:lease, "r1", {:ok, %{host: "host_a", holder: {"host_run", "host_a r1"}}}}
  end

  test "links that cannot be read are none", ctx do
    links(ctx, :unread)
    beat(ctx, "host_a", 8)
    assert {:queued, %{members: members}} = Scheduler.request(ctx.s, run("r1"))
    assert {"host_a", :no_link} in members
  end

  test "RunningKeepsLease: a silent host's own run keeps its lease, and a job's is released",
       ctx do
    beat(ctx, "host_a", 8)
    assert {:ok, %{id: own}} = Scheduler.request(ctx.s, run("r1"))
    assert {:ok, %{id: job, host: "host_a"}} = Scheduler.request(ctx.s, %{run("r2") | local: nil})

    Agent.update(ctx.world, &%{&1 | now: &1.now + 20_000})
    Scheduler.cue(ctx.s, %{topic: "beats"})
    leases = Map.new(Scheduler.leases(ctx.s), &{&1.id, &1})
    assert %{released_at: nil, lost_at: lost} = leases[own]
    assert is_integer(lost)
    assert leases[job].released_at != nil
  end

  test "a local: of another shape is refused", ctx do
    holder = {"host_run", "host_a r1"}

    for local <- [
          %{host: "ws", holder: holder},
          %{host: "", holder: holder},
          # Its host's silence would release this one.
          %{host: "host_a", holder: {"run", "r1"}},
          %{host: "host_a", holder: "r1"},
          %{host: "host_a"}
        ] do
      assert {:refused, {:bad, :local}} = Scheduler.request(ctx.s, %{run("r1") | local: local})
    end
  end
end
