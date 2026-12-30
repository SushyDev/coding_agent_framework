defmodule CodingAgentFramework.LinkHelloTest do
  # The stores, the hello and the states of a link. Tests are named after the invariants of
  # `model/tla/Link.tla` they hold.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair

  alias CodingAgentFramework.{Link, Store}
  alias CodingAgentFramework.Link.Wire

  doctest CodingAgentFramework.Link.Wire

  # The node's store is lost: another file, so another id.
  defp wipe(pair) do
    path = pair.opts.node[:path] <> ".new"
    restart(put_in(pair.opts.node[:path], path), :node)
  end

  test "two new stores agree at the first hello, and a restart changes nothing" do
    pair = start() |> connect() |> carry_all()
    assert %{state: :up, commit: "c1", node: node} = status(pair, :link)
    assert %{state: :up, commit: "c1", node: ^node} = status(pair, :node)

    pair = pair |> restart(:node) |> restart(:link)
    assert {state(pair, :link), state(pair, :node)} == {:down, :down}
    pair |> connect() |> carry_all()
    assert %{state: :up, node: ^node} = status(pair, :link)
    assert read(pair, :link, "SELECT era FROM link_nodes") == [[1]]
  end

  test "a node tells what an instance must have the same, and one that was given none tells nothing" do
    pair = start() |> connect() |> carry_all()
    assert %{commit: "c1", runs_with: nil} = status(pair, :link)

    pair = restart(put_in(pair.opts.node[:runs_with], "3-aa"), :node)
    pair |> connect() |> carry_all()
    assert %{state: :up, commit: "c1", runs_with: "3-aa"} = status(pair, :link)

    # The next hello counts alone.
    pair = restart(update_in(pair.opts.node, &Keyword.delete(&1, :runs_with)), :node)
    pair |> connect() |> carry_all()
    assert %{state: :up, runs_with: nil} = status(pair, :link)
  end

  test "SenderKnows: a lost store settles each open order as unknown, in the new numbering's commit" do
    me = self()

    lost = fn db, orders ->
      send(me, {:lost, Enum.map(orders, &{&1.n, &1.kind}), Store.query(db, "SELECT 1", [])})
      {:ok, [row("end")], [:host_lost]}
    end

    pair = start(lost: lost) |> connect() |> carry_all()
    {:ok, [1, 2]} = Link.write(pair.link, [row("start"), row("msg")])

    pair = pair |> wipe() |> connect() |> carry_all()
    assert_received {:lost, [{1, "start"}, {2, "msg"}], [[1]]}
    assert_received {:link, {:cue, :host_lost}}
    assert state(pair, :link) == :up

    assert read(pair, :link, "SELECT era, n, kind, outcome, detail FROM link_orders ORDER BY id") ==
             [
               [1, 1, "start", "unknown", "store_lost"],
               [1, 2, "msg", "unknown", "store_lost"],
               [2, 1, "end", nil, nil]
             ]

    # The next hello finds the same store, and settles nothing again.
    pair |> connect() |> carry_all()
    refute_received {:lost, _, _}
    assert read(pair, :node, "SELECT era FROM node_self") == [[2]]
  end

  test "a lost store whose callback fails changes nothing until a new connect" do
    failing = start(lost: fn _, _ -> raise "no" end) |> connect() |> carry_all()
    {:ok, [1]} = Link.write(failing.link, [row("start")])
    failing = failing |> wipe() |> connect() |> carry_all()

    assert {:stuck, :lost, {:raised, RuntimeError, _}} = state(failing, :link)
    assert state(failing, :node) == :stuck
    assert read(failing, :link, "SELECT era, outcome FROM link_orders") == [[1, nil]]
    assert read(failing, :link, "SELECT era FROM link_nodes") == [[1]]
  end

  test "a store that was put back stands as ahead or behind, with both sides' numbers" do
    pair = start() |> connect() |> carry_all()

    say = fn changes ->
      :ok = Link.connect(pair.link, self())
      node = status(pair, :node).node
      hello = %{v: 1, commit: "c1", node: node, era: 1, stored: 0, written: 0, dropped: 0}
      hello = {:hello, Map.merge(hello, changes)}
      send(pair.link, {:link_in, self(), Wire.encode(hello)})
      state(pair, :link)
    end

    assert say.(%{}) == :up
    assert {:ahead, %{theirs: %{stored: 3}, ours: %{written: 0}}} = say.(%{stored: 3})

    assert {:ahead, %{theirs: %{dropped: 2}, ours: %{applied: 0}}} =
             say.(%{dropped: 2, written: 2})

    assert {:ahead, %{theirs: %{era: 2}, ours: %{era: 1}}} = say.(%{era: 2})
    # A node that already belongs to another instance.
    assert {:ahead, %{theirs: %{era: 1}}} = say.(%{node: "another"})

    Store.write(
      pair.opts.link[:path],
      "",
      &Store.query(&1, "UPDATE link_nodes SET applied = 5", [])
    )

    pair = restart(pair, :link)
    assert %{ours: %{applied: 5}} = pair |> connect() |> carry_all() |> state(:link) |> elem(1)
    assert {state(pair, :link) |> elem(0), state(pair, :node)} == {:behind, :behind}
  end

  test "another version exchanges only hellos, and no line that does not parse goes further" do
    pair = start()
    {:ok, [1]} = Link.write(pair.link, [row("start")])
    :ok = Link.connect(pair.link, self())
    send(pair.link, {:link_in, self(), ~s({"hello":{"v":9,"commit":"c9"}})})
    assert state(pair, :link) == {:old, 9, "c9"}
    assert_received {:link_out, _, line}
    assert {:ok, {:hello, %{"state" => "old", "v" => 1}}} = Wire.decode(line)
    refute_received {:link_out, _, _}

    send(pair.link, {:link_in, self(), "Last login: Friday"})
    assert state(pair, :link) == :down
    assert_received {:link_close, _, :bad_line}
  end

  test "a second carrier takes the place of the first, whose late lines are dropped" do
    pair = start() |> connect() |> carry_all()
    late = spawn_link(fn -> Process.sleep(:infinity) end)
    :ok = Link.connect(pair.link, late)
    assert_received {:link_close, _, :replaced}
    send(pair.link, {:link_in, self(), "a late line that would cut"})
    assert state(pair, :link) == :greeting

    # The carrier's exit is a cut.
    Process.unlink(late)
    Process.exit(late, :kill)
    assert_receive {:link, {:cut, {:carrier, :killed}}}
    assert state(pair, :link) == :down
  end

  test "a write is one commit with what its function writes, or nothing" do
    pair = start()
    table = &Store.query(&1, "CREATE TABLE IF NOT EXISTS mine (a INTEGER)", [])

    assert {:refused, {:raised, KeyError, _}} =
             Link.write(pair.link, fn db -> table.(db) && [row("end"), %{agent: "a"}] end)

    longest = Wire.longest()
    large = row("msg", body: %{text: String.duplicate("a", longest)})
    assert {:refused, {:too_large, size, ^longest}} = Link.write(pair.link, [row("start"), large])
    assert size > longest
    assert {:refused, {:too_large, _, ^longest}} = Link.Node.write(pair.node, [large])
    assert read(pair, :link, "SELECT count(*) FROM link_orders") == [[0]]
    assert read(pair, :link, "SELECT name FROM sqlite_schema WHERE name = 'mine'") == []

    assert Link.write(pair.link, fn db -> table.(db) && [row("end")] end) == {:ok, [1]}
    assert %{waiting: %{rows: 1, since: at}} = status(pair, :link)
    assert_in_delta at, System.system_time(:millisecond), 60_000
  end

  test "NoneLost: every commit of a store is synced" do
    pair = start()
    # 2 is FULL. The word "stored" goes out after a commit, so a commit must be on the disk.
    {:ok, _} =
      Link.write(pair.link, fn db ->
        assert Store.query(db, "PRAGMA synchronous", []) == [[2]]
        []
      end)
  end
end
