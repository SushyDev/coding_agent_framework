defmodule CodingAgentFramework.Sessions.FilteredReadsTest do
  @moduledoc """
  The agent reads filtered in the query (F-860c): `Agents.with_status/2`, `Agents.live/1` and
  `Agents.delegates_of/2` give what the filters over `Agents.rows/1` gave, for each status and
  kind, and only this host's rows.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Sessions.{Agents, Table}

  setup do
    path = Path.join(CodingAgentFramework.TestHost.test_dir(), "caf.db")
    {:ok, db} = Table.open(path)

    for host <- ["ws", "other"], kind <- ["main", "delegate"], status <- Table.statuses() do
      name = "#{kind}-#{status}"
      parent = if kind == "delegate", do: "main-running"
      role = if kind == "delegate", do: "delegate"
      start = %{host: host, name: name, kind: kind, socket: name, role: role, parent: parent}
      id = Table.starting(db, start)
      Table.update(db, id, status: status)
    end

    {:ok, agents} = Agents.open(path, "ws")
    %{agents: agents}
  end

  test "live/1 is every row of this host whose agent has not ended", ctx do
    all = Agents.rows(ctx.agents)
    assert length(all) == 2 * length(Table.statuses())
    assert Agents.live(ctx.agents) == Enum.reject(all, &Agents.ended?/1)
    # A main whose start was refused has not ended; a refused delegate has.
    names = Enum.map(Agents.live(ctx.agents), & &1.name)
    assert "main-refused" in names and "delegate-refused" not in names
  end

  test "with_status/2 is this host's rows of those statuses", ctx do
    all = Agents.rows(ctx.agents)
    want = Enum.filter(all, &(&1.status in ["running", "stopped"]))
    assert Agents.with_status(ctx.agents, ["running", "stopped"]) == want
    assert Agents.with_status(ctx.agents, []) == []
  end

  test "delegates_of/2 is this host's delegates of the parent, ended ones too", ctx do
    all = Agents.rows(ctx.agents)
    want = Enum.filter(all, &(&1.kind == "delegate" and &1.parent == "main-running"))
    assert Agents.delegates_of(ctx.agents, "main-running") == want
    assert length(want) == length(Table.statuses())
  end
end
