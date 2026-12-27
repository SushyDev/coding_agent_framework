defmodule CodingAgentFramework.NodeLookMeasureTest do
  # What one look of `Sessions.Node` costs (F-891): it reads the row and the whole fold of each
  # agent whose run was not told gone. 20 agents that run, with sessions of more and more turns,
  # each with a report of 4 KB. Nothing changed since the look before, as for most cues.
  # Not a gate: `mix test --only measure apps/caf_sessions/test/node_look_measure_test.exs`.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{Link, Sessions, Store, Stream, TestHost}
  alias CodingAgentFramework.Stream.Fold

  @moduletag :measure
  @moduletag timeout: 600_000

  @agents 20
  @report 4_096
  @rounds 50

  test "one look at 20 agents, by the turns of each session" do
    for turns <- [5, 25, 100, 400] do
      path = Path.join(TestHost.test_dir(), "node.db")
      {:ok, db} = Sessions.Table.open(path)
      {:ok, streams} = Stream.Table.open(path)
      fold = fold(turns)
      for n <- 1..@agents, do: agent(db, streams, n, fold)
      {node, link} = start(path, turns)

      # The first look tells every turn, and those after it find nothing to tell.
      {first, _} = :timer.tc(fn -> look(node) end)
      {:ok, %{written: told}} = Link.Node.status(link)
      assert told >= @agents * turns
      times = for _ <- 1..@rounds, do: elem(:timer.tc(fn -> look(node) end), 0)
      assert {:ok, %{written: ^told}} = Link.Node.status(link)
      times = Enum.sort(times)
      kb = div(byte_size(:erlang.term_to_binary(fold)), 1024)

      IO.puts(
        "#{@agents} agents, #{turns} turns each, a fold of #{kb} KB: one look " <>
          "#{ms(Enum.at(times, div(@rounds, 2)))} ms (median of #{@rounds}, " <>
          "#{ms(hd(times))} to #{ms(List.last(times))}), the first #{ms(first)} ms"
      )
    end
  end

  defp ms(us), do: Float.round(us / 1000, 1)

  # The answer of the second call comes after the look that the first one asked for.
  defp look(node) do
    :ok = Sessions.Node.look(node)
    for _ <- 1..2, do: :sys.get_state(node, TestHost.scaled(60_000))
  end

  defp start(path, turns) do
    opts = [path: path, commit: "c1", notify: fn _ -> :ok end]
    link = start_supervised!(%{id: {:link, turns}, start: {Link.Node, :start_link, [opts]}})
    {:ok, %{node: store}} = Link.Node.status(link)

    opts = [
      db: path,
      host: "h",
      store: store,
      commit: "c1",
      boot: "b1",
      orders: fn -> Link.Node.orders(link, 0) end,
      behind: &Link.Node.behind/2,
      write: &Link.Node.write(link, &1),
      sessions: self(),
      stream: self(),
      press: 1_000,
      launch: fn _ -> {:refused, :no_account} end,
      tree: fn _, _ -> {:refused, :not_made} end,
      mcp: fn _agent, _start -> {:ok, "/none/mcp.json"} end,
      left: fn _ -> {:ok, []} end,
      head: fn _, _ -> {:refused, :not_made} end,
      setup: nil
    ]

    {start_supervised!(%{id: {:node, turns}, start: {Sessions.Node, :start_link, [opts]}}), link}
  end

  defp agent(db, streams, n, fold) do
    now = System.os_time(:millisecond)

    Store.insert(db, "agents",
      host: "h",
      name: "d#{n}",
      status: "running",
      role: "delegate",
      kind: "delegate",
      account: "work",
      socket: "d#{n}",
      session_id: "s#{n}",
      start_order: "a:#{n}:1",
      started_at: now,
      updated_at: now
    )

    delegate = %{socket: "d#{n}", transcript: "/t/s#{n}.jsonl", fold: fold}
    Stream.Table.write(streams, "h", [{"s#{n}", delegate}], nil)
  end

  defp fold(turns) do
    Enum.reduce(1..turns, %{Fold.new() | live_seen: true}, fn n, fold ->
      text = Base.encode64(:crypto.strong_rand_bytes(div(@report * 3, 4)))
      uuid = "u#{n}"
      result = %{"type" => "result", "subtype" => "success", "is_error" => false}

      fold
      |> Fold.mark({:message, uuid, "Go on."}, "", 0)
      |> Fold.event(%{"type" => "user", "isReplay" => true, "uuid" => uuid})
      |> Fold.event(
        Map.merge(result, %{"uuid" => "r#{n}", "result" => text, "user_message_uuids" => [uuid]})
      )
    end)
  end
end
