defmodule CodingAgentFramework.SessionsRebuildSettingsTest do
  # F-447: at a tree start each live agent's own settings file is rebuilt as its launch builds it
  # now, and no agent's bad row or file stops the start.
  use ExUnit.Case, async: true
  @moduletag :capture_log

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Accounts, Intake, Programs, Sessions}
  alias CodingAgentFramework.Sessions.{Agents, Table}

  @secret "s3cr3t"

  setup do
    dir = test_dir()
    {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ["work", "spare"])
    # The rows are written as Sessions writes them, through the open that makes the file.
    {:ok, table} = Table.open(Path.join(dir, "caf.db"))
    {:ok, agents} = Agents.open(Path.join(dir, "caf.db"), "ws")
    {:ok, accounts: accounts, agents: agents, table: table, programs: programs()}
  end

  defp row!(table, name, fields) do
    start = Map.merge(%{host: "ws", name: name, socket: name, kind: "main", role: "main"}, fields)
    Table.starting(table, start)
  end

  defp prepare!(ctx, port) do
    intake = %{port: port, secret: @secret}
    {:ok, account} = Accounts.prepare(ctx.accounts, "work", %{intake: intake})
    account
  end

  defp rebuild(ctx, port),
    do: Sessions.rebuild_settings(ctx.agents, ctx.accounts, ctx.programs, waiter(port))

  defp waiter(port), do: %{port: port, secret_file: "/h/intake.secret"}

  test "a start whose intake port changed leaves exactly the launch's one set of hooks", ctx do
    account = prepare!(ctx, 4790)
    row!(ctx.table, "app-main", %{account: "work"})
    {:ok, path, _} = Accounts.overlay(account, :parent, "app-main", %{})
    assert rebuild(ctx, 4790) == {:ok, %{rebuilt: ["app-main"], skipped: []}}
    assert File.read!(path) =~ "4790"

    account = prepare!(ctx, 4791)
    assert rebuild(ctx, 4791) == {:ok, %{rebuilt: ["app-main"], skipped: []}}

    # The hooks are what a launch on port 4791 writes, and nothing of port 4790 is left.
    {:ok, paths} = Programs.take(ctx.programs, [:sh, :curl])
    {:ok, waiter} = Intake.waiter_hook(4791, "work", "/h/intake.secret", paths)
    {:ok, fresh, _} = Accounts.overlay(account, :parent, "fresh-main", %{"hooks" => waiter})
    rebuilt = JSON.decode!(File.read!(path))
    assert rebuilt["hooks"] == JSON.decode!(File.read!(fresh))["hooks"]
    refute File.read!(path) =~ "4790"

    # A headless delegate's launch has no waiter hook: its file holds only the account's.
    row!(ctx.table, "app-one", %{account: "work", kind: "delegate", role: "delegate"})
    {:ok, one, _} = Accounts.overlay(account, :delegate, "app-one", %{"hooks" => waiter})
    assert {:ok, %{rebuilt: ["app-main", "app-one"]}} = rebuild(ctx, 4791)
    delegate = JSON.decode!(File.read!(account.settings[:delegate]))
    assert JSON.decode!(File.read!(one))["hooks"] == delegate["hooks"]
  end

  test "an agent that cannot be rebuilt is skipped and named; the others are rebuilt", ctx do
    account = prepare!(ctx, 4790)
    row!(ctx.table, "app-main", %{account: "work"})
    {:ok, _, _} = Accounts.overlay(account, :parent, "app-main", %{})
    # An account the config no longer names, and one it names that was never prepared.
    row!(ctx.table, "gone-main", %{account: "gone"})
    row!(ctx.table, "spare-main", %{account: "spare"})
    # Options that are not JSON, and an own file that is not a JSON object.
    row!(ctx.table, "bad-options", %{account: "work", options: "{"})
    row!(ctx.table, "bad-file", %{account: "work"})
    bad = Path.join(account.config_dir, "framework/agents/bad-file.settings.json")
    File.write!(bad, "[1]")

    assert rebuild(ctx, 4790) ==
             {:ok,
              %{
                rebuilt: ["app-main"],
                skipped: [
                  {"gone-main", {:unknown_account, "gone"}},
                  {"spare-main", {:not_prepared, "spare"}},
                  {"bad-options", {:bad_option, :options, :not_json}},
                  {"bad-file", {:not_settings, bad}}
                ]
              }}

    assert File.read!(bad) == "[1]"
  end

  test "an ended agent's leftover file that is not an object never stops a prepare", ctx do
    account = prepare!(ctx, 4790)
    id = row!(ctx.table, "old-one", %{account: "work", kind: "delegate", role: "delegate"})
    :ok = Table.update(ctx.table, id, status: hd(Table.done()))
    left = Path.join(account.config_dir, "framework/agents/old-one.settings.json")
    File.mkdir_p!(Path.dirname(left))
    File.write!(left, "[1]")
    intake = %{intake: %{port: 4790, secret: @secret}}

    log = capture_log(fn -> assert {:ok, _} = Accounts.prepare(ctx.accounts, "work", intake) end)
    assert log =~ "#{left} skipped"

    assert rebuild(ctx, 4790) == {:ok, %{rebuilt: [], skipped: []}}
    assert File.read!(left) == "[1]"
  end
end
