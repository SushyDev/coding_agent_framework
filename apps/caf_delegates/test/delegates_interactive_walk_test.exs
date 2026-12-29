defmodule CodingAgentFramework.DelegatesInteractiveWalkTest do
  @moduledoc """
  Which rows a settle walks.
  The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real and what is a
  stand-in. Each test names the `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.DelegatesInteractiveSetup
  import CodingAgentFramework.TestHost

  @subject_idle_bound 60_000
  @subject_read_bound 1_000

  alias CodingAgentFramework.DelegatesInteractiveSetup
  alias CodingAgentFramework.Delegates
  alias CodingAgentFramework.{Registry, SessionsSetup, Transcripts}
  alias CodingAgentFramework.Delegates.Table

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

  # An interactive delegate whose brief's turn ended with no reply: its id and session.
  # F-877 (`model/tla/RowMoves.tla`): a settle walks only the rows that moved. Two delegates run
  # idle, and nothing moves until a test moves it.
  describe "the rows a settle walks (F-877)" do
    setup ctx do
      projects = %{"app" => %{ctx.dopts[:projects]["app"] | cap: 2}}
      registry = start_supervised!({DelegatesInteractiveSetup.Hold, {ctx.registry, self()}})
      opts = [projects: projects, registry: registry, idle_bound: @subject_idle_bound]
      ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
      [one, two] = for branch <- ~w(unit/one unit/two), do: idle_delegate(ctx, branch)
      Map.merge(ctx, %{held: registry, one: one, two: two})
    end

    test "are none once nothing moved, and else the one that did", %{one: {one, sid}} = ctx do
      still!(ctx)

      # NoPlace: its transcript has a new line.
      path = transcript_path(ctx, sid)
      lines(path, [%{"type" => "system", "subtype" => "note"}])
      assert walked(ctx) == [one]
      still!(ctx)

      # NoHook: `Intake` holds a new event of its session.
      hook!(ctx, sid)
      assert walked(ctx) == [one]
      still!(ctx)

      # NoFile: its session file says something else.
      shell!(ctx, sid, "busy")
      assert walked(ctx) == [one]
      still!(ctx)

      # NoRow: another writer changed its row.
      Table.update(ctx.dtable, one, reason: "moved")
      assert walked(ctx) == [one]
    end

    # Without one no cue says that a process ended, so its row would stay open.
    test "need a Registry with an interval: one with none stops Delegates by name", ctx do
      still = [programs: programs(), accounts: %{}, db: Path.join(ctx.dir, "still.db")]
      still = start_supervised!(Supervisor.child_spec({Registry, still}, id: :still))
      assert {:ok, nil} = Registry.interval(still)
      assert {:ok, 3_600_000} = Registry.interval(ctx.registry)

      opts = Keyword.put(ctx.dopts, :registry, still)
      assert {:ok, {_, ref}} = :gen_server.start_monitor(Delegates, opts, [])
      assert_receive {:DOWN, ^ref, :process, _, {:bad, :registry_interval}}, scaled(5_000)
    end

    # NoTopic.
    test "are found by the cues of every part a sign is read from" do
      topics = Delegates.reads().topics
      assert Enum.all?(~w(stream transcripts sessions mailbox registry intake), &(&1 in topics))
    end

    # NoMail: only its cue tells what `Mailbox` answers, so the rows that asked it are walked.
    test "are those whose step asked Mailbox when a mailbox cue came", ctx do
      %{mailed: mailed} = still!(ctx)
      asked = Enum.sort(for {:row, id} <- mailed, do: id)
      {steps, s} = steps(ctx, "mailbox")
      assert steps == asked
      refute s.mail

      # One of any other topic walks none of them.
      assert walked(ctx) == []
    end

    # RestartTrusts: what an earlier process walked is nothing a new one may stand on.
    test "are all of them at a start", %{one: {one, _}, two: {two, _}} = ctx do
      still!(ctx)
      ctx = restart_with(ctx, Keyword.put(ctx.dopts, :registry, ctx.held))
      %{looked: looked} = state_of(ctx.delegates)
      assert Map.has_key?(looked, {:row, one}) and Map.has_key?(looked, {:row, two})
    end

    # SignAfter: a line that comes while the row's step is under way is not in the sign kept.
    test "take in one that moved again during its own step", %{one: {one, sid}} = ctx do
      still!(ctx)
      path = transcript_path(ctx, sid)
      hook!(ctx, sid)
      :ok = DelegatesInteractiveSetup.Hold.arm(ctx.held, &(&1 == :read))
      Delegates.cue(ctx.delegates, %{topic: "intake:test:work"})
      assert_receive {:holding, :read}, scaled(10_000)
      lines(path, [%{"type" => "system", "subtype" => "note"}])
      {:ok, %{failed: []}} = Transcripts.read(ctx.dopts[:transcripts])
      :ok = DelegatesInteractiveSetup.Hold.release(ctx.held)
      state_of(ctx.delegates)
      assert walked(ctx) == [one]
      still!(ctx)
    end

    # CutForgets: its step's read was not answered, so it is owed, with the timer to bring it.
    test "take in one whose step was cut, though nothing moved since", ctx do
      %{one: {one, sid}} = ctx
      opts = [registry: ctx.held, read_bound: @subject_read_bound]
      ctx = restart_with(ctx, Keyword.merge(ctx.dopts, opts))
      still!(ctx)
      reader = GenServer.whereis(ctx.dopts[:transcripts])
      :ok = :sys.suspend(reader)
      on_exit(fn -> if Process.alive?(reader), do: :sys.resume(reader) end)
      hook!(ctx, sid)
      s = settle_only(ctx)
      assert MapSet.member?(s.owed, {:row, one})
      assert is_integer(s.again_at)
      :ok = :sys.resume(reader)

      # Its rest is over: the time alone brings nothing of what the parts hold.
      Agent.update(ctx.clock, &(&1 + 300_000))
      assert one in walked(ctx)
      refute MapSet.member?(state_of(ctx.delegates).owed, {:row, one})
    end

    # LookAll and SkipForgets: a busy store stops the settle at its first row, so neither row
    # was walked, though the look has read the signs of both.
    test "take in those a busy store left unwalked, though nothing moved since", ctx do
      %{one: {one, sid}, two: {two, other}} = ctx
      still!(ctx)

      CodingAgentFramework.Store.query(
        ctx.dtable,
        "CREATE TRIGGER cut BEFORE UPDATE OF status ON delegates " <>
          "BEGIN SELECT RAISE(ABORT, 'database is locked'); END",
        []
      )

      lines(transcript_path(ctx, sid), [reply("m1", "Built.")])
      hook!(ctx, other)
      cue_read(ctx)
      %{owed: owed} = :sys.get_state(ctx.delegates, scaled(20_000))
      assert MapSet.member?(owed, {:row, one}) and MapSet.member?(owed, {:row, two})
      assert %{status: "running"} = Table.get(ctx.dtable, one)

      CodingAgentFramework.Store.query(ctx.dtable, "DROP TRIGGER cut", [])
      # The step that ends a delegate may bring a settle of its own, which walks the row again.
      assert Enum.uniq(walked(ctx)) == Enum.sort([one, two])
      assert %{status: "finished", report: "taken"} = Table.get(ctx.dtable, one)
    end

    # FileFromLook: the look read the session file idle, and the step decides on a newer one.
    test "are decided on the session file as it is after their reply", ctx do
      %{one: {one, sid}} = ctx
      still!(ctx)
      lines(transcript_path(ctx, sid), [reply("m1", "Built.")])
      {:ok, %{failed: []}} = Transcripts.read(ctx.dopts[:transcripts])
      :ok = DelegatesInteractiveSetup.Hold.arm(ctx.held, &(&1 == :read))
      Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
      assert_receive {:holding, :read}, scaled(10_000)
      shell!(ctx, sid)
      :ok = DelegatesInteractiveSetup.Hold.release(ctx.held)
      state_of(ctx.delegates)
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, one)
    end

    # UnreadSame: a sign not read is not a sign that did not move.
    test "take in one whose sign was not read when it moved", %{one: {one, sid}} = ctx do
      still!(ctx)
      shell!(ctx, sid, "busy")
      {:ok, _} = Registry.read(ctx.registry)
      :ok = DelegatesInteractiveSetup.Hold.arm(ctx.held, &(&1 == {:rows, "work"}))
      Delegates.cue(ctx.delegates, %{topic: "registry:test:work"})
      assert_receive {:holding, _}, scaled(10_000)
      # The look's own bound ends its wait.
      s = :sys.get_state(ctx.delegates, scaled(20_000))
      :ok = DelegatesInteractiveSetup.Hold.release(ctx.held)
      assert is_integer(s.again_at)
      assert walked(ctx) == [one]
    end
  end

  defp walked(ctx), do: elem(steps(ctx, "transcripts:test:work"), 0)
end
