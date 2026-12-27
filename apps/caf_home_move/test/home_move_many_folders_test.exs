defmodule CodingAgentFramework.HomeMoveManyFoldersTest do
  # A home whose account has thousands of project folders, each renamed by the move and each
  # a pair of the rewrite's mapping (F-977). The home and the account move by rename, as this
  # VM's own user, with no chown.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.Files
  alias CodingAgentFramework.Store.Places
  alias Exqlite.Sqlite3

  import CodingAgentFramework.TestHost, only: [program!: 1, test_dir: 0, user: 0]

  @folders 3_000

  setup do
    root = test_dir()
    old = Path.join(root, "old/agents")
    new = Path.join(root, "new/agents")
    account = Path.join(root, "old/claude-a")
    new_account = Path.join(root, "new/accounts/a")
    File.mkdir_p!(Path.join(root, "new/accounts"))
    File.mkdir_p!(account)

    # The drain reads the agents table in `caf.db`.
    File.mkdir_p!(old)
    {:ok, db} = Sqlite3.open(Path.join(old, Places.caf_db()))

    :ok =
      Sqlite3.execute(
        db,
        "CREATE TABLE agents (name TEXT PRIMARY KEY, pid INTEGER, proc_start TEXT, cwd TEXT, options TEXT, status TEXT, session_id TEXT)"
      )

    Sqlite3.close(db)

    File.write!(Path.join(account, ".claude.json"), "{}")

    for i <- 0..(@folders - 1) do
      x = Path.join(old, "checkouts/p#{i}")
      File.mkdir_p!(x)
      folder = Path.join([account, "projects", Files.encode(x)])
      File.mkdir_p!(folder)
      t = Path.join(folder, "s.jsonl")
      File.write!(t, ~s({"cwd":"#{x}","transcript":"#{t}"}\n))
    end

    {group, 0} = System.cmd(program!(:id), ["-gn"])

    {:ok, move} =
      HomeMove.new(
        home: {old, new},
        trees: [{account, new_account}],
        renames: [{"checkouts", "projects"}],
        user: user(),
        group: String.trim(group),
        host: "laptop",
        programs: Map.new(~w(git id ps chown sync cp find stat)a, &{&1, program!(&1)}),
        chown: false
      )

    %{old: old, new: new, new_account: new_account, move: move}
  end

  @tag timeout: 600_000
  test "F-977: a home with thousands of project folders moves whole, each transcript naming its new folder",
       c do
    assert {:ok, _} = HomeMove.run(c.move)
    assert {:ok, _} = HomeMove.run(c.move, after: true)

    for i <- [0, div(@folders, 2), @folders - 1] do
      x = Path.join(c.new, "projects/p#{i}")
      folder = Path.join([c.new_account, "projects", Files.encode(x)])
      t = Path.join(folder, "s.jsonl")
      assert File.read!(t) == ~s({"cwd":"#{x}","transcript":"#{t}"}\n)
    end
  end
end
