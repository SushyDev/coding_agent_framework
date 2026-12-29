defmodule CodingAgentFramework.Accounts.DeclaredTest do
  # F-895 (`LiveSettings.tla`): what a tree start and an act declare, and what is said of an act
  # that a tree start replaces.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.Accounts.Declared
  alias CodingAgentFramework.{Store, TestHost}

  doctest Declared

  @old %{"idleCompaction" => false, "theme" => "secret-old"}
  @new %{"idleCompaction" => true, "theme" => "secret-new"}

  setup do
    db = Path.join(TestHost.test_dir(), "declared-#{System.unique_integer([:positive])}.db")
    # A store of an earlier build has no such table.
    {:ok, old} = Store.open(db, "CREATE TABLE IF NOT EXISTS agents (id INTEGER PRIMARY KEY);")
    Store.let_go(old)
    {:ok, at: %{db: db, host: "ws"}}
  end

  test "a start with the same config keeps the rev, and another config is a new one", %{at: at} do
    assert Declared.newest(at) == {:ok, nil}
    kinds = %{delegate: %{"theme" => nil}}
    assert {:ok, %{rev: 1, by: "config", in_config: true}} = Declared.start(at, @old, kinds, 1)
    assert {:ok, %{rev: 1, declared_at: 1}} = Declared.start(at, @old, kinds, 2)

    assert {:ok, %{rev: 2}} = Declared.start(at, @new, kinds, 3)
    assert {:ok, %{rev: 3, by_kind: %{}}} = Declared.start(at, @new, %{}, 4)
    assert {:ok, %{replaced: :replaced}} = Declared.get(at, 2)

    # Each host has its own.
    assert Declared.newest(%{at | host: "other"}) == {:ok, nil}
    assert {:ok, %{rev: 1}} = Declared.start(%{at | host: "other"}, @new, %{}, 5)
    assert {:ok, %{rev: 3, replaced: nil}} = Declared.newest(at)
  end

  test "an act the config never had is said to be not stored when a start replaces it", %{at: at} do
    {:ok, _} = Declared.start(at, @old, %{}, 1)
    assert Declared.act(at, @new, "operator", 2) == {:ok, 2}

    log =
      capture_log(fn -> assert {:ok, %{rev: 3, settings: @old}} = start(at, @old) end)

    assert log =~ "operator declared (rev 2)" and log =~ "(rev 3): idleCompaction, theme"
    refute log =~ "secret"
    assert {:ok, %{replaced: :not_stored, settings: @new}} = Declared.get(at, 2)

    # Said once: the next start declares nothing new.
    refute capture_log(fn -> assert {:ok, %{rev: 3}} = start(at, @old) end) =~ "operator declared"
  end

  test "an act a start found in the config is replaced as any declaration", %{at: at} do
    {:ok, _} = Declared.start(at, @old, %{}, 1)
    {:ok, 2} = Declared.act(at, @new, "operator", 2)
    assert {:ok, %{in_config: false}} = Declared.newest(at)
    assert {:ok, %{rev: 2, by: "operator", in_config: true}} = start(at, @new)

    refute capture_log(fn -> assert {:ok, %{rev: 3}} = start(at, @old) end) =~ "operator declared"
    assert {:ok, %{replaced: :replaced}} = Declared.get(at, 2)
  end

  test "each act is a new rev, the same settings too, and the kinds' own stay", %{at: at} do
    {:ok, _} = Declared.start(at, @old, %{main: %{"theme" => "m"}}, 1)
    assert Declared.act(at, @old, "operator", 2) == {:ok, 2}
    assert Declared.act(at, @new, "operator", 3) == {:ok, 3}
    assert {:ok, %{replaced: :replaced}} = Declared.get(at, 2)
    assert {:ok, %{by_kind: %{"main" => %{"theme" => "m"}}}} = Declared.newest(at)
  end

  test "an act of a key the config alone declares is refused, and stores nothing", %{at: at} do
    assert Declared.act(at, @new, "operator", 1) == {:refused, :not_declared}
    {:ok, _} = Declared.start(at, @old, %{}, 1)

    for key <- Declared.config_only() do
      assert Declared.act(at, Map.put(@new, key, nil), "operator", 2) ==
               {:refused, {:config_only, [key]}}
    end

    assert Declared.act(at, %{theme: "x"}, "operator", 2) == {:refused, {:bad, :settings}}
    assert Declared.act(at, [], "operator", 2) == {:refused, {:bad, :settings}}
    bad = %{"theme" => {:no, :json}}
    assert Declared.act(at, bad, "operator", 2) == {:refused, {:not_json, :settings}}
    assert {:ok, %{rev: 1}} = Declared.newest(at)
  end

  test "the config's own keys are stored nowhere, and make no new declaration", %{at: at} do
    config = Map.put(@old, "env", %{"TOKEN" => "s3cr3t"})
    kinds = %{main: %{"hooks" => %{"x" => "s3cr3t"}}}
    assert {:ok, %{rev: 1, settings: @old}} = Declared.start(at, config, kinds, 1)
    assert {:ok, %{rev: 1} = declared} = Declared.start(at, @old, %{main: %{}}, 2)
    assert Declared.settings(declared, config) == config

    {:ok, db} = Store.open_read_only(at.db)
    refute inspect(Store.query(db, "SELECT * FROM settings_declared", [])) =~ "s3cr3t"
    Store.let_go(db)
  end

  defp start(at, settings), do: Declared.start(at, settings, %{}, 9)
end
