defmodule CodingAgentFramework.HomeMove.SnapshotTest do
  # A temp tree stands in for a workstation's homes, with a Claude Code config folder inside the
  # home and another as a tree of its own, each holding a fake credential. The snapshot and the
  # dry run on it run as this VM's user. Not async: the mix tasks' test sets the global shell.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.{Files, Report, Snapshot}
  alias Exqlite.Sqlite3

  import CodingAgentFramework.TestHost, only: [program!: 1, test_dir: 0, user: 0]

  @git_env [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
  @secret "SECRET-TOKEN-4711"

  setup do
    root = test_dir()
    old = Path.join(root, "old/agents")
    account = Path.join(root, "old/claude-b")
    File.mkdir_p!(Path.join(root, "new/accounts"))

    repo = Path.join(old, "checkouts/repo")
    {w1, w2} = {Path.join(old, "worktrees/w1"), Path.join(old, "worktrees/w2")}
    File.mkdir_p!(repo)
    git = fn args -> {_, 0} = System.cmd(program!(:git), ["-C", repo | args], env: @git_env) end
    git.(["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "paths.txt"), "#{repo}\n")
    git.(["add", "paths.txt"])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"])
    git.(["worktree", "add", "-q", "-b", "one", w1])
    git.(["worktree", "add", "-q", "-b", "two", w2])
    git.(["remote", "add", "origin", "https://#{@secret}@example.com/repo.git"])

    db(Path.join(old, "caf.db"), [
      "CREATE TABLE agents (name TEXT PRIMARY KEY, pid INTEGER, proc_start TEXT, cwd TEXT, options TEXT, status TEXT)",
      "CREATE TABLE jobs (id TEXT PRIMARY KEY, state TEXT, worktree TEXT)",
      {"INSERT INTO agents VALUES ('builder', NULL, NULL, ?1, ?2, 'idle')",
       [w1, JSON.encode!(%{"repo" => repo})]},
      {"INSERT INTO agents VALUES ('other', NULL, NULL, ?1, NULL, 'stopped')", [w2]},
      {"INSERT INTO agents VALUES ('lost', NULL, NULL, ?1, NULL, 'idle')",
       [Path.join(old, "worktrees/lost")]},
      {"INSERT INTO jobs VALUES ('j1', 'exited', ?1)", [w1]}
    ])

    File.mkdir_p!(Path.join(old, "parts"))

    db(Path.join(old, "parts/store.db"), [
      "CREATE TABLE places (path TEXT, secret TEXT)",
      {"INSERT INTO places VALUES (?1, ?2)", [repo, @secret]}
    ])

    notes = Path.join(old, "notes.txt")
    File.write!(notes, "#{repo} and #{old}2; #{@secret}\n")
    File.ln!(notes, Path.join(old, "notes.hard"))
    File.ln_s!(repo, Path.join(old, "repo-link"))
    {:ok, socket} = :gen_tcp.listen(0, ifaddr: {:local, Path.join(old, "tmux.sock")})
    :gen_tcp.close(socket)

    inside = Path.join(old, "accounts/a/claude")
    config(inside, %{w2 => %{"history" => [@secret]}}, [w2])
    config(account, %{w1 => %{"trust" => true}, repo => %{}}, [w1, old <> "-other"])

    {group, 0} = System.cmd(program!(:id), ["-gn"])

    fields = [
      home: {old, Path.join(root, "new/agents")},
      trees: [{account, Path.join(root, "new/accounts/b")}],
      renames: [{"checkouts", "projects"}],
      user: user(),
      group: String.trim(group),
      programs: programs()
    ]

    {:ok, move} = HomeMove.new(fields ++ [chown: false])
    %{root: root, old: old, account: account, inside: inside, move: move, fields: fields}
  end

  # A Claude Code config folder with a credential, a `.claude.json` with fields beside its
  # projects, and a transcript per project folder.
  defp config(dir, projects, folders) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, ".credentials.json"), JSON.encode!(%{"accessToken" => @secret}))
    File.write!(Path.join(dir, "settings.json"), ~s({"token": "#{@secret}"}))

    claude = %{"projects" => projects, "oauthAccount" => %{"key" => @secret}, "lastCwd" => dir}
    File.write!(Path.join(dir, ".claude.json"), JSON.encode!(claude))

    for folder <- folders do
      path = Path.join([dir, "projects", Files.encode(folder)])
      File.mkdir_p!(path)
      File.write!(Path.join(path, "s.jsonl"), ~s({"cwd":"#{folder}","text":"#{@secret}"}\n))
    end
  end

  defp programs do
    for name <- [:git, :id, :ps, :chown, :sync], into: %{}, do: {name, program!(name)}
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

  defp files(root) do
    root
    |> Files.walk(
      [],
      fn path, stat, acc -> if stat.type == :regular, do: [path | acc], else: acc end,
      objects: true
    )
    |> Enum.reverse()
  end

  # What the snapshot cannot see: the files inside a Claude Code config folder.
  defp seen(actions, configs) do
    Enum.reject(actions, fn action ->
      elem(action, 0) in [:text, :sqlite, :link, :hardlinked] and
        Enum.any?(configs, &String.starts_with?(elem(action, 1), &1 <> "/"))
    end)
  end

  test "the snapshot holds no credential, no transcript, and no field of .claude.json but the projects' keys",
       c do
    before = Files.digest(c.root)
    out = Path.join(c.root, "snap")
    assert {:ok, facts} = Snapshot.take(c.move, out)

    # The trees are as they were: the snapshot only reads them.
    after_take = Map.reject(Files.digest(c.root), fn {key, _} -> key =~ ~r/^snap(\/|$)/ end)
    assert after_take == before

    for file <- files(out) do
      refute File.read!(file) =~ @secret, "#{file} holds the credential"

      refute Path.basename(file) in ~w(.credentials.json settings.json s.jsonl),
             "#{file} is in the snapshot"
    end

    [home, tree] = facts.trees
    assert facts.configs == [c.inside, c.account]
    claude = JSON.decode!(File.read!(Path.join(tree.snap_old, ".claude.json")))
    snap_w1 = Path.join(home.snap_old, "worktrees/w1")

    assert claude == %{
             "projects" => %{snap_w1 => %{}, Path.join(home.snap_old, "checkouts/repo") => %{}}
           }

    assert Enum.sort(File.ls!(Path.join(tree.snap_old, "projects"))) ==
             Enum.sort([Files.encode(snap_w1), Files.encode(c.old <> "-other")])

    assert File.ls!(Path.join([tree.snap_old, "projects", Files.encode(snap_w1)])) == []
    # The manifest names every entry, and how it was made, the credential's folder as one entry.
    manifest = out |> Path.join("manifest.jsonl") |> File.stream!() |> Enum.map(&JSON.decode!/1)

    assert %{"made" => "claude_config", "project_keys" => 2} =
             Enum.find(manifest, &(&1["path"] == c.account))

    refute Enum.any?(manifest, &String.ends_with?(&1["path"], ".credentials.json"))

    assert %{"made" => "socket"} =
             Enum.find(manifest, &(&1["path"] == Path.join(c.old, "tmux.sock")))

    assert %{"made" => "backup"} =
             Enum.find(manifest, &(&1["path"] == Path.join(c.old, "caf.db")))

    assert {:refused, {:out_nests, _, _}} = Snapshot.take(c.move, Path.join(c.old, "snap"))
    assert {:refused, {:out_not_empty, ^out}} = Snapshot.take(c.move, out)
  end

  test "the dry run on the snapshot gives the plan the dry run gives on the fixture", c do
    out = Path.join(c.root, "snap")
    {:ok, _} = Snapshot.take(c.move, out)

    configs = [c.inside, c.account]

    # A chown's count leaves out the config folders' entries, which the snapshot does not hold.
    uncounted = fn actions ->
      for action <- actions do
        case action do
          {:chown, tree, user, group, _n, group_read} -> {:chown, tree, user, group, group_read}
          other -> other
        end
      end
    end

    for chown <- [false, true] do
      move = %{c.move | chown: chown}
      {:ok, %{actions: fixture}} = HomeMove.plan(move)
      assert {:ok, report} = Report.dry_run(move, out)

      assert Enum.sort(uncounted.(seen(report.actions, configs))) ==
               Enum.sort(uncounted.(seen(fixture, configs)))

      # What it cannot see is inside the config folders: their transcripts and settings.
      assert Enum.any?(fixture -- seen(fixture, configs), &(elem(&1, 1) =~ "s.jsonl"))
    end
  end

  test "the report names each problem with its path, its row or file, and what the run does", c do
    out = Path.join(c.root, "snap")
    {:ok, _} = Snapshot.take(c.move, out)
    {:ok, report} = Report.dry_run(c.move, out)
    problems = Enum.map(report.problems, &{&1.kind, &1.path, &1.at})

    assert {:cwd_missing, Path.join(c.old, "worktrees/lost"), "agents row lost (idle)"} in problems
    assert {:hardlinked, Path.join(c.old, "notes.txt"), nil} in problems

    assert {:tracked_text, Path.join(c.old, "checkouts/repo/paths.txt"), "old paths: 1"} in problems

    folder = Path.join([c.account, "projects", Files.encode(c.old <> "-other")])
    assert {:folder_kept, folder, nil} in problems
    assert Enum.any?(report.notes, &String.starts_with?(&1, c.account <> ":"))
    assert {Path.join(out, "old/0"), c.old} in report.mapping
  end

  test "the mix tasks take the snapshot and dry-run on it, and refuse another move", c do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    {old, new} = c.fields[:home]
    [{account, new_account}] = c.fields[:trees]

    json = %{
      home: %{old: old, new: new},
      trees: [%{old: account, new: new_account}],
      renames: [%{from: "checkouts", to: "projects"}],
      user: c.fields[:user],
      group: c.fields[:group]
    }

    config = Path.join(c.root, "move.json")
    File.write!(config, JSON.encode!(json))
    out = Path.join(c.root, "snap")
    before = Files.digest(Path.join(c.root, "old"))

    Mix.Tasks.Caf.Move.Snapshot.run(["--config", config, "--out", out])
    assert_received {:mix_shell, :info, ["mapping (real place -> snapshot place):"]}
    assert_received {:mix_shell, :info, ["  " <> ^old <> " -> " <> _]}

    Mix.Tasks.Caf.Move.run(["--config", config, "--snapshot", out])
    assert_received {:mix_shell, :info, ["dry run on a snapshot taken " <> _ = text]}
    assert text =~ "problems ("
    assert text =~ "cwd_missing"
    assert File.read!(Path.join(out, "report.txt")) =~ "mapping (snapshot place -> real place):"
    assert Files.digest(Path.join(c.root, "old")) == before

    File.write!(config, JSON.encode!(%{json | user: "someone-else"}))

    assert_raise Mix.Error, ~r/snapshot_of_another_move/, fn ->
      Mix.Tasks.Caf.Move.run(["--config", config, "--snapshot", out])
    end
  end
end
