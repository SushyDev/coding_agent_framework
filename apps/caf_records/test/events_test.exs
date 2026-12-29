defmodule CodingAgentFramework.RecordsEventsTest do
  @moduledoc """
  The moves by events (F-431; `Records.tla`'s `Event`): `Delegates`' rows and `Sessions`' agent
  rows as those parts write them, in this test's own file, and the `proves` link. Each read
  follows a cue, and a call after it answers once the read is done.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Delegates.Table, as: DelegatesTable
  alias CodingAgentFramework.Records
  alias CodingAgentFramework.Records.{Events, Status, Table}
  alias CodingAgentFramework.Sessions.Table, as: SessionsTable
  alias CodingAgentFramework.Store

  doctest Events

  @host "test"
  @roles %{"op" => "operator", "app-main" => "main"}

  # A test tagged `again_after:` gives its `Records` that bound (F-860).
  setup tags do
    db = Path.join(test_dir(), "caf.db")
    {:ok, delegates} = DelegatesTable.open_read(db)
    {:ok, sessions} = SessionsTable.open_read(db)
    ctx = %{db: db, delegates: delegates, sessions: sessions}
    Map.put(ctx, :records, start(ctx, Map.to_list(Map.take(tags, [:again_after]))))
  end

  defp start(ctx, opts \\ []) do
    me = self()

    {:ok, records} =
      Records.start_link(
        [
          db: ctx.db,
          delegates_db: ctx.db,
          host: @host,
          notify: &send(me, {:cue, &1}),
          role: &Map.get(@roles, &1, "delegate")
        ] ++ opts
      )

    records
  end

  # A delegate's start as `Delegates` and `Sessions` leave it: its agent row with `meta` (none
  # for nil), started at `at`, and its row of `delegates` in `status`, called at `at`.
  defp delegate(ctx, name, meta, status \\ "running", at \\ nil) do
    now = at || System.os_time(:millisecond)

    agent = [host: @host, name: name, kind: "delegate", socket: "s-#{name}", status: "running"]
    meta = if meta, do: [meta: JSON.encode!(meta)], else: []

    Store.insert(
      ctx.sessions,
      "agents",
      agent ++ meta ++ [started_at: now, updated_at: now],
      "ON CONFLICT (host, name) DO UPDATE SET meta = excluded.meta, started_at = excluded.started_at"
    )

    [[id]] =
      Store.insert(
        ctx.delegates,
        "delegates",
        [host: @host, name: name, branch: "unit/#{name}", model: "opus"] ++
          [brief_uuid: "b-#{name}-#{now}", status: status, resumes: 0, report: "none"] ++
          [called_at: now, deadline: now, created_at: now, updated_at: now],
        "RETURNING id"
      )

    id
  end

  defp settle(ctx, id, status), do: Store.update(ctx.delegates, "delegates", id, status: status)

  # A cue of `Delegates`, and a read of the part's state, which answers once the cue's read is
  # done. A call of `Records` would give up after its own 5 s, which a loaded host can pass.
  defp cue(r) do
    Records.cue(r, %{topic: "delegates:#{@host}"})
    _ = state_of(r)
    :ok
  end

  defp feature(r, title) do
    {:ok, %{key: key}} = Records.create(r, "app-main", %{kind: "feature", title: title})
    key
  end

  defp status(r, key) do
    {:ok, %{record: %{status: status}}} = Records.lookup(r, key)
    status
  end

  defp facts(r, key, fact) do
    {:ok, all} = Records.history(r, key)
    Enum.filter(all, &(&1.fact == fact))
  end

  defp tie(key, role), do: %{"feature" => key, "role" => role}

  test "each start moves a tied feature along its edge, mover event", ctx do
    r = ctx.records
    a = feature(r, "Researched")
    b = feature(r, "Built")

    delegate(ctx, "app-research", tie(a, "research"))
    delegate(ctx, "app-build", tie(b, "builder"))
    cue(r)
    assert status(r, a) == "research"
    assert status(r, b) == "development"

    delegate(ctx, "app-build-a", tie(a, "builder"))
    delegate(ctx, "app-review", tie(b, "reviewer"))
    cue(r)
    assert status(r, a) == "development"
    assert status(r, b) == "review"

    # A builder starting again after a review takes it back to development.
    delegate(ctx, "app-build-b2", tie(b, "builder"))
    cue(r)
    assert status(r, b) == "development"

    assert [
             %{from_status: "triage", to_status: "development", mover: "event", by: "app-build"},
             %{from_status: "development", to_status: "review", mover: "event"},
             %{from_status: "review", to_status: "development", mover: "event"}
           ] = facts(r, b, "moved")

    assert Enum.all?(facts(r, b, "moved"), &(&1.reason =~ "started (start:test:"))
    assert_received {:cue, %{topic: "records"}}
  end

  test "a proof linked proves moves its feature to test, once", ctx do
    r = ctx.records
    f = feature(r, "Proven")
    delegate(ctx, "app-build", tie(f, "builder"))
    cue(r)

    {:ok, %{key: p}} = Records.create(r, "app-main", %{kind: "proof", title: "tests pass"})
    assert {:ok, :written} = Records.link(r, "app-main", p, "proves", f)
    assert status(r, f) == "test"

    assert [%{from_status: "development", to_status: "test", mover: "event"}] =
             facts(r, f, "moved") |> Enum.drop(1)

    # The same link again is one link: nothing moves or is recorded.
    assert {:ok, :already} = Records.link(r, "app-main", p, "proves", f)
    assert facts(r, f, "event_not_moved") == []

    # A proves link from a record that is not a proof moves nothing.
    g = feature(r, "Related")
    {:ok, %{key: kb}} = Records.create(r, "app-main", %{kind: "knowledge", title: "notes"})
    assert {:ok, :written} = Records.link(r, "app-main", kb, "proves", g)
    assert status(r, g) == "triage"

    # A proof on a triage feature: no edge, so recorded, not moved.
    {:ok, %{key: p2}} = Records.create(r, "app-main", %{kind: "proof", title: "early"})
    assert {:ok, :written} = Records.link(r, "app-main", p2, "proves", g)
    assert status(r, g) == "triage"

    assert [%{from_status: "triage", to_status: "test", mover: "event"}] =
             facts(r, g, "event_not_moved")

    # A refused link writes nothing: no move and no fact.
    h = feature(r, "Built, proof deleted")
    delegate(ctx, "app-build-h", tie(h, "builder"))
    cue(r)
    {:ok, %{key: p3}} = Records.create(r, "app-main", %{kind: "proof", title: "gone"})
    {:ok, _} = Records.delete(r, "op", p3, "wrong run")
    assert {:refused, {:deleted, ^p3}} = Records.link(r, "app-main", p3, "proves", h)
    assert status(r, h) == "development"
    assert length(facts(r, h, "moved")) == 1
    assert facts(r, h, "event_not_moved") == []
  end

  test "a start not tied to a feature moves nothing", ctx do
    r = ctx.records
    f = feature(r, "Untouched")

    delegate(ctx, "app-none", nil)
    delegate(ctx, "app-no-role", %{"feature" => f})
    delegate(ctx, "app-bad-role", tie(f, "lander"))
    delegate(ctx, "app-other", %{"system" => "app", "unit" => "f-1"})
    delegate(ctx, "app-gone", tie("FEAT-99", "builder"))
    d = feature(r, "Deleted")
    {:ok, _} = Records.delete(r, "op", d, "a duplicate")
    delegate(ctx, "app-deleted", tie(d, "builder"))
    {:ok, %{key: kb}} = Records.create(r, "app-main", %{kind: "knowledge", title: "notes"})
    delegate(ctx, "app-kb", tie(kb, "builder"))
    cue(r)

    assert status(r, f) == "triage"
    {:ok, history} = Records.history(r, f)
    assert [%{fact: "created"}] = history
    assert facts(r, d, "moved") == [] and facts(r, d, "event_not_moved") == []

    outcomes = for id <- 1..7, do: Table.event(table(ctx), Events.source(@host, id))
    assert outcomes == ~w(untied untied untied untied no_feature no_feature no_feature)
  end

  test "a move the table refuses is recorded once and not applied", ctx do
    r = ctx.records
    f = feature(r, "Held")
    {:ok, _} = Records.move(r, "app-main", f, %{to: "blocked", reason: "waits on a decision"})

    delegate(ctx, "app-build", tie(f, "builder"))
    cue(r)
    cue(r)

    assert status(r, f) == "blocked"

    assert [%{from_status: "blocked", to_status: "development", mover: "event", by: "app-build"}] =
             facts(r, f, "event_not_moved")

    # Read again from the source's start: the start is kept, so nothing is recorded twice.
    Table.put_place(table(ctx), "delegates", 0)
    cue(r)
    assert length(facts(r, f, "event_not_moved")) == 1

    # A dropped feature is never revived by its work.
    {:ok, _} = Records.move(r, "op", f, %{to: "dropped", reason: "not wanted"})
    delegate(ctx, "app-research", tie(f, "research"))
    cue(r)
    assert status(r, f) == "dropped"
    assert length(facts(r, f, "event_not_moved")) == 2
  end

  test "a start before the part's first start moves nothing; a refused start never does", ctx do
    db = Path.join(test_dir(), "first.db")
    {:ok, delegates} = DelegatesTable.open_read(db)
    {:ok, sessions} = SessionsTable.open_read(db)
    ctx = %{ctx | db: db, delegates: delegates, sessions: sessions}

    delegate(ctx, "app-old", tie("FEAT-1", "builder"))
    r = start(ctx)
    f = feature(r, "New")
    cue(r)
    assert status(r, f) == "triage"

    delegate(ctx, "app-refused", tie(f, "builder"), "refused")
    cue(r)
    assert status(r, f) == "triage"
  end

  test "a restart reads the starts it missed once, and a read again applies nothing", ctx do
    r = ctx.records
    f = feature(r, "Across a restart")
    g = feature(r, "Waits for its lease")

    # A start under way when the part stops: pending, then settled while it is down.
    pending = delegate(ctx, "app-wait", tie(g, "research"), "starting")
    cue(r)
    assert status(r, g) == "triage"
    GenServer.stop(r)

    settle(ctx, pending, "running")
    delegate(ctx, "app-build", tie(f, "builder"))
    r = start(ctx)
    {:ok, _} = Records.list(r, %{})
    assert status(r, f) == "development"
    assert status(r, g) == "research"

    # The place read from the start again, as a lost place would: each move stays applied once.
    {:ok, _} = Records.move(r, "app-main", f, %{to: "research", reason: "back to research"})
    GenServer.stop(r)
    Table.put_place(table(ctx), "delegates", 0)
    r = start(ctx)
    cue(r)

    assert status(r, f) == "research"
    assert length(facts(r, f, "moved")) == 2
    assert length(facts(r, g, "moved")) == 1
  end

  test "a hand move and an event move racing give a history along the table", ctx do
    for i <- 1..10 do
      r = ctx.records
      f = feature(r, "Race #{i}")
      delegate(ctx, "app-race-#{i}", tie(f, "builder"))

      hand =
        Task.async(fn ->
          Records.move(r, "app-main", f, %{to: "blocked", reason: "race #{i}"})
        end)

      cue(r)
      assert {:ok, _} = Task.await(hand, scaled(5_000))

      {:ok, history} = Records.history(r, f)
      moves = Enum.filter(history, &(&1.fact == "moved"))

      Enum.reduce(moves, {"triage", nil}, fn m, {from, blocked_from} ->
        assert m.from_status == from
        assert Status.allowed?(from, m.to_status, blocked_from, m.mover)
        {m.to_status, if(m.to_status == "blocked", do: from)}
      end)

      assert List.last(moves).to_status == "blocked"
    end
  end

  test "a start of a name that started again since is stale and moves nothing", ctx do
    r = ctx.records
    old = feature(r, "The first start's")
    new = feature(r, "The second start's")
    t0 = System.os_time(:millisecond)

    # Both starts of one name are written before the part reads: the agent row is the newer's.
    first = delegate(ctx, "app-unit", tie(old, "builder"), "finished", t0)
    second = delegate(ctx, "app-unit", tie(new, "reviewer"), "running", t0 + 1_000)
    cue(r)

    assert status(r, old) == "triage"
    assert Table.event(table(ctx), Events.source(@host, first)) == "stale"
    # The newer start reads its own meta: a reviewer from triage has no edge.
    assert Table.event(table(ctx), Events.source(@host, second)) == "not_moved"
    assert status(r, new) == "triage"
  end

  test "a batch past its size reads on until every row is read", ctx do
    r = ctx.records
    f = feature(r, "At the end")
    for i <- 1..(Events.batch() + 5), do: delegate(ctx, "app-n#{i}", nil)
    delegate(ctx, "app-last", tie(f, "builder"))
    cue(r)

    assert status(r, f) == "development"
    assert Table.place(table(ctx), "delegates") == Events.batch() + 6
  end

  test "a pending start that ends refused, or whose row is gone, moves nothing", ctx do
    r = ctx.records
    f = feature(r, "Never started")
    refused = delegate(ctx, "app-refused", tie(f, "builder"), "waiting")
    gone = delegate(ctx, "app-gone", tie(f, "builder"), "starting")
    cue(r)
    assert Table.event(table(ctx), Events.source(@host, refused)) == "pending"

    settle(ctx, refused, "refused")
    Store.query(ctx.delegates, "DELETE FROM delegates WHERE id = ?1", [gone])
    cue(r)

    assert status(r, f) == "triage"
    assert Table.event(table(ctx), Events.source(@host, refused)) == "never"
    assert Table.event(table(ctx), Events.source(@host, gone)) == "gone"
    assert Table.pending_events(table(ctx), Events.prefix(@host)) == []
  end

  # F-469: another connection holds the file's write lock past `Store.busy_bound/0`. The
  # read is skipped and counted, Records lives on, a call answers store_busy, and the next cue
  # reads as usual.
  describe "a busy store (F-469)" do
    # No timer brings a skipped read again within the test: each skip is a cue's.
    @tag again_after: 600_000
    test "a cue's read is skipped, a call answers store_busy, and the next cue reads", ctx do
      r = ctx.records
      a = feature(r, "Researched")
      delegate(ctx, "app-research", tie(a, "research"))
      {:ok, held} = await(fn -> Store.hold(ctx.db) end)

      log =
        CodingAgentFramework.TestLog.capture_log(
          [format: "$metadata$message\n", metadata: [:pid]],
          fn ->
            # F-860: cues queued before a read are one read, so each cue here waits for its skip.
            Records.cue(r, %{topic: "delegates:#{@host}"})
            assert %{busy: %{skipped: 1, streak: 1}} = :sys.get_state(r, scaled(10_000))
            Records.cue(r, %{topic: "delegates:#{@host}"})
            assert %{busy: %{skipped: 2, streak: 2}} = :sys.get_state(r, scaled(10_000))
          end
        )

      assert skips(log, r, "Records") == 1

      assert Records.create(r, "app-main", %{kind: "feature", title: "B"}) ==
               {:unknown, :store_busy}

      assert Process.alive?(r)

      :ok = Store.let_go(held)
      cue(r)
      assert status(r, a) == "research"
      assert %{busy: %{skipped: 2, streak: 0}} = state_of(r)
    end

    # F-860: the cue is taken, so a bounded timer brings its skipped read again, with no cue.
    @tag again_after: 50
    test "a cue's read a busy store skipped is read again by a timer, with no cue", ctx do
      r = ctx.records
      a = feature(r, "Researched")
      delegate(ctx, "app-research", tie(a, "research"))
      {:ok, held} = await(fn -> Store.hold(ctx.db) end)

      CodingAgentFramework.TestLog.capture_log(fn ->
        Records.cue(r, %{topic: "delegates:#{@host}"})
        assert {:ok, _} = await(fn -> skipped(r, 2) end)
      end)

      :ok = Store.let_go(held)

      assert {:ok, _} =
               await(fn -> if status(r, a) == "research", do: {:ok, a}, else: {:not_yet, a} end)
    end
  end

  defp skipped(r, n) do
    case :sys.get_state(r, scaled(10_000)) do
      %{busy: %{skipped: skipped}} when skipped >= n -> {:ok, skipped}
      s -> {:not_yet, s[:busy]}
    end
  end

  defp table(ctx) do
    {:ok, db} = Table.open(ctx.db)
    db
  end

  # The lines of `part`'s skip warning that `pid` logged (F-469): one per streak.
  defp skips(log, pid, part) do
    from = "pid=#{:erlang.pid_to_list(pid)}"
    log |> String.split("\n") |> Enum.count(&(&1 =~ from and &1 =~ "#{part} skipped a tick"))
  end

  # The trace messages `pid` gave, once the runtime has delivered them all.
  defp traced(pid) do
    :erlang.trace(pid, false, [:call])
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, scaled(5_000)
    traces([])
  end

  defp traces(seen) do
    receive do
      {:trace, _pid, :call, _what} = t -> traces(seen ++ [t])
    after
      0 -> seen
    end
  end

  # F-860 (`CueMerge.tla`): the cues queued before a read of the events are that one read, and
  # it sees the start written before the last cue. A call trace on the part's own process
  # counts its reads.
  test "a thousand queued cues are one read of the events, which moves the last cue's start",
       ctx do
    r = ctx.records
    a = feature(r, "Researched")
    cue(r)
    :erlang.trace_pattern({Records, :read_events, 1}, true, [:local])
    1 = :erlang.trace(r, true, [:call])

    :sys.suspend(r)
    for _ <- 1..999, do: Records.cue(r, %{topic: "delegates:#{@host}"})
    delegate(ctx, "app-research", tie(a, "research"))
    Records.cue(r, %{topic: "delegates:#{@host}"})
    :sys.resume(r)

    # The call waits behind the queued cues, so their one read is done once it answers.
    assert status(r, a) == "research"
    assert [{:trace, ^r, :call, {Records, :read_events, _}}] = traced(r)
  end
end
