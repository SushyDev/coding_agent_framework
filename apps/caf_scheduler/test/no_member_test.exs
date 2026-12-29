defmodule CodingAgentFramework.NoMemberTest do
  @moduledoc """
  A pool request no member can take before its deadline is refused at once (F-635,
  `model/tla/Pool.tla`'s shape "member"), against a real `Scheduler` whose clock the test sets.
  host_b is a stand-in remote member whose beat the test sets, and the workstation `ws` a member
  in the tests that name it. Each refusal names every member with its reason.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @subject_max_wait 60_000

  @gb 1_000_000_000

  # 23:00 to 07:30 UTC, across midnight.
  @night %{from: "23:00", to: "07:30", tz: "Etc/UTC"}

  setup do
    {:ok, world} = Agent.start_link(fn -> %{beats: %{}, now: at("07:00")} end)
    state = fn _key -> :live end

    pool = [
      hosts: ["host_b"],
      beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
      lost: 10_000,
      has: %{"host_b" => ["postgres"]}
    ]

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: pool,
      interval: 3_600_000,
      # A deadline a minute after the ask.
      max_wait: @subject_max_wait
    ]

    %{opts: opts, world: world}
  end

  # Wall-clock ms of a UTC time of day on 2026-12-14.
  defp at(time) do
    {:ok, t, 0} = DateTime.from_iso8601("2026-12-14T#{time}:00Z")
    DateTime.to_unix(t, :millisecond)
  end

  defp beat(ctx, more \\ []) do
    Agent.update(ctx.world, fn w ->
      row = %{
        host: "host_b",
        os: :linux,
        cores: 4,
        memory: 16 * @gb,
        free_cores: 4,
        free_memory: 16 * @gb,
        veto: [],
        beat_at: w.now,
        late_at: w.now + 60_000,
        expires_at: w.now + 120_000
      }

      put_in(w.beats["host_b"], Map.merge(row, Map.new(more)))
    end)
  end

  defp pool(id, needs \\ %{}) do
    %{
      id: id,
      class: :heavy,
      module: "m",
      units: %{},
      holder: {"work", "job-" <> id},
      where: :pool,
      needs: needs,
      key: nil,
      local: {"run", id}
    }
  end

  defp start(ctx, pool \\ [], opts \\ []) do
    opts = Keyword.update!(Keyword.merge(ctx.opts, opts), :pool, &Keyword.merge(&1, pool))
    start_supervised!({Scheduler, opts})
  end

  defp reason(s, id), do: Enum.find(Scheduler.leases(s), &(&1.request_id == id)).reason

  test "a window that opens after the deadline refuses at once, and the row says why", ctx do
    beat(ctx)
    s = start(ctx, quiet: %{"host_b" => [@night]})
    until = at("07:30")

    assert {:refused, {:no_member, [{"host_b", {:quiet, ^until}}]}} =
             Scheduler.request(s, pool("r1"))

    assert reason(s, "r1") == ~s(["no_member",[["host_b",["quiet",#{until}]]]])
  end

  # F-982: `Hosts.Beats` reads an OS this build does not know as a veto too.
  test "a host of an unknown OS takes no run that names none, and the line says why", ctx do
    veto = [{:unknown, ["os", "f982os"]}, {:unread, {:unknown, "f982 fan"}}]
    beat(ctx, os: {:unknown, "f982os"}, veto: veto)
    s = start(ctx, [], max_wait: 3_600_000)

    assert {:queued, %{members: members}} = Scheduler.request(s, pool("r1"))
    line = Scheduler.Pool.none_now(members)
    assert line =~ ~s("f982os") and line =~ ~s("f982 fan")
  end

  test "a window that opens before the deadline keeps the request waiting, then grants", ctx do
    beat(ctx)
    s = start(ctx, [quiet: %{"host_b" => [@night]}], max_wait: 3_600_000)
    until = at("07:30")

    assert {:queued, %{members: [{"host_b", {:quiet, ^until}}]}} =
             Scheduler.request(s, pool("r1"))

    Agent.update(ctx.world, &%{&1 | now: at("07:30")})
    beat(ctx)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "r1", {:ok, %{host: "host_b"}}}, scaled(5_000)
  end

  test "a revision veto refuses, a pressure veto waits", ctx do
    revision = [{:revision, nil, "abc"}]
    beat(ctx, veto: revision)
    s = start(ctx)

    assert {:refused, {:no_member, [{"host_b", {:vetoed, ^revision}}]}} =
             Scheduler.request(s, pool("r1"))

    cpu = [{:cpu, 40.0, 25.0}]
    beat(ctx, veto: cpu)

    assert {:queued, %{members: [{"host_b", {:pressure, ^cpu}}]}} =
             Scheduler.request(s, pool("r2"))
  end

  test "a held member refuses, naming its hold", ctx do
    beat(ctx)
    s = start(ctx)
    assert {:ok, :held} = Scheduler.hold_host(s, "host_b", "the operator works on it")

    assert {:refused, {:no_member, [{"host_b", {:held, "the operator works on it"}}]}} =
             Scheduler.request(s, pool("r1"))
  end

  test "a member with no fresh beat keeps the request waiting, and its beat grants it", ctx do
    s = start(ctx)
    assert {:queued, %{members: [{"host_b", :no_beat}]}} = Scheduler.request(s, pool("r1"))

    beat(ctx)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "r1", {:ok, %{host: "host_b"}}}, scaled(5_000)
  end

  test "a held member and one with no beat: refused only once the beat's member is final",
       ctx do
    beat(ctx)

    s =
      start(ctx,
        hosts: ["host_a", "host_b"],
        has: %{"host_a" => ["postgres"], "host_b" => ["postgres"]}
      )

    assert {:ok, :held} = Scheduler.hold_host(s, "host_b", "the operator works on it")

    assert {:queued, %{members: [{"host_a", :no_beat}, {"host_b", {:held, _}}]}} =
             Scheduler.request(s, pool("r1", %{has: ["postgres"]}))

    # host_a beats with a revision veto: no member can take it now or in time.
    Agent.update(ctx.world, fn w ->
      put_in(w.beats["host_a"], %{
        w.beats["host_b"]
        | host: "host_a",
          veto: [{:revision, nil, "r"}]
      })
    end)

    Scheduler.cue(s, %{topic: "jobs:ws"})

    assert_receive {:lease, "r1",
                    {:refused, {:no_member, [{"host_a", {:vetoed, _}}, {"host_b", {:held, _}}]}}},
                   scaled(5_000)
  end

  test "a member that lacks a label refuses, by what it lacks", ctx do
    beat(ctx)
    s = start(ctx)

    assert {:refused, {:no_member, [{"host_b", {:lacks, ["browser"]}}]}} =
             Scheduler.request(s, pool("r1", %{has: ["browser"]}))
  end

  test "a pool with no member refuses with no reasons", ctx do
    s = start(ctx, hosts: [], has: %{})
    assert {:refused, {:no_member, []}} = Scheduler.request(s, pool("r1"))
  end

  test "full members keep the request waiting, and the line names each", ctx do
    beat(ctx, free_cores: 0)
    s = start(ctx, workstation: workstation(["postgres"]))

    # A local heavy run holds the workstation's one slot.
    local = %{id: "l1", class: :heavy, module: "m", units: %{"slot" => 1}, holder: {"work", "l1"}}
    assert {:ok, %{host: nil}} = Scheduler.request(s, local)

    assert {:queued, %{members: members}} = Scheduler.request(s, pool("r1"))
    assert members == [{"host_b", :full}, {"ws", :full}]
    assert Scheduler.Pool.line(members) == "host_b full; ws full"
  end

  # F-894: a bench is a heavy entry with a label one host has. The workstation is judged by its
  # labels as any member, free slot or not.
  test "a label only one host has keeps a run off the workstation, free as it is", ctx do
    beat(ctx, free_cores: 0)
    s = start(ctx, workstation: workstation([]))
    needs = %{has: ["postgres"]}

    assert {:queued, %{members: [{"host_b", :full}, {"ws", {:lacks, ["postgres"]}}]}} =
             Scheduler.request(s, pool("r1", needs))

    beat(ctx)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    assert_receive {:lease, "r1", {:ok, %{host: "host_b"}}}, scaled(5_000)

    assert {:ok, :held} = Scheduler.hold_host(s, "host_b", "off")

    assert {:refused, {:no_member, [{"host_b", {:held, "off"}}, {"ws", {:lacks, ["postgres"]}}]}} =
             Scheduler.request(s, pool("r2", needs))
  end

  # F-894, `RemotePlace.tla`'s `Here`.
  test "a request answered at once is granted, or refused for a reason that may pass", ctx do
    beat(ctx, free_cores: 0)
    s = start(ctx)
    now = &Map.put(pool(&1), :now, true)

    assert {:refused, {:no_member, [{"host_b", :full}]}} = Scheduler.request(s, now.("r1"))
    assert reason(s, "r1") == ~s(["no_member",[["host_b","full"]]])
    assert state_of(s).entries == []

    beat(ctx)
    assert {:ok, %{host: "host_b"}} = Scheduler.request(s, now.("r2"))
  end

  test "only a pool request may be answered at once, and by a boolean", ctx do
    s = start(ctx)
    local = %{id: "l1", class: :heavy, module: "m", units: %{"slot" => 1}, holder: {"work", "l1"}}
    assert {:refused, {:bad, :now}} = Scheduler.request(s, Map.put(local, :now, true))
    assert {:refused, {:bad, :now}} = Scheduler.request(s, Map.put(pool("r1"), :now, 1))
  end

  defp workstation(has),
    do: %{os: "linux", cores: 8, mem: 32 * @gb, has: has, units: %{"slot" => 1}}

  test "a waiting request is refused at the pass after its last member turns final", ctx do
    beat(ctx, free_cores: 0)
    window = %{from: "07:05", to: "08:30", tz: "Etc/UTC"}
    s = start(ctx, [quiet: %{"host_b" => [window]}], max_wait: 3_600_000)
    assert {:queued, %{members: [{"host_b", :full}]}} = Scheduler.request(s, pool("r1"))

    # 07:05: host_b's window starts, and opens at 08:30, after the deadline at 08:00.
    Agent.update(ctx.world, &%{&1 | now: at("07:05")})
    beat(ctx)
    Scheduler.cue(s, %{topic: "jobs:ws"})
    until = at("08:30")

    assert_receive {:lease, "r1", {:refused, {:no_member, [{"host_b", {:quiet, ^until}}]}}},
                   scaled(5_000)
  end
end
