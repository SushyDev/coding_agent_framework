defmodule CodingAgentFramework.SessionsStopNowTest do
  @moduledoc """
  F-891 (`StreamLink.tla`, rule 5): a stop `for: :now` ends a delegate whatever it does.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{HeadlessStandIn, Sessions, SessionsSetup, Stream}
  alias CodingAgentFramework.Sessions.Table

  @press 60_000

  setup {SessionsSetup, :sessions}

  test "a stop now ends a delegate in the middle of a turn, with a row to it open", ctx do
    launch = headless(ctx, :on_message)
    {:ok, %{pid: pid, session_id: id}} = Sessions.start(ctx.sessions, "d1", ctx.account, launch)
    turn_ended(ctx, id)
    {:ok, %{uuid: u}} = Stream.write(ctx.stream, id, {:message, "ask first"})
    stream_until(ctx, id, &(&1.requests["req-" <> u].state == :held))
    Agent.update(ctx.open, &Map.merge(&1, %{{"d1", :open} => [7], {"d1", :sending} => [7]}))

    # Each other way of ending it leaves the turn alone.
    assert {:refused, :turn_running} =
             Sessions.stop(ctx.sessions, "d1", press: @press, force: true)

    assert {:refused, {:not_idle, _}} =
             Sessions.stop(ctx.sessions, "d1", press: @press, for: :move)

    assert alive?(pid)

    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "d1", press: @press, for: :now)
    refute alive?(pid)
    assert %{status: "stopped"} = Table.get(ctx.table, "test", "d1")
    # The signal ended it: no `end_session` line went in.
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{launch[:first].uuid}", "message #{u}"]

    # Asked again, as after a restart of its caller, it answers the same. No other way does.
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "d1", press: @press, for: :now)

    for how <- [:end, :move] do
      assert {:refused, {:not_running, "stopped"}} =
               Sessions.stop(ctx.sessions, "d1", press: @press, for: how)
    end
  end

  # F-974, `StreamCut.tla`: its last row says that its turn ended, and nothing says it still is.
  test "a delegate whose log was cut is ended by a stop now, and by no other", ctx do
    launch = headless(ctx, :on_message)
    {:ok, %{pid: pid, session_id: id}} = Sessions.start(ctx.sessions, "d1", ctx.account, launch)
    turn_ended(ctx, id)
    {:ok, %{offset: offset}} = Stream.read_session(ctx.stream, id)
    log = Path.join(Stream.dir(ctx.dir, id), "events.jsonl")
    File.write!(log, binary_part(File.read!(log), 0, div(offset, 2)))
    gone = {:unknown, {:log_place_gone, offset}}

    assert Sessions.stop(ctx.sessions, "d1", press: @press, for: :move) ==
             {:refused, {:unread, gone}}

    for force <- [false, true] do
      assert Sessions.stop(ctx.sessions, "d1", press: @press, force: force) ==
               {:refused, {:log_place_gone, offset}}
    end

    assert %{status: "running"} = Table.get(ctx.table, "test", "d1")
    assert alive?(pid)

    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "d1", press: @press, for: :now)
    refute alive?(pid)
  end

  # F-1024: a session's folder that takes no file, as on a full disk.
  test "a stop now ends a delegate whose message waits for its file", ctx do
    {pid, id, out} = full(ctx, "d1")
    assert Stream.write(ctx.stream, id, {:message, "hi"}) == {:unknown, {:spool, :eacces}}
    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "d1", press: @press, for: :now)
    refute alive?(pid)
    File.chmod!(out, 0o700)
  end

  test "a stop whose line waits for its file answers no_exit, and its line goes in later", ctx do
    {pid, id, out} = full(ctx, "d1")
    stop = Task.async(fn -> Sessions.stop(ctx.sessions, "d1", press: @press) end)
    stream_until(ctx, id, & &1.ending)
    # The stop's deadline is on the clock of `Sessions`, which only a test moves.
    Agent.update(ctx.clock, &(&1 + 60_000))
    sent = {:unknown, {:spool, :eacces}}
    assert Task.await(stop, scaled(10_000)) == {:unknown, {:no_exit, sent}}
    assert %{status: "stopping", reason: "no_exit"} = Table.get(ctx.table, "test", "d1")
    assert alive?(pid)

    File.chmod!(out, 0o700)
    stream_until(ctx, id, & &1.gone)
    refute alive?(pid)
  end

  defp full(ctx, name) do
    launch = headless(ctx, :on_message)
    {:ok, %{pid: pid, session_id: id}} = Sessions.start(ctx.sessions, name, ctx.account, launch)
    turn_ended(ctx, id)
    out = Path.join(Stream.dir(ctx.dir, id), "out")
    File.chmod!(out, 0o500)
    {pid, id, out}
  end

  test "a stop now signals no process but the one its row names by pid and start time", ctx do
    {:ok, %{pid: pid}} =
      Sessions.start(ctx.sessions, "d1", ctx.account, headless(ctx, :on_message))

    # The row's process ended, its socket with it, and another process has its pid now.
    other = [proc_start: "Thu Jan  1 00:00:00 1970", socket: "gone"]
    Table.update(ctx.table, row(ctx).id, other)

    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "d1", press: @press, for: :now)
    assert alive?(pid)
  end

  test "a stop now ends a start that never confirmed, as an end does", ctx do
    bare = Keyword.delete(headless(ctx, :on_message), :first)
    stuck = Task.async(fn -> Sessions.start(ctx.sessions, "d1", ctx.account, bare) end)
    held = fn -> with(%{viewer: v} = row when v != nil <- row(ctx), do: {:ok, row}) end
    {:ok, _} = await(held, scaled(10_000))

    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "d1", press: @press, for: :now)
    assert {:refused, :stopped} = Task.await(stuck, scaled(5_000))
    assert %{status: "refused", reason: "stopped"} = row(ctx)
  end

  test "a stop now is for a delegate alone", ctx do
    main = %{
      host: "test",
      name: "d1",
      role: "parent",
      socket: "d1",
      account: "work",
      cwd: ctx.dir,
      # A look ends a start that is past its deadline, and one with none is.
      deadline: Agent.get(ctx.clock, & &1) + 3_600_000
    }

    # No process is held for this row, and none is looked for.
    _id = Table.starting(ctx.table, main)

    assert Sessions.stop(ctx.sessions, "d1", press: @press, for: :now) ==
             {:refused, {:not_delegate, "parent"}}

    assert %{status: "starting"} = row(ctx)
  end

  defp row(ctx), do: Table.get(ctx.table, "test", "d1")
end
