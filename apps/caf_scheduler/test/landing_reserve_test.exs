defmodule CodingAgentFramework.LandingReserveTest do
  @moduledoc """
  Slots kept for landings (F-672, `Schedule.tla`'s shapes `Reserve` and `ReserveTurn`), against
  a real `Scheduler`: the other classes' leases never take the kept slot (`ReserveKept`), a
  landing that fits in it is granted at once and passes no heavy run (`LandingFindsSlot`), and a
  pool grant on the workstation reads the reserve as a local heavy run does
  (`PoolIgnoresReserve` is the break). A lease's holder ends when the test marks it ended and
  cues the `Scheduler`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  doctest Scheduler.Reserve

  @gb 1_000_000_000
  @keep %{resource: "slot", reserve: 1}
  @classed %{resource: "slot", reserve: 1, classes: [:landing, :delegate]}

  setup do
    {:ok, work} = Agent.start_link(fn -> MapSet.new() end)
    state = fn key -> if key in Agent.get(work, & &1), do: :ended, else: :live end
    test = self()

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 3},
      holders: %{"work" => each_key(state), "run" => each_key(state)},
      notify: &send(test, {:cue, &1}),
      queue_bound: 8,
      max_wait: scaled(60_000),
      landing_reserve: @keep,
      landing_run: 1
    ]

    %{opts: opts, work: work}
  end

  defp req(id, class, units \\ %{"slot" => 1}),
    do: %{id: id, class: class, module: "m", account: nil, units: units, holder: {"work", id}}

  defp ended(ctx, s, key) do
    Agent.update(ctx.work, &MapSet.put(&1, key))
    Scheduler.cue(s, %{topic: "jobs:ws"})
  end

  defp released?(s, id),
    do: Enum.any?(Scheduler.leases(s), &(&1.request_id == id and &1.released_at != nil))

  # The slot units the unreleased leases of every class but landing hold.
  defp others(s) do
    for %{released_at: nil, outcome: "granted", class: class, units: units} <- Scheduler.leases(s),
        to_string(class) != "landing",
        reduce: 0,
        do: (n -> n + Map.get(units, "slot", 0))
  end

  test "ReserveKept and LandingFindsSlot: a landing is granted at once beside two heavy runs",
       ctx do
    s = start_supervised!({Scheduler, ctx.opts})

    assert {:ok, _} = Scheduler.request(s, req("h0", :heavy))
    assert {:ok, _} = Scheduler.request(s, req("h1", :heavy))

    # One slot is free, but it is kept: no other class takes it.
    assert {:queued, _} = Scheduler.request(s, req("h2", :heavy))
    assert {:queued, _} = Scheduler.request(s, req("d", :delegate))
    assert others(s) == 2

    # A landing that asks now is granted at once.
    # Its lease row is marked, so a count of landing grants from the rows skips it.
    assert {:ok, %{host: nil, in_reserve: true}} = Scheduler.request(s, req("l1", :landing))
    assert {:queued, _} = Scheduler.request(s, req("l2", :landing))

    # l1 fit in the kept slot and passed no heavy run, so h2 has no turn yet: h0's slot goes to
    # l2, the landing that waits. Had l1 counted, landing_run 1 would give h2 the slot.
    ended(ctx, s, "h0")
    assert_receive {:lease, "l2", {:ok, %{in_reserve: nil}}}
    refute_received {:lease, "h2", _}

    # l2 took a slot past the reserve while h2 waited: now h2 has its turn.
    ended(ctx, s, "h1")
    assert_receive {:lease, "h2", {:ok, _}}
    assert others(s) == 1
    refute_received {:lease, "d", _}
  end

  # F-970, `ReserveClasses`: the kept slot serves a delegate too. Its lease counts in no share
  # of the others, live and when the rows are read again after a restart.
  test "ReserveKept and LandingFindsSlot with classes: a delegate takes the kept slot, no heavy run",
       ctx do
    opts = Keyword.put(ctx.opts, :landing_reserve, @classed)
    s = start_supervised!({Scheduler, opts})

    assert {:ok, _} = Scheduler.request(s, req("h0", :heavy))
    assert {:ok, _} = Scheduler.request(s, req("d0", :delegate))

    # d0 holds the kept slot, so the other classes' second slot is still a heavy run's.
    stop_supervised!(Scheduler)
    s = start_supervised!({Scheduler, opts})
    assert {:ok, _} = Scheduler.request(s, req("h1", :heavy))
    assert {:queued, _} = Scheduler.request(s, req("d1", :delegate))
    assert {:queued, _} = Scheduler.request(s, req("h2", :heavy))
    assert {:queued, _} = Scheduler.request(s, req("l1", :landing))

    # The order among the served is the classes': the landing first, then the delegate.
    ended(ctx, s, "d0")
    assert_receive {:lease, "l1", {:ok, _}}
    ended(ctx, s, "l1")
    assert_receive {:lease, "d1", {:ok, _}}

    # The kept slot is free, and h2 does not take it.
    ended(ctx, s, "d1")
    assert {:queued, _} = Scheduler.request(s, req("h3", :heavy))
    refute_received {:lease, "h2", _}
    assert {:ok, _} = Scheduler.request(s, req("d2", :delegate))
  end

  # `ReserveClassesTurn`: the same turn as below, and a delegate that fits in the kept slot.
  test "a heavy run's turn keeps no kept slot from a delegate it serves", ctx do
    opts =
      Keyword.merge(ctx.opts, landing_reserve: @classed, resources: %{"slot" => 2, "db" => 1})

    s = start_supervised!({Scheduler, opts})

    assert {:ok, _} = Scheduler.request(s, req("x", :delegate, %{"db" => 1}))
    assert {:ok, _} = Scheduler.request(s, req("l1", :landing))
    assert {:queued, _} = Scheduler.request(s, req("h", :heavy, %{"slot" => 1, "db" => 1}))
    # l2 takes the slot past the reserve while h waits: h's turn is owed.
    assert {:ok, %{in_reserve: nil}} = Scheduler.request(s, req("l2", :landing))
    assert {:queued, _} = Scheduler.request(s, req("d", :delegate))

    # A served slot is free again, but l2 holds the one served unit: d takes no other.
    ended(ctx, s, "l1")
    assert {:queued, _} = Scheduler.request(s, req("l3", :landing))
    refute_received {:lease, "d", _}

    # Both are free: h, held by its db, holds one, and the turn holds l3 back from none either.
    ended(ctx, s, "l2")
    assert_receive {:lease, "l3", {:ok, %{in_reserve: true}}}
    ended(ctx, s, "l3")
    assert_receive {:lease, "d", {:ok, _}}
    refute_received {:lease, "h", _}
  end

  # F-675 reads the streak from the lease rows at a start. A landing granted in the kept slot
  # passed no heavy run, so its row (`in_reserve`) is skipped there too.
  test "a landing granted in the kept slot before a restart counts in no streak after it", ctx do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    at = fn -> Agent.get(clock, & &1) end
    later = fn -> Agent.update(clock, &(&1 + 10)) end
    opts = Keyword.put(ctx.opts, :clock, at)
    s = start_supervised!({Scheduler, opts})

    assert {:ok, _} = Scheduler.request(s, req("h0", :heavy))
    assert {:ok, _} = Scheduler.request(s, req("h1", :heavy))
    later.()
    h = at.()
    assert {:queued, _} = Scheduler.request(s, req("h2", :heavy))
    later.()
    assert {:ok, %{in_reserve: true}} = Scheduler.request(s, req("l1", :landing))

    stop_supervised!(Scheduler)
    s = start_supervised!({Scheduler, opts})
    later.()

    assert {:queued, _} = Scheduler.request(s, Map.put(req("h2", :heavy), :first, h))
    assert {:queued, _} = Scheduler.request(s, req("l2", :landing))

    # Had l1 counted, landing_run 1 would give h2 the turn and h0's slot.
    ended(ctx, s, "h0")
    assert_receive {:lease, "l2", {:ok, _}}
    refute_received {:lease, "h2", {:ok, _}}
  end

  # `ReserveTurn`: a heavy run with its turn that cannot be granted (its `db` is held) holds
  # back a landing that does not fit in the kept slot, and none that does.
  test "LandingFindsSlot during a turn: the turn holds back no landing that fits in the kept slot",
       ctx do
    opts = Keyword.put(ctx.opts, :resources, %{"slot" => 2, "db" => 1})
    s = start_supervised!({Scheduler, opts})

    assert {:ok, _} = Scheduler.request(s, req("x", :delegate, %{"db" => 1}))
    assert {:ok, _} = Scheduler.request(s, req("l1", :landing))
    # No heavy run waits: l2 takes the slot past the reserve, and the streak stays 0.
    assert {:ok, _} = Scheduler.request(s, req("l2", :landing))

    assert {:queued, _} = Scheduler.request(s, req("h", :heavy, %{"slot" => 1, "db" => 1}))
    assert {:queued, _} = Scheduler.request(s, req("l3", :landing))

    # l3 does not fit in the kept slot (l1 holds it) and passes h: h's turn is owed.
    ended(ctx, s, "l2")
    assert_receive {:lease, "l3", {:ok, _}}

    # l4 does not fit in the kept slot either (l1 holds it): the turn holds it back from the
    # slot l3 frees, which h cannot take while x holds the db.
    assert {:queued, _} = Scheduler.request(s, req("l4", :landing))
    ended(ctx, s, "l3")
    # A call answers after the pass that read l3's end: any grant was sent before it.
    assert released?(s, "l3")
    refute_received {:lease, "l4", _}

    # l1 ends: no landing holds a slot, so l4 fits in the kept one and passes the turn.
    ended(ctx, s, "l1")
    assert_receive {:lease, "l4", {:ok, _}}
    refute_received {:lease, "h", _}

    # The turn is still owed: l5 is held back, and h goes first once the db is free.
    assert {:queued, _} = Scheduler.request(s, req("l5", :landing))
    ended(ctx, s, "x")
    assert_receive {:lease, "h", {:ok, _}}
    refute_received {:lease, "l5", _}
  end

  test "a pool grant on the workstation is refused the kept slot", ctx do
    {:ok, beats} = Agent.start_link(fn -> [] end)
    now = 1_000_000

    workstation = %{os: "linux", cores: 8, mem: 32 * @gb, has: [], units: %{"slot" => 1}}

    pool = [
      hosts: ["host_b"],
      beats: fn -> Agent.get(beats, & &1) end,
      lost: 10_000,
      has: %{},
      workstation: workstation
    ]

    opts =
      Keyword.merge(ctx.opts, resources: %{"slot" => 2}, pool: pool, clock: fn -> now end)

    s = start_supervised!({Scheduler, opts})

    pool_req = fn id ->
      %{
        id: id,
        class: :heavy,
        module: "m",
        units: %{},
        holder: {"work", "job-" <> id},
        where: :pool,
        needs: %{},
        key: nil,
        local: {"run", id}
      }
    end

    # The workstation ranks first while it has room: the pool run takes its one free slot.
    assert {:ok, %{host: "ws", units: %{"slot" => 1}}} = Scheduler.request(s, pool_req.("w1"))

    # The last slot is kept: a second pool run goes to host_b once it beats, never here.
    beat = %{
      host: "host_b",
      os: :linux,
      cores: 4,
      memory: 16 * @gb,
      free_cores: 4,
      free_memory: 16 * @gb,
      veto: [],
      beat_at: now,
      late_at: now + 1_000,
      expires_at: now + 2_000
    }

    Agent.update(beats, fn _ -> [beat] end)
    assert {:ok, %{host: "host_b"}} = Scheduler.request(s, pool_req.("w2"))
    assert others(s) == 1

    # The kept slot is still free for a landing.
    assert {:ok, %{host: nil}} = Scheduler.request(s, req("l1", :landing))
  end

  test "a landing reserve out of shape, keeping every slot, or leaving none beside short: stops it",
       ctx do
    Process.flag(:trap_exit, true)
    short = %{resource: "slot", reserve: 1, under: 60_000}

    for {bad, more} <- [
          {%{resource: "slot", reserve: 3}, []},
          {%{resource: "seat", reserve: 1}, []},
          {%{resource: "slot", reserve: 1, under: 1}, []},
          {Map.put(@keep, :classes, [:delegate]), []},
          {Map.put(@keep, :classes, [:landing, :landing]), []},
          {Map.put(@keep, :classes, [:landing, :builder]), []},
          {Map.put(@keep, :classes, [:main, :landing, :delegate, :heavy]), []},
          {Map.put(@keep, :classes, nil), []},
          {%{resource: "slot", reserve: 2}, [short: short]}
        ] do
      opts = ctx.opts |> Keyword.put(:landing_reserve, bad) |> Keyword.merge(more)
      assert {:error, {:bad, :landing_reserve}} = Scheduler.start_link(opts)
    end

    # On another resource, both reserves pass.
    opts = Keyword.merge(ctx.opts, resources: %{"slot" => 3, "gpu" => 2}, short: short)

    assert {:ok, _} =
             start_supervised(
               {Scheduler, Keyword.put(opts, :landing_reserve, %{@keep | resource: "gpu"})}
             )
  end
end
