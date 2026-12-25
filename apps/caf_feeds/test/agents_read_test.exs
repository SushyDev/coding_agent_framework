defmodule CodingAgentFramework.Feeds.AgentsReadTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Delegates, Sessions, Store, TestHost, TestPlan}
  alias CodingAgentFramework.Feeds.Agents

  doctest Agents

  setup do
    path = Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")
    {:ok, agents} = Sessions.Table.open(path)
    {:ok, delegates} = Delegates.Table.open(path)
    %{path: path, agents: agents, delegates: delegates}
  end

  defp agent(ctx, name, project, role \\ "delegate"),
    do:
      Sessions.Table.starting(ctx.agents, %{
        host: "h",
        name: name,
        socket: name,
        role: role,
        project: project
      })

  defp delegate(ctx, name) do
    start = %{
      host: "h",
      name: name,
      branch: "unit/x",
      model: "opus",
      brief_uuid: "b",
      deadline: 1
    }

    Delegates.Table.starting(ctx.delegates, start)
  end

  defp entries({:ok, %{entries: entries}}), do: Map.new(entries, &{&1.key, &1})

  defp read(ctx, position), do: entries(Agents.read(ctx.path, "h", position))

  test "a snapshot holds every agent and delegate row of the host, with the clock", ctx do
    agent(ctx, "app-one", "app")
    id = delegate(ctx, "app-one")
    Sessions.Table.starting(ctx.agents, %{host: "other", name: "x", socket: "x"})

    assert {:ok, %{version: 3, born: born, entries: entries}} = Agents.snapshot(ctx.path, "h")
    assert is_binary(born)
    by_key = Map.new(entries, &{&1.key, &1})
    assert Map.keys(by_key) |> Enum.sort() == [{:agent, "app-one"}, {:delegate, id}]
    assert %{version: 1, project: "app", agent: "app-one"} = by_key[{:agent, "app-one"}]
    assert %{version: 2, project: "app", agent: "app-one"} = by_key[{:delegate, id}]
    refute Map.has_key?(by_key[{:delegate, id}].row, :start)
  end

  test "a delegate takes its agent row's newer version, so a project change moves both", ctx do
    id_agent = agent(ctx, "app-one", "app")
    id = delegate(ctx, "app-one")
    :ok = Sessions.Table.update(ctx.agents, id_agent, project: "web")

    entries = read(ctx, 2)
    assert Map.keys(entries) |> Enum.sort() == [{:agent, "app-one"}, {:delegate, id}]
    assert %{version: 3, project: "web"} = entries[{:agent, "app-one"}]
    assert %{version: 3, project: "web"} = entries[{:delegate, id}]
    assert read(ctx, 3) == %{}
  end

  # F-900: a wake read every agent and delegate of the host to find the few that changed.
  test "a wake finds the rows past a version by the index on it", ctx do
    agent(ctx, "app-one", "app")
    delegate(ctx, "app-one")

    read = fn -> Agents.read_in(ctx.agents, "h", 1) end
    plans = TestPlan.plans(Store, ctx.agents, read)
    [agents] = Enum.filter(plans, &(&1 =~ "agents" and not (&1 =~ "delegates")))
    [delegates] = Enum.filter(plans, &(&1 =~ "delegates"))

    assert agents == "SEARCH agents USING INDEX agents_version (host=? AND version>?)"
    assert delegates =~ "INDEX delegates_version (host=? AND version>?)"
    assert delegates =~ "INDEX agents_version (host=? AND version>?)"
    refute Enum.any?(plans, &(&1 =~ "SCAN agents" or &1 =~ "SCAN delegates"))
  end

  test "a delegate whose agent row is not written is in no scope but :all, until it comes", ctx do
    id = delegate(ctx, "app-one")
    assert %{version: 1, project: nil, agent: nil} = entry = read(ctx, 0)[{:delegate, id}]
    assert Agents.in_scope?(entry, :all)
    refute Agents.in_scope?(entry, {:agent, "app-one"})

    agent(ctx, "app-one", "app")
    assert %{version: 2, project: "app", agent: "app-one"} = read(ctx, 1)[{:delegate, id}]
  end

  test "an older delegate row of a name used again is not under the new run's project", ctx do
    agent(ctx, "app-one", "app")
    old = delegate(ctx, "app-one")
    assert %{project: "app"} = read(ctx, -1)[{:delegate, old}]

    new = delegate(ctx, "app-one")
    agent(ctx, "app-one", "web")
    entries = read(ctx, 2)
    assert %{project: nil, agent: nil, version: 4} = entries[{:delegate, old}]
    assert %{project: "web", agent: "app-one", version: 4} = entries[{:delegate, new}]

    # A name a main took is no delegate's agent.
    agent(ctx, "app-one", "web", "main")
    assert %{project: nil} = read(ctx, 4)[{:delegate, new}]
  end

  test "the read of both tables and the clock is one read transaction", ctx do
    agent(ctx, "app-one", "app")

    {:ok, {first, second}} =
      Store.snapshot(ctx.path, fn db, _tables ->
        first = Agents.read_in(db, "h", -1)
        agent(ctx, "app-two", "app")
        {first, Agents.read_in(db, "h", -1)}
      end)

    assert first == second
    assert %{version: 1, entries: [_]} = first
    assert %{version: 2} = Agents.snapshot(ctx.path, "h") |> elem(1)
  end

  test "a scope's net change: what enters is an upsert, what leaves is a delete :left_scope" do
    a = %{key: {:agent, "a"}, version: 5, project: "web", agent: "a", row: %{name: "a"}}
    d = %{key: {:delegate, 7}, version: 5, project: nil, agent: nil, row: %{name: "a"}}
    other = %{key: {:agent, "b"}, version: 5, project: "app", agent: "b", row: %{name: "b"}}
    known = MapSet.new([{:agent, "b"}, {:delegate, 7}])

    assert Agents.net([a, d, other], {:project, "web"}, MapSet.new()) ==
             {[{{:agent, "a"}, 5, %{name: "a"}}], [], MapSet.new([{:agent, "a"}])}

    assert {[{{:agent, "b"}, 5, %{name: "b"}}], [{{:delegate, 7}, 5, :left_scope}], known} =
             Agents.net([a, d, other], {:project, "app"}, known)

    assert known == MapSet.new([{:agent, "b"}])
  end
end
