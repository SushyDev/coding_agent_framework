defmodule CodingAgentFramework.SessionsLateStartTest do
  @moduledoc """
  A start whose caller gave up while its steps ran writes no row (F-829, `Move.tla`'s Written).
  The caller's deadline is checked again by the claim in `Acts`, and inside the row's own
  write, after it holds the lock. A claim taken in time before a late row is settled `failed`,
  reason `caller_gone`, and a settle that meets the busy store is owed, never left `claimed`.
  A row's write that meets the busy store in time settles its claim `failed` too, reason
  `store_busy` (F-828b). After each, the next start of the same name goes through.

  `Acts` reads the test's clock, as `Sessions` does, and stands behind `GateActs`, which holds
  one claim for the test: before `Acts` reads it, or after it answered.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Sessions, SessionsSetup, Store}
  alias CodingAgentFramework.Sessions.Table
  alias __MODULE__.GateActs

  @moduletag :capture_log

  setup {SessionsSetup, :sessions}

  setup ctx do
    Process.exit(ctx.sessions, :kill)
    acts_db = Path.join(ctx.dir, "acts.db")
    clock = fn -> Agent.get(ctx.clock, & &1) end

    acts =
      start_supervised!(
        {Acts, db: acts_db, start_id: "t", host: "test", instance: "a", clock: clock}
      )

    gate = start_supervised!({GateActs, {acts, self()}})
    opts = ctx.opts |> Keyword.put(:acts, gate) |> Keyword.put(:look, 600_000)
    child = Supervisor.child_spec({Sessions, opts}, id: make_ref(), restart: :temporary)

    {:ok,
     acts: acts,
     acts_db: acts_db,
     db: Path.join(ctx.dir, "caf.db"),
     gate: gate,
     sessions: start_supervised!(child)}
  end

  test "a start whose claim Acts reads past its caller's deadline writes nothing", ctx do
    GateActs.hold(ctx.gate, :before)
    start = late_start(ctx)
    assert_receive {:held, :claim, :unread}, scaled(20_000)

    past_deadline(ctx)
    GateActs.go(ctx.gate)

    assert {:refused, :caller_gone} = Task.await(start, scaled(30_000))
    assert {:ok, []} = Acts.rows(ctx.acts, target: "late")
    assert row(ctx) == nil
    assert {:ok, %{name: "late"}} = start_again(ctx)
  end

  test "a start whose row's write waited on the lock past its caller's deadline writes no row",
       ctx do
    GateActs.hold(ctx.gate, :after)
    start = late_start(ctx)
    assert_receive {:held, :claim, {:ok, act}}, scaled(20_000)

    # The row's write waits on this lock, and the deadline passes meanwhile.
    assert {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))
    GateActs.go(ctx.gate)
    past_deadline(ctx)
    :ok = Store.let_go(held)

    assert {:refused, :caller_gone} = Task.await(start, scaled(30_000))
    assert row(ctx) == nil
    assert {:ok, %{status: "settled", outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    assert why =~ "caller_gone"
    assert {:ok, %{name: "late"}} = start_again(ctx)
  end

  test "a late start's settle that meets the busy store is owed, then written", ctx do
    GateActs.hold(ctx.gate, :after)
    start = late_start(ctx)
    assert_receive {:held, :claim, {:ok, act}}, scaled(20_000)

    past_deadline(ctx)
    assert {:ok, held} = await(fn -> Store.hold(ctx.acts_db) end, scaled(10_000))
    GateActs.go(ctx.gate)

    assert {:refused, :caller_gone} = Task.await(start, scaled(30_000))
    assert row(ctx) == nil

    assert [{:act_answer, ^act, {:refused, :caller_gone}}] =
             :sys.get_state(ctx.sessions, scaled(10_000)).owed

    assert {:ok, %{status: "claimed"}} = Acts.get(ctx.acts, act)

    :ok = Store.let_go(held)
    send(ctx.sessions, :look)

    settled = fn ->
      case Acts.get(ctx.acts, act) do
        {:ok, %{status: "settled"} = row} -> {:ok, row}
        _open -> nil
      end
    end

    assert {:ok, %{outcome: "failed", reason: why}} = await(settled, scaled(20_000))
    assert why =~ "caller_gone"
    assert %{owed: []} = :sys.get_state(ctx.sessions, scaled(10_000))
    assert {:ok, %{name: "late"}} = start_again(ctx)
  end

  # F-828b: the row's write meets the busy store, in time. It rolled back, so nothing was made:
  # the claim is settled `failed`, reason `store_busy`, never left `claimed`.
  test "a start whose row's write meets the busy store settles its claim, and a start goes after",
       ctx do
    GateActs.hold(ctx.gate, :after)
    start = late_start(ctx)
    assert_receive {:held, :claim, {:ok, act}}, scaled(20_000)

    assert {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))
    GateActs.go(ctx.gate)

    assert {:unknown, :store_busy} = Task.await(start, scaled(30_000))
    :ok = Store.let_go(held)
    assert row(ctx) == nil

    assert {:ok, %{status: "settled", outcome: "failed", reason: why}} = Acts.get(ctx.acts, act)
    assert why =~ "store_busy"
    assert %{owed: []} = :sys.get_state(ctx.sessions, scaled(10_000))
    assert {:ok, %{name: "late"}} = start_again(ctx)
  end

  # A start of `late` whose caller gives up a minute from now on the test's clock.
  defp late_start(ctx) do
    by = Agent.get(ctx.clock, & &1) + 60_000
    launch = headless(ctx, :on_message)
    opts = [caller_deadline: by, timeout: scaled(30_000)]
    Task.async(fn -> Sessions.start(ctx.sessions, "late", ctx.account, launch, opts) end)
  end

  defp start_again(ctx),
    do: Sessions.start(ctx.sessions, "late", ctx.account, headless(ctx, :on_message))

  defp past_deadline(ctx), do: Agent.update(ctx.clock, &(&1 + 120_000))

  defp row(ctx), do: Table.get(ctx.table, "test", "late")

  defmodule GateActs do
    @moduledoc """
    An `Acts` in front of the real one. Every call goes on to it, except one claim the test
    holds (`hold/2`): `:before` holds it before `Acts` reads it, `:after` holds its answer. The
    test is told `{:held, :claim, answer}` (`:unread` before), and `go/1` lets it on.
    """
    use GenServer

    def start_link({acts, test}), do: GenServer.start_link(__MODULE__, {acts, test})

    @doc "Holds the next claim, `:before` or `:after` the real `Acts` reads it."
    def hold(gate, how), do: GenServer.call(gate, {:gate_hold, how})

    @doc "Lets the held claim on."
    def go(gate), do: GenServer.call(gate, :gate_go)

    @impl true
    def init({acts, test}), do: {:ok, %{acts: acts, test: test, hold: nil, held: nil}}

    @impl true
    def handle_call({:gate_hold, how}, _from, s), do: {:reply, :ok, %{s | hold: how}}

    def handle_call(:gate_go, _from, %{held: {from, request, answer}} = s) do
      GenServer.reply(
        from,
        if(answer == :unread, do: GenServer.call(s.acts, request), else: answer)
      )

      {:reply, :ok, %{s | held: nil}}
    end

    def handle_call({:claim, _, _, _} = request, from, %{hold: how} = s) when how != nil do
      answer = if how == :after, do: GenServer.call(s.acts, request), else: :unread
      send(s.test, {:held, :claim, answer})
      {:noreply, %{s | hold: nil, held: {from, request, answer}}}
    end

    def handle_call(request, _from, s), do: {:reply, GenServer.call(s.acts, request), s}
  end
end
