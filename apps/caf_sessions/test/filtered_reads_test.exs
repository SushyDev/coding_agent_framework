defmodule CodingAgentFramework.Sessions.FilteredReadsTest do
  @moduledoc """
  The agent reads filtered in the query (F-860c, F-860d): `Agents.with_status/2`, `Agents.live/1`,
  `Agents.delegates_of/2` and the reads by name, session, directory, limit and account give
  what the filters over `Agents.rows/1` gave, for each status and kind, and only this host's
  rows.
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
      limit = if status == "stopped", do: ~s({"until":1})
      fields = [status: status, session_id: "s-#{name}", cwd: "/w/#{kind}", account: kind]
      Table.update(db, id, fields ++ [usage_limit: limit])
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

  test "live_and/4 adds to the live rows the named rows and every row of the sessions", ctx do
    all = Agents.rows(ctx.agents)
    ended = Enum.filter(all, &Agents.ended?/1)
    [by_name, by_session | _] = ended
    got = Agents.live_and(ctx.agents, [by_name.name, nil], [by_session.session_id, "none"])
    keep = [by_name.id, by_session.id]
    assert got == Enum.filter(all, &(not Agents.ended?(&1) or &1.id in keep))
    assert Agents.live_and(ctx.agents, [], [], ended) == all
  end

  test "the reads by name, session, directory and limit are this host's rows of each", ctx do
    all = Agents.rows(ctx.agents)

    assert Agents.named(ctx.agents, ["main-ended", "nobody"]) ==
             pick(all, &(&1.name == "main-ended"))

    sessions = ["s-delegate-ended", "s-main-running"]
    assert Agents.in_sessions(ctx.agents, sessions) == pick(all, &(&1.session_id in sessions))
    assert Agents.at_cwd(ctx.agents, "/w/main") == pick(all, &(&1.cwd == "/w/main"))
    assert Agents.limited(ctx.agents) == pick(all, &(&1.usage_limit != nil))
    assert Agents.not_free(ctx.agents) == pick(all, &(not Agents.free?(&1)))
    assert Agents.by_session(ctx.agents, "main", "s-main-ended") == "main-ended"
    assert Agents.by_session(ctx.agents, "delegate", "s-main-ended") == nil
    assert Agents.named(ctx.agents, []) == [] and Agents.in_sessions(ctx.agents, [nil]) == []
  end

  test "sessions/1 is who has which session, of every status", ctx do
    all = Agents.rows(ctx.agents)
    want = for r <- all, r.session_id, do: Map.take(r, ~w(id name role account session_id)a)
    assert want != [] and Agents.sessions(ctx.agents) == want
  end

  test "ended_names(:all) and on_account?/2 read every status", ctx do
    all = Agents.rows(ctx.agents)
    want = for r <- all, Agents.ended?(r), do: r.name
    assert Agents.ended_names(ctx.agents, :all) == want
    assert Agents.on_account?(ctx.agents, "delegate")
    refute Agents.on_account?(ctx.agents, "nobody")
  end

  defp pick(rows, keep), do: Enum.filter(rows, keep)
end
