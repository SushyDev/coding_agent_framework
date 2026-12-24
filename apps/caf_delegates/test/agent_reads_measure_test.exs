defmodule CodingAgentFramework.AgentReadsMeasureTest do
  # What the agent reads of one pass cost (F-860c), at 38 agents and at 1,291, of which 1,253
  # have ended: the live tree's counts. Before: each reader reads every agent row and filters
  # in memory, and `Delegates.Table.latest/2` scans the table. After: each reads by the index
  # what it needs, and `latest/2` reads the index `delegates_name`. A pass here is the reads of
  # one Limits check (two reads, and one for its shared moves), one AbsentMains check and one
  # Delegates settle's `movable/1` (the agents, and each name's latest row twice).
  # F-860d adds Prompts' `list/1`, with and without a gone fold per ended delegate, and
  # `ended_names(:all)`.
  # Not a gate: `mix test --only measure test/agent_reads_measure_test.exs`.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Delegates.Table, as: Delegates
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Sessions.Table, as: Sessions

  @moduletag :measure
  @moduletag timeout: 600_000

  @rounds 50
  @live 38

  test "one pass's agent reads at 38 and 1,291 agents, before and after" do
    for ended <- [0, 1_253] do
      dir = Path.join(TestHost.test_dir(), "agents-#{ended}")
      File.mkdir_p!(dir)
      {agents, ddb} = tree(dir, ended)
      total = @live + ended

      plans(ddb)

      Store.query(ddb, "DROP INDEX delegates_name", [])
      before = timed(fn -> before(agents, ddb) end)
      Store.query(ddb, "CREATE INDEX delegates_name ON delegates (host, name, id)", [])
      after_ms = timed(fn -> now(agents, ddb) end)
      same!(agents)

      IO.puts(
        "#{total} agents (#{ended} ended): one pass's reads #{before} ms before, " <>
          "#{after_ms} ms after (mean of #{@rounds})"
      )

      # F-860d: each ended delegate's fold, gone, whose session `list/1` named at c434e53b.
      gone =
        for %{kind: "delegate"} = r <- Agents.rows(agents), Agents.ended?(r), do: r.session_id

      for {what, old, new} <- [
            {"Limits' check", fn -> limits_before(agents) end, fn -> limits_now(agents) end},
            {"AbsentMains' check", fn -> Agents.rows(agents) end,
             fn -> Agents.with_status(agents, ["stopped"]) end},
            {"movable/1's agents", fn -> Agents.rows(agents) end, fn -> Agents.live(agents) end},
            {"Prompts' list/1", fn -> Agents.rows(agents) end, fn -> prompts_now(agents) end},
            {"Prompts' list/1, a gone fold per ended delegate",
             fn -> prompts_now(agents, gone) end, fn -> prompts_now(agents) end},
            {"ended_names(:all)", fn -> ended_before(agents) end,
             fn -> Agents.ended_names(agents, :all) end}
          ] do
        IO.puts("  #{what}: #{timed(old)} ms before, #{timed(new)} ms after")
      end

      Store.query(ddb, "DROP INDEX delegates_name", [])
      old = timed(fn -> Delegates.latest(ddb, "h") end)
      one_old = timed(fn -> Enum.find(Delegates.latest(ddb, "h"), &(&1.name == "d-1")) end)
      Store.query(ddb, "CREATE INDEX delegates_name ON delegates (host, name, id)", [])
      new = timed(fn -> Delegates.latest(ddb, "h") end)
      one_new = timed(fn -> Delegates.latest_of(ddb, "h", "d-1") end)
      IO.puts("  Delegates.Table.latest/2: #{old} ms before, #{new} ms after")
      IO.puts("  one name's latest row (Work.state): #{one_old} ms before, #{one_new} ms after")
    end
  end

  # 38 agents that have not ended, as the live tree's: mains and delegates running or stopped,
  # with `ended` more, each delegate with two rows in the delegates table (a start and a
  # resume).
  defp tree(dir, ended) do
    path = Path.join(dir, "caf.db")
    {:ok, sdb} = Sessions.open(path)
    {:ok, ddb} = Delegates.open(path)

    for n <- 1..(@live + ended) do
      {kind, parent} = if rem(n, 5) == 0, do: {"main", nil}, else: {"delegate", "m-5"}

      status =
        cond do
          n > @live -> "ended"
          rem(n, 7) == 0 -> "stopped"
          true -> "running"
        end

      name = if kind == "main", do: "m-#{n}", else: "d-#{n}"
      agent(sdb, name, kind, parent, status)
      if kind == "delegate", do: delegate(ddb, name, status)
    end

    {:ok, agents} = Agents.open(path, "h")
    {agents, ddb}
  end

  defp agent(db, name, kind, parent, status) do
    now = System.os_time(:millisecond)
    meta = JSON.encode!(%{"note" => String.duplicate("x", 200)})

    fields = [
      host: "h",
      name: name,
      kind: kind,
      parent: parent,
      project: "app",
      socket: "/tmp/#{name}.sock",
      account: "work",
      role: if(kind == "delegate", do: "delegate"),
      cwd: "/work/#{name}",
      status: status,
      reason: if(status == "stopped", do: "exited"),
      session_id: "s-#{name}",
      started_at: now,
      updated_at: now,
      ended_at: if(status == "ended", do: now),
      meta: meta
    ]

    Store.insert(db, "agents", fields)
  end

  defp delegate(db, name, status) do
    for _ <- 1..2 do
      start = %{
        host: "h",
        name: name,
        branch: "unit/#{name}",
        model: "opus",
        brief_uuid: CodingAgentFramework.Stream.uuid(),
        deadline: 0
      }

      id = Delegates.starting(db, start)
      done = if status == "ended", do: "finished", else: "running"

      Delegates.update(db, id,
        status: done,
        report: if(done == "finished", do: "taken", else: "none")
      )
    end
  end

  defp before(agents, ddb) do
    limits_before(agents)
    Agents.rows(agents)
    Map.new(Agents.rows(agents), &{&1.name, &1})
    Delegates.latest(ddb, "h")
    Delegates.latest(ddb, "h")
  end

  defp now(agents, ddb) do
    limits_now(agents)
    Agents.with_status(agents, ["stopped"])
    Map.new(Agents.live(agents), &{&1.name, &1})
    Delegates.latest(ddb, "h")
    Delegates.latest(ddb, "h")
  end

  defp limits_before(agents) do
    Agents.rows(agents)
    Agents.rows(agents)
    Agents.rows(agents)
  end

  defp limits_now(agents) do
    Agents.with_status(agents, ["running", "stopped"])
    Agents.with_status(agents, ["running", "stopped"])
    Agents.with_status(agents, ["running"])
  end

  # F-860d: Prompts' `list/1` reads the live rows, the rows that keep a limit, and its
  # owners: here three ended by name and three by session, as open prompts of ended owners.
  # A gone fold has no open request, so it names no session now; `gone` are the sessions that
  # every fold named before.
  defp prompts_now(agents, gone \\ []) do
    names = for n <- (@live + 1)..(@live + 3), do: name(n)
    sessions = for n <- (@live + 4)..(@live + 6), do: "s-#{name(n)}"
    Agents.live_and(agents, names, sessions ++ gone, Agents.limited(agents))
  end

  defp ended_before(agents), do: for(r <- Agents.rows(agents), Agents.ended?(r), do: r.name)

  defp name(n), do: if(rem(n, 5) == 0, do: "m-#{n}", else: "d-#{n}")

  # The reads after give the rows the filters in memory gave before.
  defp same!(agents) do
    all = Agents.rows(agents)
    live = Enum.reject(all, &Agents.ended?/1)
    ^live = Agents.live(agents)
    stopped = Enum.filter(all, &(&1.status == "stopped"))
    ^stopped = Agents.with_status(agents, ["stopped"])
    ended = for r <- all, Agents.ended?(r), do: r.name
    ^ended = Agents.ended_names(agents, :all)
    :ok
  end

  defp plans(ddb) do
    inner = "SELECT max(id) FROM delegates WHERE host = ?1 GROUP BY name"
    latest = "SELECT id FROM delegates WHERE id IN (#{inner})"

    for {what, sql, args} <- [
          {"latest/2", latest, ["h"]},
          {"latest_of/3", "SELECT id FROM delegates WHERE host = ?1 AND name = ?2", ["h", "d-1"]}
        ] do
      Store.query(ddb, "DROP INDEX IF EXISTS delegates_name", [])
      old = plan(ddb, sql, args)
      Store.query(ddb, "CREATE INDEX delegates_name ON delegates (host, name, id)", [])
      IO.puts("  plan of #{what} before: #{old}")
      IO.puts("  plan of #{what} after: #{plan(ddb, sql, args)}")
    end

    statuses = Sessions.statuses() -- ["ended"]
    marks = Enum.map_join(2..(length(statuses) + 1), ",", &"?#{&1}")

    live =
      "SELECT id FROM agents WHERE host = ?1 AND status IN (#{marks}) " <>
        "AND NOT (kind = 'delegate' AND status = 'refused')"

    IO.puts("  plan of Agents.live/1: #{plan(ddb, live, ["h" | statuses])}")

    IO.puts(
      "  plan of Agents.rows/1: #{plan(ddb, "SELECT id FROM agents WHERE host = ?1", ["h"])}"
    )
  end

  defp plan(db, sql, args) do
    db
    |> Store.query("EXPLAIN QUERY PLAN " <> sql, args)
    |> Enum.map_join("; ", &List.last/1)
  end

  defp timed(fun) do
    fun.()
    {us, _} = :timer.tc(fn -> for _ <- 1..@rounds, do: fun.() end)
    Float.round(us / 1000 / @rounds, 2)
  end
end
