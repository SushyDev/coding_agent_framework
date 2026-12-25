defmodule CodingAgentFramework.Sessions.NarrowReadsMeasureTest do
  # What each narrowed read costs beside the read it replaced (F-905), on 1,450 agents of a live
  # host's shape: 1,400 ended, each row about 2 KB. The two forms run in turn.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{Store, TestHost}
  alias CodingAgentFramework.Sessions.{Agents, Table}

  @moduletag :measure
  @moduletag timeout: 600_000

  test "each read, before and after" do
    path = Path.join(TestHost.test_dir(), "caf.db")
    {:ok, db} = Table.open(path)
    Store.transaction(db, fn -> for n <- 1..1_450, do: row(db, n) end)
    {:ok, agents} = Agents.open(path, "ws")
    last = agents |> Agents.sessions_since(-1) |> Enum.map(& &1.version) |> Enum.max()
    sessions = "host = ?1 AND session_id IS NOT NULL ORDER BY id"
    five = [:id, :name, :role, :account, :session_id]

    reads = [
      chat_page:
        {fn -> Enum.find(Table.rows(db, "ws"), &(&1.name == "a700")) end,
         fn -> Table.first(db, ["ws"], "a700") end},
      start_confirm:
        {fn -> for r <- Table.rows(db, "ws"), r.id != 1, r.pid, do: r.pid end,
         fn -> Table.pids_beside(db, "ws", 1, [3]) end},
      tidy:
        {fn -> Enum.filter(Table.rows(db, "ws"), &Agents.ended?/1) end,
         fn -> Table.ended_places(db, "ws") end},
      guards: {fn -> Agents.rows(agents) end, fn -> Agents.processes(agents) end},
      running:
        {fn -> Agents.read_only(path, "ws") end,
         fn -> Agents.read_only_with_status(path, "ws", ["running"]) end},
      interventions:
        {fn -> Store.select(db, "agents", five, sessions, ["ws"]) end,
         fn -> Agents.sessions_since(agents, last) end}
    ]

    for {name, {before, now}} <- reads do
      {old, new} = Enum.unzip(for _ <- 1..41, do: {us(before), us(now)})
      IO.puts("#{name}: median #{median(old)} µs before, #{median(new)} µs after")
    end
  end

  defp row(db, n) do
    status = if n > 1_400, do: "running", else: "ended"
    name = "a#{n}"

    Store.insert(db, "agents",
      host: "ws",
      name: name,
      kind: "delegate",
      role: "delegate",
      parent: "main",
      socket: name,
      project: "app",
      account: "work",
      cwd: "/trees/app/#{name}",
      status: status,
      pid: n,
      proc_start: "start-#{n}",
      session_id: "s#{n}",
      options: String.duplicate("o", 500),
      meta: ~s({"a":"#{String.duplicate("m", 1_000)}"}),
      started_at: 1,
      updated_at: 1,
      version: n
    )
  end

  defp us(fun), do: fun |> :timer.tc() |> elem(0)
  defp median(us), do: us |> Enum.sort() |> Enum.at(20)
end
