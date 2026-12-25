defmodule CodingAgentFramework.Accounts.LiveKeysTest do
  # F-895: the rows of the keys the framework wrote into an account's `settings.json`.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Accounts.LiveKeys
  alias CodingAgentFramework.{Store, TestHost}

  doctest LiveKeys

  @key "idleCompaction"

  test "set-backs older than an hour do not count" do
    {rows, _} = LiveKeys.decide(%{}, %{}, %{@key => false}, 0)
    row = %{LiveKeys.settled(rows, 0)[@key] | set_backs: [1, 2, 3]}
    now = 3_600_002

    assert {%{@key => %{state: :writing, set_backs: [3, ^now]}}, %{@key => false}} =
             LiveKeys.decide(%{@key => row}, %{@key => true}, %{@key => false}, now)
  end

  # The live keys are booleans; three values show which one is kept.
  test "two changes cut before the file keep the value the file still holds" do
    {rows, held} = LiveKeys.decide(%{}, %{@key => 0}, %{@key => 1}, 1)
    {rows, _} = rows |> LiveKeys.settled(2) |> LiveKeys.decide(held, %{@key => 2}, 3)
    {rows, _} = LiveKeys.decide(rows, held, %{@key => 3}, 4)
    assert %{state: :writing, value: 3, was: {:ok, 1}, before: {:ok, 0}} = rows[@key]

    assert {%{@key => %{state: :removing}} = removing, %{@key => 0}} =
             LiveKeys.decide(rows, held, %{}, 5)

    # The removal cut too, and the key declared again: 1 is still ours, never a `before`.
    assert {%{@key => %{state: :writing, before: {:ok, 0}, was: {:ok, 1}}}, %{@key => 4}} =
             LiveKeys.decide(removing, held, %{@key => 4}, 6)

    # Any other value is the person's, and so is 1 once the file was seen to hold 3.
    assert LiveKeys.decide(rows, %{@key => 9}, %{}, 5) == {%{}, %{@key => 9}}
    seen = LiveKeys.settled(rows, 5)
    assert seen[@key].was == :error
    assert LiveKeys.decide(seen, held, %{}, 6) == {%{}, held}
  end

  test "a store not made yet has no rows, and a read makes no file" do
    db = Path.join(TestHost.test_dir(), "none-#{System.unique_integer([:positive])}.db")
    assert LiveKeys.read(%{db: db, host: "ws", account: "work"}) == {:ok, %{}}
    refute File.exists?(db)
  end

  test "an earlier build's store reads as no rows, and gets the table with the first one" do
    db = Path.join(TestHost.test_dir(), "older-#{System.unique_integer([:positive])}.db")
    {:ok, old} = Store.open(db, "CREATE TABLE IF NOT EXISTS agents (id INTEGER PRIMARY KEY);")
    Store.let_go(old)
    at = %{db: db, host: "ws", account: "work"}
    assert LiveKeys.read(at) == {:ok, %{}}

    # A `before` of any JSON value comes back as it was, a null too, and an absent one apart.
    for held <- [%{}, %{@key => nil}, %{@key => %{"a" => [1.5, "x"]}}] do
      {rows, _} = LiveKeys.decide(%{}, held, %{@key => false}, 1)
      assert :ok = LiveKeys.store(at, %{}, rows)
      assert LiveKeys.read(at) == {:ok, rows}
      assert rows[@key].before == Map.fetch(held, @key)
      assert :ok = LiveKeys.store(at, rows, %{})
      assert LiveKeys.read(at) == {:ok, %{}}
    end
  end

  test "an import's `before` stays when the framework stores the same row" do
    db = Path.join(TestHost.test_dir(), "import-#{System.unique_integer([:positive])}.db")
    at = %{db: db, host: "ws", account: "work"}
    {rows, _} = LiveKeys.decide(%{}, %{}, %{@key => false}, 1)
    seen = LiveKeys.settled(rows, 2)
    :ok = LiveKeys.store(at, %{}, seen)

    assert :ok = LiveKeys.imported(at, %{@key => true})
    :ok = LiveKeys.store(at, seen, put_in(seen[@key].state, :writing))
    assert {:ok, %{@key => %{state: :writing, before: {:ok, true}}}} = LiveKeys.read(at)

    # Rows are one host's and one account's.
    assert LiveKeys.read(%{at | host: "other"}) == {:ok, %{}}
    assert LiveKeys.read(%{at | account: "spare"}) == {:ok, %{}}
  end
end
