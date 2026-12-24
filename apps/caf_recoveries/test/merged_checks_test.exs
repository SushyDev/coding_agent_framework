defmodule CodingAgentFramework.MergedChecksTest do
  @moduledoc """
  A healer's queued cues are one check (F-860, `model/tla/CueMerge.tla`), for `Limits` and
  `AbsentMains` on real `Acts`, `Watch` and `Sessions` files in this test's directory. The
  healer's `Watch` is a proxy of the real one, so the test counts each check by its call of
  `Watch.remedies/2`, the first call of its check after the cues are taken. The proxy can hold
  that call until the test lets it go, or answer it as failed. Each wait is on a message the
  proxy or the healer sends; nothing sleeps.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, AbsentMains, Limits, Sessions, Watch}
  alias CodingAgentFramework.Tmux.Fake

  setup do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    {:ok, acts} = Acts.start_link(db: db, start_id: "s1", host: "test", instance: "a")
    {:ok, watch} = Watch.start_link(db: db, remedies: Watch.default_remedies())
    {:ok, mode} = Agent.start_link(fn -> :pass end)
    proxy = proxy(watch, mode, self())
    %{dir: dir, db: db, acts: acts, mode: mode, proxy: proxy}
  end

  # The real `Watch` behind a process that tells the test of each `remedies` call. In mode
  # `:hold` it tells the test and waits for `:go` before it answers; in `:fail` it answers
  # `{:unknown, :held}`.
  defp proxy(watch, mode, test) do
    spawn_link(fn -> serve(watch, mode, test) end)
  end

  defp serve(watch, mode, test) do
    receive do
      {:"$gen_call", from, {:remedies, :list} = request} ->
        send(test, {:remedies, self()})

        answer =
          case Agent.get(mode, & &1) do
            :pass ->
              GenServer.call(watch, request)

            :fail ->
              {:unknown, :held}

            :hold ->
              receive do
                :go -> GenServer.call(watch, request)
              end
          end

        GenServer.reply(from, answer)

      {:"$gen_call", from, request} ->
        GenServer.reply(from, GenServer.call(watch, request))

      {:"$gen_cast", request} ->
        GenServer.cast(watch, request)
    end

    serve(watch, mode, test)
  end

  @doc false
  def limits(ctx, extra) do
    File.mkdir_p!(Path.join(ctx.dir, "d"))
    {:ok, fake} = Fake.start_link(key: {"test", "fake"})
    tmux = Fake.new(fake, {"test", "fake"})

    {:ok, sessions} =
      Sessions.start_link(
        programs: programs(),
        dir: Path.join(ctx.dir, "d"),
        tmux: tmux,
        db: ctx.db
      )

    {:ok, agents} = Sessions.Agents.open(ctx.db, "test")

    opts = [
      agents: agents,
      sessions: sessions,
      acts: ctx.acts,
      watch: ctx.proxy,
      host: "test",
      transcript: fn _account, _sid -> {:refused, :unknown_session} end,
      folds: fn -> {:ok, %{rows: []}} end,
      look: fn _row -> {:ok, %{state: :idle}} end,
      word: fn _name, _text, _key -> {:ok, {:queued, 1}} end
    ]

    {:ok, healer} = Limits.start_link(Keyword.merge(opts, extra))
    {healer, &Limits.cue/1, &Limits.check/1}
  end

  @doc false
  def absent_mains(ctx, extra) do
    {:ok, agents} = Sessions.Agents.open(ctx.db, "test")

    opts = [
      agents: agents,
      acts: ctx.acts,
      watch: ctx.proxy,
      mains_db: Path.join(ctx.dir, "mains.db"),
      resume: fn _name -> {:ok, %{}} end,
      host: "test"
    ]

    {:ok, healer} = AbsentMains.start_link(Keyword.merge(opts, extra))
    {healer, &AbsentMains.cue/1, &AbsentMains.check/1}
  end

  # The healer's first check, its own at its start, has run once a call is answered: the call
  # waits behind it in the mailbox. Its `remedies` calls are then taken.
  defp started(ctx, start, extra \\ []) do
    {healer, cue, check} = apply(__MODULE__, start, [ctx, extra])
    assert {:ok, _} = check.(healer)
    assert_receive {:remedies, _}, scaled(5_000)
    assert_receive {:remedies, _}, scaled(5_000)
    refute_received {:remedies, _}
    {healer, cue, check}
  end

  defp count_remedies(n) do
    receive do
      {:remedies, _} -> count_remedies(n + 1)
    after
      0 -> n
    end
  end

  for start <- [:limits, :absent_mains] do
    @start start

    test "#{start}: a thousand cues queued before a check are that one check", ctx do
      {healer, cue, check} = started(ctx, @start)

      :sys.suspend(healer)
      for _ <- 1..1_000, do: cue.(healer)
      :sys.resume(healer)

      # The call waits behind the queued cues: one check for all of them, then the call's own.
      assert {:ok, _} = check.(healer)
      assert count_remedies(0) == 2
    end

    test "#{start}: cues after a check's first read bring one more check, and no more", ctx do
      {healer, cue, check} = started(ctx, @start)
      Agent.update(ctx.mode, fn _ -> :hold end)

      cue.(healer)
      assert_receive {:remedies, proxy}, scaled(5_000)
      for _ <- 1..1_000, do: cue.(healer)
      Agent.update(ctx.mode, fn _ -> :pass end)
      send(proxy, :go)

      # The held check, one more for the thousand cues that came after its read, the call.
      assert {:ok, _} = check.(healer)
      assert count_remedies(0) == 2
    end

    test "#{start}: a check that could not read is brought again by a bounded timer", ctx do
      {healer, cue, check} = started(ctx, @start, again_after: 1_000)
      Agent.update(ctx.mode, fn _ -> :fail end)

      cue.(healer)
      assert_receive {:remedies, _}, scaled(5_000)

      # A call that fails in between keeps the timer the failed check armed: once it is
      # answered, a check still comes with no cue, and only a timer brings it.
      assert {:unknown, :held} = check.(healer)
      count_remedies(0)
      assert_receive {:remedies, _}, scaled(5_000)
    end
  end
end
