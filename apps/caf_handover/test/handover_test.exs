defmodule CodingAgentFramework.HandoverTest do
  # The queue's rows and reads (F-788): each agent judged by its facts, its place in the order,
  # a restart under the same target and a new one, and a pass a busy store skips. The facts come
  # from a stand-in `read:`; each test waits on the queue's own `handover` cue.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Handover, Store}
  alias CodingAgentFramework.Handover.{Config, Table}

  doctest Table

  @release "2.1.322"
  @old "2.1.300"

  setup do
    dir = Path.join(test_dir(), "handover-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {:ok, facts} = Agent.start_link(fn -> %{} end)
    {:ok, clock} = Agent.start_link(fn -> 1_000 end)
    %{db: Path.join(dir, "caf.db"), facts: facts, clock: clock}
  end

  defp config(agents, lists \\ %{}) do
    agents = Map.new(agents, &{&1, %{model: "m-1"}})
    {:ok, config} = Config.new(Map.merge(%{release: @release, agents: agents}, lists))
    config
  end

  defp start(ctx, config, id \\ :handover) do
    test = self()

    opts = [
      config: config,
      db: ctx.db,
      host: "ws",
      read: fn a -> Agent.get(ctx.facts, &Map.get(&1, a, {:ok, nil})) end,
      notify: &send(test, {:cue, &1}),
      clock: fn -> Agent.get(ctx.clock, & &1) end
    ]

    pid = start_supervised!({Handover, opts}, id: id)
    # The first pass runs before any call (`handle_continue`), and tells before it answers, so
    # its cue, if it wrote, is here once the rows answer: taken, so a test waits on its own.
    assert {:ok, _} = Handover.rows(pid)

    receive do
      {:cue, %{topic: "handover"}} -> :ok
    after
      0 -> :ok
    end

    pid
  end

  defp runs(ctx, agent, release, model \\ "m-1") do
    reading = %{alive: :live, version: release, line_model: model, line_at: 1, account: "w"}
    Agent.update(ctx.facts, &Map.put(&1, agent, {:ok, reading}))
  end

  defp rows(pid) do
    {:ok, rows} = Handover.rows(pid)
    Map.new(rows, &{&1.agent, &1})
  end

  test "each agent is judged by its facts, and waits behind the first one before it unsettled",
       ctx do
    runs(ctx, "a", @release)
    runs(ctx, "c", @old)
    pid = start(ctx, config(~w(a b c), %{first: ["a", "b"]}))

    assert %{
             "a" => %{state: :current, reason: nil, facts: %{release: @release}},
             "b" => %{state: :waiting, reason: :not_running, facts: nil},
             "c" => %{state: :waiting, reason: {:behind, "b"}, facts: %{release: @old}}
           } = rows(pid)

    assert {:ok, rows} = Handover.rows(pid)
    assert Enum.map(rows, & &1.agent) == ~w(a b c)
  end

  test "one at a time: of the agents free, the first in the order has its turn", ctx do
    runs(ctx, "a", @old)
    runs(ctx, "b", @old)
    pid = start(ctx, config(~w(a b)))

    assert %{"a" => %{state: :waiting, reason: :free}, "b" => %{reason: {:behind, "a"}}} =
             rows(pid)
  end

  test "a fact not read waits by name, and a cue judges again, moving since", ctx do
    reading = %{alive: :live, version: @release, line_model: nil, line_at: nil, account: "w"}
    Agent.update(ctx.facts, &Map.put(&1, "a", {:ok, reading}))
    pid = start(ctx, config(~w(a)))
    assert %{"a" => %{state: :waiting, reason: {:not_read, :model}, since: 1_000}} = rows(pid)

    Agent.update(ctx.clock, &(&1 + 500))
    runs(ctx, "a", @release)
    Handover.cue(pid, %{topic: "registry:ws:w", ids: []})
    assert_receive {:cue, %{topic: "handover", ids: ["a"]}}
    assert %{"a" => %{state: :current, since: 1_500}} = rows(pid)
  end

  test "a read that answers unknown leaves the row as it was", ctx do
    runs(ctx, "a", @release)
    pid = start(ctx, config(~w(a b)))
    Agent.update(ctx.facts, &Map.put(&1, "a", {:unknown, :registry_unread}))
    runs(ctx, "b", @release)
    Handover.cue(pid, %{topic: "sessions:ws", ids: []})
    assert_receive {:cue, %{topic: "handover", ids: ["b"]}}
    assert %{"a" => %{state: :current}, "b" => %{state: :current}} = rows(pid)
  end

  test "a restart under the same target keeps a failure, and its hold", ctx do
    failed = row("a", :failed, %{outcome: :back, new: "{:launch, :program_ignored}", old: nil})
    {:ok, db} = Table.open(ctx.db)
    Table.save(db, "ws", [failed], [])
    runs(ctx, "a", @old)
    runs(ctx, "b", @old)
    pid = start(ctx, config(~w(a b)))

    assert %{
             "a" => %{state: :failed, reason: %{outcome: :back}, facts: %{release: @old}},
             "b" => %{state: :waiting, reason: {:held, "a"}}
           } = rows(pid)
  end

  test "a restart under a new target judges a failure again, but keeps an act under way", ctx do
    {:ok, db} = Table.open(ctx.db)
    failed = row("a", :failed, %{outcome: :down, new: "x", old: "y"})
    handing = %{row("b", :handing_over, :stopping) | act: 7}
    Table.save(db, "ws", [%{failed | passed: %{by: "sam", at: 1}}, handing], [])
    runs(ctx, "a", @old)
    runs(ctx, "b", @old)

    {:ok, config} =
      Config.new(%{release: "2.1.400", agents: %{"a" => %{model: "m-1"}, "b" => %{model: "m-1"}}})

    pid = start(ctx, config)

    assert %{
             "a" => %{state: :waiting, reason: {:behind, "b"}, passed: nil},
             "b" => %{
               state: :handing_over,
               reason: :stopping,
               act: 7,
               target: %{release: @release}
             }
           } = rows(pid)
  end

  test "a hold its own new target ended stays ended at the next restart, its read unknown",
       ctx do
    {:ok, db} = Table.open(ctx.db)
    current = %{row("a", :current, nil) | attempt: 0}
    failed = row("x", :failed, %{outcome: :back, new: "x", old: nil})
    Table.save(db, "ws", [current, failed], [])
    runs(ctx, "a", @release)
    runs(ctx, "c", @old)
    Agent.update(ctx.facts, &Map.put(&1, "x", {:unknown, :registry_unread}))
    agents = %{"a" => %{model: "m-1"}, "c" => %{model: "m-1"}, "x" => %{model: "m-2"}}
    {:ok, config} = Config.new(%{release: @release, agents: agents})

    pid = start(ctx, config)
    assert %{"x" => %{state: :waiting, reason: {:not_read, :release}}} = rows(pid)
    assert %{state: :waiting} = Enum.find(Table.rows(db, "ws"), &(&1.agent == "x"))

    :ok = stop_supervised(:handover)
    pid = start(ctx, config)

    assert %{
             "a" => %{state: :current},
             "c" => %{state: :waiting, reason: :free},
             "x" => %{state: :waiting, reason: {:not_read, :release}}
           } = rows(pid)
  end

  test "a new target for one agent ends its own hold and pass, and keeps another's hold", ctx do
    {:ok, db} = Table.open(ctx.db)
    a = row("a", :failed, %{outcome: :down, new: "x", old: "y"})
    b = %{row("b", :failed, %{outcome: :back, new: "x", old: nil}) | passed: %{by: "sam", at: 1}}
    Table.save(db, "ws", [a, b], [])
    runs(ctx, "a", @old)
    runs(ctx, "b", @old)
    agents = %{"a" => %{model: "m-1"}, "b" => %{model: "m-2"}}
    {:ok, config} = Config.new(%{release: @release, agents: agents})
    pid = start(ctx, config)

    assert %{
             "a" => %{state: :failed, reason: %{outcome: :down}},
             "b" => %{state: :waiting, reason: {:held, "a"}, passed: nil}
           } = rows(pid)
  end

  test "a dropped agent keeps its row while its act is under way, and stands before the rest",
       ctx do
    {:ok, db} = Table.open(ctx.db)
    handing = %{row("b", :handing_over, :stopping) | act: 7}
    left = row("c", :waiting, :not_running)
    Table.save(db, "ws", [handing, left], [])
    runs(ctx, "a", @old)
    pid = start(ctx, config(~w(a)))

    assert {:ok, [%{agent: "a", reason: {:behind, "b"}}, %{agent: "b", act: 7}]} =
             Handover.rows(pid)

    assert ~w(a b) == db |> Table.rows("ws") |> Enum.map(& &1.agent)
  end

  test "an agent the declaration no longer names loses its row", ctx do
    runs(ctx, "a", @release)
    runs(ctx, "b", @release)
    _pid = start(ctx, config(~w(a b)))
    :ok = stop_supervised(:handover)
    _pid = start(ctx, config(~w(a)))
    {:ok, db} = Table.open(ctx.db)
    assert [%{agent: "a", state: :current}] = Table.rows(db, "ws")
  end

  test "a pass that meets the busy store changes nothing, and runs again", ctx do
    pid = start(ctx, config(~w(a)))
    {:ok, held} = await(fn -> Store.hold(ctx.db) end, scaled(10_000))
    runs(ctx, "a", @release)

    ExUnit.CaptureLog.capture_log(fn ->
      Handover.cue(pid, %{topic: "registry:ws:w", ids: []})

      skipped = fn ->
        case :sys.get_state(pid, 30_000) do
          %{busy: %{streak: 1}, timer: t} = s when t != nil -> {:ok, s}
          _ -> :not_yet
        end
      end

      assert {:ok, _} = await(skipped, scaled(15_000))
      assert %{"a" => %{state: :waiting, reason: :not_running}} = rows(pid)
    end)

    :ok = Store.let_go(held)
    assert_receive {:cue, %{topic: "handover", ids: ["a"]}}, scaled(15_000)
    assert %{"a" => %{state: :current}} = rows(pid)
  end

  defp row(agent, state, reason) do
    %{
      agent: agent,
      state: state,
      reason: reason,
      since: 10,
      attempt: 1,
      target: %{release: @release, model: "m-1", account: nil},
      facts: nil,
      act: nil,
      passed: nil
    }
  end
end
