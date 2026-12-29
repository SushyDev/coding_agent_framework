defmodule CodingAgentFramework.HoldLogTest do
  @moduledoc """
  Who held, released or resumed a host, and when (F-1022): the one line the `Scheduler` logs for each
  such act, and what its reads show of a hold. Each test has a host name of its own, since a log is
  captured from every test that runs at the same time.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Scheduler, Store}
  alias CodingAgentFramework.Scheduler.Table

  # 2026-12-14T23:00:00Z, in the quiet window of the hosts that have one, and that window's end.
  @now 1_797_289_200_000
  @since "2026-12-14T23:00:00.000Z"
  @morning "2026-12-15T06:00:00.000Z"
  @night %{from: "22:00", to: "06:00", tz: "Etc/UTC"}

  setup do
    {:ok, clock} = Agent.start_link(fn -> @now end)
    host = "ws#{System.unique_integer([:positive])}"
    %{host: host, clock: clock, db: Path.join(test_dir(), "leases.db")}
  end

  defp start(ctx, windows \\ []) do
    start_supervised!(
      {Scheduler,
       db: ctx.db,
       host: ctx.host,
       resources: %{"slot" => 2},
       holders: %{"work" => each_key(fn _ -> :live end), "run" => each_key(fn _ -> :live end)},
       clock: fn -> Agent.get(ctx.clock, & &1) end,
       pool: [
         hosts: [],
         beats: fn -> [] end,
         workstation: %{os: "linux", cores: 8, mem: 32, has: [], units: %{"slot" => 1}},
         quiet: %{ctx.host => windows}
       ],
       interval: 3_600_000,
       max_wait: 3_600_000}
    )
  end

  # The answer of `act`, and the lines it logged that name the test's host.
  defp logged(ctx, act) do
    test = self()
    log = capture_log(fn -> send(test, {:answer, act.()}) end)
    assert_received {:answer, answer}
    {answer, for(l <- String.split(log, "\n"), l =~ ctx.host, do: l)}
  end

  test "a hold and its release log one line each, with who asked and since when it was held",
       ctx do
    s = start(ctx)
    h = ctx.host

    assert {{:ok, :held}, [line]} =
             logged(ctx, fn -> Scheduler.hold_host(s, h, "hot", by: "op") end)

    assert line =~ ~s|caf: hold of host #{h} ("hot") by "op": held|

    Agent.update(ctx.clock, &(&1 + 60_000))

    assert {{:ok, :released}, [line]} =
             logged(ctx, fn -> Scheduler.release_host(s, h, by: "other") end)

    assert line =~
             ~s|caf: release of host #{h} by "other": was held since #{@since} by "op" ("hot")|
  end

  test "a hold or release that changed nothing says so, and why", ctx do
    s = start(ctx)
    h = ctx.host

    assert {{:ok, :not_held}, [line]} =
             logged(ctx, fn -> Scheduler.release_host(s, h, by: "op") end)

    assert line =~ ~s|by "op": nothing changed: neither held nor in a quiet window|

    assert {:ok, :held} = Scheduler.hold_host(s, h, "hot", by: "op")

    assert {{:ok, :already_held}, [line]} =
             logged(ctx, fn -> Scheduler.hold_host(s, h, "again", by: "other") end)

    assert line =~
             ~s|("again") by "other": nothing changed: already held since #{@since} by "op" ("hot")|

    assert {{:refused, {:no_end, ^h}}, [line]} =
             logged(ctx, fn -> Scheduler.hold_host(s, h, "off", end: true) end)

    assert line =~ "nothing changed: the work of this host cannot be asked to end"

    assert {{:refused, {:unknown_host, _}}, [line]} =
             logged(ctx, fn -> Scheduler.hold_host(s, h <> "x", "off") end)

    assert line =~ "nothing changed: no such host"
  end

  test "a lift and a resume of a quiet window log who asked and until when", ctx do
    s = start(ctx, [@night])
    h = ctx.host
    release = fn -> Scheduler.release_host(s, h, by: "op") end
    resume = fn -> Scheduler.resume_quiet(s, h, by: "op") end

    assert {{:ok, {:lifted, _}}, [line]} = logged(ctx, release)
    assert line =~ ~s|by "op": was not held; its quiet window is lifted until #{@morning}|

    assert {{:ok, {:lifted, _}}, [line]} = logged(ctx, release)
    assert line =~ "nothing changed: not held; its quiet window is lifted until #{@morning}"

    assert {{:ok, {:quiet, _}}, [line]} = logged(ctx, resume)

    assert line =~
             ~s|caf: the quiet window of host #{h} applies again, by "op": until #{@morning}|

    assert {{:refused, :not_lifted}, [line]} = logged(ctx, resume)

    assert line =~
             ~s|resume of the quiet window of host #{h} by "op": nothing changed: its window is not|
  end

  test "a caller that gives no name still acts, and its text stays on one line", ctx do
    s = start(ctx)
    h = ctx.host
    assert {{:ok, :held}, [line]} = logged(ctx, fn -> Scheduler.hold_host(s, h, "a\n#{h}") end)
    assert line =~ "by a caller with no name: held"
    assert {:ok, [%{held_by: nil, since: @now}]} = Scheduler.held_hosts(s)

    assert {:refused, {:bad, :by}} = Scheduler.release_host(s, h, by: :op)
    assert {:refused, {:bad, :by}} = Scheduler.resume_quiet(s, h, by: "")
    assert {:ok, [_]} = Scheduler.held_hosts(s)
  end

  test "the leases view shows by whom and since when a host is held, after a restart too", ctx do
    s = start(ctx)
    h = ctx.host
    assert {:ok, %{hosts: [%{held: nil, held_by: nil, held_since: nil}]}} = Scheduler.view(s)
    assert {:ok, :held} = Scheduler.hold_host(s, h, "hot", by: "op")
    :ok = stop_supervised(Scheduler)
    s = start(ctx)

    assert {:ok, %{hosts: [row]}} = Scheduler.view(s)
    assert %{state: :held, held: "hot", held_by: "op", held_since: @now} = row
    assert {:ok, [%{host: ^h, why: "hot", held_by: "op", since: @now}]} = Scheduler.held_hosts(s)
  end

  # The table as it was before the column.
  @old """
  CREATE TABLE host_holds (
    host TEXT PRIMARY KEY, why TEXT NOT NULL, since INTEGER NOT NULL, end_work INTEGER NOT NULL);
  """

  test "a hold written by an older build is kept, and says it does not know who asked", ctx do
    h = ctx.host
    sql = "INSERT INTO host_holds VALUES (?1, 'hot', ?2, 0)"
    Store.write(ctx.db, @old, fn db -> Store.query(db, sql, [h, @now]) end)

    {:ok, db} = Table.open(ctx.db)

    assert [%{host: ^h, why: "hot", since: @now, end_work: false, held_by: nil}] =
             Table.held_hosts(db)

    s = start(ctx)

    assert {{:ok, :released}, [line]} =
             logged(ctx, fn -> Scheduler.release_host(s, h, by: "op") end)

    assert line =~ ~s|was held since #{@since} by a caller with no name ("hot")|
  end
end
