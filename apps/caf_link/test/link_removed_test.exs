defmodule CodingAgentFramework.LinkRemovedTest do
  # A person removes the host: `model/tla/HostSeat.tla`, rule 9.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair

  alias CodingAgentFramework.{Link, Store}

  @outcomes "SELECT n, outcome, detail FROM link_orders ORDER BY n"

  defp up, do: start() |> connect() |> carry_all()

  defp remove(pair), do: Link.remove(pair.link, fn _db, orders -> {:ok, orders, [:gone]} end)

  # Brings over what the instance said, and drops what the node says.
  defp to_node_alone(%{link: link, node: node} = pair) do
    status(pair, :link)

    receive do
      {:link_out, ^link, line} ->
        send(node, {:link_in, self(), line})
        to_node_alone(pair)
    after
      0 -> status(pair, :node)
    end
  end

  test "an order that the node stored, with its word on that lost, closes as unknown too" do
    pair = up()
    {:ok, [1]} = Link.write(pair.link, [row("start")])
    carry_all(pair)
    {:ok, [2]} = Link.write(pair.link, [row("end")])
    to_node_alone(pair)
    # Order 2 is there, and nothing here says so.
    assert %{said: 1, written: 2} = status(pair, :link)
    assert {:ok, [_, %{n: 2}]} = Link.Node.orders(pair.node, 0)

    assert {:ok, [%{n: 1}, %{n: 2}] = open} = Link.open_orders(pair.link)
    assert remove(pair) == {:ok, open}
    assert [%{kind: "start", outcome: nil}, %{kind: "end", outcome: nil}] = open
    assert_received {:link, {:cue, :gone}}
    assert read(pair, :link, @outcomes) == [[1, "unknown", "removed"], [2, "unknown", "removed"]]
    assert Link.open_orders(pair.link) == {:ok, []}
  end

  test "a fact is applied and confirmed before the removal, and neither after it" do
    pair = up()
    {:ok, [1]} = Link.Node.write(pair.node, [row("call")])
    carry_all(pair)
    # The second one is on its way when the host is removed.
    {:ok, [2]} = Link.Node.write(pair.node, [row("call")])
    status(pair, :node)
    assert_received {:link_out, from, line} when from == pair.node
    assert {:ok, [%{kind: "reply"}]} = remove(pair)
    assert_received {:link_close, _, :removed}
    send(pair.link, {:link_in, self(), line})

    assert %{state: :removed, taken: 1} = status(pair, :link)
    assert read(pair, :link, "SELECT n FROM seen") == [[1]]
    link = pair.link
    refute_received {:link_out, ^link, _}
    assert %{waiting: %{rows: 1}, said: 1} = status(pair, :node)
  end

  test "a removed host gets no carrier and no order, also after a restart" do
    pair = up()
    {:ok, db} = Store.open(pair.opts.link[:path], "")
    refute Link.removed?(db, "mac")
    assert {:ok, []} = remove(pair)
    assert Link.removed?(db, "mac")
    refute Link.removed?(db, "box")

    for again <- [& &1, &restart(&1, :link)] do
      pair = again.(pair)
      assert Link.connect(pair.link, self()) == {:refused, :removed}
      assert Link.write(pair.link, [row("start")]) == {:refused, :removed}
      assert remove(pair) == {:refused, :removed}
      assert_received {:link, :removed}
      refute_received {:link, :removed}
      assert %{state: :removed, written: 0} = status(pair, :link)
    end
  end

  test "a removal that its owner refuses changes nothing" do
    pair = up()
    {:ok, [1]} = Link.write(pair.link, [row("start")])

    for no <- [fn _, _ -> {:refused, :changed} end, fn _, _ -> throw({:refused, :changed}) end],
        do: assert(Link.remove(pair.link, no) == {:refused, :changed})

    assert Link.remove(pair.link, fn _, _ -> :ok end) == {:refused, :bad_answer}
    assert read(pair, :link, @outcomes) == [[1, nil, nil]]
    carry_all(pair)
    assert %{state: :up, said: 1} = status(pair, :link)
    assert {:ok, [2]} = Link.write(pair.link, [row("end")])
  end
end
