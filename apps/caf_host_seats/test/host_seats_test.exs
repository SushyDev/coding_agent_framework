defmodule CodingAgentFramework.HostSeatsTest do
  # Each test is named for the HostSeat.tla step or invariant that it checks.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{HostSeats, Store}
  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.Sessions.{Hosts, Orders}

  @base String.duplicate("a", 40)
  @at %{cap: 1, node: "c1", commit: "c1"}

  setup do
    path = Path.join(test_dir(), "seats.db")
    {:ok, db} = HostSeats.open(path)
    %{db: db, path: path}
  end

  defp want(agent, more \\ []) do
    work = %{
      "account" => "work",
      "model" => "opus",
      "permission_mode" => "auto",
      "viewer" => [200, 50],
      "first" => %{"uuid" => "m-" <> agent, "text" => "The brief."}
    }

    ask = %{project: "app", agent: agent, branch: "fix/" <> agent, host: "mac", base: @base}
    Map.merge(Map.merge(ask, %{parent: "main", work: work}), Map.new(more))
  end

  defp ask(db, want, opts \\ []) do
    none = [cap: 9, taken: fn _, _ -> false end, holding: fn _, _ -> [] end]
    HostSeats.ask(db, want, Keyword.merge(none, opts))
  end

  defp asked(db, agent, more \\ []) do
    {:ok, row} = ask(db, want(agent, more))
    row.id
  end

  # As `Link.write/2` runs its function.
  defp write(db, fun) do
    Store.transaction(db, fn -> {:ok, fun.(db)} end)
  catch
    refused -> refused
  end

  defp order(db, id, at \\ @at), do: write(db, &HostSeats.order(&1, id, at))
  defp stop(db, id, how \\ :now), do: write(db, &HostSeats.stop(&1, id, how))

  test "Ask: a start waits, without a seat, and holds its branch", %{db: db} do
    {:ok, row} = ask(db, want("a"))
    assert %{state: "waiting", reason: "new", seat: false, fence: 1, host: "mac"} = row
    refute Map.has_key?(row, :body)
    assert %{id: id, agent: "a"} = Starts.holder(db, "app", "fix/a")
    assert id == row.id
    assert {:refused, {:held, %{agent: "a"}}} = ask(db, want("b", branch: "fix/a", host: "box"))
    assert [%{agent: "a"}] = HostSeats.open_on(db, "mac")
    assert HostSeats.open_on(db, "box") == []
  end

  test "a name is one agent's over all hosts, this one too", %{db: db} do
    id = asked(db, "a")
    again = want("a", branch: "fix/two", host: "box")
    assert ask(db, again) == {:refused, {:taken, "mac"}}
    assert ask(db, want("b"), taken: fn _, "b" -> true end) == {:refused, {:taken, :here}}
    # What is refused holds no branch.
    assert Starts.holder(db, "app", "fix/two") == nil
    assert Starts.holder(db, "app", "fix/b") == nil
    assert {:ok, []} = stop(db, id)
    assert {:ok, %{fence: 2}} = ask(db, again)
  end

  test "a parent's cap counts its agents on every host, this one too", %{db: db} do
    {:ok, [_]} = order(db, asked(db, "a"))
    asked(db, "b", host: "box")
    asked(db, "other", parent: "another")
    here = fn _, "main" -> [{"c", :active}] end
    why = [%{name: "a", why: :active}, %{name: "b", why: :waiting}, %{name: "c", why: :active}]
    assert ask(db, want("d"), cap: 3, holding: here) == {:refused, {:cap, 3, why}}
    assert {:ok, _} = ask(db, want("d"), cap: 4, holding: here)
  end

  test "a start that no node could read never waits", %{db: db} do
    bad = Map.delete(want("a").work, "account")
    assert ask(db, want("a", work: bad)) == {:refused, {:bad, "account"}}
    assert HostSeats.open_on(db, "mac") == []
  end

  test "Grant: the seat and the order are one step, and the order is one a node reads", %{db: db} do
    id = asked(db, "a")
    assert {:ok, [order]} = order(db, id)
    assert %{agent: "a", kind: "start", fence: 1} = order
    assert {:ok, {:start, start}} = Orders.read(order)
    assert %{commit: "c1", start_id: ^id, account: "work", permission_mode: "auto"} = start
    assert %{state: "ordered", seat: true, reason: nil, since: nil} = HostSeats.get(db, id)
    assert %{fence: 1} = Hosts.agent(db, "mac", "a")
    assert order(db, id) == {:refused, {:state, "ordered"}}

    # Its transaction did not go through: neither did the seat.
    two = asked(db, "b", host: "box")

    fun = fn db ->
      HostSeats.order(db, two, @at)
      throw({:refused, :cut})
    end

    assert write(db, fun) == {:refused, :cut}
    assert %{state: "waiting", seat: false} = HostSeats.get(db, two)
  end

  test "CapHolds: two that ask at once never both take the last seat", %{db: db, path: path} do
    ids = for name <- ~w(a b c), do: asked(db, name)

    answers =
      ids
      |> Enum.map(fn id ->
        Task.async(fn ->
          {:ok, own} = HostSeats.open(path)
          order(own, id, %{@at | cap: 2})
        end)
      end)
      |> Task.await_many(scaled(10_000))

    assert [{:refused, {:waits, {:cap, 2, seated}}}] = Enum.reject(answers, &match?({:ok, _}, &1))
    assert length(seated) == 2
    # Each host has its own cap.
    assert {:ok, [_]} = order(db, asked(db, "d", host: "box"))
  end

  test "a node that runs another commit, or is not heard, gets no order", %{db: db} do
    id = asked(db, "a")
    assert {:refused, {:waits, why}} = order(db, id, %{@at | node: "c0"})
    assert {:ok, %{reason: ~s(["commit","c0"]), since: since}} = HostSeats.waits(db, id, why)
    # The same reason again keeps the time.
    assert {:ok, %{since: ^since}} = HostSeats.waits(db, id, why)
    assert {:refused, {:waits, {:commit, nil}}} = order(db, id, %{@at | node: nil})
    assert {:ok, [_]} = order(db, id)
    assert HostSeats.waits(db, id, :quiet) == {:refused, {:state, "ordered"}}
  end

  test "Stop: a start that waits is over; one that was ordered keeps its seat", %{db: db} do
    id = asked(db, "a")
    assert stop(db, id) == {:ok, []}
    assert %{state: "over", seat: false} = HostSeats.get(db, id)
    assert order(db, id) == {:refused, {:state, "over"}}

    two = asked(db, "b")
    {:ok, [_]} = order(db, two)
    assert {:ok, [%{kind: "end", fence: 1} = soft]} = stop(db, two, :after_messages)
    assert {:ok, {:end, :after_messages}} = Orders.read(soft)
    assert stop(db, two, :after_messages) == {:ok, []}
    assert {:ok, [hard]} = stop(db, two, :now)
    assert {:ok, {:end, :now}} = Orders.read(hard)
    assert stop(db, two, :now) == {:ok, []}
    assert stop(db, two, :after_messages) == {:ok, []}
    assert %{state: "ordered", seat: true, ending: "now"} = HostSeats.get(db, two)
    assert stop(db, 99) == {:refused, {:no_start, 99}}
  end

  test "home: the newest start says where an agent is, with its fence", %{db: db} do
    assert HostSeats.home(db, "a") == :here
    id = asked(db, "a")
    assert HostSeats.home(db, "a") == {:unknown, :starting}
    {:ok, [_]} = order(db, id)
    assert HostSeats.home(db, "a") == {:host, "mac", 1}

    # A fence that moved in the host's row alone is not given twice.
    :ok = Hosts.fence(db, "mac", "b", 5)
    assert {:ok, %{fence: 6}} = ask(db, want("b", host: "box"))
    {:ok, []} = stop(db, HostSeats.get(db, id + 1).id)
    assert HostSeats.home(db, "b") == {:host, "box", 6}
  end
end
