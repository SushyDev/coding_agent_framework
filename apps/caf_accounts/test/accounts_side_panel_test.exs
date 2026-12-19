defmodule CodingAgentFramework.AccountsSidePanelTest do
  @moduledoc """
  `Accounts.side_panel_off/1` on disk (F-682): `diffSidebarOpen` set false in `.claude.json`
  under Claude Code's own lock, every other key kept, and every refusal writes nothing. The
  home is under the test VM's own directory.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Accounts, TestHost}

  @state %{
    "diffSidebarOpen" => true,
    "hasCompletedOnboarding" => true,
    "numStartups" => 7,
    "oauthAccount" => %{"emailAddress" => "a@example.org"},
    "projects" => %{"/srv/w/app/one" => %{"allowedTools" => ["Read"]}}
  }

  setup do
    home = Path.join(TestHost.test_dir(), "panel-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    {:ok, account} = Accounts.prepare(accounts, "work", %{})
    file = Path.join(account.config_dir, ".claude.json")
    File.write!(file, JSON.encode!(@state))
    File.chmod!(file, 0o600)
    {:ok, account: account, state_file: file, lock: file <> ".lock"}
  end

  defp left(ctx), do: File.ls!(Path.dirname(ctx.state_file)) |> Enum.filter(&(&1 =~ "tmp"))

  test "the key is set false, every other key and the file's mode kept", ctx do
    assert Accounts.side_panel_off(ctx.account) == {:ok, :closed}

    assert JSON.decode!(File.read!(ctx.state_file)) == %{@state | "diffSidebarOpen" => false}
    assert Bitwise.band(File.stat!(ctx.state_file).mode, 0o777) == 0o600
    refute File.exists?(ctx.lock)
    assert left(ctx) == []

    # False already: nothing is written.
    before = File.stat!(ctx.state_file)
    assert Accounts.side_panel_off(ctx.account) == {:ok, :already}
    assert File.stat!(ctx.state_file).inode == before.inode
  end

  test "a file with no such key gains it", ctx do
    File.write!(ctx.state_file, JSON.encode!(Map.delete(@state, "diffSidebarOpen")))
    assert Accounts.side_panel_off(ctx.account) == {:ok, :closed}
    assert JSON.decode!(File.read!(ctx.state_file)) == %{@state | "diffSidebarOpen" => false}
  end

  test "a file that is not a JSON object is refused, and nothing is written", ctx do
    for text <- ["[1, 2]", "\"open\"", "{\"diffSidebarOpen\": false", ""] do
      File.write!(ctx.state_file, text)

      assert Accounts.side_panel_off(ctx.account) ==
               {:refused, {:not_json, ctx.state_file}}

      assert File.read!(ctx.state_file) == text
      refute File.exists?(ctx.lock)
      assert left(ctx) == []
    end
  end

  test "a missing file is refused and not made", ctx do
    File.rm!(ctx.state_file)
    assert Accounts.side_panel_off(ctx.account) == {:refused, {:no_state, ctx.state_file}}
    refute File.exists?(ctx.state_file)
    refute File.exists?(ctx.lock)
  end

  test "a held lock is refused at once, and nothing is written", ctx do
    File.mkdir!(ctx.lock)
    assert Accounts.side_panel_off(ctx.account) == {:refused, :locked}
    assert JSON.decode!(File.read!(ctx.state_file)) == @state
    assert File.dir?(ctx.lock)
  end
end
