defmodule CodingAgentFramework.Prompts.NodeTest do
  @moduledoc """
  F-891, unit 9 (`HostPrompt.tla`, the node's half). The test writes the folds, holds the orders, and
  plays the link and `Stream`. `caf_surface`'s `node_test` has the real ones.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Prompts, Sessions, Store, Stream}
  alias CodingAgentFramework.Stream.Fold

  defmodule PlayedStream do
    @moduledoc "Marks the request in its fold, as `Stream` does before it writes, and tells the test."
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, Map.new(opts)}

    @impl true
    def handle_call({:write, session, {:answer, id, decision}, _timeout}, _from, s) do
      send(s.test, {:given, session, id, decision})
      s.mark.(session, id)
      {:reply, {:ok, %{uuid: id}}, s}
    end
  end

  setup do
    path = Path.join(test_dir(), "node.db")
    {:ok, sessions} = Sessions.Table.open(path)
    {:ok, db} = Stream.Table.open(path)
    row = Sessions.Table.declare(sessions, "h", "app-fix", "app")
    Sessions.Table.update(sessions, row, session_id: "s1", start_order: "5f:1:2")
    {:ok, agents} = Sessions.Agents.open(path, "h")
    orders = start_supervised!({Agent, fn -> [] end})
    {:ok, path: path, db: db, agents: agents, orders: orders}
  end

  # Writes the fold of session `s1` with these requests, by id and state. Answers its row's id.
  defp fold(c, requests) do
    requests =
      Map.new(requests, fn {id, state} ->
        {id, %{state: state, tool_name: "Bash", tool_use_id: "t", input: %{"command" => "ls"}}}
      end)

    write_fold(c, requests)
  end

  defp write_fold(c, requests) do
    fold = %{Fold.new() | requests: requests}
    delegate = %{socket: "s1", transcript: "/t", fold: fold}
    [id] = Stream.Table.write(c.db, "h", [{"s1", delegate}], System.os_time(:millisecond))
    id
  end

  defp answering(c), do: fn _session, id -> fold(c, %{id => :answering}) end

  defp stream(c), do: start_supervised!({PlayedStream, test: self(), mark: answering(c)})

  defp part(c, more \\ []) do
    me = self()

    write = fn facts ->
      Store.transaction(c.db, fn ->
        told = facts.(c.db)
        for fact <- told, do: send(me, {:told, fact})
        {:ok, Enum.to_list(1..length(told)//1)}
      end)
    end

    orders = fn -> Agent.get(c.orders, & &1) end

    behind = fn _db, %{n: n, agent: agent} ->
      Enum.filter(orders.(), &(&1.n > n and &1.agent == agent))
    end

    opts = [db: c.path, host: "h", agents: c.agents, stream: more[:stream] || :no_such_stream]

    opts =
      opts ++ [orders: fn -> {:ok, orders.()} end, behind: behind, write: more[:write] || write]

    opts =
      opts ++ [again_after: more[:again_after] || 3_600_000, input_bound: more[:bound] || 100]

    part = start_supervised!({Prompts.Node, opts})
    state_of(part)
    part
  end

  defp order(c, n, kind, body, fence \\ 2) do
    order = %{n: n, agent: "app-fix", kind: kind, fence: fence, body: body}
    Agent.update(c.orders, &(&1 ++ [order]))
  end

  defp look(part) do
    Prompts.Node.look(part)
    state_of(part)
  end

  defp cue(part, id) do
    Prompts.Node.cue(part, %{ids: [id]})
    state_of(part)
  end

  # What was told since the last ask: the kind, and the request or the order it is about.
  defp told do
    receive do
      {:told, %{agent: "app-fix", fence: 2} = fact} ->
        [{fact.kind, fact[:about] || request(fact)} | told()]
    after
      0 -> []
    end
  end

  defp request(%{body: %{"request" => "s1:" <> id}}), do: id

  # F-1050: each quote is two bytes of the JSON, so this is the longest input of the largest card.
  test "an input that a card can show crosses whole by default", c do
    part = part(c, bound: Prompts.Node.input_bound())
    input = %{"command" => String.duplicate(~s("), 65_536 - byte_size("command: "))}
    held = %{state: :held, tool_name: "Bash", tool_use_id: "t", input: input}
    cue(part, write_fold(c, %{"r1" => held}))
    assert_received {:told, %{kind: "asked", body: %{"input" => text, "cut" => false}}}
    assert JSON.decode!(text) == input
    assert {:whole, _} = CodingAgentFramework.Sessions.Menu.input(input)
  end

  test "a request is told once, cut for the eye, and so is its end", c do
    part = part(c, bound: 14)
    input = %{"command" => "aé"}
    held = %{state: :held, tool_name: "Bash", tool_use_id: "t", input: input}
    id = write_fold(c, %{"r1" => held})
    cue(part, id)
    # The bound falls inside the last letter.
    assert_received {:told, %{kind: "asked", agent: "app-fix", fence: 2, body: body}}
    text = ~s({"command":"a)
    assert body == %{"request" => "s1:r1", "tool" => "Bash", "input" => text, "cut" => true}

    stop_supervised!(Prompts.Node)
    part = part(c)
    cue(part, id)
    assert told() == []

    # A second one of the same turn, whole.
    cue(part, fold(c, %{"r1" => :canceled, "r2" => :held}))

    assert_received {:told,
                     %{kind: "asked", body: %{"request" => "s1:r2", "cut" => false} = body}}

    assert JSON.decode!(body["input"]) == %{"command" => "ls"}
    assert told() == [{"over", "r1"}]
    cue(part, id)
    assert told() == []
  end

  test "an answer that was marked and not given goes in once, also after a restart", c do
    fold(c, %{"r1" => :held})
    order(c, 5, "decide", %{"request" => "s1:r1", "allow" => true, "by" => "sam"})
    # `Stream` does not run, so the node ends between the mark and the act.
    log = capture_log(fn -> part(c) end)
    assert log =~ "the answer 5 of app-fix is not in yet"
    assert told() == [{"asked", "r1"}]
    stop_supervised!(Prompts.Node)

    stream = stream(c)
    part = part(c, stream: stream)
    assert_received {:given, "s1", "r1", :allow}
    look(part)
    stop_supervised!(Prompts.Node)
    part = part(c, stream: stream)
    look(part)
    refute_received {:given, _, _, _}
    assert told() == []

    cue(part, fold(c, %{"r1" => :answered}))
    assert told() == [{"over", "r1"}, {"done", 5}]
    # The order stays until the instance has the outcome, and is not taken for a new one.
    look(part)
    assert told() == []
    Agent.update(c.orders, fn _ -> [] end)
    look(part)
    assert Store.query(c.db, "SELECT n FROM node_decides", []) == []
  end

  test "what ended the request is what became of its answer", c do
    stream = stream(c)
    part = part(c, stream: stream)

    for {state, word, n} <- [
          {:answered, "done", 1},
          {:canceled, "refused", 2},
          {:lost, "unknown", 3}
        ] do
      id = "r#{n}"
      cue(part, fold(c, %{id => :held}))
      order(c, n, "decide", %{"request" => "s1:" <> id, "deny" => "No.", "by" => "sam"})
      look(part)
      assert_received {:given, "s1", ^id, {:deny, "No."}}
      cue(part, fold(c, %{id => state}))
      assert told() == [{"asked", id}, {"over", id}, {word, n}]
    end

    # A session that is followed no more says nothing of its request.
    cue(part, fold(c, %{"r4" => :held}))
    order(c, 4, "decide", %{"request" => "s1:r4", "allow" => true, "by" => "sam"})
    look(part)
    Store.query(c.db, "DELETE FROM stream_delegates", [])
    stop_supervised!(Prompts.Node)
    part(c, stream: stream)
    assert told() == [{"asked", "r4"}, {"over", "r4"}, {"unknown", 4}]
  end

  test "an answer to no waiting request, and one for an agent with an end now, are refused", c do
    part = part(c, stream: stream(c))
    cue(part, fold(c, %{"r1" => :held}))
    assert told() == [{"asked", "r1"}]
    allow = %{"request" => "s1:r1", "allow" => true, "by" => "sam"}

    order(c, 1, "decide", %{allow | "request" => "s1:r0"})
    order(c, 2, "decide", %{"request" => "s1:r1", "allow" => "yes"})
    order(c, 10, "decide", %{allow | "request" => "r1"})
    look(part)
    assert told() == [{"refused", 1}, {"refused", 2}, {"refused", 10}]

    # Behind it, and ahead of it.
    order(c, 3, "decide", allow)
    order(c, 4, "end", %{"how" => "now"})
    order(c, 5, "decide", allow)
    look(part)
    assert told() == [{"refused", 3}, {"refused", 5}]

    # An end of the run before, and one that waits for the turn, which waits for the answer.
    Agent.update(c.orders, &Enum.reject(&1, fn order -> order.n == 4 end))
    order(c, 6, "end", %{"how" => "now"}, 1)
    order(c, 7, "end", %{"how" => "after_messages"})
    refute_received {:given, _, _, _}
    order(c, 8, "decide", allow)
    look(part)
    assert_received {:given, "s1", "r1", :allow}
    assert told() == []

    # An end that is stored after the mark refuses nothing: the log says how it went.
    order(c, 9, "end", %{"how" => "now"})
    look(part)
    assert told() == []
    cue(part, fold(c, %{"r1" => :lost}))
    assert told() == [{"over", "r1"}, {"unknown", 8}]
  end

  test "an answer for another run of the agent is refused", c do
    part = part(c, stream: stream(c))
    cue(part, fold(c, %{"r1" => :held}))
    order(c, 1, "decide", %{"request" => "s1:r1", "allow" => true, "by" => "sam"}, 3)
    look(part)
    assert_received {:told, %{kind: "refused", about: 1, fence: 3}}
    refute_received {:given, _, _, _}
  end

  # Short, so that the part itself looks again.
  @subject_again 50
  test "a fact that is not stored is told later, and no log line has the input", c do
    me = self()
    refuses = start_supervised!({Agent, fn -> true end}, id: :refuses)

    write = fn facts ->
      if Agent.get_and_update(refuses, &{&1, false}) do
        {:refused, :full}
      else
        Store.transaction(c.db, fn ->
          for fact <- facts.(c.db), do: send(me, {:told, fact})
          {:ok, []}
        end)
      end
    end

    log =
      capture_log(fn ->
        input = %{"command" => "TOKEN=s3cret"}
        held = %{state: :held, tool_name: "Bash", tool_use_id: "t", input: input}
        write_fold(c, %{"r1" => held})
        part(c, write: write, again_after: @subject_again)
        assert_receive {:told, %{kind: "asked"}}, scaled(5_000)
      end)

    assert log =~ "a request of session s1 is not told, and is tried again: {:refused, :full}"
    refute log =~ "s3cret"
  end
end
