defmodule CodingAgentFramework.LinkPassTest do
  # A person's pass over a fact that the instance can't take: `model/tla/Link.tla`, rule 11.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair

  alias CodingAgentFramework.{Link, Link.Wire}

  # `apply:` of the pair refuses a fact of this kind.
  @alien "alien"

  # A link that is stuck at fact 2, which is about order 1, with a fact behind it.
  defp stuck(opts \\ []) do
    pair = opts |> start() |> connect() |> carry_all()
    {:ok, [1]} = Link.write(pair.link, [row("end")])
    carry_all(pair)
    alien = row(@alien, about: 1, body: %{text: "a report"})
    {:ok, [1, 2, 3]} = Link.Node.write(pair.node, [row("call"), alien, row("msg")])
    carry_all(pair)
    assert {:stuck, 2, :unknown_kind} = state(pair, :link)
    {:ok, held} = Link.held(pair.link)
    {pair, held}
  end

  defp passed_over do
    me = self()

    fn _db, fact ->
      send(me, {:passed, fact})
      {:ok, [row("reply")], [:changed], %{agent: "lost"}}
    end
  end

  test "a fact that is passed over is kept whole, its order is unknown, and the next ones come" do
    {pair, held} = stuck(passed: passed_over())
    assert %{n: 2, reason: :unknown_kind, row: %{"body" => %{"text" => "a report"}}} = held

    assert Link.pass(pair.link, held, "sam") == {:ok, 2}
    assert_received {:link_close, _, {:passed, 2}}
    assert_received {:passed, %{n: 2, kind: @alien, order: %{n: 1, kind: "end", outcome: nil}}}
    assert_received {:link, {:cue, :changed}}
    assert %{state: :down, taken: 2} = status(pair, :link)
    assert Link.held(pair.link) == {:ok, nil}

    # Order 3 is one that the owner wrote with the pass.
    assert [[1, "unknown", detail], [2, nil, nil], [3, nil, nil]] =
             read(pair, :link, "SELECT n, outcome, detail FROM link_orders")

    assert detail =~ "passed"

    assert {:ok, [%{n: 2, who: "sam", agent: "a", kind: @alien, reason: ":unknown_kind"} = kept]} =
             Link.passed(pair.link, 10)

    assert kept.fact == held.row and kept.node == held.node
    assert kept.reads == %{"agent" => "lost", "order" => %{"n" => 1, "outcome" => "unknown"}}

    # The rows behind it were sent while the link was stuck. They come again after the hello.
    pair |> connect() |> carry_all()
    assert %{state: :up, taken: 3} = status(pair, :link)
    assert %{waiting: %{rows: 0}} = status(pair, :node)
    assert read(pair, :link, "SELECT n FROM seen") == [[1], [3]]
  end

  test "PassedIsSeen: another fact than the one that was read is not passed over" do
    {pair, held} = stuck()

    for other <- [%{held | n: 1}, %{held | n: 3}, %{held | node: "another store"}] do
      at = Map.take(held, [:node, :n])
      assert Link.pass(pair.link, other, "sam") == {:refused, {:stuck_at, at}}
    end

    assert %{state: {:stuck, 2, _}, taken: 1} = status(pair, :link)
    connect(pair)
    assert Link.pass(pair.link, held, "sam") == {:refused, :not_stuck}
    assert Link.passed(pair.link, 10) == {:ok, []}
  end

  test "a pass that is asked for again answers the same, and is one act" do
    {pair, held} = stuck()
    assert Link.pass(pair.link, held, "sam") == {:ok, 2}
    assert Link.pass(pair.link, held, "kim") == {:ok, 2}
    pair = pair |> restart(:link) |> connect() |> carry_all()
    assert Link.pass(pair.link, held, "kim") == {:ok, 2}
    assert {:ok, [%{n: 2, who: "sam"}]} = Link.passed(pair.link, 10)
    assert %{state: :up, taken: 3} = status(pair, :link)
  end

  test "a pass that its owner refuses changes nothing" do
    {pair, held} = stuck(passed: fn _, _ -> {:refused, :not_mine} end)
    assert Link.pass(pair.link, held, "sam") == {:refused, :not_mine}
    assert %{state: {:stuck, 2, _}, taken: 1} = status(pair, :link)
    assert Link.passed(pair.link, 10) == {:ok, []}
    assert [[1, nil], _] = read(pair, :link, "SELECT n, outcome FROM link_orders")
  end

  test "a fact with no shape is passed over with no word to its owner" do
    pair = [passed: passed_over()] |> start() |> connect() |> carry_all()
    send(pair.link, {:link_in, self(), Wire.encode({:row, 1, %{"agent" => 7, "kind" => "gone"}})})
    assert {:stuck, 1, :bad_row} = state(pair, :link)
    {:ok, held} = Link.held(pair.link)
    assert Link.pass(pair.link, held, "sam") == {:ok, 1}
    refute_received {:passed, _}
    assert {:ok, [%{agent: nil, kind: "gone", fact: %{"agent" => 7}}]} = Link.passed(pair.link, 1)
    assert %{taken: 1} = status(pair, :link)
  end

  test "a side that crashes logs nothing of the fact it holds" do
    notify = &if(match?({:cut, {:passed, _}}, &1), do: raise("a fault"))
    {pair, held} = stuck(notify: notify)

    log =
      crash(pair.link, fn ->
        assert {:unknown, {:exit, _}} = Link.pass(pair.link, held, "sam")
      end)

    refute log =~ "a report"
  end
end
