defmodule CodingAgentFramework.OwnersAskedTest do
  @moduledoc """
  A check asks each kind of owner once, for all its leases (F-944, `OwnersAsked.tla`), against a
  real `Scheduler`. The owners are the test's: each tells it the keys it was asked for. A check
  comes by a cue alone, but where a test is about the one that a busy file arms.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Scheduler, Store}

  setup do
    {:ok, world} = Agent.start_link(fn -> %{} end)
    %{world: world, db: Path.join(test_dir(), "leases.db")}
  end

  # The kinds `a`, `b` and `c`, asked in this order. Each answers `:live` for every key until the
  # test sets another answer, a function of the keys.
  defp start(ctx, more \\ []) do
    test = self()

    owner = fn kind ->
      fn keys ->
        send(test, {:asked, kind, Enum.sort(keys)})
        Agent.get(ctx.world, &Map.get(&1, kind, each_key(fn _ -> :live end))).(keys)
      end
    end

    opts = [
      db: ctx.db,
      host: "ws",
      resources: %{"seat" => 4},
      holders: Map.new(["a", "b", "c"], &{&1, owner.(&1)}),
      heal: nil
    ]

    start_supervised!({Scheduler, Keyword.merge(opts, more)})
  end

  defp answers(ctx, kind, answer), do: Agent.update(ctx.world, &Map.put(&1, kind, answer))

  defp ended(ctx, kind, keys),
    do: answers(ctx, kind, each_key(&if(&1 in keys, do: :ended, else: :live)))

  defp lease(s, id, kind, key, units \\ 1) do
    Scheduler.request(s, %{
      id: id,
      class: :delegate,
      module: "app",
      units: %{"seat" => units},
      holder: {kind, key}
    })
  end

  # One check, whole: its state after it.
  defp check(s) do
    Scheduler.cue(s, %{topic: "jobs:ws"})
    :sys.get_state(s, scaled(30_000))
  end

  defp asked do
    receive do
      {:asked, kind, keys} -> [{kind, keys} | asked()]
    after
      0 -> []
    end
  end

  defp held(s),
    do: for(%{released_at: nil} = l <- Scheduler.leases(s), do: l.request_id) |> Enum.sort()

  defp row(s, id), do: Enum.find(Scheduler.leases(s), &(&1.request_id == id))

  test "a check asks each kind that holds a lease once, for each of its keys once", ctx do
    s = start(ctx)

    for {id, kind, key} <- [{"1", "a", "x"}, {"2", "a", "y"}, {"3", "a", "x"}, {"4", "b", "z"}],
        do: assert({:ok, _} = lease(s, id, kind, key))

    asked()
    check(s)
    assert asked() == [{"a", ["x", "y"]}, {"b", ["z"]}]

    # A kind whose last lease ended is asked no more.
    ended(ctx, "a", ["x", "y"])
    check(s)
    assert held(s) == ["4"]
    asked()
    check(s)
    assert asked() == [{"b", ["z"]}]
  end

  describe "an answer that is missing" do
    # A queue that waits, so that a mark may be kept: `w` waits for all four seats.
    defp queued(ctx) do
      s = start(ctx)

      for {id, kind} <- [{"1", "a"}, {"2", "a"}, {"3", "b"}],
          do: assert({:ok, _} = lease(s, id, kind, id))

      assert {:queued, _} = lease(s, "w", "c", "w", 4)
      check(s)
      assert check(s).mark
      s
    end

    test "for one key keeps its lease and leaves no mark; the other keys' count", ctx do
      s = queued(ctx)
      answers(ctx, "a", fn keys -> Map.new(keys -- ["2"], &{&1, :ended}) end)
      state = check(s)
      assert held(s) == ["2", "3"]
      assert is_integer(row(s, "2").unknown_since)
      assert state.mark == nil

      # It stays without one, though nothing changes, until the key is answered for.
      assert check(s).mark == nil
      answers(ctx, "a", each_key(fn _ -> :live end))
      check(s)
      assert check(s).mark
      assert row(s, "2").unknown_since == nil
    end

    test "for a whole kind keeps all its leases; another kind's still end", ctx do
      s = queued(ctx)
      answers(ctx, "a", fn _keys -> {:unknown, {:read, "no such table"}} end)
      ended(ctx, "b", ["3"])
      state = check(s)
      assert held(s) == ["1", "2"]
      assert Enum.all?(["1", "2"], &is_integer(row(s, &1).unknown_since))
      assert state.mark == nil
    end

    # OwnersAsked.tla's EndedIsReleased, and the check that a busy file brings by itself.
    test "as its file is held keeps its leases as they are; another kind's end in that check",
         ctx do
      path = Path.join(test_dir(), "owner.db")
      {:ok, db} = Store.open(path, "CREATE TABLE IF NOT EXISTS t (a INTEGER)")
      test = self()
      notify = &send(test, {:cue, &1})
      s = start(ctx, notify: notify, again_after: scaled(50))
      for {id, kind} <- [{"1", "a"}, {"3", "b"}], do: assert({:ok, _} = lease(s, id, kind, id))
      assert {:queued, _} = lease(s, "w", "c", "w", 4)
      check(s)

      # Any statement of the owner's meets the hold: here a write, as a read waits for no writer.
      answers(ctx, "a", fn keys ->
        Store.query(db, "INSERT INTO t (a) VALUES (1)", [])
        Map.new(keys, &{&1, :ended})
      end)

      ended(ctx, "b", ["3"])

      log =
        capture_log(fn ->
          {:ok, hold} = Store.hold(path)
          asked()
          state = check(s)
          assert [{"a", ["1"]}, {"b", ["3"]} | _] = asked()
          assert held(s) == ["1"]
          assert row(s, "1").unknown_since == nil
          assert state.mark == nil
          assert %{skipped: skipped} = state.busy
          assert skipped > 0
          :ok = Store.let_go(hold)
        end)

      assert log =~ "Scheduler skipped a tick"
      # No cue comes: the check that the busy file armed asks again, and `w` gets the seats.
      assert_receive {:lease, "w", {:ok, _}}, scaled(30_000)
      assert held(s) == ["w"]
    end
  end

  # OwnersAsked.tla's StoreBusy: the acts before it stay, and the answers left over are dropped.
  test "a store that turns busy halfway keeps what was done, and the next check asks anew", ctx do
    test = self()
    {:ok, arm} = Agent.start_link(fn -> :off end)

    # Called in the `Scheduler` after the first release's write.
    notify = fn _cue ->
      if Agent.get_and_update(arm, &{&1, :off}) == :armed do
        {:ok, hold} = Store.hold(ctx.db)
        send(test, {:held, hold})
      end
    end

    s = start(ctx, notify: notify)

    for {id, kind} <- [{"1", "a"}, {"2", "a"}, {"3", "b"}],
        do: assert({:ok, _} = lease(s, id, kind, id))

    check(s)
    asked()
    ended(ctx, "a", ["1", "2"])
    Agent.update(arm, fn _ -> :armed end)

    capture_log(fn ->
      check(s)
      assert_received {:held, hold}
      assert held(s) == ["2", "3"]
      assert asked() == [{"a", ["1", "2"]}]

      # The key holds other work by the next check: what was said of it before ends nothing.
      ended(ctx, "a", [])
      :ok = Store.let_go(hold)
      check(s)
      assert held(s) == ["2", "3"]
      assert asked() == [{"a", ["2"]}, {"b", ["3"]}]
    end)
  end
end
