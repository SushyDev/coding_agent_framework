defmodule CodingAgentFramework.SessionsCuesTest do
  @moduledoc """
  The cues `Sessions` takes (F-795): one settle answers every cue queued before it, a call
  queued among them waits for that one settle, and what a busy store kept from its settle is
  settled at the next cue. The settles are counted in a trace session of the test's own.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{HeadlessStandIn, Holder, Sessions, SessionsSetup, Store}
  alias CodingAgentFramework.Sessions.Table

  setup {SessionsSetup, :sessions}

  test "cues queued on both sides of a call are answered by one settle, before the call", ctx do
    scopes =
      settles(ctx.sessions, fn ->
        :sys.suspend(ctx.sessions)
        for _ <- 1..20, do: cue(ctx, "registry:test:work")
        for _ <- 1..20, do: cue(ctx, "stream:test")
        call = Task.async(fn -> Sessions.stop(ctx.sessions, "nobody", press: @press) end)
        assert {:ok, _} = queued(ctx.sessions, 41)
        for _ <- 1..20, do: cue(ctx, "tmux:test:caf")
        for _ <- 1..20, do: cue(ctx, "registry:test:work")
        :sys.resume(ctx.sessions)
        assert {:refused, _} = Task.await(call, scaled(10_000))
      end)

    # The sampler's cue names every row, so its settle is the other cues' too.
    assert scopes == [:all]
  end

  test "with no sampler's cue, each scope the queued cues name is settled once", ctx do
    scopes =
      settles(ctx.sessions, fn ->
        :sys.suspend(ctx.sessions)

        for _ <- 1..10,
            topic <- ~w(registry:test:work stream:test registry:elsewhere:work usage:test),
            do: cue(ctx, topic)

        :sys.resume(ctx.sessions)
        # Answered once the cues before it are.
        :sys.get_state(ctx.sessions, scaled(10_000))
      end)

    assert scopes == [{:account, "work"}, :delegates]
  end

  test "what a busy store kept from its settle is settled at the next cue, whatever it names",
       ctx do
    assert {:ok, _} = Sessions.start(ctx.sessions, "d1", ctx.account, headless(ctx, :on_message))
    HeadlessStandIn.kill_all(ctx.dir)

    assert {:ok, :gone} =
             await(
               fn -> if Holder.state(ctx.holder, "d1") == {:ok, :absent}, do: {:ok, :gone} end,
               scaled(10_000)
             )

    # The hold tries once, and another part of this test may be writing the file just then.
    assert {:ok, held} = await(fn -> Store.hold(ctx.opts[:db]) end, scaled(10_000))

    try do
      cue(ctx, "stream:test")
      assert %{cued: [:delegates], busy: busy} = :sys.get_state(ctx.sessions, scaled(20_000))
      assert %{skipped: 1, streak: 1} = busy
    after
      Store.let_go(held)
    end

    assert %{status: "running"} = Table.get(ctx.table, "test", "d1")
    # A cue of an account the delegate is not on names none of its rows.
    cue(ctx, "registry:test:other")
    assert %{cued: []} = :sys.get_state(ctx.sessions, scaled(20_000))
    assert %{status: "stopped", reason: "exited"} = Table.get(ctx.table, "test", "d1")
  end

  defp cue(ctx, topic), do: Sessions.cue(ctx.sessions, %{topic: topic, ids: []})

  defp queued(pid, count) do
    await(
      fn ->
        if Process.info(pid, :message_queue_len) == {:message_queue_len, count}, do: {:ok, count}
      end,
      scaled(10_000)
    )
  end

  # The scope of each settle `sessions` ran while `fun` did, in order.
  defp settles(sessions, fun) do
    # The start's own settle is over once it answers, so it is not counted.
    :sys.get_state(sessions, scaled(10_000))
    trace = :trace.session_create(:f795, self(), [])
    :trace.function(trace, {Sessions, :settle, 3}, true, [:local])
    :trace.process(trace, sessions, true, [:call])

    try do
      fun.()
      ref = :trace.delivered(trace, sessions)
      assert_receive {:trace_delivered, ^sessions, ^ref}, scaled(5_000)
      scopes(sessions)
    after
      :trace.session_destroy(trace)
    end
  end

  defp scopes(sessions) do
    receive do
      {:trace, ^sessions, :call, {Sessions, :settle, [_state, scope, _read?]}} ->
        [scope | scopes(sessions)]
    after
      0 -> []
    end
  end
end
