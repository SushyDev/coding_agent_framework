defmodule CodingAgentFramework.LinkHeardTest do
  # The state unheard. Tests are named after the invariants of `model/tla/Carrier.tla` they hold.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair

  alias CodingAgentFramework.{Link, Link.Heard, Link.Wire}

  doctest Heard

  # The clock is a number the test sets, and a timer comes when the test sends it.
  defp heard(opts \\ []) do
    me = self()
    clock = :counters.new(1, [])

    given = [
      host: "mac",
      clock: fn -> :counters.get(clock, 1) end,
      timer: &send(me, {:timer, &1, &2}),
      notify: &send(me, {:heard, &1})
    ]

    %{pid: start_supervised!({Heard, Keyword.merge(given, opts)}), clock: clock}
  end

  defp at(h, ms), do: :counters.put(h.clock, 1, ms)

  defp read(h) do
    {:ok, read} = Heard.read(h.pid)
    read
  end

  test "ShownAfterBound: a cut is shown after its bound, with its age, until a hello" do
    h = heard()
    assert_receive {:timer, first, 15_000}
    Heard.event(h.pid, {:state, :up})
    send(h.pid, first)
    assert %{host: "mac", state: :heard, since: nil, age: nil, told: :state} = read(h)

    at(h, 1_000)
    Heard.event(h.pid, {:cut, :closed})
    assert %{state: :heard} = read(h)
    assert_receive {:timer, second, 15_000}
    # The timer of the time before says nothing of this one.
    send(h.pid, first)
    assert %{state: :heard} = read(h)

    # ShownAtLast: a dial that fails does not start the count again.
    at(h, 9_000)
    Heard.event(h.pid, {:cut, :closed})
    read(h)
    refute_received {:timer, _, _}

    at(h, 16_000)
    send(h.pid, second)
    assert %{state: :unheard, since: 1_000, age: 15_000} = read(h)
    assert_received {:heard, {:unheard, 1_000}}

    Heard.event(h.pid, {:state, :up})
    assert %{state: :heard} = read(h)
    assert_received {:heard, {:heard, 1_000}}
    refute_received {:heard, _}
  end

  test "the table says it with no call, at the latest when the event comes, and none for a gone process" do
    table = Heard.table()
    me = self()
    told = &send(me, {:heard, &1, Heard.known(table, "mac")})
    h = heard(table: table, notify: told)
    assert Heard.known(table, "mac") == :heard
    assert_receive {:timer, first, 15_000}
    at(h, 15_000)
    send(h.pid, first)
    assert_receive {:heard, {:unheard, 0}, {:unheard, 0}}

    # A process that waits for something answers no call, and the table still says it.
    :ok = :sys.suspend(h.pid)
    assert Heard.known(table, "mac") == {:unheard, 0}
    :ok = :sys.resume(h.pid)

    Heard.event(h.pid, {:state, :up})
    assert_receive {:heard, {:heard, 0}, :heard}
    Heard.event(h.pid, :removed)
    assert %{state: :removed} = read(h)
    assert Heard.known(table, "mac") == :removed
    Heard.event(h.pid, :returned)
    assert %{state: :heard} = read(h)
    assert Heard.known(table, "mac") == :heard

    assert Heard.known(table, "box") == {:unheard, nil}
    :ok = stop_supervised!(Heard)
    assert Heard.known(table, "mac") == {:unheard, nil}
    :ets.delete(table)
    assert Heard.known(table, "mac") == {:unheard, nil}
  end

  test "a host never heard since the start is shown, and only a setting asks for a notice" do
    h = heard(told: {:notice, 60_000})
    assert_receive {:timer, unheard, 15_000}
    assert_receive {:timer, notice, 60_000}
    send(h.pid, unheard)
    send(h.pid, notice)
    assert %{state: :unheard, since: 0, told: {:notice, 60_000}} = read(h)
    assert_received {:heard, {:unheard, 0}}
    assert_received {:heard, {:notice, 0}}
  end

  test "a host that a person removed is not unheard, and nothing is told of it" do
    h = heard(told: {:notice, 60_000})
    assert_received {:timer, unheard, _}
    assert_received {:timer, notice, _}
    pair = start(notify: &Heard.event(h.pid, &1))
    {:ok, []} = Link.remove(pair.link, fn _db, orders -> {:ok, orders, []} end)
    assert %{state: :removed, since: nil, age: nil} = read(h)
    # The timers that were set before it.
    for timer <- [unheard, notice], do: send(h.pid, timer)
    assert %{state: :removed} = read(h)
    refute_received {:heard, _}
  end

  test "a host that is taken back is unheard after the same time as any other" do
    h = heard()
    for event <- [:removed, :returned], do: Heard.event(h.pid, event)
    assert %{state: :heard} = read(h)
    assert_received {:timer, {:unheard, 1}, _}
    assert_received {:timer, {:unheard, 2} = unheard, 15_000}
    send(h.pid, unheard)
    assert %{state: :unheard} = read(h)
  end

  test "the cut of a removal starts no count" do
    h = heard()
    assert_received {:timer, {:unheard, 1}, _}
    pair = start(notify: &Heard.event(h.pid, &1)) |> connect() |> carry_all()
    {:ok, []} = Link.remove(pair.link, fn _db, orders -> {:ok, orders, []} end)
    assert_received {:link_close, _, :removed}
    assert %{state: :removed} = read(h)
    refute_received {:timer, _, _}
  end

  test "a host that reads `old` or `ahead` is heard, and one with no hello is not" do
    ahead = %{v: 1, commit: "c1", node: "other", era: 1, stored: 3, written: 0, dropped: 0}

    for {hello, state} <- [
          {~s({"hello":{"v":99,"commit":"c9"}}), :old},
          {Wire.encode({:hello, ahead}), :ahead}
        ] do
      h = heard()
      assert_receive {:timer, unheard, _}
      send(h.pid, unheard)
      pair = start(notify: &Heard.event(h.pid, &1))

      # GoneAtHello: a connection alone is no word from the host.
      :ok = Link.connect(pair.link, self())
      assert %{state: :unheard} = read(h)

      send(pair.link, {:link_in, self(), hello})
      assert elem(state(pair, :link), 0) == state
      assert %{state: :heard} = read(h)
      for id <- [Heard, :link, :node], do: :ok = stop_supervised!(id)
    end
  end
end
