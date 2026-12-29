defmodule CodingAgentFramework.AccountsLiveKeysTest do
  # F-895 (`LiveSettings.tla`): a live key goes from the launch files into the account's own
  # `settings.json`, which running sessions read again. A row says what the framework wrote.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Accounts, Store, TestHost}
  alias CodingAgentFramework.Accounts.LiveKeys

  @key "idleCompaction"

  setup do
    home = Path.join(TestHost.test_dir(), "live-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    {:ok, dir} = Accounts.config_dir(accounts, "work")
    File.mkdir_p!(dir)
    db = Path.join(home, "caf.db")
    # A store of an earlier build: the file is there, and has no table of these rows.
    {:ok, old} = Store.open(db, "CREATE TABLE IF NOT EXISTS agents (id INTEGER PRIMARY KEY);")
    Store.let_go(old)

    {:ok,
     accounts: accounts,
     dir: dir,
     user: Path.join(dir, "settings.json"),
     live: %{db: db, host: "ws", rev: 1},
     at: %{db: db, host: "ws", account: "work"}}
  end

  defp prepare(ctx, settings, more \\ %{}) do
    data = Map.merge(%{settings: settings, live: ctx.live}, more)
    Accounts.prepare(ctx.accounts, "work", data)
  end

  defp write!(path, settings), do: File.write!(path, JSON.encode!(settings))
  defp read!(path), do: JSON.decode!(File.read!(path))
  defp launch(ctx, kind), do: read!(Path.join([ctx.dir, "framework", "#{kind}.settings.json"]))
  defp row(ctx), do: with({:ok, rows} <- LiveKeys.read(ctx.at), do: rows[@key])

  test "a row in a state of a newer build is left alone, and so is its key in the file", ctx do
    assert {:ok, _} = prepare(ctx, %{@key => false})
    assert row(ctx).state == :written
    state = "UPDATE account_settings SET state = 'paused'"
    table = "CREATE TABLE IF NOT EXISTS agents (id INTEGER PRIMARY KEY);"

    {:ok, _} =
      Store.write(ctx.live.db, table, &Store.query(&1, state, []), wait: TestHost.scaled(1_000))

    before = row(ctx)
    assert before.state == :unknown

    # Our value, another and none, each with the key declared the same, anew and no more.
    for held <- [%{@key => false}, %{@key => true}, %{}],
        declared <- [%{@key => false}, %{@key => true}, %{}] do
      write!(ctx.user, held)
      live = %{ctx.live | rev: 2}
      assert {:ok, _} = prepare(ctx, declared, %{live: live})
      assert Map.take(read!(ctx.user), [@key]) == held
      assert row(ctx) == before
      # A new session still gets the declared value.
      assert Map.take(launch(ctx, :parent), [@key]) == declared
    end

    sql = "SELECT state FROM account_settings"

    assert {:ok, [["paused"]]} =
             Store.write(ctx.live.db, table, &Store.query(&1, sql, []),
               wait: TestHost.scaled(1_000)
             )
  end

  # Another writer, who writes just before the reads whose numbers `at` names; the first is 1.
  defp reader(at, change) do
    count = :counters.new(1, [])

    fn path ->
      :counters.add(count, 1, 1)
      n = :counters.get(count, 1)
      if n in at, do: change.(n)
      File.read(path)
    end
  end

  test "a declared live key goes into settings.json and out of the launch files", ctx do
    # What an earlier build left: the key in the launch files, and a person's own settings.
    assert {:ok, _} = prepare(ctx, %{@key => false}, %{live: nil})
    assert launch(ctx, :parent)[@key] == false
    own = %{"theme" => "dark", "env" => %{"A" => "1"}, "n" => 1.5, "none" => nil, @key => true}
    write!(ctx.user, own)
    File.chmod!(ctx.user, 0o640)

    settings = %{@key => false, "autoCompactWindow" => 300_000, "feedbackSurveyRate" => 0}
    assert {:ok, _} = prepare(ctx, settings)

    assert Map.delete(read!(ctx.user), "permissions") == %{own | @key => false}
    assert Bitwise.band(File.stat!(ctx.user).mode, 0o777) == 0o640

    for kind <- [:parent, :delegate] do
      refute Map.has_key?(launch(ctx, kind), @key)
      assert %{"autoCompactWindow" => 300_000, "feedbackSurveyRate" => 0} = launch(ctx, kind)
    end

    assert %{state: :written, value: false, before: {:ok, true}, rev: 1, set_backs: []} = row(ctx)
    assert is_integer(row(ctx).written_at)

    # A start that changes nothing writes nothing: every write makes each session post.
    # The read time says nothing about a write: the start and this test read the file.
    state = fn -> {row(ctx), %{File.stat!(ctx.user, time: :posix) | atime: nil}} end
    before = state.()
    assert {:ok, _} = prepare(ctx, settings)
    assert state.() == before
    refute Map.has_key?(launch(ctx, :parent), @key)
  end

  test "a key a kind names, or whose value is no boolean, stays in the launch files", ctx do
    assert {:ok, _} = prepare(ctx, %{@key => false}, %{by_kind: %{delegate: %{@key => nil}}})
    assert launch(ctx, :parent)[@key] == false
    refute Map.has_key?(launch(ctx, :delegate), @key)
    refute Map.has_key?(read!(ctx.user), @key)

    assert {:ok, _} = prepare(ctx, %{@key => "no"})
    assert launch(ctx, :parent)[@key] == "no"
    refute Map.has_key?(read!(ctx.user), @key)
    assert row(ctx) == nil

    # Written, and then named by a kind: back in the launch files, out of settings.json.
    assert {:ok, _} = prepare(ctx, %{@key => false})
    assert read!(ctx.user)[@key] == false
    assert {:ok, _} = prepare(ctx, %{@key => false}, %{by_kind: %{main: %{@key => true}}})
    assert launch(ctx, :parent)[@key] == true and launch(ctx, :delegate)[@key] == false
    refute Map.has_key?(read!(ctx.user), @key)
    assert row(ctx) == nil
  end

  test "a key no longer declared gives back what was there, unless another value is", ctx do
    write!(ctx.user, %{@key => true})
    assert {:ok, _} = prepare(ctx, %{@key => false})
    assert {:ok, _} = prepare(ctx, %{})
    assert read!(ctx.user)[@key] == true
    assert row(ctx) == nil

    write!(ctx.user, %{})
    assert {:ok, _} = prepare(ctx, %{@key => false})
    assert {:ok, _} = prepare(ctx, %{})
    refute Map.has_key?(read!(ctx.user), @key)

    assert {:ok, _} = prepare(ctx, %{@key => false})
    write!(ctx.user, %{@key => true})
    assert {:ok, _} = prepare(ctx, %{})
    assert read!(ctx.user)[@key] == true
    assert row(ctx) == nil
  end

  test "another value is set back three times in an hour, then the key is contested", ctx do
    assert {:ok, _} = prepare(ctx, %{@key => false})

    for n <- 1..3 do
      write!(ctx.user, Map.put(read!(ctx.user), @key, true))
      assert {:ok, _} = prepare(ctx, %{@key => false})
      assert read!(ctx.user)[@key] == false
      assert %{state: :written, theirs: {:ok, true}, set_backs: backs} = row(ctx)
      assert length(backs) == n
    end

    write!(ctx.user, Map.put(read!(ctx.user), @key, true))

    # The same config started again declares nothing new, so it does not end the contest.
    for _ <- 1..2 do
      assert {:ok, _} = prepare(ctx, %{@key => false})
      assert read!(ctx.user)[@key] == true
      assert %{state: :contested, value: false, theirs: {:ok, true}} = row(ctx)
      refute Map.has_key?(launch(ctx, :parent), @key)
    end

    # A new declaration does.
    assert {:ok, _} = prepare(ctx, %{@key => true}, rev(ctx, 2))
    assert %{state: :written, value: true, rev: 2, set_backs: []} = row(ctx)
  end

  test "a start cut between the row, the file and the settle is gone on with", ctx do
    declared = %{@key => false}
    write!(ctx.user, %{@key => true})

    # Cut before the file: the row is fresh. What the person sets meanwhile is `before`.
    {fresh, _} = LiveKeys.decide(%{}, %{@key => true}, %{rev: 1, keys: declared}, 1)
    :ok = LiveKeys.store(ctx.at, %{}, fresh, wait: TestHost.scaled(1_000))
    write!(ctx.user, %{"theme" => "dark"})
    assert {:ok, _} = prepare(ctx, declared)
    assert %{state: :written, before: :error, rev: 1} = row(ctx)

    # Cut after the file: our own value is never taken as `before`.
    {:ok, written} = LiveKeys.read(ctx.at)
    :ok = LiveKeys.store(ctx.at, written, fresh, wait: TestHost.scaled(1_000))
    assert {:ok, _} = prepare(ctx, declared)
    assert %{state: :written, before: {:ok, true}} = row(ctx)

    # A removal cut after its file, then declared again: `before` is what the file holds now.
    {:ok, written} = LiveKeys.read(ctx.at)

    :ok =
      LiveKeys.store(ctx.at, written, put_in(written[@key].state, :removing),
        wait: TestHost.scaled(1_000)
      )

    write!(ctx.user, %{})
    assert {:ok, _} = prepare(ctx, declared)
    assert %{state: :written, before: :error} = row(ctx)
  end

  # F-895's new-6: the row says the new value, and the file still holds the one before it.
  test "a change cut before its file, then a removal, leaves no value of ours", ctx do
    for theirs <- [%{}, %{@key => true}] do
      write!(ctx.user, theirs)
      assert {:ok, _} = prepare(ctx, %{@key => false})
      cut!(ctx, %{@key => true})
      assert read!(ctx.user)[@key] == false

      assert {:ok, _} = prepare(ctx, %{})
      assert Map.delete(read!(ctx.user), "permissions") == theirs
      assert row(ctx) == nil
    end
  end

  test "a change cut before its file, then the older value declared again", ctx do
    assert {:ok, _} = prepare(ctx, %{@key => false})
    cut!(ctx, %{@key => true})
    assert %{state: :writing, value: true, was: {:ok, false}} = row(ctx)

    assert {:ok, _} = prepare(ctx, %{@key => false}, rev(ctx, 3))
    assert read!(ctx.user)[@key] == false
    assert %{state: :written, value: false, was: :error, before: :error, rev: 3} = row(ctx)

    # The value that never reached the file is not ours there: a person's own stays.
    write!(ctx.user, %{@key => true})
    assert {:ok, _} = prepare(ctx, %{})
    assert read!(ctx.user)[@key] == true
  end

  test "an act writes a prepared account's files by the start's own step", ctx do
    act = fn value, rev ->
      data = %{settings: %{@key => value, "theme" => "x"}, live: %{ctx.live | rev: rev}}
      Accounts.apply_declared(ctx.accounts, "work", data)
    end

    assert act.(true, 2) == {:refused, {:not_prepared, "work"}}
    refute File.exists?(ctx.user)

    assert {:ok, _} = prepare(ctx, %{@key => false})
    assert act.(true, 2) == {:ok, %{in_settings: [@key], skipped: nil}}
    assert read!(ctx.user)[@key] == true
    assert %{state: :written, value: true, rev: 2} = row(ctx)
    assert %{"theme" => "x"} = parent = launch(ctx, :parent)
    refute Map.has_key?(parent, @key)

    # A file that is no JSON object is refused before anything is written.
    File.write!(ctx.user, "[1]")
    assert act.(false, 3) == {:refused, {:not_settings, ctx.user}}
    assert {row(ctx).rev, launch(ctx, :parent), File.read!(ctx.user)} == {2, parent, "[1]"}

    # A link is not written, and the launch files carry the key.
    target = Path.join(ctx.dir, "elsewhere.json")
    File.rename!(ctx.user, target)
    File.ln_s!(target, ctx.user)
    assert act.(false, 3) == {:ok, %{in_settings: [], skipped: {:symlink, ctx.user}}}
    assert launch(ctx, :parent)[@key] == false
  end

  defp rev(ctx, rev), do: %{live: %{ctx.live | rev: rev}}

  # A tree that died with its rows stored and its file not written.
  defp cut!(ctx, declared) do
    {:ok, rows} = LiveKeys.read(ctx.at)
    {new, _} = LiveKeys.decide(rows, read!(ctx.user), %{rev: 2, keys: declared}, 1)
    :ok = LiveKeys.store(ctx.at, rows, new, wait: TestHost.scaled(1_000))
  end

  test "a linked settings.json leaves the key in the launch files, then takes it", ctx do
    assert {:ok, _} = prepare(ctx, %{@key => false})
    target = Path.join(ctx.dir, "elsewhere.json")
    File.rename!(ctx.user, target)
    File.ln_s!(target, ctx.user)

    log = capture_log(fn -> assert {:ok, _} = prepare(ctx, %{@key => false}) end)
    assert log =~ "work: {:symlink" and log =~ "keep: #{@key}"
    assert launch(ctx, :parent)[@key] == false

    File.rm!(ctx.user)
    assert {:ok, _} = prepare(ctx, %{@key => false})
    assert read!(ctx.user)[@key] == false
    refute Map.has_key?(launch(ctx, :parent), @key)
  end

  test "a settings.json that is no JSON object is left, and the launch files keep the key", ctx do
    assert {:ok, _} = prepare(ctx, %{@key => false})
    text = ~s({"token": "s3cret")
    File.write!(ctx.user, text)

    log = capture_log(fn -> assert {:ok, _} = prepare(ctx, %{@key => false}) end)
    assert log =~ "work: {:not_settings" and log =~ "keep: #{@key}"
    refute log =~ "s3cret"
    assert File.read!(ctx.user) == text
    assert launch(ctx, :parent)[@key] == false
  end

  test "a busy settings.json stops no start: the launch files keep the key", ctx do
    write!(ctx.user, %{"n" => 0})
    read = reader([2, 4, 6], &write!(ctx.user, %{"n" => &1}))
    more = %{live: Map.put(ctx.live, :read, read)}

    declared = %{@key => false, "cleanupPeriodDays" => 3650}
    log = capture_log(fn -> assert {:ok, _} = prepare(ctx, declared, more) end)
    assert log =~ "work: {:file_busy" and log =~ "keep: #{@key}"
    assert log =~ "the account's old chats may be deleted"
    assert read!(ctx.user) == %{"n" => 6}
    assert launch(ctx, :parent)[@key] == false and launch(ctx, :delegate)[@key] == false
    assert %{state: :fresh, before: :error} = row(ctx)

    # The next start tries again.
    assert {:ok, _} = prepare(ctx, %{@key => false})
    assert %{"n" => 6, @key => false} = read!(ctx.user)
    refute Map.has_key?(launch(ctx, :parent), @key)
    assert %{state: :written} = row(ctx)
  end

  test "a tree start takes a live key out of a live agent's own file", ctx do
    {:ok, account} = prepare(ctx, %{@key => false}, %{live: nil})
    assert {:ok, path, _} = Accounts.overlay(account, :parent, "app-main", %{"theme" => "x"})
    assert read!(path)[@key] == false

    {:ok, account} = prepare(ctx, %{@key => false})
    assert {:ok, ^path} = Accounts.refresh_overlay(account, :parent, "app-main", %{}, %{})
    refute Map.has_key?(read!(path), @key)
    assert read!(path)["theme"] == "x"

    # An agent's own option still wins, from its own file.
    own = %{@key => true}
    assert {:ok, ^path} = Accounts.refresh_overlay(account, :parent, "app-main", own, %{})
    assert read!(path)[@key] == true
  end
end
