defmodule CodingAgentFramework.LinkQuestionTest do
  # The question to a node that says nothing. Tests are named after the properties of
  # `model/tla/Carrier.tla` they hold. A timer comes when the test sends its message, except in
  # `link_carrier_test.exs`, where a node hangs behind the real `nc`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair
  import CodingAgentFramework.TestHost, only: [scaled: 1, state_of: 1]

  alias CodingAgentFramework.{Link, Link.Wire}

  @ask ~s({"ask":true})
  @here ~s({"here":true})
  @never [ask: 3_600_000, answer: 3_600_000]

  defp up(opts \\ @never), do: opts |> start() |> connect() |> carry_all()
  defp timer(pair), do: state_of(pair.link).timer

  # The timer's own message. The state shows that the side has handled it.
  defp due(pair, timer, step) do
    send(pair.link, {:timeout, timer, step})
    state(pair, :link)
  end

  test "the node answers in every state after its hello" do
    pair = start()
    %{node: id} = status(pair, :node)
    say = &send(pair.node, {:link_in, self(), Wire.encode(&1)})
    hello = &{:hello, %{v: 1, commit: "c1", node: id, era: 1, applied: 0, state: &1}}

    answers = fn state ->
      assert state(pair, :node) == state
      say.(:ask)
      assert_receive {:link_out, _, @here}
    end

    for state <- [:up, :ahead, :behind, :stuck] do
      :ok = Link.Node.connect(pair.node, self())
      answers.(:greeting)
      say.(hello.(to_string(state)))
      answers.(state)
    end

    :ok = Link.Node.connect(pair.node, self())
    say.(hello.("up"))
    say.({:row, 1, %{}})
    assert {:stuck, 1, _} = state = state(pair, :node)
    answers.(state)
  end

  test "the node's answer goes out before it reads its store" do
    pair = up()
    :sys.replace_state(pair.node, &put_in(&1.side.db, nil), scaled(5_000))
    # It sends its rows next, for which it needs the store.
    crash(pair.node, fn -> send(pair.node, {:link_in, self(), @ask}) end)
    assert_received {:link_out, _, @here}
  end

  test "a silent node is asked once, after 10 s, and cut 30 s later" do
    pair = up([])
    asks = timer(pair)
    assert :erlang.read_timer(asks) in 1..10_000
    due(pair, asks, :ask)
    due(pair, asks, :ask)
    assert_received {:link_out, _, @ask}
    refute_received {:link_out, _, @ask}

    ends = timer(pair)
    assert :erlang.read_timer(ends) in 10_001..30_000
    assert due(pair, ends, :answer) == :down
    assert_received {:link, {:cut, :no_answer}}
    assert_received {:link_close, _, :no_answer}
    assert timer(pair) == nil
  end

  test "KeptIfAlive: a timer from before the last line, or of an earlier carrier, does nothing" do
    pair = up()
    before = timer(pair)
    {:ok, [1]} = Link.Node.write(pair.node, [row("note")])
    carry_all(pair)
    assert due(pair, before, :ask) == :up
    refute_received {:link_out, _, @ask}

    # A line comes just before the timer's message.
    due(pair, timer(pair), :ask)
    open = timer(pair)
    {:ok, [2]} = Link.Node.write(pair.node, [row("note")])
    send(pair.link, {:link_in, self(), Wire.encode({:row, 2, row("note", about: nil)})})
    assert due(pair, open, :answer) == :up

    # A new carrier comes while the question is open.
    due(pair, timer(pair), :ask)
    open = timer(pair)
    connect(pair)
    assert due(pair, open, :answer) == :greeting
    carry_all(pair)
    assert due(pair, open, :answer) == :up
    refute_received {:link, {:cut, :no_answer}}
  end

  test "KeptIfAlive: a node that is busy with a full window is not cut" do
    pair = up()
    {:ok, _} = Link.write(pair.link, for(_ <- 1..40, do: row("msg")))
    due(pair, timer(pair), :ask)
    open = timer(pair)

    # The question waits behind 32 rows. The word on the first one is a word of the node.
    lines = for _ <- 1..33, do: carry(pair)
    assert List.last(lines) == @ask
    assert carry(pair) == ~s({"got":1})
    assert due(pair, open, :answer) == :up

    carry_all(pair)
    assert %{said: 40, waiting: %{rows: 0}} = status(pair, :link)
    refute_received {:link, {:cut, _}}
  end

  test "a node of another version is not asked" do
    pair = up()
    send(pair.link, {:link_in, self(), ~s({"hello":{"v":9,"commit":"c9"}})})
    assert {:old, 9, "c9"} = state(pair, :link)
    assert timer(pair) == nil
  end
end
