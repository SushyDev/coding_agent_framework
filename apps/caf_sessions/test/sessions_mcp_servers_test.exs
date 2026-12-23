defmodule CodingAgentFramework.SessionsMcpServersTest do
  @moduledoc """
  An agent's server names (F-781c, `Sessions.mcp_servers/3`) over a real `Sessions`, with
  `ScreenStandIn` in place of Claude Code: the files its launch named are kept on the agent row,
  and their `mcpServers` keys read when asked, names only.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{ScreenStandIn, Sessions, SessionsSetup}

  setup {SessionsSetup, :sessions}

  test "the names of the servers the launch's files give, sorted, and no value of one", ctx do
    own = Path.join(ctx.dir, "own.json")
    config(own, %{"caf" => %{"headers" => %{"x-caf-token" => "secret-token"}}})
    start(ctx, mcp: own)

    # Written after the start: the files are read when asked, not at the launch.
    config(ctx.account.mcp_config, %{
      "zeta" => %{"env" => %{"KEY" => "secret-key"}},
      "docs" => %{"url" => "http://secret.example/mcp"},
      "caf" => %{}
    })

    assert {:ok, ["caf", "docs", "zeta"]} = answer = Sessions.mcp_servers(ctx.sessions, "main")
    refute inspect(answer) =~ "secret"

    File.write!(own, "{not json")
    assert {:unknown, {:unread, ^own}} = answer = Sessions.mcp_servers(ctx.sessions, "main")
    refute inspect(answer) =~ "secret"

    File.write!(own, JSON.encode!(%{"servers" => %{"x" => "secret"}}))
    assert {:unknown, {:unread, ^own}} = Sessions.mcp_servers(ctx.sessions, "main")
  end

  test "a launch with no own file names the account's alone", ctx do
    config(ctx.account.mcp_config, %{"docs" => %{}})
    start(ctx, [])
    assert {:ok, ["docs"]} = Sessions.mcp_servers(ctx.sessions, "main")
  end

  # A row written before the launch's files were kept says nothing of them: never the account's
  # servers alone, which would look complete without `caf`.
  test "a row that kept no files is not recorded, and no row is no agent", ctx do
    config(ctx.account.mcp_config, %{"docs" => %{}})
    old = %{host: "test", name: "old", socket: "old", account: "work", cwd: ctx.dir}
    Sessions.Table.starting(ctx.table, Map.merge(old, %{role: "delegate", resume: nil}))

    assert {:unknown, :not_recorded} = Sessions.mcp_servers(ctx.sessions, "old")
    assert {:refused, {:no_agent, "nobody"}} = Sessions.mcp_servers(ctx.sessions, "nobody")
  end

  defp config(path, servers) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(%{"mcpServers" => servers}))
  end

  defp start(ctx, launch) do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.354", stand_in_idle())

    launch =
      SessionsSetup.launch(ctx, :at_start)
      |> Keyword.put(:claude, claude)
      |> Keyword.merge(launch)

    {:ok, _} = Sessions.start(ctx.sessions, "main", ctx.account, launch)
  end
end
