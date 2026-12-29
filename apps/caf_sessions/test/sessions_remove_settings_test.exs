defmodule CodingAgentFramework.SessionsRemoveSettingsTest do
  @moduledoc """
  F-895: a tree start removes the own settings files no session can run on any more, and leaves
  every other file in the folder.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Accounts, Holder, Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.{Agents, Table}

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  describe "over rows alone" do
    setup do
      dir = test_dir()
      {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ["work", "spare"])
      {:ok, table} = Table.open(Path.join(dir, "caf.db"))
      {:ok, agents} = Agents.open(Path.join(dir, "caf.db"), "ws")
      for name <- ["work", "spare"], do: File.mkdir_p!(folder(accounts, name))
      {:ok, accounts: accounts, table: table, agents: agents}
    end

    test "an ended agent's goes, a refused delegate's, and one of a name with no row", ctx do
      row!(ctx, "ended", kind: "delegate", status: "ended")
      row!(ctx, "ended-main", kind: "main", status: "ended")
      row!(ctx, "refused", kind: "delegate", status: "refused")
      gone = for name <- ~w(ended-main ended no-row refused), do: file!(ctx, "work", name)

      assert Sessions.remove_settings(ctx.agents, ctx.accounts) == {:ok, gone}
      for path <- gone, do: refute(File.exists?(path))
    end

    test "every other status stays, a main's and a delegate's, a refused main's too", ctx do
      stays =
        for kind <- ~w(main delegate),
            status <- Table.statuses(),
            status != "ended" and {kind, status} != {"delegate", "refused"} do
          row!(ctx, "#{kind}-#{status}", kind: kind, status: status)
          file!(ctx, "work", "#{kind}-#{status}")
        end

      assert Sessions.remove_settings(ctx.agents, ctx.accounts) == {:ok, []}
      for path <- stays, do: assert(File.exists?(path))
    end

    test "a running agent's goes from the account it left, and from none while it moves", ctx do
      row!(ctx, "moved", status: "running")
      row!(ctx, "moving", status: "running", move: "resuming")
      row!(ctx, "ended-moving", kind: "delegate", status: "ended", move: "stopping")
      row!(ctx, "stopped", status: "stopped")
      names = ~w(moved moving ended-moving stopped)
      for name <- names, account <- ~w(work spare), do: file!(ctx, account, name)

      left = Path.join(folder(ctx.accounts, "spare"), "moved.settings.json")
      assert Sessions.remove_settings(ctx.agents, ctx.accounts) == {:ok, [left]}
    end

    test "a name another host has stays, and an empty store removes nothing", ctx do
      path = file!(ctx, "work", "theirs")
      assert Sessions.remove_settings(ctx.agents, ctx.accounts) == {:ok, []}

      row!(ctx, "theirs", host: "other", status: "running")
      assert Sessions.remove_settings(ctx.agents, ctx.accounts) == {:ok, []}
      assert File.exists?(path)
    end

    test "a link, its target and every other file stay", ctx do
      row!(ctx, "a-main", status: "running")
      target = Path.join(test_dir(), "theirs.json")
      File.write!(target, "{}")
      dir = folder(ctx.accounts, "work")
      File.ln_s!(target, Path.join(dir, "linked.settings.json"))
      File.mkdir_p!(Path.join(dir, "folder.settings.json"))
      for name <- ["notes.json", ".settings.json", "a b.settings.json"], do: write!(dir, name)
      before = File.ls!(dir)

      assert Sessions.remove_settings(ctx.agents, ctx.accounts) == {:ok, []}
      assert File.ls!(dir) == before
      assert File.read!(target) == "{}"

      # A folder that is a link: its files are another's.
      file!(ctx, "work", "no-row")
      File.rm_rf!(folder(ctx.accounts, "spare"))
      elsewhere = test_dir()
      File.ln_s!(elsewhere, folder(ctx.accounts, "spare"))
      far = write!(elsewhere, "far.settings.json")
      log = capture_log(fn -> Sessions.remove_settings(ctx.agents, ctx.accounts) end)
      assert log =~ "not a directory"
      assert File.exists?(far)
      refute File.exists?(Path.join(dir, "no-row.settings.json"))
    end

    test "a file that cannot be removed is logged without its content, and the others go", ctx do
      row!(ctx, "a-main", status: "running")
      stuck = file!(ctx, "work", "stuck")
      gone = file!(ctx, "spare", "gone")
      File.chmod!(Path.dirname(stuck), 0o500)
      on_exit(fn -> File.chmod(Path.dirname(stuck), 0o700) end)

      log =
        capture_log(fn ->
          assert Sessions.remove_settings(ctx.agents, ctx.accounts) == {:ok, [gone]}
        end)

      assert log =~ "#{stuck} not removed: :eacces"
      refute log =~ "s3cr3t"
    end

    test "rows that cannot be read remove nothing", ctx do
      row!(ctx, "a-main", status: "running")
      path = file!(ctx, "work", "no-row")
      :ok = Exqlite.Sqlite3.execute(ctx.table, "ALTER TABLE agents RENAME TO away")

      assert_raise MatchError, fn -> Sessions.remove_settings(ctx.agents, ctx.accounts) end
      assert File.exists?(path)
    end
  end

  describe "over a real Sessions" do
    setup {SessionsSetup, :sessions}

    test "a stopped delegate's stays, an ended one's goes, and its resume writes it anew", ctx do
      {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
      {:ok, agents} = Agents.open(ctx.opts[:db], "test")
      launch = headless(ctx, :on_message)
      {:ok, %{session_id: id}} = Sessions.start(ctx.sessions, "d1", ctx.account, launch)
      path = Path.join(ctx.account.config_dir, "framework/agents/d1.settings.json")
      turn_ended(ctx, id)
      assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "d1", press: @press)

      {:ok, _} =
        await(fn -> if Holder.state(ctx.holder, "d1") == {:ok, :absent}, do: {:ok, 1} end)

      assert %{id: row, status: "stopped"} = Table.get(ctx.table, "test", "d1")
      assert Sessions.remove_settings(agents, accounts) == {:ok, []}

      :ok = Table.update(ctx.table, row, status: "ended")
      assert Sessions.remove_settings(agents, accounts) == {:ok, [path]}

      again = Keyword.delete(headless(ctx, :on_message), :model)
      assert {:ok, _} = Sessions.resume(ctx.sessions, "d1", ctx.account, id, again)
      assert File.exists?(path)
    end
  end

  defp row!(ctx, name, fields) do
    {status, fields} = Keyword.pop!(fields, :status)
    {move, fields} = Keyword.pop(fields, :move)
    start = %{host: "ws", name: name, socket: name, kind: "main", role: "main", account: "work"}
    id = Table.starting(ctx.table, Map.merge(start, Map.new(fields)))
    :ok = Table.update(ctx.table, id, status: status, move: move)
  end

  defp file!(ctx, account, name),
    do: write!(folder(ctx.accounts, account), name <> ".settings.json")

  defp write!(dir, name) do
    path = Path.join(dir, name)
    File.write!(path, ~s({"hooks":"s3cr3t"}))
    path
  end

  defp folder(accounts, name) do
    {:ok, dir} = Accounts.config_dir(accounts, name)
    Path.join(dir, "framework/agents")
  end
end
