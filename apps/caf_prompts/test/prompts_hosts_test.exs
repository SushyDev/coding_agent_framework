defmodule CodingAgentFramework.Prompts.HostsTest do
  @moduledoc """
  The instance's half of what agents on other hosts ask of a person (F-891, unit 9). The test plays the
  link: it applies each fact as the link does. The table is a real file, read by a real inbox.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Prompts.Hosts
  alias CodingAgentFramework.{Sessions, Store}

  doctest CodingAgentFramework.Prompts.Hosts

  @cue %{topic: "host_prompts:mac"}
  @day 86_400_000

  setup do
    path = Path.join(test_dir(), "caf.db")
    {:ok, _} = Sessions.Hosts.open(path)
    {:ok, db} = Hosts.open(path)
    {:ok, db: db}
  end

  defp fact(kind, body, more \\ %{}),
    do: Map.merge(%{n: 1, agent: "app-fix", kind: kind, fence: 1, age: 0, body: body}, more)

  defp asked(id, more \\ %{}) do
    body = %{"request" => id, "tool" => "Bash", "input" => ~s({"command":"ls"}), "cut" => false}
    fact("asked", body, more)
  end

  defp over(id), do: fact("over", %{"request" => id})

  # The id of the row that a request got.
  defp ask(c, id, more \\ %{}) do
    assert Hosts.apply_fact(c.db, "mac", asked(id, more)) == {:ok, [], [@cue]}
    List.last(Hosts.shown(c.db)).id
  end

  # The order of a start, which gives the agent its fence here.
  defp start(c) do
    body = %{"commit" => "c1", "start_id" => 7, "account" => "work", "project" => "app"}
    body = Map.merge(body, %{"branch" => "app/fix", "head" => String.duplicate("a", 40)})
    order = %{agent: "app-fix", kind: "start", fence: 1, body: body}
    [_] = Sessions.Hosts.orders(c.db, "mac", [order])
  end

  test "a request is open until it is over, and one told again or over with no row changes nothing",
       c do
    id = ask(c, "r1", %{age: 5_000})

    assert [%{id: ^id, state: "open", tool: "Bash", cut: false, settled_at: nil}] =
             Hosts.shown(c.db)

    assert Hosts.apply_fact(c.db, "mac", asked("r1")) == {:ok, [], []}

    # The `asked` of this one was lost, or a person passed over it.
    assert Hosts.apply_fact(c.db, "mac", over("r0")) == {:ok, [], []}
    assert Hosts.apply_fact(c.db, "mac", over("r1")) == {:ok, [], [@cue]}
    assert Hosts.shown(c.db) == []
    assert Hosts.decide(c.db, id, :allow, "sam") == []

    assert Hosts.apply_fact(c.db, "mac", asked("r1")) == {:ok, [], []}
    assert Hosts.shown(c.db) == []
    assert %{state: "closed"} = Hosts.get(c.db, id)
  end

  test "an answer is one order without the input, and its outcome is the row's", c do
    for {word, state} <- [{"done", "answered"}, {"refused", "stale"}, {"unknown", "unknown"}] do
      id = ask(c, word)
      assert [order] = Hosts.decide(c.db, id, {:deny, "No."}, "sam")
      assert %{agent: "app-fix", kind: "decide", fence: 1} = order
      assert order.body == %{"request" => word, "deny" => "No.", "by" => "sam"}
      assert Hosts.decide(c.db, id, :allow, "kim") == []

      # The request ended there while the answer was on the way: the outcome says which came first.
      assert Hosts.apply_fact(c.db, "mac", over(word)) == {:ok, [], []}
      assert %{state: "answering"} = Hosts.get(c.db, id)

      assert Hosts.settle(c.db, "mac", order, word) == {:ok, [], [@cue]}
      assert Hosts.settle(c.db, "mac", order, "done") == {:ok, [], []}
      assert %{state: ^state} = Hosts.get(c.db, id)
    end

    assert ["stale", "unknown"] = for(row <- Hosts.shown(c.db), do: row.state)
  end

  test "a request of an agent that was given up is not shown and takes no answer", c do
    start(c)
    id = ask(c, "r1")
    Sessions.Hosts.fence(c.db, "mac", "app-fix", 2)
    assert %{fence: 2} = Sessions.Hosts.agent(c.db, "mac", "app-fix")
    assert Hosts.shown(c.db) == []
    assert Hosts.decide(c.db, id, :allow, "sam") == []
    assert %{state: "open"} = Hosts.get(c.db, id)

    # The next request of any agent there closes it, and one of the run that goes on stays.
    now = ask(c, "r2", %{fence: 2})
    assert %{state: "closed", settled_at: at} = Hosts.get(c.db, id)
    assert is_integer(at)
    ask(c, "r3", %{fence: 2})
    assert %{state: "open"} = Hosts.get(c.db, now)
  end

  test "with the node's store lost or the host removed, no request waits and an answer is unknown",
       c do
    [open, answered] = for id <- ["r1", "r2"], do: ask(c, id)
    [_] = Hosts.decide(c.db, answered, :allow, "sam")
    {:ok, [], [_]} = Hosts.apply_fact(c.db, "pi", asked("r1"))
    assert Hosts.gone(c.db, "mac") == [@cue]
    assert Hosts.gone(c.db, "mac") == []
    assert %{state: "closed"} = Hosts.get(c.db, open)
    assert [%{id: ^answered, state: "unknown"}, %{host: "pi", state: "open"}] = Hosts.shown(c.db)
  end

  test "a request that a person passed over keeps its row, with what can be read of it", c do
    secret = "TOKEN=s3cret"
    bad = fact("asked", %{"request" => "r1", "tool" => 7, "input" => %{"command" => secret}})
    assert Hosts.apply_fact(c.db, "mac", bad) == {:refused, {:bad_fact, "asked"}}
    assert Hosts.apply_fact(c.db, "mac", fact("over", %{})) == {:refused, {:bad_fact, "over"}}

    assert Hosts.passed(c.db, "mac", bad) == {:ok, [], [@cue], %{prompt: "open"}}

    assert Hosts.passed(c.db, "mac", fact("asked", %{})) ==
             {:ok, [], [@cue], %{prompt: "unknown"}}

    assert Hosts.passed(c.db, "mac", fact("over", %{})) == {:ok, [], [], %{prompt: nil}}

    assert [%{state: "open", tool: nil, input: nil, cut: true} = row, %{state: "unknown"} = lost] =
             Hosts.shown(c.db)

    # What it can't answer takes no answer. The other does.
    assert Hosts.decide(c.db, lost.id, {:deny, "No."}, "sam") == []
    assert [%{body: %{"request" => "r1"}}] = Hosts.decide(c.db, row.id, {:deny, "No."}, "sam")
  end

  defp grant(call, more \\ %{}) do
    body = %{
      "grant" => 1,
      "account" => "work",
      "session" => "s1",
      "call" => call,
      "tool" => "Bash"
    }

    fact = %{n: 1, agent: "app-fix", kind: "allow_unknown", fence: 0, age: 0, body: body}
    Map.merge(fact, more)
  end

  test "an unknown allow is one row for each call, told by any host, with or without an agent",
       c do
    before = System.system_time(:millisecond)
    assert Hosts.apply_fact(c.db, "mac", grant("toolu_1", %{age: 60_000})) == {:ok, [], [@cue]}
    assert {:ok, [], [_]} = Hosts.apply_fact(c.db, "pi", grant("toolu_1"))
    # A new store of the node numbers its grants from 1 again: another call is another row.
    assert {:ok, [], [_]} = Hosts.apply_fact(c.db, "mac", grant("toolu_2", %{agent: ""}))

    assert [%{host: "mac", agent: "app-fix"} = first, %{host: "pi"}, %{agent: ""}] =
             Hosts.shown(c.db)

    # When it was, by the node's own clock.
    assert_in_delta first.opened_at, before - 60_000, 30_000
  end

  test "a fact told again makes no second row, and brings no row back", c do
    assert {:ok, [], [_]} = Hosts.apply_fact(c.db, "mac", grant("toolu_1"))
    assert Hosts.apply_fact(c.db, "mac", grant("toolu_1")) == {:ok, [], []}
    assert [_] = Hosts.shown(c.db)
  end

  test "a row goes 30 days after it was over, and its id is never another's", c do
    {:ok, [], [_]} = Hosts.apply_fact(c.db, "mac", grant("toolu_1"))
    [%{id: id}] = Hosts.shown(c.db)
    age = &Store.query(c.db, "UPDATE host_prompts SET settled_at = settled_at - ?1", [&1])

    age.(29 * @day)
    {:ok, [], [_]} = Hosts.apply_fact(c.db, "mac", grant("toolu_2"))
    assert [%{id: ^id}, _] = Hosts.shown(c.db)

    age.(2 * @day)
    {:ok, [], [_]} = Hosts.apply_fact(c.db, "mac", grant("toolu_3"))
    assert [%{id: second}, %{id: third}] = Hosts.shown(c.db)
    assert id < second and second < third
    assert Hosts.get(c.db, id) == nil
  end

  test "a fact out of shape is refused by its kind alone, and has a row once it is passed over",
       c do
    secret = %{"call" => 7, "tool" => %{"command" => "TOKEN=s3cret"}}

    for bad <- [%{}, secret] do
      assert Hosts.apply_fact(c.db, "mac", grant("x", %{body: bad})) ==
               {:refused, {:bad_fact, "allow_unknown"}}
    end

    assert Hosts.shown(c.db) == []

    assert Hosts.passed(c.db, "mac", grant("x", %{body: secret})) ==
             {:ok, [], [@cue], %{prompt: "unknown"}}

    assert [%{agent: "app-fix", tool: nil, state: "unknown"}] = Hosts.shown(c.db)
  end
end
