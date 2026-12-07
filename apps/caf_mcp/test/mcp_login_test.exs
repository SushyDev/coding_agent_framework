defmodule CodingAgentFramework.MCPLoginTest do
  # The operator's login tools (F-482) against a stand-in of `Logins`, which records each call:
  # only the operator drives a login, and the call log keeps no text sent to one.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Grants, MCP, Operator}

  @tree [%{name: "main", kind: "main", project: "app", parent: nil}]

  defmodule StandIn do
    @moduledoc false
    def start_login(me, account, _opts), do: answer(me, {:start_login, account}, {:ok, "home-1"})
    def screen(me, id, _opts), do: answer(me, {:screen, id}, {:ok, screen(id)})

    # The window echoes the sent code, and its URL carries the OAuth state.
    def screen(id) do
      %{
        id: id,
        account: "home",
        state: :running,
        reason: nil,
        text: "Paste code here if prompted > secret-code",
        url: "https://claude.test/oauth?state=secret-state"
      }
    end

    def send(me, id, text, _opts), do: answer(me, {:send, id, text}, {:ok, :sent})

    defp answer(me, call, outcome) do
      Kernel.send(me, call)
      outcome
    end
  end

  defp start(dir, logins) do
    start_supervised!(
      {MCP,
       dir: Path.join(dir, "mcp-#{System.unique_integer([:positive])}"),
       port: 4791,
       grants: Grants.new(fn -> @tree end, operator: "op"),
       acts: :unused,
       mailbox: {__MODULE__, :unused},
       delegates: {__MODULE__, :unused},
       services: {__MODULE__, :unused},
       workstation: "ws",
       tracker: {__MODULE__, :unused},
       stream: {__MODULE__, :unused},
       transcripts: nil,
       place: fn _ -> {:refused, :none} end,
       tool_timeout: 600_000,
       margin: 60_000,
       efforts: ~w(low high),
       logins: logins},
      id: make_ref()
    )
  end

  test "the operator starts, reads and drives a login; no code, text or URL is kept" do
    mcp = start(test_dir(), {StandIn, self()})
    assert Operator.login_start(mcp, "home") == {:ok, "home-1"}
    assert_received {:start_login, "home"}
    assert Operator.login_screen(mcp, "home-1") == {:ok, StandIn.screen("home-1")}
    assert_received {:screen, "home-1"}
    assert Operator.login_send(mcp, "home-1", "secret-code") == {:ok, :sent}
    assert_received {:send, "home-1", "secret-code"}

    rows = MCP.calls(mcp)
    assert Enum.all?(rows, &(&1.agent == "op"))
    refute Enum.any?(rows, &(&1.args =~ "secret"))
    refute Enum.any?(rows, &(&1.outcome =~ "secret" or &1.outcome =~ "https:"))
    screen = Enum.find(rows, &(&1.tool == "login_screen"))

    assert JSON.decode!(screen.outcome) == %{
             "ok" => %{"id" => "home-1", "state" => "running", "reason" => nil}
           }

    assert Enum.any?(rows, &(&1.tool == "login_send" and &1.args =~ "(not kept)"))
  end

  test "an agent is refused, and sees none of the login tools" do
    mcp = start(test_dir(), {StandIn, self()})

    for {tool, args} <- [
          {"login_start", %{"account" => "home"}},
          {"login_screen", %{"login" => "home-1"}},
          {"login_send", %{"login" => "home-1", "text" => "code"}}
        ] do
      assert MCP.call(mcp, "main", tool, args) == {:refused, :operator_only}
    end

    refute_received {_, _}
    refute_received {_, _, _}
    names = Enum.map(MCP.tools(mcp, "main"), & &1.name)
    refute Enum.any?(names, &String.starts_with?(&1, "login_"))
    assert "login_send" in Enum.map(MCP.tools(mcp, "op"), & &1.name)
  end

  test "bad arguments, and no Logins, are refused by name" do
    mcp = start(test_dir(), {StandIn, self()})
    assert Operator.login_start(mcp, 7) == {:refused, {:bad, :args}}
    assert MCP.operate(mcp, "login_send", %{"login" => "x"}) == {:refused, {:bad, :args}}
    bare = start(test_dir(), nil)
    assert Operator.login_start(bare, "home") == {:refused, :no_logins}
  end
end
