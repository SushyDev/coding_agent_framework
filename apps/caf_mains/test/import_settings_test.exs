defmodule CodingAgentFramework.ImportSettingsTest do
  # F-895: an import tells the framework's `settings.json` from a person's by the rows of the
  # live keys, and gives a row the person's value first (`ImportReads`, `ImportEnds`).
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Store}
  alias CodingAgentFramework.Accounts.LiveKeys
  alias CodingAgentFramework.Mains.{Import, Table}

  @key "idleCompaction"

  setup do
    home = Path.join(test_dir(), "import-#{System.unique_integer([:positive])}")
    source = Path.join(home, "person")
    db = Path.join(home, "caf.db")
    File.mkdir_p!(source)
    {:ok, tables} = Table.open(db)
    Table.put(tables, "ws", "app", path: Path.join(home, "checkouts/app"))
    {:ok, accounts} = Accounts.new(home, ["work"])
    {:ok, dir} = Accounts.config_dir(accounts, "work")
    data = %{settings: %{@key => false}, live: %{db: db, host: "ws", rev: 1}}

    run = %{
      home: home,
      account: "work",
      source: source,
      maps: [{"/old/app", "app"}],
      names: %{},
      metas: %{},
      programs: programs()
    }

    {:ok,
     tables: tables,
     run: run,
     from: Path.join(source, "settings.json"),
     to: Path.join(dir, "settings.json"),
     at: %{db: db, host: "ws", account: "work"},
     prepare: &Accounts.prepare(accounts, "work", Map.merge(data, &1))}
  end

  defp write!(path, settings), do: File.write!(path, JSON.encode!(settings))
  defp read!(path), do: JSON.decode!(File.read!(path))
  defp row(ctx), do: with({:ok, rows} <- LiveKeys.read(ctx.at), do: rows[@key])

  test "the person's file replaces the framework's, and a removal gives their value back", ctx do
    assert {:ok, _} = ctx.prepare.(%{})
    assert %{@key => false, "permissions" => _} = read!(ctx.to)
    write!(ctx.from, %{"model" => "opus", @key => true})

    assert {:ok, [line | _]} = Import.run(ctx.run)
    assert line == "settings: settings.json copied, the framework's rules and keys kept"
    assert %{"model" => "opus", @key => false, "permissions" => %{"allow" => _}} = read!(ctx.to)
    assert %{state: :written, before: {:ok, true}} = row(ctx)

    # It is the person's now: a second import keeps it.
    assert {:ok, ["settings: settings.json kept: the account has its own" | _]} =
             Import.run(ctx.run)

    # The next start finds nothing to set back.
    assert {:ok, _} = ctx.prepare.(%{})
    assert %{set_backs: []} = row(ctx)

    assert {:ok, _} = ctx.prepare.(%{settings: %{}})
    assert %{"model" => "opus", @key => true} = read!(ctx.to)
  end

  # F-1053: the key has no row, so the file is still the framework's, and no value is lowered.
  test "an import keeps the longer time chats are kept", ctx do
    days = "cleanupPeriodDays"

    for {theirs, kept} <- [{%{}, 3650}, {%{days => 30}, 3650}, {%{days => 9999}, 9999}] do
      File.rm(ctx.to)
      assert {:ok, _} = ctx.prepare.(%{settings: %{@key => false, days => 3650}})
      write!(ctx.from, Map.put(theirs, "model", "opus"))
      assert {:ok, ["settings: settings.json copied" <> _ | _]} = Import.run(ctx.run)
      assert %{"model" => "opus", ^days => ^kept} = read!(ctx.to)
    end
  end

  test "an import cut between the row and the file runs again to the same end", ctx do
    assert {:ok, _} = ctx.prepare.(%{})
    write!(ctx.from, %{"model" => "opus", @key => true})
    assert :ok = LiveKeys.imported(ctx.at, %{@key => true})
    refute Map.has_key?(read!(ctx.to), "model")

    assert {:ok, _} = Import.run(ctx.run)
    assert %{"model" => "opus", @key => false} = read!(ctx.to)
    assert %{before: {:ok, true}} = row(ctx)
  end

  test "a file whose key the rows do not name, or name otherwise, is the person's", ctx do
    assert {:ok, _} = ctx.prepare.(%{})
    write!(ctx.from, %{"model" => "opus"})

    # The person changed the key: the file holds another value than the row.
    write!(ctx.to, Map.put(read!(ctx.to), @key, true))
    kept = File.read!(ctx.to)

    assert {:ok, ["settings: settings.json kept" <> _ | _]} = Import.run(ctx.run)
    assert File.read!(ctx.to) == kept

    # A key of the live list with no row, in a store an earlier build made.
    Store.query(ctx.tables, "DROP TABLE account_settings", [])
    write!(ctx.to, %{"permissions" => %{}, @key => false})
    assert {:ok, ["settings: settings.json kept" <> _ | _]} = Import.run(ctx.run)
    assert read!(ctx.to)[@key] == false

    # Rules alone are still the framework's.
    write!(ctx.to, %{"permissions" => %{"allow" => ["Artifact"]}})
    assert {:ok, ["settings: settings.json copied" <> _ | _]} = Import.run(ctx.run)
    assert %{"model" => "opus", "permissions" => %{"allow" => ["Artifact"]}} = read!(ctx.to)
  end

  test "tables that turn busy refuse the row, by name, and the account's file stays", ctx do
    assert {:ok, _} = ctx.prepare.(%{})
    write!(ctx.from, %{"model" => "opus", @key => true})
    before = File.read!(ctx.to)
    db = ctx.at.db

    # The import has opened the tables when it reads the session files with `sh`. This one says
    # so and waits for a word, so the lock is taken between the opens and the row's write. (A
    # lock held from the start is refused by the open itself, which names the file too.)
    [at_sh, go] = for name <- ["at_sh", "go"], do: Path.join(ctx.run.home, name)
    {_, 0} = System.cmd(program!(:mkfifo), [at_sh, go])
    sh = Path.join(ctx.run.home, "sh")

    File.write!(sh, """
    #!#{program!(:sh)}
    echo ready > #{at_sh}
    read word < #{go}
    exec #{program!(:sh)} "$@"
    """)

    File.chmod!(sh, 0o755)
    run = %{ctx.run | programs: programs(host(), %{sh: sh})}
    running = Task.async(fn -> Import.run(run) end)

    assert {"ready\n", 0} = System.cmd(program!(:cat), [at_sh])
    {:ok, held} = await(fn -> Store.hold(db) end)
    {_, 0} = System.cmd(program!(:sh), ["-c", "echo go > #{go}"])
    assert Task.await(running, scaled(30_000)) == {:refused, {:rows_not_written, db, :busy}}
    Store.let_go(held)

    assert File.read!(ctx.to) == before
    assert %{before: :error} = row(ctx)

    # The same import again, with the tables free.
    assert {:ok, _} = Import.run(ctx.run)
    assert %{"model" => "opus", @key => false} = read!(ctx.to)
    assert %{before: {:ok, true}} = row(ctx)
  end
end
