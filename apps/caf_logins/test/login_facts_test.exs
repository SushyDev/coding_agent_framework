defmodule CodingAgentFramework.LoginFactsTest do
  # The two ends of a host's logins (F-891, unit 3), with no link between them: `Facts` over a
  # node's store, its `write:` a transaction there, and `Hosts` over the instance's.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Logins.{Facts, Hosts, Table}
  alias CodingAgentFramework.Store

  setup do
    {:ok, node} = Table.open(Path.join(test_dir(), "node.db"))
    {:ok, instance} = Table.open(Path.join(test_dir(), "caf.db"))
    %{node: node, instance: instance}
  end

  defp out(at), do: %{state: "logged_out", checked_at: at, refused_at: at}

  defp changed(db, accounts \\ ~w(work home)),
    do: Store.transaction(db, fn -> Facts.changed(db, accounts) end)

  # Of a node whose accounts were told.
  defp named(c) do
    [%{kind: "accounts"}] = changed(c.node)
    :ok
  end

  defp fact(n, body), do: %{kind: "login", n: n, body: body}
  defp login(state, more \\ %{}), do: Map.merge(%{"account" => "work", "state" => state}, more)

  test "each login is told once, and again only when it changed", c do
    named(c)
    assert changed(c.node) == []
    Table.put(c.node, "work", out(1_000))
    Table.put(c.node, "home", %{state: "logged_in", checked_at: 1_000})

    assert [%{body: %{"account" => "home"}}, %{body: work, kind: "login", agent: ""}] =
             changed(c.node)

    assert %{"account" => "work", "state" => "logged_out", "refused_at" => 1_000} = work
    assert changed(c.node) == []

    # A later check that says the same is no change.
    Table.put(c.node, "work", %{state: "logged_out", checked_at: 9_000})
    assert changed(c.node) == []
    Table.put(c.node, "work", %{state: "logged_in", checked_at: 9_500, refused_at: nil})
    assert [%{body: %{"state" => "logged_in", "refused_at" => nil}}] = changed(c.node)
  end

  test "facts that were not stored are told again", c do
    Table.put(c.node, "work", out(1_000))

    assert_raise RuntimeError, fn ->
      Store.transaction(c.node, fn ->
        [_, _] = Facts.changed(c.node, ["work"])
        raise "the store's write failed"
      end)
    end

    assert [%{kind: "accounts"}, %{kind: "login"}] = changed(c.node, ["work"])
  end

  test "the accounts are told first, and again only when they differ", c do
    for a <- ~w(work home), do: Table.put(c.node, a, out(1_000))
    kinds = &for(f <- changed(c.node, &1), do: {f.kind, f.body["accounts"] || f.body["account"]})
    both = {"accounts", ~w(home work)}
    assert kinds.(~w(work home)) == [both, {"login", "home"}, {"login", "work"}]
    assert kinds.(~w(home work)) == []

    # The login of an account that went is not told, and one that came back is told anew.
    Table.put(c.node, "home", out(2_000))
    assert kinds.(~w(work)) == [{"accounts", ~w(work)}]
    # As it was last told: only what the node forgot makes it news.
    Table.put(c.node, "home", out(1_000))
    assert kinds.(~w(work home)) == [both, {"login", "home"}]
  end

  test "what a check printed stays on its host", c do
    Table.put(c.node, "work", %{state: "unknown", problem: "printed-this", checked_at: 1})
    Table.put(c.node, "home", Map.put(out(1), :problem, "expired") |> Map.put(:state, "lost"))
    [_names, home, work] = changed(c.node)
    assert home.body["problem"] == "expired"
    refute inspect(work) =~ "printed-this"
  end

  @tag :capture_log
  test "it tells at its start and at a cue, and tries again when the store refuses", c do
    me = self()
    {:ok, answers} = Agent.start_link(fn -> [{:refused, {:sqlite, :busy}}] end)

    write = fn fun ->
      case Agent.get_and_update(answers, &Enum.split(&1, 1)) do
        [no] ->
          send(me, no)
          no

        [] ->
          facts = Store.transaction(c.node, fn -> fun.(c.node) end)
          send(me, {:told, for(f <- facts, do: f.body["state"])})
          {:ok, Enum.to_list(1..length(facts)//1)}
      end
    end

    Table.put(c.node, "work", out(1_000))
    facts = start_supervised!({Facts, accounts: ["work"], write: write, again_after: 10})
    assert_receive {:refused, _}
    # The names of the accounts have no state.
    assert_receive {:told, [nil, "logged_out"]}

    Table.put(c.node, "work", %{state: "logged_in", checked_at: 2, refused_at: nil})
    Facts.cue(facts, %{topic: "logins:mac"})
    assert_receive {:told, ["logged_in"]}
  end

  test "each login is checked once, when the link is first up", c do
    me = self()
    write = fn fun -> {:ok, Store.transaction(c.node, fn -> fun.(c.node) end)} end
    check = &send(me, {:checked, &1})
    given = [accounts: ~w(work home), write: write, check: check]
    facts = start_supervised!({Facts, given})
    :sys.get_state(facts)
    refute_received {:checked, _}

    for _ <- 1..2, do: Facts.up(facts)
    assert_receive {:checked, "work"}
    assert_receive {:checked, "home"}
    :sys.get_state(facts)
    refute_received {:checked, _}

    # Started again under a link that is up, it hears of no new one.
    stop_supervised!(Facts)
    start_supervised!({Facts, given ++ [up?: fn -> true end]})
    assert_receive {:checked, "work"}
    assert_receive {:checked, "home"}
  end

  test "a host's rows go with its accounts, and with the host", c do
    db = c.instance

    for host <- ~w(mac pi), a <- ~w(work home) do
      body = %{login("logged_out", %{"refused_at" => 1}) | "account" => a}
      {:ok, [], [_]} = Hosts.apply_fact(db, "ws", host, fact(1, body))
    end

    :ok = Table.put_loan(db, %{host: "mac", account: "home"}, n: 7)
    names = &%{kind: "accounts", n: 2, body: %{"accounts" => &1}}
    say = &Hosts.apply_fact(db, "ws", "mac", names.(&1))
    assert say.(~w(work spare)) == {:ok, [], [%{topic: "logins:mac"}]}
    assert say.(~w(work spare)) == {:ok, [], []}
    assert say.([1]) == {:refused, :bad_login}
    assert Hosts.apply_fact(db, "ws", "ws", names.([])) == {:refused, {:own_host, "ws"}}

    assert Enum.sort(Map.keys(Hosts.rows(db))) == [
             {"mac", "work"},
             {"pi", "home"},
             {"pi", "work"}
           ]

    assert Hosts.keep(db, ["pi"]) == :ok
    assert Enum.sort(Map.keys(Hosts.rows(db))) == [{"pi", "home"}, {"pi", "work"}]
    # The number of a send never goes back, whoever goes.
    assert %{n: 7} = Table.loan(db, %{host: "mac", account: "home"})
  end

  test "two hosts that lose one account are two rows, the instance's own a third", c do
    Table.put(c.instance, "work", out(500))
    body = login("logged_out", %{"refused_at" => 1_000})

    for host <- ["mac", "pi"] do
      cue = %{topic: "logins:#{host}"}
      assert {:ok, [], [^cue]} = Hosts.apply_fact(c.instance, "ws", host, fact(1, body))
    end

    assert [%{host: "mac"}, %{host: "pi"}] = Hosts.refused(c.instance)
    assert [%{account: "work", refused_at: 500}] = Table.refused(c.instance)

    # One host's login found again leaves the other's.
    {:ok, [], [_]} = Hosts.apply_fact(c.instance, "ws", "mac", fact(2, login("logged_in")))
    assert [%{host: "pi"}] = Hosts.refused(c.instance)
  end

  test "a fact older than its row, by the link's numbers, changes nothing", c do
    say = &Hosts.apply_fact(c.instance, "ws", "mac", fact(&1, &2))
    out = login("logged_out", %{"refused_at" => 9_000})
    assert {:ok, [], [_]} = say.(7, login("logged_in"))
    # Its time is later, and its number is not.
    assert {:ok, [], []} = say.(6, out)
    assert {:ok, [], []} = say.(7, out)
    assert %{{"mac", "work"} => %{state: "logged_in", n: 7}} = Hosts.rows(c.instance)

    # A new store on the node numbers from 1 again. The other host's rows keep their numbers.
    {:ok, [], [_]} = Hosts.apply_fact(c.instance, "ws", "pi", fact(7, login("logged_in")))
    assert Hosts.lost(c.instance, "mac") == {:ok, [], []}
    assert {:ok, [], [_]} = say.(1, out)

    assert %{{"mac", "work"} => %{state: "logged_out"}, {"pi", "work"} => %{n: 7}} =
             Hosts.rows(c.instance)
  end

  test "a login whose fact was passed over is unknown until the next one", c do
    for {host, account} <- [{"mac", "work"}, {"mac", "home"}, {"pi", "work"}] do
      body = login("logged_out", %{"account" => account, "refused_at" => 500})
      {:ok, [], [_]} = Hosts.apply_fact(c.instance, "ws", host, fact(1, body))
    end

    states = fn -> Map.new(Hosts.rows(c.instance), fn {at, row} -> {at, row.state} end) end
    cue = %{topic: "logins:mac"}

    now = %{"work" => "unknown", "home" => "logged_out"}

    assert Hosts.passed(c.instance, "mac", fact(2, login("asleep"))) ==
             {:ok, [], [cue], %{logins: now}}

    assert states.() == %{
             {"mac", "work"} => "unknown",
             {"mac", "home"} => "logged_out",
             {"pi", "work"} => "logged_out"
           }

    # Its prompt stays, and a person who logs in there makes the node tell it again.
    assert {"mac", "work"} in for(r <- Hosts.refused(c.instance), do: {r.host, r.account})
    {:ok, [], [_]} = Hosts.apply_fact(c.instance, "ws", "mac", fact(3, login("logged_in")))
    assert %{{"mac", "work"} => "logged_in"} = states.()

    # It names no account, so it may have been of any login of its host.
    assert {:ok, [], [^cue], _} = Hosts.passed(c.instance, "mac", fact(4, %{"account" => 7}))

    assert %{{"mac", "work"} => "unknown", {"mac", "home"} => "unknown"} = states.()
    assert %{{"pi", "work"} => "logged_out"} = states.()

    new = login("asleep", %{"account" => "new"})
    assert {:ok, [], [], _} = Hosts.passed(c.instance, "mac", fact(5, new))

    # The names of the accounts say nothing of a login's state.
    names = %{kind: "accounts", n: 6, body: %{"accounts" => "work"}}
    assert {:ok, [], [], _} = Hosts.passed(c.instance, "pi", names)
    assert %{{"pi", "work"} => "logged_out"} = states.()
  end

  test "a fact that names the instance's own host, or is out of shape, is refused", c do
    refused = &Hosts.apply_fact(c.instance, "ws", &1, &2)
    assert refused.("ws", fact(1, login("logged_in"))) == {:refused, {:own_host, "ws"}}

    for bad <- [
          login("asleep"),
          # A refusal with no time would be a row no prompt shows.
          login("logged_out"),
          login("logged_in", %{"expires_at" => "soon"}),
          %{"state" => "logged_in"}
        ],
        do: assert(refused.("mac", fact(1, bad)) == {:refused, :bad_login})

    assert refused.("mac", %{kind: "gone", n: 1, body: %{}}) == {:refused, :bad_login}
    assert Hosts.rows(c.instance) == %{}
  end
end
