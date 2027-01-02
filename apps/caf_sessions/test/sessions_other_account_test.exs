defmodule CodingAgentFramework.SessionsOtherAccountTest do
  @moduledoc """
  F-1066: Claude Code asks before it goes on with a conversation that another account began. The
  framework turns that off where it moved the conversation, and nowhere else.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, HeadlessStandIn, Holder, Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.Table
  alias CodingAgentFramework.Stream
  alias CodingAgentFramework.Stream.Fold

  setup {SessionsSetup, :sessions}

  setup ctx do
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work", "other"])
    {:ok, other} = Accounts.prepare(accounts, "other", %{})
    %{other: other}
  end

  test "a start and a resume on its own account ask, a move and all after it do not", ctx do
    id = started(ctx)
    assert {asks(ctx, id), ran_on(ctx)} == {0, ["work"]}

    assert {:ok, _} = resumed(ctx, ctx.account, id)
    assert {asks(ctx, id), ran_on(ctx)} == {0, ["work"]}

    # The move, a later resume on the new account, and the way back.
    for {account, n} <- [{ctx.other, 1}, {ctx.other, 2}, {ctx.account, 3}] do
      assert {:ok, _} = resumed(ctx, account, id)
      assert {asks(ctx, id), ran_on(ctx)} == {n, ["work", "other"]}
    end

    # A new conversation under the same name begins on the account it starts on.
    stopped(ctx)
    assert {:ok, %{session_id: new}} = start(ctx, ctx.other)
    assert {asks(ctx, new), ran_on(ctx)} == {0, ["other"]}
  end

  test "an interactive resume of a moved conversation has it too", ctx do
    seen = Path.join(ctx.dir, "seen")
    claude = Path.join(ctx.dir, "claude-env")
    stand_in = launch(ctx, :at_start)[:claude]

    File.write!(claude, """
    #!#{program!(:sh)}
    [ "$1" = --version ] || printf '%s\\n' "[$CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG]" >> #{seen}
    exec #{stand_in} "$@"
    """)

    File.chmod!(claude, 0o755)
    launch = Keyword.put(launch(ctx, :at_start), :claude, claude)

    assert {:ok, %{session_id: id}} = Sessions.start(ctx.sessions, "m1", ctx.account, launch)
    row = Table.get(ctx.table, "test", "m1")
    assert {:ok, _} = Sessions.stop(ctx.sessions, "m1", press: ctx.press)
    freed(ctx, "m1")
    Table.update(ctx.table, row.id, ran_on: ~s(["other","work"]), session_id: id, resume: id)
    assert {:ok, _} = Sessions.resume(ctx.sessions, "m1", ctx.account, id, launch)
    assert File.read!(seen) == "[]\n[1]\n"
  end

  for stream <- ~w(stderr stdout) do
    test "a -p that still stops with the question names it, said on #{stream}", ctx do
      id = started(ctx)
      stopped(ctx)
      File.write!(Path.join(ctx.dir, "question"), unquote(stream))

      # The own account, so with no switch: the stand-in stops, and the start's deadline passes.
      launch = headless(ctx, :on_message)
      again = fn -> Sessions.resume(ctx.sessions, "d1", ctx.account, id, launch) end
      resume = Task.async(again)
      uuid = launch[:first].uuid
      # Its line written and its process gone, as `Sessions` reads both at the deadline.
      assert {:ok, :gone} =
               await(fn -> if written?(ctx, id, uuid) and gone?(ctx), do: {:ok, :gone} end)

      Agent.update(ctx.clock, &(&1 + 3_600_000))

      assert Task.await(resume, scaled(20_000)) == {:refused, :other_account}
      assert %{status: "stopped", reason: "other_account"} = row(ctx)

      # It replayed no line, so `Stream` lets no other message in before that one (`Fold.check/2`). The
      # next resume brings it again under its own uuid, as `Mailbox` does with a row due again.
      held = {:refused, {:undelivered, uuid}}
      stream_until(ctx, id, &(Fold.check(Fold.again(&1), {:message, "u2", "x"}) == held))

      File.rm!(Path.join(ctx.dir, "question"))
      assert {:ok, _} = again.()
      assert "message #{uuid}" in HeadlessStandIn.taken(ctx.dir)
    end
  end

  test "a row an earlier build moved takes its accounts once, and one never moved takes none",
       ctx do
    id = started(ctx)
    stopped(ctx)
    Table.update(ctx.table, row(ctx).id, ran_on: nil)

    again = fn accounts, tag ->
      me = self()

      ran_on = fn name, session ->
        send(me, {tag, name, session})
        accounts
      end

      stop_supervised(Sessions)
      stop_supervised(:again)
      opts = Keyword.put(ctx.opts, :ran_on, ran_on)
      sessions = start_supervised!(Supervisor.child_spec({Sessions, opts}, id: :again))
      state_of(sessions)
      sessions
    end

    again.(["work"], :first)
    assert_received {:first, "d1", ^id}
    assert row(ctx).ran_on == nil

    sessions = again.(["other", "work"], :second)
    assert_received {:second, "d1", ^id}
    assert ran_on(ctx) == ["other", "work"]
    kept = row(ctx)

    assert {:ok, _} = resume(%{ctx | sessions: sessions}, ctx.account, id)
    assert asks(ctx, id) == 1
    stopped(%{ctx | sessions: sessions})

    again.(["third"], :third)
    refute_received {:third, _, _}
    assert row(ctx).ran_on == kept.ran_on
  end

  defp started(ctx) do
    assert {:ok, %{session_id: id}} = start(ctx, ctx.account)
    id
  end

  defp start(ctx, account),
    do: Sessions.start(ctx.sessions, "d1", account, headless(ctx, :on_message))

  defp resumed(ctx, account, id) do
    stopped(ctx)
    resume(ctx, account, id)
  end

  defp resume(ctx, account, id),
    do: Sessions.resume(ctx.sessions, "d1", account, id, headless(ctx, :on_message))

  # Its turn is over before the stop, and its name is free only once its dtach master ended too.
  defp stopped(ctx) do
    turn_ended(ctx, row(ctx).session_id)
    assert {:ok, _} = Sessions.stop(ctx.sessions, "d1", press: ctx.press)
    freed(ctx, "d1")
  end

  defp written?(ctx, id, uuid) do
    {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
    Enum.any?(rows, &(&1.session == id and is_map_key(&1.messages, uuid)))
  end

  defp gone?(ctx), do: Holder.state(ctx.holder, "d1") in [{:ok, :stale}, {:ok, :absent}]

  defp freed(ctx, name) do
    absent = fn -> if Holder.state(ctx.holder, name) == {:ok, :absent}, do: {:ok, :absent} end
    assert {:ok, :absent} = await(absent)
  end

  defp row(ctx), do: Table.get(ctx.table, "test", "d1")
  defp ran_on(ctx), do: JSON.decode!(row(ctx).ran_on)

  # How many launches of the conversation had the question turned off.
  defp asks(ctx, id), do: Enum.count(HeadlessStandIn.no_question(ctx.dir), &(&1 == id))
end
