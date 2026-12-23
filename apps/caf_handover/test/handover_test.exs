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
    # What the stand-ins of `safe:`, `refresh:` and `act:` answer: the asks' plans in turn (an
    # ask past them is held), and the acts by key.
    {:ok, plans} = Agent.start_link(fn -> %{safe: :safe, asks: [], acts: %{}, asked: 0} end)
    %{db: Path.join(dir, "caf.db"), facts: facts, clock: clock, plans: plans}
  end

  defp config(agents, lists \\ %{}) do
    agents = Map.new(agents, &{&1, %{model: "m-1"}})
    {:ok, config} = Config.new(Map.merge(%{release: @release, agents: agents}, lists))
    config
  end

  defp start(ctx, config, id \\ :handover, opts \\ []) do
    test = self()

    opts =
      [
        config: config,
        db: ctx.db,
        host: "ws",
        read: fn a -> Agent.get(ctx.facts, &Map.get(&1, a, {:ok, nil})) end,
        notify: &send(test, {:cue, &1}),
        clock: fn -> Agent.get(ctx.clock, & &1) end,
        safe: fn _reading -> Agent.get(ctx.plans, & &1.safe) end,
        refresh: fn agent, _target, key -> refresh(ctx.plans, test, agent, key) end,
        act: &act(ctx.plans, &1)
      ] ++ opts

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

  defp runs(ctx, agent, release, model \\ "m-1", line_at \\ 1) do
    reading = %{alive: :live, version: release, line_model: model, line_at: line_at, account: "w"}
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

    assert %{"a" => %{state: :handing_over, reason: :asking}, "b" => %{reason: {:behind, "a"}}} =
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
             "c" => %{state: :handing_over, reason: :asking},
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

  # Begin and Ask (OneActPerAttempt): the row is written first, then its act is asked for under
  # the attempt's key, and the act's end decides the row.
  test "the agent whose turn it is is written handing over, then asked under its key", ctx do
    runs(ctx, "a", @old)
    plan(ctx, [{:claim, 5}])
    pid = start(ctx, config(~w(a)))
    key = key("a", 1)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    {:ok, db} = Table.open(ctx.db)

    assert %{state: :handing_over, attempt: 1} =
             Enum.find(Table.rows(db, "ws"), &(&1.agent == "a"))

    assert %{reason: :stopping} = row_when(pid, "a", &(&1.act == 5))

    settle(ctx, pid, key, "verified", nil)
    assert %{reason: nil, act: 5} = row_when(pid, "a", &(&1.state == :done))
    assert Agent.get(ctx.plans, & &1.asked) == 1
  end

  test "a way back fails the row, and the failure holds the queue", ctx do
    runs(ctx, "a", @old)
    runs(ctx, "b", @old)
    plan(ctx, [{:claim, 5}])
    pid = start(ctx, config(~w(a b)))
    key = key("a", 1)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    row_when(pid, "a", &(&1.act == 5))

    settle(ctx, pid, key, "failed", ["back", "{:launch, :program_ignored}"])
    failed = %{outcome: :back, new: "{:launch, :program_ignored}", old: nil}
    assert %{reason: ^failed} = row_when(pid, "a", &(&1.state == :failed))
    assert %{state: :waiting, reason: {:held, "a"}} = rows(pid)["b"]
  end

  # Refused, then a Cue: the same reading asks nothing again; a changed one is a new attempt.
  test "a refused stop waits by its blocker, and is asked again once its reading changes", ctx do
    runs(ctx, "a", @old)
    plan(ctx, [{:claim, 5}, {:claim, 6}])
    pid = start(ctx, config(~w(a)))
    refused(ctx, pid, "turn")
    assert %{state: :waiting, reason: :turn} = rows(pid)["a"]

    # The second call answers after the pass the cue asked for.
    Handover.cue(pid, %{topic: "registry:ws:w", ids: []})
    rows(pid)
    assert %{state: :waiting, reason: :turn, attempt: 1} = rows(pid)["a"]

    runs(ctx, "a", @old, "m-1", 2)
    Handover.cue(pid, %{topic: "registry:ws:w", ids: []})
    key = key("a", 2)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    assert %{state: :handing_over, attempt: 2} = row_when(pid, "a", &(&1.act == 6))
  end

  # A draft erased moves no reading: the recheck timer is the cue.
  test "a draft erased with no new reading is handed over after the recheck", ctx do
    runs(ctx, "a", @old)
    plan(ctx, [{:claim, 5}, {:claim, 6}])
    pid = start(ctx, config(~w(a)), :handover, recheck: 200)
    refused(ctx, pid, "draft")
    assert %{state: :waiting, reason: :draft} = rows(pid)["a"]

    Agent.update(ctx.clock, &(&1 + 200))
    key = key("a", 2)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    assert %{state: :handing_over} = row_when(pid, "a", &(&1.act == 6))
  end

  test "an ask past its bound holds no call, and its act is found under the key", ctx do
    runs(ctx, "a", @old)
    plan(ctx, [{:claim_hold, 5}])
    pid = start(ctx, config(~w(a)), :handover, ask: 1_000)
    key = key("a", 1)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    assert %{state: :handing_over, reason: :asking} = rows(pid)["a"]

    assert %{reason: :stopping} = row_when(pid, "a", &(&1.act == 5))
    assert Agent.get(ctx.plans, & &1.asked) == 1
  end

  test "an ask whose task dies with no act claimed is asked again under the same key", ctx do
    runs(ctx, "a", @old)
    plan(ctx, [:die, {:claim, 5}])
    pid = start(ctx, config(~w(a)))
    key = key("a", 1)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    assert %{attempt: 1} = row_when(pid, "a", &(&1.act == 5))
  end

  test "after a restart a row handing over with no act is asked again under its own key", ctx do
    {:ok, db} = Table.open(ctx.db)
    Table.save(db, "ws", [%{row("a", :handing_over, :asking) | attempt: 2}], [])
    runs(ctx, "a", @old)
    plan(ctx, [{:claim, 9}])
    pid = start(ctx, config(~w(a)))
    key = key("a", 2)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    assert %{attempt: 2, reason: :stopping} = row_when(pid, "a", &(&1.act == 9))
  end

  test "after a restart a row handing over whose act was claimed takes it, asking nothing",
       ctx do
    {:ok, db} = Table.open(ctx.db)
    Table.save(db, "ws", [%{row("a", :handing_over, :asking) | attempt: 2}], [])
    runs(ctx, "a", @old)
    claim(ctx.plans, key("a", 2), 9)
    pid = start(ctx, config(~w(a)))
    assert %{attempt: 2, reason: :stopping} = row_when(pid, "a", &(&1.act == 9))
    assert Agent.get(ctx.plans, & &1.asked) == 0
  end

  # The surface's pre-check refuses a background command, as `Sessions.stop/3` does: a main
  # that keeps one running takes no turn and claims nothing, and the agent after it goes on.
  test "a main running a background command begins nothing, and the next agent goes on", ctx do
    runs(ctx, "a", @old)
    runs(ctx, "b", @old)

    Agent.update(ctx.facts, fn f ->
      update_in(f["a"], fn {:ok, r} -> {:ok, Map.put(r, :status, "shell")} end)
    end)

    background = fn
      %{status: "shell"} -> {:not_safe, {:background, nil, nil}}
      _reading -> :safe
    end

    Agent.update(ctx.plans, &%{&1 | safe: background, asks: [{:claim, 5}]})
    pid = start(ctx, config(~w(a b)))
    key = "handover:b:#{@release}:m-1:own:1"
    assert_receive {:asked_for, "b", ^key}, scaled(15_000)

    assert %{state: :waiting, reason: {:background, nil, nil}, attempt: 0} =
             row_when(pid, "a", &(&1.state == :waiting))

    assert %{state: :handing_over} = row_when(pid, "b", &(&1.act == 5))
    assert Agent.get(ctx.plans, & &1.asked) == 1
  end

  # Retry: judged again by its facts, its hold ended, and its next begin a new attempt.
  test "a retry at the shown attempt judges a failed agent again, as a new attempt", ctx do
    {:ok, db} = Table.open(ctx.db)
    Table.save(db, "ws", [row("a", :failed, %{outcome: :back, new: "x", old: nil})], [])
    runs(ctx, "a", @old)
    plan(ctx, [{:claim, 5}])
    pid = start(ctx, config(~w(a)))
    assert %{state: :failed} = rows(pid)["a"]
    assert {:refused, :no_agent} = Handover.retry(pid, "z", by: "sam", attempt: 1)

    # A press on an old page: refused, nothing changed, nothing asked.
    assert {:refused, {:attempt, 1}} = Handover.retry(pid, "a", by: "sam", attempt: 0)
    assert %{state: :failed, attempt: 1} = rows(pid)["a"]
    assert Agent.get(ctx.plans, & &1.asked) == 0

    assert {:ok, %{state: :handing_over, reason: :asking, attempt: 2, passed: nil}} =
             Handover.retry(pid, "a", by: "sam", attempt: 1)

    key = key("a", 2)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    assert {:refused, {:state, :handing_over}} = Handover.retry(pid, "a", by: "sam", attempt: 2)
  end

  # Pass: a failed agent stays failed and holds nothing; a second pass changes nothing.
  test "a pass ends a failure's hold, and the agent after it takes its turn, at its attempt",
       ctx do
    {:ok, db} = Table.open(ctx.db)
    Table.save(db, "ws", [row("a", :failed, %{outcome: :down, new: "x", old: "y"})], [])
    runs(ctx, "a", @old)
    runs(ctx, "b", @old)
    plan(ctx, [{:claim, 5}])
    pid = start(ctx, config(~w(a b)))
    assert %{state: :waiting, reason: {:held, "a"}} = rows(pid)["b"]

    # A press on an old page: refused, and the hold stays.
    assert {:refused, {:attempt, 1}} = Handover.pass(pid, "a", by: "sam", attempt: 0)
    assert %{"a" => %{passed: nil}, "b" => %{reason: {:held, "a"}}} = rows(pid)

    assert {:ok, %{state: :failed, passed: %{by: "sam", at: 1_000}} = passed} =
             Handover.pass(pid, "a", by: "sam", attempt: 1)

    key = "handover:b:#{@release}:m-1:own:1"
    assert_receive {:asked_for, "b", ^key}, scaled(15_000)
    Agent.update(ctx.clock, &(&1 + 5))
    assert {:ok, ^passed} = Handover.pass(pid, "a", by: "ann", attempt: 1)
    assert {:refused, {:state, :handing_over}} = Handover.pass(pid, "b", by: "sam", attempt: 1)
  end

  # Pass of a waiting agent: it no longer stands before the agents its order puts after it.
  test "a passed waiting agent no longer stands before the agents after it", ctx do
    runs(ctx, "b", @old)
    plan(ctx, [{:claim, 5}])
    pid = start(ctx, config(~w(a b), %{first: ["a"]}))
    assert %{"a" => %{reason: :not_running}, "b" => %{reason: {:behind, "a"}}} = rows(pid)

    assert {:ok, %{state: :waiting, passed: %{by: "sam"}}} =
             Handover.pass(pid, "a", by: "sam", attempt: 0)

    key = "handover:b:#{@release}:m-1:own:1"
    assert_receive {:asked_for, "b", ^key}, scaled(15_000)
  end

  # Ends: a dropped agent loses its row once its act ends, and the next agent goes on.
  test "a dropped agent's row goes when its act ends", ctx do
    {:ok, db} = Table.open(ctx.db)
    Table.save(db, "ws", [%{row("b", :handing_over, :stopping) | act: 7}], [])
    claim(ctx.plans, "handover:b:#{@release}:m-1:own:1", 7)
    runs(ctx, "a", @old)
    plan(ctx, [{:claim, 5}])
    pid = start(ctx, config(~w(a)))
    assert %{"a" => %{reason: {:behind, "b"}}, "b" => %{act: 7}} = rows(pid)

    settle(ctx, pid, "handover:b:#{@release}:m-1:own:1", "failed", ["back", "x"])
    key = key("a", 1)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    assert ["a"] == db |> Table.rows("ws") |> Enum.map(& &1.agent)
    refute Map.has_key?(rows(pid), "b")
  end

  # Done and Failed on an old target: judged again by the new one, holding nothing.
  test "an act that ends on an old target judges the agent again by the new one", ctx do
    {:ok, db} = Table.open(ctx.db)
    Table.save(db, "ws", [%{row("a", :handing_over, :stopping) | act: 7}], [])
    claim(ctx.plans, key("a", 1), 7)
    runs(ctx, "a", @old)
    plan(ctx, [{:claim, 8}])
    {:ok, config} = Config.new(%{release: "2.1.400", agents: %{"a" => %{model: "m-1"}}})
    pid = start(ctx, config)
    assert %{state: :handing_over, act: 7, target: %{release: @release}} = rows(pid)["a"]

    settle(ctx, pid, key("a", 1), "failed", ["back", "x"])
    key = "handover:a:2.1.400:m-1:own:2"
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    assert %{attempt: 2, target: %{release: "2.1.400"}} = row_when(pid, "a", &(&1.act == 8))
  end

  # F-831: a switch the target refuses for trust, in the reason the `Mover` writes, kept.
  test "a switch refused for trust fails the row as kept, and holds the queue", ctx do
    runs(ctx, "a", @old)
    runs(ctx, "b", @old)
    plan(ctx, [{:claim, 5}])
    pid = start(ctx, config(~w(a b)))
    key = key("a", 1)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    row_when(pid, "a", &(&1.act == 5))

    settle(ctx, pid, key, "failed", ["trust", "spare", ["not_trusted", "/srv/app"]])

    kept = %{
      outcome: :kept,
      new: {:refused, {:trust, "spare", ["not_trusted", "/srv/app"]}},
      old: nil
    }

    assert %{reason: ^kept} = row_when(pid, "a", &(&1.state == :failed))
    assert %{state: :waiting, reason: {:held, "a"}} = rows(pid)["b"]
  end

  defp safe(plans, reading) do
    case Agent.get(plans, & &1.safe) do
      safe when is_function(safe, 1) -> safe.(reading)
      safe -> safe
    end
  end

  defp key(agent, attempt), do: "handover:#{agent}:#{@release}:m-1:own:#{attempt}"

  defp plan(ctx, asks), do: Agent.update(ctx.plans, &%{&1 | asks: asks})

  # The first attempt asked, its act claimed as 5, then its stop refused by one blocker.
  defp refused(ctx, pid, kind) do
    key = key("a", 1)
    assert_receive {:asked_for, "a", ^key}, scaled(15_000)
    row_when(pid, "a", &(&1.act == 5))
    blockers = %{"blockers" => [%{"kind" => kind}]}
    settle(ctx, pid, key, "failed", ["unbegun", ["a #{kind}"]], blockers)
    row_when(pid, "a", &(&1.state == :waiting))
  end

  # The `Mover`'s refresh as the queue asks for it: it tells the test, then takes its next plan.
  defp refresh(plans, test, agent, key) do
    plan =
      Agent.get_and_update(plans, fn
        %{asks: [plan | rest]} = p -> {plan, %{p | asks: rest, asked: p.asked + 1}}
        p -> {:hold, %{p | asked: p.asked + 1}}
      end)

    send(test, {:asked_for, agent, key})

    case plan do
      :die ->
        exit(:stand_in)

      {:claim, id} ->
        claim(plans, key, id)
        {:ok, %{act: id}}

      {:claim_hold, id} ->
        claim(plans, key, id)
        hold()

      :hold ->
        hold()
    end
  end

  defp hold do
    receive do
      :go -> {:unknown, :no_go}
    after
      30_000 -> {:unknown, :no_go}
    end
  end

  defp act(plans, key) do
    case Agent.get(plans, & &1.acts[key]) do
      {:unknown, why} -> {:unknown, why}
      act -> {:ok, act}
    end
  end

  defp claim(plans, key, id) do
    act = %{id: id, status: "claimed", outcome: nil, reason: nil, answer: nil}
    Agent.update(plans, &put_in(&1.acts[key], act))
  end

  defp settle(ctx, pid, key, outcome, reason, answer \\ nil) do
    ended = %{status: "settled", outcome: outcome, reason: reason, answer: answer}
    Agent.update(ctx.plans, &update_in(&1.acts[key], fn act -> Map.merge(act, ended) end))
    Handover.cue(pid, %{topic: "acts:ws:a", ids: []})
  end

  # The agent's row once `ready?` holds, waiting on the queue's cues in between.
  defp row_when(pid, agent, ready?) do
    row = rows(pid)[agent]

    if row && ready?.(row) do
      row
    else
      assert_receive {:cue, %{topic: "handover"}}, scaled(15_000)
      row_when(pid, agent, ready?)
    end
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
