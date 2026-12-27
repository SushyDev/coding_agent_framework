defmodule CodingAgentFramework.LinkRowsTest do
  # The rows of a link and their cursors. Tests are named after the invariants of
  # `model/tla/Link.tla` they hold.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair

  alias CodingAgentFramework.{Link, Link.Wire, Store}

  test "an order goes down, its outcome comes up, and what both stores no longer need goes" do
    pair = start() |> connect() |> carry_all()
    {:ok, [1, 2]} = Link.write(pair.link, [row("start"), row("msg", body: %{text: "é\n"})])
    carry_all(pair)

    assert {:ok, [%{n: 1}, %{n: 2, kind: "msg", body: %{"text" => "é\n"}}]} =
             Link.Node.orders(pair.node, 0)

    assert %{waiting: %{rows: 0, since: nil}} = status(pair, :link)

    {:ok, [1]} = Link.Node.write(pair.node, [row("settled", about: 1)])
    assert %{waiting: %{rows: 1}} = status(pair, :node)
    carry_all(pair)
    assert read(pair, :link, "SELECT n, outcome FROM link_orders") == [[1, "settled"], [2, nil]]
    assert read(pair, :link, "SELECT n, about FROM seen") == [[1, 1]]
    assert {:ok, [%{n: 2}]} = Link.Node.orders(pair.node, 0)
    assert read(pair, :node, "SELECT count(*) FROM node_facts") == [[0]]

    # A second word on the same order does not change its outcome.
    {:ok, [2]} = Link.Node.write(pair.node, [row("unknown", about: 1)])
    carry_all(pair)
    assert [[1, "settled"], _] = read(pair, :link, "SELECT n, outcome FROM link_orders")
  end

  test "a side that crashes logs nothing of a line" do
    pair = start(notify: &if(match?({:took, _}, &1), do: raise(inspect(&1)))) |> connect()
    {:ok, [1]} = Link.Node.write(pair.node, [row("call", body: %{text: "a person's words"})])
    log = crash(pair.link, fn -> for _ <- 1..3, do: assert(carry(pair)) end)
    refute log =~ "a person's words"
  end

  test "a fact's orders and cues come with it" do
    pair = start() |> connect() |> carry_all()
    {:ok, [1]} = Link.Node.write(pair.node, [row("call")])
    carry_all(pair)
    assert_received {:link, {:cue, {:called, 1}}}
    assert {:ok, [%{n: 1, kind: "reply"}]} = Link.Node.orders(pair.node, 0)
  end

  test "OnceEach: a row that comes twice, out of turn, or again after a restart is taken once" do
    pair = start() |> connect() |> carry_all()
    {:ok, [1]} = Link.write(pair.link, [row("start")])
    {:ok, [1]} = Link.Node.write(pair.node, [row("msg")])
    # Each row comes over twice. The words that they are stored do not.
    carry(pair, 2)
    carry(pair, 2)
    # Row 3, with no row 2 before it.
    ahead = Wire.encode({:row, 3, row("msg", about: nil)})
    for side <- [pair.link, pair.node], do: send(side, {:link_in, self(), ahead})
    assert {status(pair, :link).taken, status(pair, :node).taken} == {1, 1}
    assert {state(pair, :link), state(pair, :node)} == {:up, :up}
    assert read(pair, :link, "SELECT n FROM seen") == [[1]]

    pair = pair |> restart(:link) |> restart(:node) |> connect() |> carry_all()
    assert read(pair, :link, "SELECT n FROM seen") == [[1]]
    assert {:ok, [%{n: 1}]} = Link.Node.orders(pair.node, 0)
    assert %{state: :up, said: 1, taken: 1} = status(pair, :link)
  end

  # Every line may come twice, every connection may end with lines on the wire, and either side
  # may restart, at any step. The seed of a failure is in ExUnit's output.
  # Each step is a synced commit or more, so one run walks little, and each run walks elsewhere.
  test "OnceEach, NoneLost and AllSettled: each row is taken once, in order, through any faults" do
    :rand.seed(:exsss, {ExUnit.configuration()[:seed], 891, 1})

    for _ <- 1..2 do
      pair =
        Enum.reduce(1..100, start() |> connect(), fn _, pair -> step(pair, :rand.uniform(40)) end)

      pair = pair |> connect() |> carry_all()
      orders = status(pair, :link).written
      facts = status(pair, :node).written

      assert pair |> read(:link, "SELECT n FROM seen") |> List.flatten() ==
               Enum.to_list(1..facts//1)

      {:ok, stored} = Link.Node.orders(pair.node, 0)
      assert Enum.map(stored, & &1.n) == Enum.to_list(1..orders//1)
      assert %{said: ^orders, taken: ^facts, waiting: %{rows: 0}} = status(pair, :link)
      assert %{said: ^facts, taken: ^orders, waiting: %{rows: 0}} = status(pair, :node)
      for side <- [:link, :node], do: ExUnit.Callbacks.stop_supervised!(side)
    end
  end

  defp step(pair, 1), do: connect(pair)
  defp step(pair, 2), do: pair |> restart(:link) |> connect()
  defp step(pair, 3), do: pair |> restart(:node) |> connect()
  defp step(pair, n) when n in 4..7, do: write(pair, Link, pair.link, "msg")
  defp step(pair, n) when n in 8..11, do: write(pair, Link.Node, pair.node, "call")
  defp step(pair, n) when n in 12..18, do: carried(pair, 2)
  defp step(pair, _), do: carried(pair, 1)

  defp carried(pair, times) do
    carry(pair, times)
    pair
  end

  defp write(pair, side, pid, kind) do
    {:ok, _} = side.write(pid, for(_ <- 1..:rand.uniform(3), do: row(kind)))
    pair
  end

  for {kind, reason} <- [
        {"alien", :unknown_kind},
        {"odd", :bad_answer},
        {"raises", {:raised, ArgumentError}},
        # It opens a transaction inside the link's own.
        {"nests", {:raised, MatchError}}
      ] do
    @tag capture_log: true
    test "a fact that is #{inspect(reason)} stops the facts there, and undoes its own writes" do
      pair = start() |> connect() |> carry_all()
      {:ok, _} = Link.Node.write(pair.node, [row("call"), row(unquote(kind)), row("call")])
      carry_all(pair)

      assert {:stuck, 2, reason} = state(pair, :link)

      assert reason
             |> inspect()
             |> String.starts_with?(unquote(reason |> inspect() |> String.trim("}")))

      refute inspect(reason) =~ "text of a message"
      assert read(pair, :link, "SELECT n FROM seen") == [[1]]
      assert status(pair, :link).taken == 1

      # The host still gets its orders, and says so.
      {:ok, [2]} = Link.write(pair.link, [row("end")])
      carry_all(pair)
      assert {:ok, [%{n: 1}, %{n: 2, kind: "end"}]} = Link.Node.orders(pair.node, 0)
      assert status(pair, :link).said == 2
      assert {:stuck, 2, _} = state(pair, :link)

      # A new connect tries it again, once.
      pair |> connect() |> carry_all()
      assert {:stuck, 2, _} = state(pair, :link)
      fixed = put_in(pair.opts.link[:apply], fn _, _ -> {:ok, [], []} end)
      fixed = fixed |> restart(:link) |> connect() |> carry_all()
      assert %{state: :up, taken: 3} = status(fixed, :link)
    end
  end

  test "a fact says its age as it is sent, by the node's clock, also when it is sent again" do
    me = self()
    pair = start()

    took = fn _db, fact ->
      send(me, {:age, fact.age})
      {:ok, [], []}
    end

    pair = put_in(pair.opts.link[:apply], took) |> restart(:link)
    {:ok, [1]} = Link.Node.write(pair.node, [row("call")])
    held = &Store.query(&1, "UPDATE node_facts SET at = at - ?1", [&2])
    {:ok, db} = Store.open(pair.opts.node[:path], "")

    held.(db, 3_600_000)
    connect(pair)
    carry(pair)
    carry(pair)
    assert %{state: :up} = status(pair, :node)
    [line] = rows_out()
    assert {:ok, {:row, 1, %{"age" => age}}} = Wire.decode(line)
    assert age in 3_600_000..3_700_000

    # That line was lost with its connection. Meanwhile the clock was set back by more than all of it.
    held.(db, -7_200_000)
    pair |> connect() |> carry_all()
    assert_received {:age, back}
    assert back < 0

    # An age that is no number is a row out of shape. A node of an earlier release says none.
    {:ok, [2]} = Link.Node.write(pair.node, [row("call")])
    connect(pair)
    carry(pair)
    carry(pair)
    bad = Map.put(row("call", about: nil), :age, "1")
    send(pair.link, {:link_in, self(), Wire.encode({:row, 2, bad})})
    assert {:ok, %{n: 2, reason: :bad_row}} = Link.held(pair.link)
    refute_received {:age, _}
  end

  test "a backlog goes out 32 rows at a time, and each is a commit of its own" do
    pair = start()
    {:ok, _} = Link.Node.write(pair.node, for(_ <- 1..100, do: row("msg")))
    connect(pair)
    # The node's hello, and the instance's.
    carry(pair)
    carry(pair)
    assert %{state: :up} = status(pair, :node)
    assert length(rows_out()) == 32
    assert status(pair, :link).taken == 0

    pair |> connect() |> carry_all()
    assert status(pair, :link).taken == 100
    assert [1 | _] = took = for({:link, {:took, n}} <- mailbox(), do: n)
    assert took == Enum.to_list(1..100)
  end

  defp rows_out,
    do:
      for({:link_out, _, line} <- mailbox(), {:ok, {:row, _, _}} <- [Wire.decode(line)], do: line)

  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end
end
