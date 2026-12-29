defmodule CodingAgentFramework.LoginEventsTest do
  @moduledoc """
  The reader of lost logins in `Intake`'s rows (F-857) on a real `Intake` and `Logins` in this
  test's own directory. Rows are written as `Intake` writes a post (`Intake.Event.parse/1`, so a
  `StopFailure` is keyed by its body's hash), each with the time the test gives. A stand-in of
  `Logins` answers unknown while the test says its store is busy. Each test waits on `Logins`'
  cues, never on a sleep.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Accounts, Intake, LoginEvents, Logins}
  alias CodingAgentFramework.Intake.{Event, Table}

  doctest LoginEvents

  @logged_in ~s({"loggedIn": true, "authMethod": "claude.ai", "loginExpiresAt": null})
  @helper "Login reached its time limit · Please run /login"

  # Answers unknown, as a busy store does, until the test releases it; then it passes each call
  # on. A release, not a count, so a retry between two asserts cannot use up the busy answers.
  defmodule Busy do
    @moduledoc false
    use GenServer

    def start_link(logins), do: GenServer.start_link(__MODULE__, {logins, true})

    def release(busy), do: GenServer.call(busy, :release)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(:release, _from, {logins, _held}), do: {:reply, :ok, {logins, false}}

    def handle_call(_request, _from, {_logins, true} = state),
      do: {:reply, {:unknown, :store_busy}, state}

    def handle_call(request, _from, {logins, false} = state),
      do: {:reply, GenServer.call(logins, request), state}
  end

  setup do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    me = self()
    {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ~w(work home))
    clock = start_supervised!({Agent, fn -> 1_000_000 end}, id: :clock)
    run = fn _ -> {:ok, %{status: 0, output: @logged_in}} end

    logins =
      start_supervised!(
        {Logins,
         accounts: accounts,
         host: "test",
         db: Path.join(dir, "logins.db"),
         run: run,
         notify: &send(me, {:cue, &1}),
         clock: fn -> Agent.get(clock, & &1) end}
      )

    owner = start_supervised!({Intake, db: db, host: "test", prune_every: 3_600_000})
    {:ok, table} = Table.open(db)
    %{db: db, table: table, owner: owner, logins: logins, clock: clock}
  end

  defp reader(ctx, opts \\ []) do
    defaults = [intake: ctx.owner, intake_db: ctx.db, logins: ctx.logins, host: "test"]
    opts = Keyword.merge(defaults, opts)
    reader = start_supervised!({LoginEvents, opts}, id: make_ref())
    # Its read at start is queued before this call, so the call answers once it ran.
    {:ok, _} = LoginEvents.check(reader)
    reader
  end

  defp post(ctx, account, event, sid, at, fields \\ %{}) do
    body = %{"hook_event_name" => event, "session_id" => sid, "prompt_id" => "p-#{at}"}
    row = Event.parse(JSON.encode!(Map.merge(body, fields)))
    {:new, id} = Table.insert(ctx.table, "test", account, row, at)
    id
  end

  defp lost(ctx, sid, at, text \\ @helper) do
    fields = %{"error" => "authentication_failed", "last_assistant_message" => text}
    post(ctx, "work", "StopFailure", sid, at, fields)
  end

  defp marked(ctx), do: Logins.marked(ctx.logins, "work")

  test "a first start begins past the last row, and stores its places at once", ctx do
    old = lost(ctx, "s1", 900_000)
    r = reader(ctx)

    assert LoginEvents.check(r) == {:ok, %{read: 0, owed: false}}
    assert marked(ctx) == {:ok, false}
    assert Table.place(ctx.table, "test", "login_events") == old
    assert Table.place(ctx.table, "test", "login_events_stop") == old

    new = lost(ctx, "s1", 1_000_001)
    assert LoginEvents.check(r) == {:ok, %{read: 1, owed: false}}
    assert marked(ctx) == {:ok, true}
    assert Table.place(ctx.table, "test", "login_events") == new
  end

  # The incident (F-857): a helper's notice hid the main's line from the screen; the main's own
  # `StopFailure` follows when its next turn runs on the lost login, after its earlier Stop.
  test "a main's failure marks its account while its helper's notice hides the line", ctx do
    r = reader(ctx)
    post(ctx, "work", "Stop", "s1", 1_000_001)
    post(ctx, "work", "SubagentStop", "s1", 1_000_002, %{"agent_id" => "a1"})
    lost(ctx, "s1", 1_000_003)
    other = %{"error" => "rate_limit", "last_assistant_message" => "You've hit your limit"}
    post(ctx, "home", "StopFailure", "s9", 1_000_004, other)

    assert LoginEvents.check(r) == {:ok, %{read: 3, owed: false}}
    assert_receive {:cue, %{topic: "logins:test"}}
    assert marked(ctx) == {:ok, true}
    assert Logins.marked(ctx.logins, "home") == {:ok, false}
    assert Logins.check(ctx.logins, "work") == {:refused, {:login, :lost}}
  end

  test "two sessions failing at once open one prompt", ctx do
    r = reader(ctx)
    lost(ctx, "s1", 1_000_001)
    lost(ctx, "s2", 1_000_001)

    assert LoginEvents.check(r) == {:ok, %{read: 2, owed: false}}
    assert_receive {:cue, %{topic: "logins:test"}}
    refute_received {:cue, _}
    assert marked(ctx) == {:ok, true}
  end

  # D2: a failure written at or before the last login is stale, a tie too, whenever it is read.
  test "a failure written before the last login marks nothing, though read after it", ctx do
    r = reader(ctx)
    Agent.update(ctx.clock, fn _ -> 2_000_000 end)
    assert Logins.lost(ctx.logins, "work", :expired) == :ok
    assert Logins.recheck(ctx.logins, "work") == :ok
    assert marked(ctx) == {:ok, false}

    lost(ctx, "s1", 1_999_999)
    lost(ctx, "s2", 2_000_000)
    assert LoginEvents.check(r) == {:ok, %{read: 2, owed: false}}
    assert marked(ctx) == {:ok, false}

    lost(ctx, "s1", 2_000_001)
    assert LoginEvents.check(r) == {:ok, %{read: 1, owed: false}}
    assert marked(ctx) == {:ok, true}
  end

  # Intake keys a `StopFailure` by its body's hash, and each prompt has its own `prompt_id`.
  test "a session lost, cleared by its own Stop, and lost in a later prompt marks both times",
       ctx do
    r = reader(ctx)
    lost(ctx, "s1", 1_000_001)
    post(ctx, "work", "Stop", "s2", 1_000_002)
    post(ctx, "work", "Stop", "s1", 1_000_003)
    assert LoginEvents.check(r) == {:ok, %{read: 3, owed: false}}
    assert marked(ctx) == {:ok, false}

    lost(ctx, "s1", 1_000_003)
    lost(ctx, "s1", 1_000_004)
    assert LoginEvents.check(r) == {:ok, %{read: 2, owed: false}}
    assert marked(ctx) == {:ok, true}
  end

  # The owed mark: an unknown answer keeps the place and reads the row again after `retry:`,
  # with no cue; a restart before it reads from the stored place.
  test "a mark a busy store refused is owed, past a retry and a restart", ctx do
    busy = start_supervised!({Busy, ctx.logins}, id: :busy)
    r = reader(ctx, logins: busy, retry: 50)
    id = lost(ctx, "s1", 1_000_001)

    assert LoginEvents.check(r) == {:ok, %{read: 0, owed: true}}
    assert Table.place(ctx.table, "test", "login_events") == id - 1
    :ok = Busy.release(busy)
    assert_receive {:cue, %{topic: "logins:test"}}, scaled(5_000)
    assert marked(ctx) == {:ok, true}
    assert LoginEvents.check(r) == {:ok, %{read: 0, owed: false}}
    assert Table.place(ctx.table, "test", "login_events") == id

    :ok = stop_supervised(:busy)
    busy = start_supervised!({Busy, ctx.logins}, id: :busy)
    r2 = reader(ctx, logins: busy)
    post(ctx, "work", "Stop", "s1", 1_000_002)
    assert LoginEvents.check(r2) == {:ok, %{read: 0, owed: true}}

    r3 = reader(ctx)
    assert LoginEvents.check(r3) == {:ok, %{read: 0, owed: false}}
    assert marked(ctx) == {:ok, false}
  end

  test "an answer that can never be ok is logged and passed", ctx do
    r = reader(ctx)
    fields = %{"error" => "authentication_failed", "last_assistant_message" => @helper}
    post(ctx, "nope", "StopFailure", "s1", 1_000_001, fields)
    lost(ctx, "s2", 1_000_002)

    log = capture_log(fn -> assert {:ok, %{read: 2, owed: false}} = LoginEvents.check(r) end)
    assert log =~ "unknown_account"
    assert marked(ctx) == {:ok, true}
  end

  test "a line no table holds marks expired, and is logged once", ctx do
    r = reader(ctx)
    lost(ctx, "s1", 1_000_001, "Session over · Please run /login")
    lost(ctx, "s2", 1_000_002, "Session over · Please run /login")

    log = capture_log(fn -> assert {:ok, %{read: 2}} = LoginEvents.check(r) end)
    assert length(String.split(log, "Session over")) == 2
    assert Logins.check(ctx.logins, "work") == {:refused, {:login, :lost}}
  end

  # F-860 (`CueMerge.tla`): the checks queued behind one are that one check, and it marks the
  # row posted before the last of them. A call trace on the reader counts its checks.
  test "a thousand queued checks are one check, which marks the last check's row", ctx do
    r = reader(ctx)
    :erlang.trace_pattern({LoginEvents, :check_now, 1}, true, [:local])
    on_exit(fn -> :erlang.trace_pattern({LoginEvents, :check_now, 1}, false, [:local]) end)
    1 = :erlang.trace(r, true, [:call])

    :ok = :sys.suspend(r)
    for _ <- 1..999, do: LoginEvents.cue(r)
    lost(ctx, "s1", 1_000_001)
    LoginEvents.cue(r)
    :ok = :sys.resume(r)

    _ = state_of(r)
    :erlang.trace(r, false, [:call])
    traced = :erlang.trace_delivered(r)
    assert_receive {:trace_delivered, ^r, ^traced}, scaled(5_000)
    assert_received {:trace, ^r, :call, {LoginEvents, :check_now, _}}
    refute_received {:trace, ^r, :call, _}
    assert marked(ctx) == {:ok, true}
  end
end
