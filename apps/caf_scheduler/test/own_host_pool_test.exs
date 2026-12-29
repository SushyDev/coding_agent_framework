defmodule CodingAgentFramework.OwnHostPoolTest do
  @moduledoc """
  A run whose wrapper is on a pool host (F-891, `Pool.tla`'s shape "elsewhere"), against a real
  `Scheduler`. The wrapper is on host_a; host_b is the other pool host, and the workstation is a
  member too, whose entry lets it take such a run in the tests tagged `other_hosts` (the shape
  "elsewherews"). The tests set the beats, the links, the clock and which holders ended. Each test
  is named for the rule of the model that it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @subject_max_wait 60_000

  @gb 1_000_000_000
  # How long a mark on the workstation holds.
  @subject_mark 300

  setup tags do
    {:ok, world} =
      Agent.start_link(fn ->
        %{beats: %{}, links: ["host_a"], now: 1_000_000, ended: MapSet.new()}
      end)

    state = fn key -> if key in Agent.get(world, & &1.ended), do: :ended, else: :live end
    live = each_key(state)
    ws = %{os: "linux", cores: 16, mem: 64 * @gb, has: [], units: %{"slot" => 1}}
    ws = if tags[:other_hosts], do: Map.put(ws, :other_hosts, true), else: ws

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => Map.get(tags, :slots, 1)},
      holders: %{"work" => live, "host_run" => live},
      clock: fn -> Agent.get(world, & &1.now) end,
      max_wait: @subject_max_wait,
      pool: [
        hosts: ["host_a", "host_b"],
        beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
        links: fn -> Agent.get(world, & &1.links) end,
        # host_b is the faster one for the key "suite".
        history: fn "suite" -> [%{host: "host_b", duration: 1_000}] end,
        lost: 10_000,
        interval: @subject_mark,
        workstation: ws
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

  defp ended(ctx, key) do
    Agent.update(ctx.world, &%{&1 | ended: MapSet.put(&1.ended, key)})
    Scheduler.cue(ctx.s, %{topic: "jobs:ws"})
  end

  # A request of the workstation's own.
  defp local(id, class),
    do: %{id: id, class: class, module: "m", units: %{"slot" => 1}, holder: {"work", id}}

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

  # Nothing cues the `Scheduler` once the mark's time has passed: its own timer looks again.
  @tag other_hosts: true
  test "WsMarkEnds: the workstation takes a run again once its mark's time has passed", ctx do
    ask = fn id, run -> Scheduler.request(ctx.s, Map.put(run(id), :run, run)) end
    pass = fn -> Agent.update(ctx.world, &%{&1 | now: &1.now + @subject_mark}) end

    # It refused the run: another run is granted it.
    assert {:ok, %{id: id, host: "ws"}} = ask.("r1", "one")
    assert {:ok, "ws"} = Scheduler.bar(ctx.s, id)
    ended(ctx, "job-r1")
    assert {:queued, %{members: members}} = ask.("r2", "one")
    assert {"ws", :refused} in members
    pass.()
    assert_receive {:lease, "r2", {:ok, %{id: id, host: "ws"}}}, scaled(5_000)

    # A start there had no reply: no run is.
    assert {:ok, "ws"} = Scheduler.away(ctx.s, id)
    ended(ctx, "job-r2")
    assert {:queued, %{members: members}} = ask.("r3", "two")
    assert {"ws", :no_reply} in members
    pass.()
    assert_receive {:lease, "r3", {:ok, %{host: "ws"}}}, scaled(5_000)
  end

  test "WsAsked: without the entry's yes the workstation takes no run of another host", ctx do
    assert {:queued, %{members: members}} = Scheduler.request(ctx.s, run("r1"))

    assert Map.new(members) ==
             %{"host_a" => :no_beat, "host_b" => :no_beat, "ws" => {:lacks, [:local]}}
  end

  @tag other_hosts: true
  test "WsIsAJob, WsIsLast: the workstation takes the run as a job, and only after every other",
       ctx do
    beat(ctx, "host_b", 1)

    # The workstation has more cores, and comes last all the same.
    assert {:ok, %{host: "host_b"}} = Scheduler.request(ctx.s, run("r1", %{cores: 1}))

    assert {:ok, %{host: "ws", holder: {"work", "job-r2"}, units: %{"slot" => 1}}} =
             Scheduler.request(ctx.s, run("r2", %{cores: 1}))
  end

  @tag other_hosts: true
  test "WsIsLast: a link that is down holds up no grant there", ctx do
    links(ctx, [])
    beat(ctx, "host_a", 8)
    assert {:ok, %{host: "ws"}} = Scheduler.request(ctx.s, run("r1"))
  end

  @tag other_hosts: true
  test "FreeWsTaken: the run waits for no host that is full, though it is faster", ctx do
    suite = &%{&1 | key: "suite"}

    # The workstation has a time of its own for the key, 5 s.
    assert {:ok, %{host: "ws"}} = Scheduler.request(ctx.s, suite.(run("past")))
    Agent.update(ctx.world, &%{&1 | now: &1.now + 5_000})
    ended(ctx, "job-past")

    beat(ctx, "host_b", 1)
    assert {:ok, %{host: "host_b"}} = Scheduler.request(ctx.s, suite.(run("r1", %{cores: 1})))
    assert {:ok, %{host: "ws"}} = Scheduler.request(ctx.s, suite.(run("r2", %{cores: 1})))
  end

  @tag other_hosts: true
  test "LandingNotPassed: a landing that waits goes before a run of another host", ctx do
    assert {:ok, %{}} = Scheduler.request(ctx.s, local("l1", :heavy))
    assert {:queued, %{members: members}} = Scheduler.request(ctx.s, run("r1"))
    assert {"ws", :full} in members
    assert {:queued, _} = Scheduler.request(ctx.s, local("land", :landing))

    ended(ctx, "l1")
    assert_receive {:lease, "land", {:ok, %{host: nil}}}
    assert [_] = for(%{released_at: nil} = l <- Scheduler.leases(ctx.s), do: l)
    refute_received {:lease, "r1", _}

    ended(ctx, "land")
    assert_receive {:lease, "r1", {:ok, %{host: "ws", holder: {"work", "job-r1"}}}}
  end

  # Pool.tla's shape has one run, so no state of the model shows this.
  @tag other_hosts: true, slots: 3
  test "NoGrantBesideOwn: a run of another host waits for its copy on the workstation", ctx do
    own = &Map.merge(run(&1), %{run: &2, copy: "web/fix", alone: true})
    assert {:ok, %{host: "ws"}} = Scheduler.request(ctx.s, own.("r1", "r1"))

    # Another run of the agent, and the run itself, asked again while its older job has the copy.
    assert {:queued, %{members: whys}} = Scheduler.request(ctx.s, own.("r2", "r2"))
    assert {"ws", :busy} in whys
    assert {:queued, %{members: whys}} = Scheduler.request(ctx.s, own.("r1-2", "r1"))
    assert {"ws", :busy} in whys

    # Another copy's run has room there.
    assert {:ok, %{host: "ws"}} = Scheduler.request(ctx.s, %{own.("r3", "r3") | copy: "web/new"})
    for _ <- 1..5, do: Scheduler.cue(ctx.s, %{topic: "beats"})
    assert length(Scheduler.leases(ctx.s)) == 2

    ended(ctx, "job-r1")
    assert_receive {:lease, "r2", {:ok, %{host: "ws"}}}
    refute_received {:lease, "r1-2", _}
    ended(ctx, "job-r2")
    assert_receive {:lease, "r1-2", {:ok, %{host: "ws"}}}
    assert length(Scheduler.leases(ctx.s)) == 4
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
