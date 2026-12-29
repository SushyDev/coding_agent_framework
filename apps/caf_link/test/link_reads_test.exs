defmodule CodingAgentFramework.LinkReadsTest do
  # A question over the link. Tests are named after the rules of `model/tla/LinkRead.tla` they hold.
  # The node asks and the instance answers. The test carries each line, and sends a timer's message
  # itself, so no test waits for one.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair
  import CodingAgentFramework.TestHost, only: [scaled: 1, state_of: 1]

  alias CodingAgentFramework.{Link, Link.Reads, Link.Wire}

  @never [ask: 3_600_000, answer: 3_600_000]
  @long 3_600_000
  @asks %{"rule" => %{places: 1, wait: true}, "file" => %{places: 1, wait: false}}

  defp pair(answers \\ %{}) do
    pair = start(@never)
    told = %{"rule" => &{:ok, &1}, "file" => &{:ok, &1}}
    reads(pair, :there, link: pair.link, answers: Map.merge(told, answers))
    Map.put(pair, :reads, reads(pair, :here, link: pair.node, asks: @asks))
  end

  defp reads(_pair, id, opts) do
    child = %{id: id, start: {Reads, :start_link, [opts]}, restart: :temporary}
    start_supervised!(child)
  end

  defp up(pair), do: pair |> connect() |> settle()

  # Every line, also those that an answering task says later.
  defp settle(pair) do
    carry_all(pair)
    if pair[:reads], do: state_of(pair.reads)
    pair
  end

  # What `Reads.ask/4` calls, from this process: so the question is there before the next call.
  defp ask(pair, kind, of \\ %{}, within \\ @long) do
    request = :gen_server.send_request(pair.reads, {:ask, kind, of, within})
    state_of(pair.reads)
    request
  end

  defp answer(request) do
    {:reply, answer} = :gen_server.receive_response(request, scaled(5_000))
    answer
  end

  defp open?(request), do: :gen_server.wait_response(request, 0) == :timeout

  # The line that the task of a question says, once it is there.
  defp answered(pair) do
    link = pair.link
    assert_receive {:link_out, ^link, line}, scaled(5_000)
    assert %{"a" => _} = JSON.decode!(line)
    line
  end

  defp asks!(pair), do: assert(%{"q" => _} = JSON.decode!(carry(pair)))

  defp bring(pair, line) do
    send(pair.node, {:link_in, self(), line})
    state(pair, :node)
    state_of(pair.reads)
  end

  # Whether each open question was sent, the oldest first.
  defp sent(pair), do: for({_, q} <- Enum.sort(state_of(pair.reads).open), do: q.sent)

  # The timer's own message for the oldest question that is open.
  defp due(pair) do
    {n, q} = Enum.min(state_of(pair.reads).open)
    send(pair.reads, {:timeout, q.timer, {:ask, n}})
  end

  test "OwnAnswer: a question has its answer, and neither side stores a row" do
    pair = up(pair())
    asked = ask(pair, "rule", %{"tool_name" => "Bash"})
    asks!(pair)
    bring(pair, answered(pair))
    assert answer(asked) == {:ok, %{"tool_name" => "Bash"}}

    assert %{written: 0, taken: 0} = status(pair, :link)
    assert %{written: 0, taken: 0} = status(pair, :node)
  end

  test "RefusedLast: a rule waits for the link, and another read is refused at once" do
    pair = pair()
    assert answer(ask(pair, "file")) == {:refused, :no_link}

    rule = ask(pair, "rule")
    assert open?(rule)
    connect(pair)
    assert %{"hello" => _} = JSON.decode!(carry(pair))
    assert %{"hello" => %{"reads" => ["file", "rule"]}} = JSON.decode!(carry(pair))
    asks!(pair)
    bring(pair, answered(pair))
    assert answer(rule) == {:ok, %{}}

    # And at its bound it is refused, as nothing was sent.
    :ok = Link.Node.connect(pair.node, self())
    late = ask(pair, "rule")
    due(pair)
    assert answer(late) == {:refused, :no_link}
  end

  test "SentOnce: a cut ends what was sent, and no hello sends it again" do
    pair = up(pair())
    asked = ask(pair, "rule")
    state(pair, :node)
    connect(pair)
    assert answer(asked) == {:unknown, :cut}

    assert %{"hello" => _} = JSON.decode!(carry(pair))
    assert %{"hello" => _} = JSON.decode!(carry(pair))
    state_of(pair.reads)
    assert carry(pair) == nil
  end

  test "EndsInTime, RunsOnWord: a question ends at its bound, and a late answer is dropped" do
    pair = up(pair())
    first = ask(pair, "rule", %{"n" => 1})
    asks!(pair)
    late = answered(pair)
    due(pair)
    assert answer(first) == {:unknown, {:timeout, @long}}

    second = ask(pair, "rule", %{"n" => 2})
    bring(pair, late)
    assert open?(second)
    asks!(pair)
    bring(pair, answered(pair))
    assert answer(second) == {:ok, %{"n" => 2}}
  end

  test "RulesHavePlaces: a rule waits for a rule and never for another read" do
    pair = up(pair())
    file = ask(pair, "file", %{"is" => "file"})
    assert answer(ask(pair, "file")) == {:refused, :busy}

    first = ask(pair, "rule", %{"is" => "first"})
    second = ask(pair, "rule", %{"is" => "second"})
    third = ask(pair, "rule", %{"is" => "third"})

    # The file has no answer yet, and the first rule is sent all the same.
    assert sent(pair) == [true, true, false, false]
    assert carry(pair) =~ "file"
    bring(pair, answered(pair))
    assert answer(file) == {:ok, %{"is" => "file"}}

    # The second has the place of the first, and the third none within its bound.
    assert sent(pair) == [true, false, false]
    assert carry(pair) =~ "first"
    bring(pair, answered(pair))
    assert answer(first) == {:ok, %{"is" => "first"}}

    [_, {n, q}] = Enum.sort(state_of(pair.reads).open)
    send(pair.reads, {:timeout, q.timer, {:ask, n}})
    assert answer(third) == {:refused, :busy}

    assert carry(pair) =~ "second"
    bring(pair, answered(pair))
    assert answer(second) == {:ok, %{"is" => "second"}}
  end

  test "an answer to a process before this one is not taken" do
    pair = up(pair())
    ask(pair, "rule", %{"n" => 1})
    asks!(pair)
    old = answered(pair)

    :ok = stop_supervised!(:here)
    pair = Map.put(pair, :reads, reads(pair, :here, link: pair.node, asks: @asks))
    asked = ask(pair, "rule", %{"n" => 2})
    bring(pair, old)
    assert open?(asked)
    asks!(pair)
    bring(pair, answered(pair))
    assert answer(asked) == {:ok, %{"n" => 2}}
  end

  test "RowsGoOn, WorkEnds: a slow read holds up no row, and ends with its time or a cut" do
    me = self()

    slow = fn _ ->
      send(me, {:works, self()})
      receive do: (:never -> {:ok, %{}})
    end

    pair = up(pair(%{"rule" => slow}))
    there = part(:there)

    for how <- [:time, :cut] do
      asked = ask(pair, "rule")
      asks!(pair)
      assert_receive {:works, work}, scaled(5_000)
      monitor = Process.monitor(work)

      {:ok, [n]} = Link.write(pair.link, [row("start")])
      carry_all(pair)
      assert status(pair, :node).taken == n

      if how == :cut do
        connect(pair)
      else
        [{task, %{timer: timer}}] = Map.to_list(state_of(there).work)
        send(there, {:timeout, timer, {:work, task}})
        due(pair)
      end

      assert_receive {:DOWN, ^monitor, _, _, :killed}, scaled(5_000)
      assert {:unknown, _} = answer(asked)
      settle(pair)
    end
  end

  defp part(id) do
    {:ok, sup} = ExUnit.fetch_test_supervisor()
    {_, pid, _, _} = List.keyfind(Supervisor.which_children(sup), id, 0)
    pid
  end

  test "a side that names no reads is asked none, and an unknown field cuts no link" do
    pair = start(@never)
    pair = Map.put(pair, :reads, reads(pair, :here, link: pair.node, asks: @asks))
    waits = ask(pair, "rule")
    :ok = Link.Node.connect(pair.node, self())
    %{node: id} = status(pair, :node)

    hello = %{v: 1, commit: "c0", node: id, era: 1, applied: 0, state: "up"}
    bring(pair, Wire.encode({:hello, hello}))
    assert state(pair, :node) == :up
    assert answer(waits) == {:refused, :unknown_read}
    assert answer(ask(pair, "rule")) == {:refused, :unknown_read}

    # What an older side gets from a newer one: a field that it does not know.
    :ok = Link.Node.connect(pair.node, self())
    bring(pair, Wire.encode({:hello, Map.put(hello, :of_a_later_release, ["x"])}))
    assert state(pair, :node) == :up
  end

  test "a read that fails, or is too long, says so and none of what it held" do
    fails = fn _ -> raise "a secret" end
    long = fn _ -> {:refused, %{text: String.duplicate("x", Reads.longest())}} end
    pair = up(pair(%{"rule" => fails, "file" => long}))

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        asked = ask(pair, "rule", %{"text" => "a secret"})
        asks!(pair)
        bring(pair, answered(pair))
        assert answer(asked) == {:refused, {:said, %{"read" => "failed"}}}
      end)

    refute log =~ "a secret"

    asked = ask(pair, "file")
    asks!(pair)
    bring(pair, answered(pair))
    assert {:refused, {:said, %{"read" => "too_large", "bound" => bound}}} = answer(asked)
    assert bound == Reads.longest()

    of = %{"text" => String.duplicate("x", Reads.longest())}
    assert {:refused, {:too_large, _, ^bound}} = Reads.ask(pair.reads, "rule", of, @long)
    assert Reads.ask(pair.reads, "screen", %{}, @long) == {:refused, :unknown_read}
  end

  test "a crash says none of what it held" do
    pair = up(pair())
    ask(pair, "rule", %{"text" => "a secret"})
    :sys.replace_state(pair.reads, &%{&1 | open: nil}, scaled(5_000))

    log =
      crash(pair.reads, fn ->
        :gen_server.send_request(pair.reads, {:ask, "rule", %{"text" => "a secret"}, @long})
      end)

    refute log =~ "a secret"
  end
end
