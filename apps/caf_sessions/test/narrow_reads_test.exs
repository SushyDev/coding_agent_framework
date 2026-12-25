defmodule CodingAgentFramework.Sessions.NarrowReadsTest do
  @moduledoc """
  The reads that take only the rows they need (F-905): over random rows each gives what the read
  of every row gave, and SQLite answers each by the index named here.
  """
  # Not async: `TestPlan` traces `Store`, which one test of a VM does at a time.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{Store, TestHost, TestPlan}
  alias CodingAgentFramework.Sessions.{Agents, Table}

  @hosts ~w(ws far)
  @names for n <- 1..60, do: "a#{n}"

  setup do
    path = Path.join(TestHost.test_dir(), "caf.db")
    {:ok, db} = Table.open(path)

    Store.transaction(db, fn ->
      for host <- @hosts,
          name <- Enum.shuffle(@names),
          :rand.uniform(4) > 1,
          do: row(db, host, name)
    end)

    {:ok, agents} = Agents.open(path, "ws")
    %{db: db, path: path, agents: agents}
  end

  # Few pids, sessions and directories, so rows share them; each may be NULL.
  defp row(db, host, name) do
    pid = Enum.random([nil | Enum.to_list(1..20)])

    Store.insert(db, "agents",
      host: host,
      name: name,
      kind: Enum.random(~w(main delegate)),
      role: Enum.random([nil, "parent", "delegate"]),
      socket: name,
      project: Enum.random([nil, "app"]),
      cwd: Enum.random([nil, "/w", "/trees/app/#{name}"]),
      status: Enum.random(Table.statuses()),
      pid: pid,
      proc_start: pid && Enum.random([nil, "start-#{pid}"]),
      started_at: 1,
      updated_at: 1
    )
  end

  test "first/3 is the name's row on the first host that has it", ctx do
    for hosts <- [@hosts, Enum.reverse(@hosts), ["none", "far"], []],
        name <- ["nobody" | @names] do
      every =
        Enum.find_value(hosts, &Enum.find(Table.rows(ctx.db, &1), fn r -> r.name == name end))

      assert Table.first(ctx.db, hosts, name) == every
    end

    assert plans(ctx, &Table.first(&1, ["none", "none too"], "a1")) ==
             List.duplicate(
               "SEARCH agents USING INDEX sqlite_autoindex_agents_1 (host=? AND name=?)",
               2
             )
  end

  @all "SEARCH agents USING INDEX agents_"

  test "pids_beside/4 is the pids that a row of another id has", ctx do
    rows = Table.rows(ctx.db, "ws")

    for row <- Enum.take_random(rows, 10), n <- [0, 1, 5] do
      pids = Enum.take_random(1..25, n)
      others = for r <- rows, r.id != row.id, r.pid, do: r.pid

      assert Enum.sort(Table.pids_beside(ctx.db, "ws", row.id, pids)) ==
               Enum.sort(Enum.filter(pids, &(&1 in others)))
    end

    assert plans(ctx, &Table.pids_beside(&1, "ws", 1, [])) == []
    # The host's rows by an index on the host: no walk of another host's.
    assert [@all <> _] = plans(ctx, &Table.pids_beside(&1, "ws", 1, [2, 3]))
  end

  test "ended_places/2 is the ended rows' names, projects and directories", ctx do
    ended = Enum.filter(Table.rows(ctx.db, "ws"), &Agents.ended?/1)
    want = Enum.map(ended, &Map.take(&1, [:name, :project, :cwd]))
    assert want != [] and Table.ended_places(ctx.db, "ws") == want
    assert Table.ended_names(ctx.db, "ws") == Enum.map(ended, & &1.name)

    assert [@all <> "status (host=? AND status=?)" <> _] =
             plans(ctx, &Table.ended_places(&1, "ws"))
  end

  test "processes/1 is each row's process whose start time is known", ctx do
    want =
      for %{pid: pid, proc_start: start} = r <- Agents.rows(ctx.agents),
          is_integer(pid) and is_binary(start),
          do: Map.take(r, [:name, :pid, :proc_start])

    assert want != [] and Agents.processes(ctx.agents) == want
    assert [@all <> _] = plans(ctx, &Table.processes(&1, "ws"))
  end

  test "the reads of a file by status are its rows of those statuses", ctx do
    {:ok, rows} = Agents.read_only(ctx.path, "ws")
    running = Enum.filter(rows, &(&1.status == "running"))
    assert Agents.read_only_with_status(ctx.path, "ws", ["running"]) == {:ok, running}
    held = Enum.reject(rows, &Agents.free?/1)
    assert held != [] and Agents.read_only_not_free(ctx.path, "ws") == {:ok, held}

    assert Agents.read_only_not_free(ctx.path <> "-none", "ws") ==
             Agents.read_only(ctx.path <> "-none", "ws")

    assert [@all <> "status (host=? AND status=?)" <> _] =
             plans(ctx, &Table.with_status(&1, "ws", ["running"]))
  end

  defp plans(ctx, read), do: TestPlan.plans(Store, ctx.db, fn -> read.(ctx.db) end)
end
