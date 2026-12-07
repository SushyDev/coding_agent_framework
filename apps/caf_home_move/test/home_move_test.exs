defmodule CodingAgentFramework.HomeMoveTest do
  # A temp tree stands in for a workstation's homes, and moves to a second temp root as this
  # VM's own user: `chown: false` leaves owners and modes alone, and lets the run go on as a
  # user that is not root. Every other step runs as it would for the operator.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{HomeMove, Store}
  alias CodingAgentFramework.HomeMove.{Files, Journal}
  alias Exqlite.Sqlite3

  import CodingAgentFramework.TestHost, only: [program!: 1, test_dir: 0, user: 0]

  doctest HomeMove
  doctest Files
  doctest Journal

  @git_env [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

  setup do
    root = test_dir()
    old = Path.join(root, "old/agents")
    new = Path.join(root, "new/agents")
    account = Path.join(root, "old/claude-a")
    new_account = Path.join(root, "new/accounts/a")
    File.mkdir_p!(Path.join(root, "new/accounts"))
    File.mkdir_p!(old)

    repo = Path.join(old, "checkouts/repo")
    {w1, w2} = {Path.join(old, "worktrees/w1"), Path.join(old, "worktrees/w2")}
    File.mkdir_p!(repo)
    git = fn args -> {_, 0} = System.cmd(program!(:git), ["-C", repo | args], env: @git_env) end
    git.(["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "README"), "a repo\n")
    git.(["add", "README"])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"])
    git.(["worktree", "add", "-q", "-b", "one", w1])
    git.(["worktree", "add", "-q", "-b", "two", w2])

    db(Path.join(old, "caf.db"), [
      "CREATE TABLE agents (name TEXT PRIMARY KEY, pid INTEGER, proc_start TEXT, cwd TEXT, options TEXT)",
      "CREATE TABLE jobs (id TEXT PRIMARY KEY, state TEXT, worktree TEXT)",
      {"INSERT INTO agents VALUES (?1, NULL, NULL, ?2, ?3)",
       ["builder", w1, JSON.encode!(%{"repo" => repo, "n" => 1})]},
      {"INSERT INTO agents VALUES (?1, NULL, NULL, ?2, NULL)", ["other", w2]},
      {"INSERT INTO jobs VALUES ('j1', 'exited', ?1)", [w1]}
    ])

    File.write!(
      Path.join(old, "notes.txt"),
      "the checkout is #{repo}; #{old}2 is another place\n"
    )

    File.ln_s!(repo, Path.join(old, "repo-link"))

    File.mkdir_p!(Path.join([account, "projects", Files.encode(w1)]))
    claude = JSON.encode!(%{"projects" => %{w1 => %{"trust" => true}, repo => %{}}})
    File.write!(Path.join(account, ".claude.json"), claude)

    File.write!(
      Path.join([account, "projects", Files.encode(w1), "s.jsonl"]),
      ~s({"cwd":"#{w1}"}\n)
    )

    {group, 0} = System.cmd(program!(:id), ["-gn"])

    {:ok, move} =
      HomeMove.new(
        home: {old, new},
        trees: [{account, new_account}],
        renames: [{"checkouts", "projects"}],
        user: user(),
        group: String.trim(group),
        programs: %{git: program!(:git), id: program!(:id), ps: program!(:ps)},
        chown: false
      )

    %{
      root: root,
      old: old,
      new: new,
      account: account,
      new_account: new_account,
      move: move,
      w1: w1,
      repo: repo
    }
  end

  defp db(path, statements) do
    {:ok, db} = Sqlite3.open(path)

    for statement <- statements do
      case statement do
        {sql, args} ->
          {:ok, stmt} = Sqlite3.prepare(db, sql)
          :ok = Sqlite3.bind(stmt, args)
          :done = Sqlite3.step(db, stmt)
          Sqlite3.release(db, stmt)

        sql ->
          :ok = Sqlite3.execute(db, sql)
      end
    end

    Sqlite3.close(db)
  end

  defp rows(path, sql) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    Sqlite3.close(db)
    rows
  end

  test "the dry run changes nothing and lists every move, rename, rewrite and chown", c do
    before = Files.digest(c.root)
    {:ok, %{check: :ok, actions: actions}} = HomeMove.plan(c.move)
    assert Files.digest(c.root) == before

    assert {:move, c.old, c.new, :rename} in actions
    assert {:move, c.account, c.new_account, :rename} in actions
    assert {:rename, Path.join(c.old, "checkouts"), Path.join(c.new, "projects")} in actions
    assert {:text, Path.join(c.old, "notes.txt"), 1} in actions
    assert {:text, Path.join(c.account, ".claude.json"), 2} in actions
    assert {:text, Path.join(c.w1, ".git"), 1} in actions

    assert {:link, Path.join(c.old, "repo-link"), c.repo, Path.join(c.new, "projects/repo")} in actions

    assert {:sqlite, Path.join(c.old, "caf.db"), "agents", "cwd", 2} in actions
    assert {:sqlite, Path.join(c.old, "caf.db"), "agents", "options", 1} in actions
    assert {:sqlite, Path.join(c.old, "caf.db"), "jobs", "worktree", 1} in actions

    folder = Path.join(c.account, "projects/#{Files.encode(c.w1)}")

    new_folder =
      Path.join(c.account, "projects/#{Files.encode(Path.join(c.new, "worktrees/w1"))}")

    assert {:folder, folder, new_folder} in actions
    assert {:repair, c.repo, [c.w1, Path.join(c.old, "worktrees/w2")]} in actions
    assert {:chown_skipped, c.new} in actions
    assert {:remove, c.old} in actions
  end

  test "an apply moves and rewrites everything, and its verify passes", c do
    assert {:ok, steps} = HomeMove.run(c.move)
    assert {"verify", :passed} in steps
    assert {"chown", :skipped} in steps
    assert HomeMove.problems(c.move) == {:ok, []}

    new_w1 = Path.join(c.new, "worktrees/w1")
    db = Path.join(c.new, "caf.db")
    assert [[^new_w1]] = rows(db, "SELECT cwd FROM agents WHERE name = 'builder'")
    [[options]] = rows(db, "SELECT options FROM agents WHERE name = 'builder'")
    assert JSON.decode!(options)["repo"] == Path.join(c.new, "projects/repo")

    claude = c.new_account |> Path.join(".claude.json") |> File.read!() |> JSON.decode!()

    assert Map.keys(claude["projects"]) |> Enum.sort() ==
             Enum.sort([new_w1, Path.join(c.new, "projects/repo")])

    assert File.dir?(Path.join([c.new_account, "projects", Files.encode(new_w1)]))
    assert File.read!(Path.join(c.new, "notes.txt")) =~ "#{c.old}2 is another place"

    {list, 0} =
      System.cmd(program!(:git), ["-C", Path.join(c.new, "projects/repo"), "worktree", "list"])

    assert list =~ new_w1
    refute list =~ "prunable"

    # A rename leaves the old home empty and the account's old place gone.
    assert File.ls!(c.old) == []
    refute File.exists?(c.account)
  end

  test "a second apply is a no-op", c do
    {:ok, _} = HomeMove.run(c.move, remove_old: true)
    before = {Files.digest(c.new), Files.digest(c.new_account)}
    {:ok, steps} = HomeMove.run(c.move, remove_old: true)
    assert Enum.all?(steps, &match?({_, :journaled}, &1))
    assert {Files.digest(c.new), Files.digest(c.new_account)} == before
    refute File.exists?(c.old)
  end

  test "a run that died between steps goes on from the journal", c do
    {:ok, steps} = HomeMove.run(c.move, until: "rename checkouts")
    assert List.last(steps) == {"rename checkouts", :renamed}

    # It died after the rename's work and before its end was journaled, with a file half written.
    journal = Journal.path(c.new)
    lines = journal |> File.read!() |> String.split("\n", trim: true)
    File.write!(journal, Enum.join(Enum.drop(lines, -1), "\n") <> "\ndone rew")
    stray = Path.join(c.new, "notes.txt" <> Files.tmp_suffix())
    File.write!(stray, "half")

    {:ok, steps} = HomeMove.run(c.move, remove_old: true)
    assert {"move 0", :journaled} in steps
    assert {"rename checkouts", :nothing} in steps
    assert {"verify", :passed} in steps
    assert {"remove", [c.old]} in steps
    refute File.exists?(stray)
    refute File.exists?(c.old)
  end

  test "the old prefix anywhere fails the verify, which is not journaled", c do
    {:ok, _} = HomeMove.run(c.move, until: "chown")
    left = Path.join(c.new, "projects/repo/later.txt")
    File.write!(left, "made in #{c.old}/worktrees/w1\n")

    assert {:refused, {"verify", {:verify_failed, [{:old_prefix, [{:text, ^left, 1}]}]}}} =
             HomeMove.run(c.move, remove_old: true)

    {:ok, %{done: done}} = Journal.read(Journal.path(c.new))
    refute "verify" in done
    assert File.dir?(c.old)
  end

  test "a tree not drained is refused, by name, having changed nothing", c do
    {start, 0} =
      System.cmd(program!(:ps), ["-o", "lstart=", "-p", "#{System.pid()}"],
        env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
      )

    db(Path.join(c.old, "caf.db"), [
      {"INSERT INTO agents VALUES ('live', ?1, ?2, NULL, NULL)",
       [String.to_integer(System.pid()), start]},
      "INSERT INTO jobs VALUES ('j2', 'running', NULL)"
    ])

    before = Files.digest(c.root)
    pid = String.to_integer(System.pid())

    assert HomeMove.run(c.move) ==
             {:refused, {:not_drained, [{:agent, "live", pid}, {:job, "j2", "running"}]}}

    assert Files.digest(c.root) == before
  end

  test "a home a tree holds is refused", c do
    lock = Path.join(c.old, "home.lock")
    File.write!(lock, "")
    {:ok, held} = Store.hold(lock)
    assert HomeMove.run(c.move) == {:refused, {:not_drained, [{:home_held, lock}]}}
    Sqlite3.close(held)
  end

  test "a move whose homes nest, either way, is refused", c do
    fields = [trees: [], renames: [], user: "caf", group: "caf", programs: c.move.programs]
    assert HomeMove.new([home: {"/a/b", "/a"}] ++ fields) == {:refused, {:nested, "/a", "/a/b"}}
    assert HomeMove.new([home: {"/a", "/a/b"}] ++ fields) == {:refused, {:nested, "/a", "/a/b"}}
    assert HomeMove.new([home: {"/a/", "/b"}] ++ fields) == {:refused, {:not_absolute, "/a/"}}
  end

  test "a copy across filesystems is compared, and a resume compares again", c do
    target = Path.join(c.root, "copy")
    File.chmod!(Path.join(c.old, "notes.txt"), 0o600)
    assert Files.copy(c.old, target) == {:ok, :copied}
    assert Files.digest(target) == Files.digest(c.old)
    assert Files.move(c.old, target) == {:ok, :copied_before}

    File.write!(Path.join(target, "notes.txt"), "changed")
    assert Files.move(c.old, target) == {:refused, {:copy_differs, target}}
  end

  test "mix caf.move's dry run prints every action, and its apply is refused to a non-root user",
       c do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    args = [
      "--old-home",
      c.old,
      "--new-home",
      c.new,
      "--tree",
      "#{c.account}=#{c.new_account}",
      "--rename",
      "checkouts=projects",
      "--user",
      c.move.user,
      "--group",
      c.move.group
    ]

    before = Files.digest(c.root)
    Mix.Tasks.Caf.Move.run(args)
    assert_received {:mix_shell, :info, ["move " <> _]}
    assert_received {:mix_shell, :info, ["counts: " <> counts]}
    assert counts =~ "2 move"
    assert_received {:mix_shell, :info, ["check: {:refused, {:not_root, " <> _]}
    assert Files.digest(c.root) == before

    assert_raise Mix.Error, ~r/not_root/, fn -> Mix.Tasks.Caf.Move.run(args ++ ["--apply"]) end
    assert Files.digest(c.root) == before
  end
end
