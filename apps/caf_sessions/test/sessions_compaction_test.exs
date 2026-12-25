defmodule CodingAgentFramework.SessionsCompactionTest do
  @moduledoc """
  A running interactive row's compaction (F-884, `Compaction.tla`), over a real `Sessions`, tmux
  and dtach, with the screen stand-in as the session. An `Inlet` in between answers a look as the
  test says and tells the test of each, and the look runs only when the test sends it, so a test
  decides what each look reads and when its answer comes.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Inlet, ScreenStandIn, Sessions, SessionsSetup, Store}
  alias CodingAgentFramework.Sessions.{Agents, Compaction, Table}

  defmodule Looks do
    @moduledoc "An `Inlet` whose looks the test answers; any other call goes to the real one."
    use GenServer

    def start_link({inlet, test}), do: GenServer.start_link(__MODULE__, {inlet, test})

    @doc "What the looks from now on answer: `:real`, `{:answer, answer}` or `:hold`."
    def set(looks, how), do: GenServer.call(looks, {:set, how})

    @impl true
    def init({inlet, test}), do: {:ok, %{inlet: inlet, test: test, how: :real}}

    @impl true
    def handle_call({:set, how}, _from, s), do: {:reply, :ok, %{s | how: how}}

    def handle_call({{:look, _name, _release}, _see, _deadline} = call, from, s) do
      case s.how do
        {:answer, answer} ->
          send(s.test, :looked)
          {:reply, answer, s}

        :hold ->
          send(s.test, {:held, from})
          {:noreply, s}

        :real ->
          {:reply, GenServer.call(s.inlet, call, 60_000), s}
      end
    end

    def handle_call(call, _from, s), do: {:reply, GenServer.call(s.inlet, call, 60_000), s}
  end

  setup {SessionsSetup, :sessions}

  setup ctx do
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    looks = start_supervised!({Looks, {inlet, self()}})
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle())
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    {:ok, agents} = Agents.open(Path.join(ctx.dir, "caf.db"), "test")
    ctx = Map.merge(ctx, %{looks: looks, agents: agents})

    sessions = sessions(ctx)
    assert {:ok, %{pid: pid}} = Sessions.start(sessions, "alpha", ctx.account, launch)
    # A stop is refused while the turn of the start's prompt still runs.
    SessionsSetup.stored_idle(ctx, pid)
    {:ok, looks: looks, agents: agents, own: sessions}
  end

  defp sessions(ctx) do
    opts = Keyword.merge(ctx.opts, inlet: ctx.looks, look: 600_000)

    start_supervised!(
      Supervisor.child_spec({Sessions, opts}, id: make_ref(), restart: :temporary)
    )
  end

  defp spinner(elapsed), do: {:ok, %{state: :running, compacting: %{elapsed_s: elapsed}}}
  defp row(ctx), do: Agents.get(ctx.agents, "alpha")
  defp now(ctx), do: Agent.get(ctx.clock, & &1)
  defp later(ctx, ms), do: Agent.update(ctx.clock, &(&1 + ms))

  # One look whose read answers `answer`, and the row once its answer is written. A second read of
  # the pane would come as a second `:looked`.
  defp look(ctx, sessions, answer) do
    :ok = Looks.set(ctx.looks, {:answer, answer})
    send(sessions, :look)
    assert_receive :looked, scaled(10_000)
    applied(sessions)
    refute_received :looked
    row(ctx)
  end

  defp applied(sessions) do
    assert {:ok, _} =
             await(fn -> if :sys.get_state(sessions).menus == %{}, do: {:ok, :written} end)
  end

  test "each look writes what it read, at a change alone, with one read of the pane", ctx do
    assert Compaction.of(row(ctx)) == nil
    since = now(ctx) - 3_000
    first = look(ctx, ctx.own, spinner(3))
    assert %{state: :running, since: ^since, why: nil, trigger: nil} = Compaction.of(first)

    id = first.id
    assert_received {:cue, %{topic: "sessions:test", ids: [^id]}}

    later(ctx, 5_000)
    assert look(ctx, ctx.own, spinner(8)) == first

    # A retry line, then a read that fails: it may still run, and neither ends it.
    assert %{state: :unknown, since: ^since, why: "retrying"} =
             Compaction.of(look(ctx, ctx.own, {:ok, %{state: :running, retrying: true}}))

    assert %{state: :running, since: ^since} = Compaction.of(look(ctx, ctx.own, spinner(8)))

    assert %{state: :unknown, since: ^since, why: "unread"} =
             Compaction.of(look(ctx, ctx.own, {:unknown, {:unrecognized, "2.1.322"}}))

    assert %{state: :unknown, why: "unread"} =
             Compaction.of(look(ctx, ctx.own, {:refused, :no_pane}))

    assert look(ctx, ctx.own, {:ok, %{state: :idle, box: :empty}}).compacting == nil
  end

  # Compaction.tla's Up, SeenThisLife and Break_Compaction_KeepAtBoot.
  test "after a restart a running one is unknown until a look reads the pane", ctx do
    since = now(ctx)
    assert %{state: :running} = Compaction.of(look(ctx, ctx.own, spinner(0)))
    :ok = GenServer.stop(ctx.own)
    :ok = Looks.set(ctx.looks, {:answer, spinner(2)})

    sessions = sessions(ctx)
    :sys.get_state(sessions)
    assert %{state: :unknown, since: ^since, why: "restart"} = Compaction.of(row(ctx))

    later(ctx, 2_000)
    assert %{state: :running, since: ^since} = Compaction.of(look(ctx, sessions, spinner(2)))
  end

  # Compaction.tla's OwnStart: Break_Compaction_LateRead and Break_Compaction_KeepAtStart.
  test "a look of an earlier start writes nothing, and its field is not the next start's", ctx do
    assert %{state: :running} = Compaction.of(look(ctx, ctx.own, spinner(0)))
    :ok = Looks.set(ctx.looks, :hold)
    send(ctx.own, :look)
    assert_receive {:held, from}, scaled(10_000)

    # The next start of the row, as a resume writes it, while the look is in flight.
    :ok = Table.update(ctx.table, row(ctx).id, started_at: row(ctx).started_at + 1)
    next = row(ctx)
    assert Compaction.of(next) == nil

    GenServer.reply(from, spinner(5))
    applied(ctx.own)
    assert row(ctx) == next
  end

  # Compaction.tla's NotGone and Break_Compaction_KeepAtGone.
  test "a row whose process is gone compacts nothing", ctx do
    assert %{state: :running} = Compaction.of(look(ctx, ctx.own, spinner(0)))
    :ok = Looks.set(ctx.looks, :real)
    assert {:ok, _} = Sessions.stop(ctx.own, "alpha", press: 60_000)
    assert %{status: "stopped", compacting: "{" <> _} = stopped = row(ctx)
    assert Compaction.of(stopped) == nil
  end

  test "a file an earlier build made opens, and its rows read none", ctx do
    path = Path.join(ctx.dir, "older.db")
    {:ok, old} = Table.open(path)
    :ok = Exqlite.Sqlite3.execute(old, "ALTER TABLE agents DROP COLUMN compacting")
    at = [started_at: 1, updated_at: 1]
    fields = [host: "h", name: "alpha", kind: "main", socket: "alpha", status: "running"]
    Store.insert(old, "agents", fields ++ at)
    Exqlite.Sqlite3.close(old)

    {:ok, db} = Table.open(path)
    assert %{compacting: nil, status: "running"} = row = Table.get(db, "h", "alpha")
    assert Compaction.of(row) == nil
  end
end
