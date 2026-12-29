defmodule CodingAgentFramework.WaitsTest do
  @moduledoc """
  Held waits on a real file, with kinds the test plays. The `thing` kind reads what the test set
  in `things`, and each of its reads is announced, so a test knows when one began. The clock is
  the test's, so no test waits a bound out.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.Waits
  alias CodingAgentFramework.Waits.Table

  @subject_ask 5_000

  doctest Waits
  doctest Table

  @t0 1_795_251_600_000
  @hour 3_600_000
  @day 24 * @hour

  setup do
    test = self()
    path = Path.join(test_dir(), "caf.db")
    # What the test plays: each thing's state, the answer of a tell, and who ended for good.
    start = %{now: @t0, things: %{}, tell: {:ok, {:queued, 1}}, ended: [], hold: false}
    world = start_supervised!({Agent, fn -> start end}, id: :world)
    get = fn key -> Agent.get(world, & &1[key]) end

    thing = %{
      take: fn %{"thing" => name} ->
        case get.(:things)[name] do
          nil -> {:refused, {:no_thing, name}}
          :open -> {:ok, name}
          {:open, _} -> {:ok, name}
          says -> says
        end
      end,
      read: fn marks ->
        things = get.(:things)
        send(test, {:read, marks, self()})
        # A held read looked already, and lands when the test says so.
        if get.(:hold), do: receive(do: (:land -> :ok))
        Map.new(marks, fn {key, _} -> {key, things[key]} end)
      end,
      cues: ["things"]
    }

    took = fn on -> {:ok, on |> Map.values() |> Enum.join()} end

    kinds = %{
      "thing" => thing,
      "app" => %{take: took, read: &Map.new(&1, fn {k, _} -> {k, :open} end), needs: ["since"]},
      "hangs" => %{take: took, read: fn _ -> receive(do: (:never -> %{})) end},
      "raises" => %{take: took, read: fn _ -> raise "oops" end}
    }

    opts = [
      db: path,
      host: "test",
      kinds: kinds,
      interval: @hour,
      timeout: scaled(5_000),
      clock: fn -> get.(:now) end,
      notify: &send(test, {:cue, &1}),
      ended: fn names -> {:ok, Enum.filter(names, &(&1 in get.(:ended)))} end,
      tell: fn agent, text, key ->
        send(test, {:tell, agent, text, key})
        with :raise <- get.(:tell), do: raise("no way through")
      end
    ]

    {:ok, db} = Table.open(path)
    ctx = %{world: world, opts: opts, db: db}
    Map.put(ctx, :part, start_supervised!({Waits, opts}))
  end

  defp put(ctx, key, value), do: Agent.update(ctx.world, &Map.put(&1, key, value))
  defp thing(ctx, name, says), do: Agent.update(ctx.world, &put_in(&1.things[name], says))
  defp pass(ctx, ms), do: Agent.update(ctx.world, &%{&1 | now: &1.now + ms})

  defp restart(ctx, opts \\ []) do
    :ok = stop_supervised(Waits)
    %{ctx | part: start_supervised!({Waits, Keyword.merge(ctx.opts, opts)})}
  end

  defp ask(ctx, name, more \\ %{}) do
    ask = Map.merge(%{on: %{"thing" => name}, timeout: @hour}, more)
    Waits.ask(ctx.part, Map.get(more, :agent, "app-main"), ask)
  end

  defp held(ctx, name, more \\ %{}) do
    thing(ctx, name, :open)
    {:ok, {:held, %{id: id}}} = ask(ctx, name, more)
    id
  end

  # One read of the things, by a cue, and its marks.
  defp read(ctx) do
    Waits.cue(ctx.part, %{topic: "things"})
    assert_receive {:read, marks, _pid}
    marks
  end

  defp row(ctx, id), do: Table.row(ctx.db, "test", id)

  # The row as soon as `field` has a value.
  defp row(ctx, id, field) do
    {:ok, row} =
      await(fn ->
        row = row(ctx, id)
        if row[field], do: {:ok, row}, else: {:not_yet, row}
      end)

    row
  end

  # The open waits once each has been read at the clock's time.
  defp read_now(ctx) do
    now = Agent.get(ctx.world, & &1.now)

    {:ok, waits} =
      await(fn ->
        {:ok, waits} = Waits.list(ctx.part)

        if Enum.all?(waits, &(&1.last_read[:at] == now)),
          do: {:ok, waits},
          else: {:not_yet, waits}
      end)

    waits
  end

  test "an ask is held, ended, refused or unknown, and only a held one has a row", ctx do
    thing(ctx, "a", :open)
    thing(ctx, "b", {:ended, "Exit 0."})
    thing(ctx, "c", {:unknown, :no_answer})
    until = @t0 + @hour

    assert ask(ctx, "a") == {:ok, {:held, %{id: 1, on: %{"thing" => "a"}, until: until}}}
    assert ask(ctx, "b") == {:ok, {:ended, %{on: %{"thing" => "b"}, text: "Exit 0."}}}
    assert ask(ctx, "c") == {:unknown, :no_answer}
    assert ask(ctx, "d") == {:refused, {:no_thing, "d"}}

    assert {:ok, [wait]} = Waits.list(ctx.part, "app-main")

    assert wait == %{
             id: 1,
             agent: "app-main",
             on: %{"thing" => "a"},
             note: nil,
             holder: nil,
             asked_at: @t0,
             until: until,
             last_read: %{at: @t0, said: "open"}
           }

    assert Waits.list(ctx.part, "other-main") == {:ok, []}
    refute_received {:tell, _, _, _}
  end

  test "an ask out of shape is refused before its kind is called", ctx do
    kinds = ~w(app hangs raises thing)
    ask = &Waits.ask(ctx.part, "app-main", &1)
    assert ask.(%{on: %{"else" => 1}, timeout: 1}) == {:refused, {:no_kind, kinds}}
    assert ask.(%{on: %{"app" => 1, "thing" => 1}, timeout: 1}) == {:refused, {:no_kind, kinds}}
    assert ask.(%{on: %{"app" => "x"}, timeout: 1}) == {:refused, {:needs, ["since"]}}
    assert ask.(%{on: "thing", timeout: 1}) == {:refused, {:bad, :on}}
    assert ask.(%{on: %{"thing" => "a"}}) == {:refused, {:bad, :timeout}}

    for timeout <- [0, @day + 1, "1"],
        do: assert(ask(ctx, "a", %{timeout: timeout}) == {:refused, {:bad, :timeout}})

    assert ask(ctx, "a", %{note: String.duplicate("a", 501)}) == {:refused, {:bad, :note}}
  end

  test "an agent has one open wait for a thing, and at most its cap of them", ctx do
    ctx = restart(ctx, cap: 2)
    id = held(ctx, "a", %{note: "first"})
    pass(ctx, 1_000)
    held(ctx, "b")
    thing(ctx, "c", :open)

    assert {:ok, {:held, %{id: ^id, until: until}}} = ask(ctx, "a", %{note: "second"})
    assert until == @t0 + @hour
    assert row(ctx, id).note == "first"
    assert ask(ctx, "c") == {:refused, {:too_many, 2}}
    assert {:ok, {:held, %{id: other}}} = ask(ctx, "a", %{agent: "other-main"})
    assert other != id
  end

  test "one read has all open keys of its kind, and an end wakes its agent once", ctx do
    a = held(ctx, "a", %{note: "then merge"})
    b = held(ctx, "b")
    assert read(ctx) == %{"a" => nil, "b" => nil}
    read_now(ctx)

    thing(ctx, "a", {:ended, "Exit 0."})
    read(ctx)
    key = "wait:test:#{a}"
    assert_receive {:tell, "app-main", text, ^key}
    assert text == ~s(Wait #{a} on {"thing":"a"} ended. Exit 0.\nYour note: then merge)
    assert %{state: "ended", ended_at: @t0} = row(ctx, a, :told)

    assert read(ctx) == %{"b" => nil}
    assert {:ok, [%{id: ^b}]} = Waits.list(ctx.part)
    refute_received {:tell, _, _, _}
  end

  test "a wake with no stored answer stays owed, and is told again under its key", ctx do
    ctx = restart(ctx, interval: 50)
    answers = [{{:unknown, :timeout}, "a"}, {{:refused, :no_mailbox}, "b"}, {:raise, "c"}]

    for {answer, name} <- answers do
      put(ctx, :tell, answer)
      id = held(ctx, name)
      key = "wait:test:#{id}"

      log =
        capture_log(fn ->
          thing(ctx, name, {:ended, "Exit 0."})
          for _ <- 1..3, do: assert_receive({:tell, "app-main", _text, ^key})
        end)

      assert log =~ "wake of wait #{id}"
      assert %{state: "ended", told: nil} = row(ctx, id)
      # F-938: gone from the open ones, and its agent is still to be told.
      assert {Waits.list(ctx.part), Waits.due(ctx.part, "app-main")} == {{:ok, []}, {:ok, [id]}}
      put(ctx, :tell, {:ok, :stored_before})
      assert row(ctx, id, :told).told == "told"
      assert Waits.due(ctx.part, "app-main") == {:ok, []}
    end
  end

  test "a restart reads what is open and tells what is owed", ctx do
    put(ctx, :tell, {:unknown, :timeout})
    a = held(ctx, "a")
    b = held(ctx, "b")
    thing(ctx, "a", {:ended, "Exit 0."})

    capture_log(fn ->
      read(ctx)
      assert_receive {:tell, _, _, _}
      :ok = stop_supervised(Waits)
    end)

    put(ctx, :tell, {:ok, :stored_before})
    thing(ctx, "b", {:ended, "Exit 1."})
    start_supervised!({Waits, ctx.opts})
    {key_a, key_b} = {"wait:test:#{a}", "wait:test:#{b}"}
    assert_receive {:tell, "app-main", _, ^key_a}
    assert_receive {:tell, "app-main", _, ^key_b}
    assert row(ctx, a, :told).told == "told"
    assert row(ctx, b, :told).text == "ended. Exit 1."
  end

  test "a kind that hangs or raises has no answer for its own keys only", ctx do
    bound = scaled(1_000)
    ctx = restart(ctx, timeout: bound, interval: 50)
    held(ctx, "a", %{timeout: 2 * @hour})

    for kind <- ~w(hangs raises) do
      ask = %{on: %{kind => "x"}, timeout: 2 * @hour}
      {:ok, {:held, _}} = Waits.ask(ctx.part, "app-main", ask)
    end

    pass(ctx, 1_000)
    assert [thing, hangs, raises] = read_now(ctx)
    assert thing.last_read.said == "open"
    assert hangs.last_read.said == "no answer: {:timeout, #{bound}}"
    assert raises.last_read.said =~ "oops"

    # Past the bound, the thing's end is known and theirs is not.
    pass(ctx, 2 * @hour)
    assert row(ctx, thing.id, :told).state == "expired"
    assert %{state: "unknown", text: text} = row(ctx, hangs.id, :told)
    assert text =~ "its time has passed, with no answer"
    assert row(ctx, raises.id, :told).state == "unknown"
  end

  test "only a read that began after the bound ends a wait by it", ctx do
    id = held(ctx, "a")
    put(ctx, :hold, true)
    Waits.cue(ctx.part, %{topic: "things"})
    assert_receive {:read, _, early}
    pass(ctx, @hour)
    # Three cues during a read ask for one more after it.
    for _ <- 1..3, do: Waits.cue(ctx.part, %{topic: "things"})
    {:ok, [_]} = Waits.list(ctx.part)
    refute_received {:read, _, _}
    send(early, :land)

    assert_receive {:read, _, late}
    assert row(ctx, id).state == "waiting"
    send(late, :land)
    assert %{state: "expired", text: text} = row(ctx, id, :told)
    assert text == "is still open, and its time has passed. Nothing was stopped."
    refute_received {:read, _, _}
  end

  test "a thing whose record is gone has no known end", ctx do
    id = held(ctx, "a")
    thing(ctx, "a", :gone)
    read(ctx)
    assert %{state: "unknown"} = row(ctx, id, :told)
    assert_receive {:tell, "app-main", text, _}
    assert text =~ "its record is gone"
  end

  test "an agent's cancel is quiet, also during a read that then finds the end", ctx do
    id = held(ctx, "a")
    held(ctx, "b")
    put(ctx, :hold, true)
    thing(ctx, "a", {:ended, "Exit 0."})
    Waits.cue(ctx.part, %{topic: "things"})
    assert_receive {:read, _, reader}

    assert Waits.cancel(ctx.part, id, {:agent, "other-main"}) == {:refused, :not_yours}
    assert Waits.cancel(ctx.part, id, {:agent, "app-main"}) == {:ok, {:canceled, id}}
    assert Waits.cancel(ctx.part, id, {:agent, "app-main"}) == {:refused, :ended}
    assert Waits.cancel(ctx.part, 99, {:agent, "app-main"}) == {:refused, :no_wait}

    # The read has landed once the other wait shows it.
    pass(ctx, 1_000)
    send(reader, :land)
    assert [%{on: %{"thing" => "b"}}] = read_now(ctx)
    assert %{state: "canceled", told: "quiet"} = row(ctx, id)
    refute_received {:tell, _, _, _}
  end

  # `HeldWait.tla`'s MoveAsks, MoveCancels and AskAgain.
  test "a wait held for the agent is canceled by its holder, until the agent asks too", ctx do
    mover = %{holder: "mover", note: "for b12"}
    a = held(ctx, "a", mover)
    assert {:ok, [%{id: ^a, holder: "mover", note: "for b12"}]} = Waits.list(ctx.part)
    assert {:ok, {:held, %{id: ^a}}} = ask(ctx, "a", mover)
    assert Waits.cancel(ctx.part, a, {:holder, "other"}) == {:refused, :not_yours}
    assert Waits.cancel(ctx.part, a, {:holder, "mover"}) == {:ok, {:canceled, a}}
    assert %{state: "canceled", told: "quiet"} = row(ctx, a)

    b = held(ctx, "b", mover)
    pass(ctx, 1_000)
    until = @t0 + 1_000 + @subject_ask

    assert {:ok, {:held, %{id: ^b, until: ^until}}} =
             ask(ctx, "b", %{timeout: @subject_ask, note: "mine"})

    assert {:ok, [%{id: ^b, holder: nil, note: "mine"}]} = Waits.list(ctx.part)

    # A later ask by the holder takes nothing back.
    assert {:ok, {:held, %{id: ^b, until: ^until}}} = ask(ctx, "b", mover)
    assert Waits.cancel(ctx.part, b, {:holder, "mover"}) == {:refused, :not_yours}
    assert ask(ctx, "b", %{holder: :mover}) == {:refused, {:bad, :holder}}
    refute_received {:tell, _, _, _}

    thing(ctx, "b", {:ended, "Exit 0."})
    read(ctx)
    assert_receive {:tell, "app-main", _, _}, scaled(10_000)
  end

  test "an operator's cancel wakes the agent", ctx do
    id = held(ctx, "a")
    assert Waits.cancel(ctx.part, id, {:operator, "operator"}) == {:ok, {:canceled, id}}
    assert_receive {:tell, "app-main", text, _}
    assert text =~ "was canceled by operator. What it waited on was not stopped."
    assert %{state: "canceled", told: "told"} = row(ctx, id, :told)
  end

  test "the waits of an agent that ended for good are closed, and no wake is owed", ctx do
    put(ctx, :tell, {:refused, :ended})
    a = held(ctx, "a")
    b = held(ctx, "b")
    c = held(ctx, "a", %{agent: "other-main"})

    capture_log(fn ->
      thing(ctx, "b", {:ended, "Exit 0."})
      read(ctx)
      assert_receive {:tell, "app-main", _, _}
      put(ctx, :ended, ["app-main"])
      send(ctx.part, :look)
      assert %{state: "canceled", told: "lost"} = row(ctx, a, :told)
      assert %{state: "ended", told: "lost", text: "ended. Exit 0."} = row(ctx, b, :told)
    end)

    assert {:ok, [%{id: ^c}]} = Waits.list(ctx.part)
  end

  test "an ended row goes after 7 days, one still owed stays, and no id comes again", ctx do
    a = held(ctx, "a")
    b = held(ctx, "b")
    {:ok, _} = Waits.cancel(ctx.part, b, {:agent, "app-main"})
    put(ctx, :tell, {:unknown, :timeout})

    capture_log(fn ->
      {:ok, _} = Waits.cancel(ctx.part, a, {:operator, "operator"})
      assert_receive {:tell, _, _, _}
      pass(ctx, 7 * @day + 1)
      send(ctx.part, :look)
      {:ok, []} = Waits.list(ctx.part)
    end)

    assert row(ctx, b) == nil
    assert %{told: nil} = row(ctx, a)
    assert held(ctx, "c") > b
  end

  test "a read's mark is given to the next read, also after a restart", ctx do
    id = held(ctx, "a")
    thing(ctx, "a", {:open, "at 40"})
    assert read(ctx) == %{"a" => nil}
    assert row(ctx, id, :mark).mark == "at 40"
    assert read(ctx) == %{"a" => "at 40"}
    restart(ctx)
    assert_receive {:read, %{"a" => "at 40"}, _}
  end

  test "what a read says of an open thing is listed, and repeated when its time passes", ctx do
    id = held(ctx, "a")
    thing(ctx, "a", {:open, "m1", "open, with 5 bytes not read yet"})
    pass(ctx, 1_000)
    read(ctx)
    assert [%{last_read: %{said: "open, with 5 bytes not read yet"}}] = read_now(ctx)
    assert row(ctx, id).mark == "m1"
    pass(ctx, 2 * @hour)
    read(ctx)
    assert %{state: "expired", text: text} = row(ctx, id, :told)
    assert text =~ "Its last read said: open, with 5 bytes not read yet."
  end

  test "a cue names the rows that changed", ctx do
    id = held(ctx, "a")
    assert_receive {:cue, %{topic: "waits", ids: [^id]}}
    thing(ctx, "a", {:ended, "Exit 0."})
    read(ctx)
    # Its end, then its told wake.
    for _ <- 1..2, do: assert_receive({:cue, %{topic: "waits", ids: [^id]}})
    assert Waits.writes() == ["waits"]
  end

  test "kinds out of shape stop the start, and no part is an answer", ctx do
    Process.flag(:trap_exit, true)
    opts = Keyword.put(ctx.opts, :kinds, %{"run" => %{take: fn _ -> :ok end}})
    assert Waits.start_link(opts) == {:error, {:bad, :kinds}}
    :ok = stop_supervised(Waits)
    assert Waits.list(ctx.part) == {:refused, :no_waits}
  end
end
