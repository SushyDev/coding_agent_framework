defmodule CodingAgentFramework.HomeMoveTest do
  # A temp tree stands in for a workstation's homes, and moves to a second temp root as this
  # VM's own user: `chown: false` leaves owners and modes alone, and lets the run go on as a
  # user that is not root. Every other step runs as it would for the operator.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{HomeMove, Store}
  alias CodingAgentFramework.HomeMove.{Files, Journal, Listing}
  alias CodingAgentFramework.Store.Places
  alias Exqlite.Sqlite3

  import CodingAgentFramework.TestHost,
    only: [program!: 1, disk_dir: 0, test_timeout: 0, unseen: 2, user: 0]

  doctest HomeMove
  doctest Files
  doctest Journal
  doctest CodingAgentFramework.HomeMove.Encoded
  doctest CodingAgentFramework.HomeMove.Drain, only: [lock_files: 1]

  @git_env [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

  setup do
    root = disk_dir()
    # A new file takes its folder's group on macOS, and the creator's primary group on Linux.
    # The root in the user's primary group gives every file under it that group on both, as a
    # home's files have once the move's chown ran.
    File.chgrp!(root, elem(ids(), 1))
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
    # A tracked file that names a path: the dry run marks it, as the rewrite leaves it changed.
    File.write!(Path.join(repo, "paths.txt"), "#{repo}\n")
    git.(["add", "README", "paths.txt"])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"])
    git.(["worktree", "add", "-q", "-b", "one", w1])
    git.(["worktree", "add", "-q", "-b", "two", w2])

    # Each table in the file the app keeps it in (F-817): a jobs table in `caf.db` hid that
    # the drain never read the jobs' own file.
    db(Path.join(old, Places.caf_db()), [
      "CREATE TABLE agents (name TEXT PRIMARY KEY, pid INTEGER, proc_start TEXT, cwd TEXT, options TEXT, status TEXT, session_id TEXT)",
      {"INSERT INTO agents VALUES (?1, NULL, NULL, ?2, ?3, 'stopped', 's-1')",
       ["builder", w1, JSON.encode!(%{"repo" => repo, "n" => 1})]},
      {"INSERT INTO agents VALUES (?1, NULL, NULL, ?2, NULL, 'stopped', NULL)", ["other", w2]}
    ])

    File.mkdir_p!(Path.join(old, Places.part(:jobs)))

    db(part_db(old, :jobs), [
      "CREATE TABLE jobs (id TEXT PRIMARY KEY, state TEXT, worktree TEXT, host TEXT, run TEXT, deadline INTEGER)",
      {"INSERT INTO jobs VALUES ('j1', 'exited', ?1, 'laptop', NULL, NULL)", [w1]}
    ])

    File.write!(
      Path.join(old, "notes.txt"),
      "the checkout is #{repo}; #{old}2 is another place; /backup#{old}/x is a backup\n"
    )

    File.ln_s!(repo, Path.join(old, "repo-link"))

    File.mkdir_p!(Path.join([account, "projects", Files.encode(w1)]))
    claude = JSON.encode!(%{"projects" => %{w1 => %{"trust" => true}, repo => %{}}})
    File.write!(Path.join(account, ".claude.json"), claude)

    File.write!(
      Path.join([account, "projects", Files.encode(w1), "s.jsonl"]),
      ~s({"cwd":"#{w1}"}\n{"cwd":"#{String.replace(w1, "/", "\\/")}"}\n)
    )

    # A folder of `<old>-other`, which encodes as `<old>/other` would; no such folder is moved.
    File.mkdir_p!(Path.join([account, "projects", Files.encode(old <> "-other")]))

    {group, 0} = System.cmd(program!(:id), ["-gn"])

    {:ok, move} =
      HomeMove.new(
        home: {old, new},
        trees: [{account, new_account}],
        renames: [{"checkouts", "projects"}],
        user: user(),
        group: String.trim(group),
        host: "laptop",
        programs: programs(),
        chown: false
      )

    %{
      root: root,
      w2: w2,
      old: old,
      new: new,
      account: account,
      new_account: new_account,
      move: move,
      w1: w1,
      repo: repo
    }
  end

  # Both calls of a move (F-911): the first through the seal under the hold, then the second
  # with `after: true`. A run that stops at a step of the first makes the first alone.
  # A step that is no step goes to the first call, which refuses it.
  defp both(move, opts \\ []) do
    {held, live} = Enum.split_while(HomeMove.steps(move, true), &(&1 != "verify"))

    if opts[:until] == nil or opts[:until] in live do
      with {:ok, first} <- HomeMove.run(move, Keyword.drop(opts, [:remove_old, :until])),
           {:ok, second} <- HomeMove.run(move, [after: true] ++ opts),
           do: {:ok, first ++ second}
    else
      HomeMove.run(
        move,
        Keyword.drop(opts, if(opts[:until] in held, do: [], else: [:remove_old]))
      )
    end
  end

  defp programs do
    %{
      git: program!(:git),
      id: program!(:id),
      ps: program!(:ps),
      chown: program!(:chown),
      sync: program!(:sync),
      cp: program!(:cp),
      find: program!(:find),
      stat: program!(:stat)
    }
  end

  defp part_db(home, part), do: Path.join(home, Places.db(part))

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
    assert {:text, Path.join(c.repo, "paths.txt"), 1, :tracked} in actions
    assert {:text, Path.join(c.w1, "paths.txt"), 1, :tracked} in actions

    assert {:text, Path.join([c.account, "projects", Files.encode(c.w1), "s.jsonl"]), 2} in actions

    refute Enum.any?(actions, &(match?({:folder, _, _}, &1) and elem(&1, 1) =~ "-other"))

    assert {:link, Path.join(c.old, "repo-link"), c.repo, Path.join(c.new, "projects/repo")} in actions

    assert {:sqlite, Path.join(c.old, Places.caf_db()), "agents", "cwd", 2} in actions
    assert {:sqlite, Path.join(c.old, Places.caf_db()), "agents", "options", 1} in actions
    assert {:sqlite, part_db(c.old, :jobs), "jobs", "worktree", 1} in actions

    folder = Path.join(c.account, "projects/#{Files.encode(c.w1)}")

    new_folder =
      Path.join(c.account, "projects/#{Files.encode(Path.join(c.new, "worktrees/w1"))}")

    assert {:folder, folder, new_folder} in actions
    assert {:repair, c.repo, [c.w1, Path.join(c.old, "worktrees/w2")]} in actions
    assert {:chown_skipped, c.new} in actions
    assert {:remove, c.old} in actions
  end

  test "an apply moves and rewrites everything, and its verify passes", c do
    assert {:ok, steps} = both(c.move)
    assert {"verify", :passed} in steps
    assert {"chown", :skipped} in steps

    new_w1 = Path.join(c.new, "worktrees/w1")
    db = Path.join(c.new, Places.caf_db())
    assert [[^new_w1]] = rows(db, "SELECT cwd FROM agents WHERE name = 'builder'")
    [[options]] = rows(db, "SELECT options FROM agents WHERE name = 'builder'")
    assert JSON.decode!(options)["repo"] == Path.join(c.new, "projects/repo")

    claude = c.new_account |> Path.join(".claude.json") |> File.read!() |> JSON.decode!()

    assert Map.keys(claude["projects"]) |> Enum.sort() ==
             Enum.sort([new_w1, Path.join(c.new, "projects/repo")])

    assert File.dir?(Path.join([c.new_account, "projects", Files.encode(new_w1)]))
    notes = File.read!(Path.join(c.new, "notes.txt"))
    assert notes =~ "#{c.old}2 is another place"
    assert notes =~ "/backup#{c.old}/x is a backup"
    assert File.dir?(Path.join([c.new_account, "projects", Files.encode(c.old <> "-other")]))

    escaped = String.replace(new_w1, "/", "\\/")

    assert File.read!(Path.join([c.new_account, "projects", Files.encode(new_w1), "s.jsonl"])) =~
             escaped

    {list, 0} =
      System.cmd(program!(:git), ["-C", Path.join(c.new, "projects/repo"), "worktree", "list"])

    assert list =~ new_w1
    refute list =~ "prunable"

    # The seal renamed the old home, which kept only its lock, aside (F-911); a rename left the
    # account's old place gone. The lock was held at the rename, so its journal, which SQLite
    # deletes by the old path at the let go, stays beside it; the remove deletes both.
    assert {"prove", :passed} in steps
    assert {"seal", [c.old]} in steps
    assert File.ls!(HomeMove.sealed(c.old)) |> Enum.sort() == ["home.lock", "home.lock-journal"]
    refute File.exists?(c.old)
    refute File.exists?(c.account)
  end

  test "a second apply is a no-op", c do
    {:ok, _} = both(c.move, remove_old: true)
    before = {Files.digest(c.new), Files.digest(c.new_account)}
    {:ok, steps} = both(c.move, remove_old: true)
    assert Enum.all?(steps, &match?({_, :journaled}, &1))
    assert {Files.digest(c.new), Files.digest(c.new_account)} == before
    refute File.exists?(c.old)
  end

  test "a run that died between steps goes on from the journal", c do
    {:ok, steps} = both(c.move, until: "rename checkouts")
    assert List.last(steps) == {"rename checkouts", :renamed}

    # It died after the rename's work and before its end was journaled, with a file half written
    # by a rewrite it began: the rewrite records that first, so the next run sweeps.
    journal = Journal.path(c.new)
    lines = journal |> File.read!() |> String.split("\n", trim: true)
    begun = "entry " <> JSON.encode!(%{step: "rewrite", kind: "begun"})
    File.write!(journal, Enum.join(Enum.drop(lines, -1) ++ [begun], "\n") <> "\ndone rew")
    stray = Path.join(c.new, "notes.txt" <> Files.tmp_suffix())
    File.write!(stray, "half")

    {:ok, steps} = both(c.move, remove_old: true)
    assert {"move 0", :journaled} in steps
    assert {"rename checkouts", :nothing} in steps
    assert {"verify", :passed} in steps
    sealed = HomeMove.sealed(c.old)
    lock = Path.join(sealed, "home.lock")
    assert {"remove", [lock, lock <> "-journal", sealed]} in steps
    refute File.exists?(stray)
    refute File.exists?(c.old)
    refute File.exists?(sealed)
  end

  test "the old prefix anywhere fails the verify, which is not journaled", c do
    {:ok, _} = both(c.move, until: "chown")
    left = Path.join(c.new, "projects/repo/later.txt")
    File.write!(left, "made in #{c.old}/worktrees/w1\n")

    assert {:refused, {"verify", {:verify_failed, [{:old_prefix, [{:text, ^left, 1}]}]}}} =
             both(c.move, remove_old: true)

    {:ok, %{done: done}} = Journal.read(Journal.path(c.new))
    refute "verify" in done
    assert File.dir?(HomeMove.sealed(c.old))
  end

  test "F-911: the prove scans the files the move names first; an old prefix there refuses", c do
    File.write!(Path.join(c.account, "settings.json"), ~s({"hook":"#{c.w1}/hook"}\n))
    settings = Path.join(c.new_account, "settings.json")
    move = %{c.move | first: [settings]}
    {:ok, _} = both(move, until: "chown")
    assert File.read!(settings) =~ Path.join(c.new, "worktrees/w1")

    # A hook written back with the old path after the rewrite: an agent would start and fail.
    File.write!(settings, ~s({"hook":"#{c.w1}/hook"}\n))

    assert both(move) ==
             {:refused, {"prove", {:prove_failed, [{:old_prefix, [{:text, settings, 1}]}]}}}

    assert File.dir?(c.old)
    File.write!(settings, ~s({"hook":"#{Path.join(c.new, "worktrees/w1")}/hook"}\n))
    assert {:ok, steps} = both(move)
    assert {"prove", :passed} in steps
  end

  test "F-911: a file named first must be there and inside a new tree", c do
    missing = Path.join(c.new_account, "settings.json")

    assert both(%{c.move | first: [missing]}) ==
             {:refused, {:first_missing, missing}}

    fields = c.move |> Map.take([:home, :trees, :renames, :user, :group, :host, :programs])
    first = Path.join(c.account, "settings.json")

    assert HomeMove.new(Keyword.new(fields) ++ [first: [first]]) ==
             {:refused, {:first_outside, first}}
  end

  test "F-911: a run cut before a folder's rename goes on; the prove refuses a missing first",
       c do
    # Named at the renamed folder: after `move 0` it is at neither its old nor its new path.
    readme = Path.join(c.new, "projects/repo/README")
    move = %{c.move | first: [readme]}
    {:ok, _} = both(move, until: "move 0")
    refute File.exists?(readme)
    assert {:ok, _} = both(move, until: "chown")

    File.rm!(readme)

    assert both(move) ==
             {:refused, {"prove", {:prove_failed, [{:first_missing, readme}]}}}
  end

  test "F-911: a sealed name there before the move refuses its first run, by its path", c do
    for old <- [c.old, c.account] do
      File.mkdir!(HomeMove.sealed(old))
      assert both(c.move) == {:refused, {:sealed_exists, HomeMove.sealed(old)}}
      assert File.dir?(old)
      File.rmdir!(HomeMove.sealed(old))
    end

    refute File.exists?(c.new)
  end

  test "F-911: a seal cut between its rename and the sync syncs the parent when it goes on", c do
    {:ok, _} = both(c.move, until: "prove")
    File.rename!(c.old, HomeMove.sealed(c.old))

    {sync, log} = fake_sync(c, "noting-sync", c.old, false)
    move = %{c.move | programs: %{c.move.programs | sync: sync}}
    assert {:ok, steps} = both(move, until: "seal")
    assert {"seal", []} in steps
    assert [synced] = lines(log)
    assert synced =~ " #{Path.dirname(c.old)} absent"
  end

  test "F-911: the first call ends at the seal and lets go; the second needs the seal", c do
    journal = Journal.path(c.new)
    assert HomeMove.run(c.move, remove_old: true) == {:refused, :remove_old_needs_after}
    assert HomeMove.run(c.move, after: true) == {:refused, {:not_sealed, journal}}

    assert {:ok, steps} = HomeMove.run(c.move)
    assert List.last(steps) == {"seal", [c.old]}
    refute List.keymember?(steps, "verify", 0)

    # The app starts: it holds the new home, and an agent's row runs. The first call, again, is
    # all journaled and takes no hold; the second takes none and drains nothing.
    {:ok, held} = Store.hold(Path.join(c.new, "home.lock"))

    db(Path.join(c.new, Places.caf_db()), [
      "UPDATE agents SET status = 'running' WHERE name = 'other'"
    ])

    assert {:ok, again} = HomeMove.run(c.move)
    assert Enum.all?(again, &match?({_, :journaled}, &1))

    assert {:ok, [{"verify", :passed}, {"remove", _}]} =
             HomeMove.run(c.move, after: true, remove_old: true)

    refute File.exists?(HomeMove.sealed(c.old))
    Store.let_go(held)
  end

  test "F-911: an old path written after the start is listed and passes; one before blocks", c do
    {:ok, _} = HomeMove.run(c.move)
    early = Path.join(c.new, "projects/repo/early.txt")
    File.write!(early, "cd #{c.w1}\n")

    # A stamp made again after the write: the file counts as the move's, and blocks.
    stamp = HomeMove.seal_stamp(c.move)
    File.rm!(stamp)
    File.write!(stamp, "")

    assert HomeMove.run(c.move, after: true) ==
             {:refused, {"verify", {:verify_failed, [{:old_prefix, [{:text, early, 1}]}]}}}

    File.rm!(early)
    later = Path.join(c.new, "projects/repo/agent.txt")
    File.write!(later, "cd #{c.w1}\n")

    assert {:ok, [{"verify", {:passed, [written]}}]} = HomeMove.run(c.move, after: true)
    assert written == {:written_after_start, {:text, later, 1}}

    assert Mix.Tasks.Caf.Move.line(written) ==
             "#{later} holds an old path, and was written after the start"
  end

  test "F-911: the list of a passed verify stays readable when the remove refuses", c do
    {:ok, _} = HomeMove.run(c.move)
    assert HomeMove.written_after_start(c.move) == {:ok, []}

    # A list a call cut before its mark wrote: the verify run again writes the list that counts.
    # Its finding has a name this VM never saw, as one of a later build (F-978).
    gone = Path.join(c.new, "gone.txt")
    {bytes, name} = unseen([{:written_after_start, {:later, gone, 1}}], :later)
    items = Base.encode64(bytes)

    Journal.record(Journal.path(c.new), %{
      step: "verify",
      kind: "written_after_start",
      items: items
    })

    assert {:ok, [{:written_after_start, {kind, ^gone, 1}}]} =
             HomeMove.written_after_start(c.move)

    assert Atom.to_string(kind) == name

    later = Path.join(c.new, "projects/repo/agent.txt")
    File.write!(later, "cd #{c.w1}\n")
    File.write!(Path.join(HomeMove.sealed(c.old), "left.txt"), "")
    listed = [{:written_after_start, {:text, later, 1}}]

    assert {:refused, {"remove", _}} = HomeMove.run(c.move, after: true, remove_old: true)
    assert HomeMove.written_after_start(c.move) == {:ok, listed}

    # The next call trusts the journaled verify and still reads the same list.
    assert {:refused, {"remove", _}} = HomeMove.run(c.move, after: true, remove_old: true)
    assert HomeMove.written_after_start(c.move) == {:ok, listed}
  end

  test "F-911: the second call with no seal stamp is unknown, never a pass", c do
    {:ok, _} = HomeMove.run(c.move)
    File.rm!(HomeMove.seal_stamp(c.move))

    assert HomeMove.run(c.move, after: true) ==
             {:unknown, {"verify", {:no_seal_stamp, HomeMove.seal_stamp(c.move)}}}
  end

  test "F-911: an old place that is a mount point is refused at the check, by name", c do
    # A line as the kernel writes it; a space in a mount point is written `\040`.
    mountinfo = Path.join(c.root, "mountinfo")
    File.write!(mountinfo, "36 35 98:0 / #{c.account} rw - ext4 /dev/sda1 rw\n")
    assert both(%{c.move | mountinfo: mountinfo}) == {:refused, {:mount_point, c.account}}
    assert File.dir?(c.account)

    File.write!(mountinfo, "36 35 98:0 / /a\\040b rw - ext4 /dev/sda1 rw\n")
    assert {:ok, _} = both(%{c.move | mountinfo: mountinfo}, until: "move 0")

    gone = Path.join(c.root, "no-mountinfo")

    assert both(%{c.move | mountinfo: gone}) ==
             {:unknown, {:mountinfo, gone, :enoent}}
  end

  test "F-911: an old place made again after the seal refuses the seal and the remove", c do
    {:ok, _} = both(c.move, until: "prove")

    # A seal that died after its rename, and an app started with the old home since.
    File.rename!(c.old, HomeMove.sealed(c.old))
    File.mkdir!(c.old)

    assert {:refused, {"seal", {:remade_at_old, old}}} = refused = both(c.move)
    assert old == c.old
    assert [text] = Mix.Tasks.Caf.Move.not_drained(refused)
    assert text == Mix.Tasks.Caf.Move.remade_at_old(c.old)
    assert text =~ "was made again after the move renamed it to #{HomeMove.sealed(c.old)}"

    File.rm_rf!(c.old)
    assert {:ok, steps} = both(c.move, until: "verify")
    assert {"seal", []} in steps

    File.mkdir!(c.old)

    assert both(c.move, remove_old: true) ==
             {:refused, {"remove", {:remade_at_old, c.old}}}

    assert File.dir?(HomeMove.sealed(c.old))
    File.rm_rf!(c.old)
    assert {:ok, _} = both(c.move, remove_old: true)
    refute File.exists?(HomeMove.sealed(c.old))
  end

  test "a tree not drained is refused, by name, having changed nothing", c do
    {start, 0} =
      System.cmd(program!(:ps), ["-o", "lstart=", "-p", "#{System.pid()}"],
        env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
      )

    db(Path.join(c.old, Places.caf_db()), [
      {"INSERT INTO agents VALUES ('live', ?1, ?2, NULL, NULL, 'running', 's-2')",
       [String.to_integer(System.pid()), start]}
    ])

    db(part_db(c.old, :jobs), [
      "INSERT INTO jobs VALUES ('j2', 'running', NULL, 'pool-1', 'run-7', 1700000000000)"
    ])

    before = Files.digest(c.root)
    pid = String.to_integer(System.pid())

    assert both(c.move) ==
             {:refused,
              {:not_drained,
               [
                 {:agent, "live", pid},
                 {:job, "j2", "running",
                  %{host: "pool-1", run: "run-7", deadline: 1_700_000_000_000, ends: :cancel}}
               ]}}

    # The run takes the old home's lock before it judges the rows, which makes the lock's empty
    # file, as an app does.
    assert Map.drop(Files.digest(c.root), ["old/agents/home.lock", "old/agents/home.lock-journal"]) ==
             before
  end

  test "a home a tree holds is refused", c do
    lock = Path.join(c.old, "home.lock")
    File.write!(lock, "")
    {:ok, held} = CodingAgentFramework.TestHost.await(fn -> Store.hold(lock) end)
    assert both(c.move) == {:refused, {:not_drained, [{:home_held, lock}]}}
    Sqlite3.close(held)
  end

  test "a first run refuses a checkout git cannot read before its first step", c do
    # A `.git` folder that holds objects alone is no repository: the repair's git refuses it.
    bare = Path.join(c.old, "other/bare")
    File.mkdir_p!(Path.join(bare, ".git/objects"))
    before = Files.digest(c.root)

    assert {:refused, {:git, ^bare, 128, out}} = both(c.move)
    assert out =~ "not a git repository"

    assert Map.drop(Files.digest(c.root), ["old/agents/home.lock", "old/agents/home.lock-journal"]) ==
             before
  end

  test "a run that goes on from the journal leaves its checkouts to the repair", c do
    {:ok, _} = both(c.move, until: "move 0")
    bare = Path.join(c.new, "other/bare")
    File.mkdir_p!(Path.join(bare, ".git/objects"))

    assert {:ok, _} = both(c.move, until: "rewrite")
    assert {:refused, {"repair", {:git, ^bare, 128, _}}} = both(c.move)
  end

  # F-907: a move of hours says how far each step is. `progress_every: 0` reports at each entry,
  # so no test waits on the clock.
  test "progress hears each step's begin and end in order, and its walks' counts", c do
    me = self()
    progress = fn p -> send(me, {:progress, p}) end
    opts = [remove_old: true, progress: progress, progress_every: 0]

    assert {:ok, steps} = both(c.move, opts)
    heard = heard([])

    assert for(%{phase: phase} = p <- heard, phase != :during, do: {p.step, phase}) ==
             Enum.flat_map(steps, fn {step, _} -> [{step, :begin}, {step, :end}] end)

    assert [%{entries: entries, files: files}] =
             for(%{step: "rewrite", phase: :end} = p <- heard, do: p)

    assert entries > 0 and files > 0
    assert Enum.any?(heard, &match?(%{step: "verify", phase: :during, entries: _}, &1))
    # Counts alone: no path, so a report may go to any log.
    assert Enum.all?(
             heard,
             &(Map.keys(&1) -- [:step, :phase, :seconds, :entries, :files, :bytes] == [])
           )
  end

  test "a progress function that raises leaves the move's result, and is named once", c do
    raising = fn _ -> raise "a broken progress function" end
    opts = [remove_old: true, progress: raising, progress_every: 0]

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        send(self(), {:result, both(c.move, opts)})
      end)

    assert_received {:result, {:ok, steps}}
    assert Enum.map(steps, &elem(&1, 0)) == HomeMove.steps(c.move, true)
    assert {"verify", :passed} in steps
    # Once in each of the two calls.
    assert [_, _] = Regex.scan(~r/called no more/, log)
    assert log =~ "a broken progress function"
  end

  defp heard(acc) do
    receive do
      {:progress, p} -> heard([p | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a move whose homes nest, either way, is refused", c do
    fields = [trees: [], renames: [], user: "caf", group: "caf", programs: c.move.programs]
    fields = [host: "laptop"] ++ fields
    assert HomeMove.new([home: {"/a/b", "/a"}] ++ fields) == {:refused, {:nested, "/a", "/a/b"}}
    assert HomeMove.new([home: {"/a", "/a/b"}] ++ fields) == {:refused, {:nested, "/a", "/a/b"}}
    assert HomeMove.new([home: {"/a/", "/b"}] ++ fields) == {:refused, {:not_absolute, "/a/"}}
  end

  test "a copy across filesystems is compared, and a resume compares again", c do
    target = Path.join(c.root, "copy")
    File.chmod!(Path.join(c.old, "notes.txt"), 0o600)
    print = Files.fingerprint(c.old)
    way = Files.clone_probe(c.old, target, c.move.programs.cp)

    assert Files.copy(c.old, target, c.move.programs.cp, c.move.programs.sync) ==
             {:ok, {:copied, way}, print}

    assert Files.digest(target) == Files.digest(c.old)

    assert Files.move(c.old, target, c.move.programs.cp, c.move.programs.sync) ==
             {:ok, :copied_before, print}

    File.write!(Path.join(target, "notes.txt"), "changed")

    assert Files.move(c.old, target, c.move.programs.cp, c.move.programs.sync) ==
             {:refused, {:copy_differs, target}}
  end

  # A stand-in `sync`. It notes its words and whether `probe` is there, then fails, or runs the
  # real `sync`.
  defp fake_sync(c, name, probe, fail) do
    path = Path.join(c.root, name)
    log = path <> ".log"
    tail = if fail, do: "echo 'sync: failed'; exit 1", else: ~s(exec #{program!(:sync)} "$@")

    File.write!(path, """
    #!#{program!(:sh)}
    if [ -e '#{probe}' ]; then s=there; else s=absent; fi
    echo "$* $s" >> '#{log}'
    #{tail}
    """)

    File.chmod!(path, 0o755)
    {path, log}
  end

  defp lines(log), do: log |> File.read!() |> String.split("\n", trim: true)

  test "a copy is synced before its rename, and a failed sync leaves nothing at the target", c do
    target = Path.join(c.root, "copy")
    {fails, log} = fake_sync(c, "failing-sync", target, true)

    assert Files.copy(c.old, target, c.move.programs.cp, fails) ==
             {:unknown, {:sync, 1, "sync: failed\n"}}

    refute Files.exists?(target)
    assert [first] = lines(log)
    assert String.ends_with?(first, " absent")

    {sync, log} = fake_sync(c, "noting-sync", target, false)
    print = Files.fingerprint(c.old)
    assert {:ok, {:copied, _}, ^print} = Files.copy(c.old, target, c.move.programs.cp, sync)
    assert Files.digest(target) == Files.digest(c.old)
    assert lines(log) != [] and Enum.all?(lines(log), &String.ends_with?(&1, " absent"))

    if Files.syncs() == :filesystem,
      do: assert(lines(log) == ["-f -- #{c.root} absent"])
  end

  test "a link copied is synced by its folder, never followed: dangling or pointing elsewhere",
       c do
    nowhere = Path.join(c.root, "nowhere")
    {sync, log} = fake_sync(c, "noting-sync", nowhere, false)
    # A folder outside the copy, never `/`: the suite's end looks for processes to end under
    # the test VM's folder by a wildcard, which follows links, and would walk every disk.
    elsewhere = Path.join(c.root, "elsewhere-folder")
    File.mkdir_p!(elsewhere)
    File.write!(Path.join(elsewhere, "f"), "x")

    for {name, to} <- [{"dangling", nowhere}, {"elsewhere", elsewhere}] do
      link = Path.join(c.root, name)
      File.ln_s!(to, link)
      target = Path.join(c.new, name)
      File.mkdir_p!(c.new)

      assert {:ok, {:copied, :bytes}, _} = Files.copy(link, target, c.move.programs.cp, sync)
      assert File.read_link!(target) == to
    end

    if Files.syncs() == :filesystem,
      do: assert(lines(log) == ["-f -- #{c.new} absent", "-f -- #{c.new} absent"])
  end

  test "the rewrite syncs its temporaries before their renames, and a failed sync stops it", c do
    {:ok, _} = both(c.move, until: "rename checkouts")
    note = Path.join(c.new, "notes.txt")
    tmp = note <> ".caf-move-tmp"
    # No run began the rewrite, so this one looks for no strays.
    early = Path.join(c.new, "early.caf-move-tmp")
    File.write!(early, "")

    {fails, _} = fake_sync(c, "failing-sync", tmp, true)
    failing = %{c.move | programs: %{c.move.programs | sync: fails}}

    assert both(failing) == {:unknown, {"rewrite", {:sync, 1, "sync: failed\n"}}}
    {:ok, %{done: done}} = Journal.read(Journal.path(c.new))
    refute "rewrite" in done
    assert File.exists?(early)

    if Files.syncs() == :filesystem do
      assert File.read!(note) =~ "the checkout is #{c.repo};"
      assert File.exists?(tmp)
    end

    {sync, log} = fake_sync(c, "noting-sync", tmp, false)
    assert {:ok, _} = both(%{c.move | programs: %{c.move.programs | sync: sync}})
    refute File.exists?(early) or File.exists?(tmp)
    refute File.read!(note) =~ "the checkout is #{c.repo};"

    if Files.syncs() == :filesystem do
      # The sweep's sync, the batch's before its renames and after, the last; then later steps.
      assert ["-f -- " <> _ = swept, "-f -- " <> _ = before, "-f -- " <> _ = renamed | _] =
               lines(log)

      assert String.ends_with?(swept, " absent")
      assert String.ends_with?(before, " there")
      assert String.ends_with?(renamed, " absent")
    end
  end

  test "a sync passes over a path not there, and refuses one it cannot read", c do
    # It notes its words and ends well, on any host: the test is of the paths it is given.
    sync = Path.join(c.root, "noting-sync")
    log = sync <> ".log"
    File.write!(sync, "#!#{program!(:sh)}\necho \"$*\" >> '#{log}'\n")
    File.chmod!(sync, 0o755)
    missing = Path.join(c.root, "missing")

    assert Files.sync_filesystems(sync, [missing]) == :ok
    refute File.exists?(log)

    assert Files.sync_filesystems(sync, [missing, c.old]) == :ok
    assert lines(log) == ["-f -- #{c.old}"]

    locked = Path.join(c.root, "locked")
    File.mkdir_p!(locked)
    File.chmod!(locked, 0o000)

    try do
      unread = Path.join(locked, "x")
      assert Files.sync_filesystems(sync, [unread]) == {:unknown, {:sync, unread, :eacces}}
      assert length(lines(log)) == 1
    after
      File.chmod!(locked, 0o755)
    end
  end

  # A stand-in `sync` that notes how many temporaries stand in `dir` at each call, and fails at
  # call `fail` (0: never).
  defp counting_sync(c, name, dir, fail) do
    path = Path.join(c.root, name)
    log = path <> ".log"

    File.write!(path, """
    #!#{program!(:sh)}
    n=0
    for f in '#{dir}'/*.caf-move-tmp; do [ -e "$f" ] && n=$((n+1)); done
    echo "$n" >> '#{log}'
    calls=0
    while read -r _; do calls=$((calls+1)); done < '#{log}'
    if [ "$calls" -eq #{fail} ]; then echo 'sync: failed'; exit 1; fi
    exit 0
    """)

    File.chmod!(path, 0o755)
    {path, log}
  end

  test "a rewrite's batches are bounded, each synced before and after its renames", c do
    dir = Path.join(c.root, "batched")
    File.mkdir_p!(dir)
    files = for i <- 1..5, do: Path.join(dir, "f#{i}.txt")
    for file <- files, do: File.write!(file, "in #{c.old}/x\n")
    mapping = [{c.old, c.new}]
    {sync, log} = counting_sync(c, "counting-sync", dir, 0)
    opts = [sweep: false, syncs: :filesystem, sync: sync, batch: {2, 1_048_576}]

    assert {:ok, _} = Files.rewrite([dir], mapping, [], &nowhere/1, opts)
    # Two, two and one temporaries, each batch synced before its renames and after; then the
    # rewrite's last sync.
    assert lines(log) == ~w(2 0 2 0 1 0 0)
    for file <- files, do: assert(File.read!(file) == "in #{c.new}/x\n")
  end

  test "a sync that fails in the middle of a rewrite's walk stops it, and a second run ends it",
       c do
    dir = Path.join(c.root, "batched")
    File.mkdir_p!(dir)
    files = for i <- 1..5, do: Path.join(dir, "f#{i}.txt")
    for file <- files, do: File.write!(file, "in #{c.old}/x\n")
    mapping = [{c.old, c.new}]
    # The third call is the second batch's first sync.
    {fails, _} = counting_sync(c, "failing-sync", dir, 3)
    opts = [sweep: false, syncs: :filesystem, sync: fails, batch: {2, 1_048_576}]

    assert Files.rewrite([dir], mapping, [], &nowhere/1, opts) ==
             {:unknown, {:sync, 1, "sync: failed\n"}}

    assert Enum.map(files, &File.read!/1) ==
             List.duplicate("in #{c.new}/x\n", 2) ++ List.duplicate("in #{c.old}/x\n", 3)

    {sync, _} = counting_sync(c, "counting-sync", dir, 0)
    opts = [sweep: true, syncs: :filesystem, sync: sync, batch: {2, 1_048_576}]
    assert {:ok, _} = Files.rewrite([dir], mapping, [], &nowhere/1, opts)
    for file <- files, do: assert(File.read!(file) == "in #{c.new}/x\n")
    assert Path.wildcard(Path.join(dir, "*.caf-move-tmp")) == []
  end

  defp nowhere(_path), do: %{declared: [], ours: false}

  # A stand-in `cp`. It runs `body` with the real `cp` as `$CP`, and finds its words by name, not
  # by place, so a flag added to the call changes nothing: `$TARGET` is the word after `-t` (a
  # directory's files), `$FIRST` the first word after `--`, `$LAST` the last word (one file's copy,
  # the probe's included). `real "$@"` runs the real `cp` with `--reflink=auto`, as the test's
  # filesystem may not clone.
  @cp_words """
  TARGET=; FIRST=; LAST=; next=; after=
  for a in "$@"; do
    if [ -n "$after" ]; then [ -z "$FIRST" ] && FIRST=$a
    elif [ "$next" = t ]; then TARGET=$a; next=
    elif [ "$a" = -t ]; then next=t
    elif [ "$a" = -- ]; then after=1
    fi
    LAST=$a
  done
  real() {
    for a in "$@"; do
      shift
      if [ "$a" = --reflink=always ]; then set -- "$@" --reflink=auto; else set -- "$@" "$a"; fi
    done
    "$CP" "$@"
  }
  """

  defp fake_cp(c, name, body) do
    path = Path.join(c.root, name)
    File.write!(path, "#!#{program!(:sh)}\nCP=#{program!(:cp)}\n#{@cp_words}#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  test "a filesystem that cannot clone answers bytes, and the copy copies its bytes", c do
    cp =
      fake_cp(c, "no-clone-cp", ~s(echo "cp: failed to clone: Operation not supported"; exit 1))

    target = Path.join(c.root, "copy")
    assert Files.clone_probe(c.old, target, cp) == :bytes
    assert {:ok, {:copied, :bytes}, _} = Files.copy(c.old, target, cp, c.move.programs.sync)
    assert Files.digest(target) == Files.digest(c.old)
    refute File.exists?(target <> ".caf-move-probe")
  end

  test "a filesystem that clones copies each file by clone", c do
    cp = fake_cp(c, "clone-cp", ~s(real "$@"))
    target = Path.join(c.root, "copy")
    assert {:ok, {:copied, :clone}, _} = Files.copy(c.old, target, cp, c.move.programs.sync)
    assert Files.digest(target) == Files.digest(c.old)
  end

  test "a clone that fails after the probe is refused with its file named, never copied by bytes",
       c do
    cp =
      fake_cp(c, "half-clone-cp", """
      case "$LAST" in *.caf-move-probe) real "$@"; exit;; esac
      echo "cp: failed to clone from '$FIRST'"; exit 1
      """)

    target = Path.join(c.root, "copy")

    assert {:refused, {:clone_failed, file, output}} =
             Files.copy(c.old, target, cp, c.move.programs.sync)

    assert String.starts_with?(file, c.old <> "/")
    assert output =~ file
    refute File.exists?(target)
  end

  test "a copy keeps the files' and directories' times, by clone and by bytes", c do
    dir = Path.join(c.old, "dated")
    File.mkdir_p!(dir)
    file = Path.join(dir, "f")
    File.write!(file, "x")
    File.touch!(file, 1_000_000_000)
    File.touch!(dir, 1_100_000_000)
    clone = fake_cp(c, "clone-cp", ~s(real "$@"))
    bytes = fake_cp(c, "no-clone-cp", ~s(echo "cp: failed to clone"; exit 1))

    for {cp, way} <- [{clone, :clone}, {bytes, :bytes}] do
      target = Path.join(c.root, "copy-#{way}")
      assert {:ok, {:copied, ^way}, _} = Files.copy(c.old, target, cp, c.move.programs.sync)
      assert File.stat!(Path.join(target, "dated/f"), time: :posix).mtime == 1_000_000_000
      assert File.stat!(Path.join(target, "dated"), time: :posix).mtime == 1_100_000_000
    end
  end

  test "a whole move and its chown keep the times of a file, a folder and a file made private",
       c do
    dir = Path.join(c.old, "dated")
    File.mkdir_p!(dir)
    file = Path.join(dir, "f")
    open = Path.join(dir, "open")
    File.write!(file, "x")
    File.write!(open, "y")
    File.chmod!(open, 0o666)
    File.touch!(file, 1_000_000_000)
    File.touch!(open, 1_050_000_000)
    File.touch!(dir, 1_100_000_000)

    {:ok, _} = both(c.move)
    # The run's chown step, which this user may run on its own files: `chown: false` skips it.
    {uid, gid} = ids()
    {:ok, _} = Files.own(c.new, uid, gid, chown: program!(:chown))

    at = fn name -> File.stat!(Path.join(c.new, name), time: :posix).mtime end
    assert at.("dated/f") == 1_000_000_000
    assert at.("dated/open") == 1_050_000_000
    assert at.("dated") == 1_100_000_000
    assert Bitwise.band(File.stat!(Path.join(c.new, "dated/open")).mode, 0o777) == 0o640
  end

  test "one cp clones a directory's files, names with a newline or a leading dash included", c do
    odd = Path.join(c.old, "odd")
    File.mkdir_p!(odd)
    names = ["-n", "--help", "a\nb", "-t x"]
    for {name, i} <- Enum.with_index(names), do: File.write!(Path.join(odd, name), "#{i}")
    File.chmod!(Path.join(odd, "-n"), 0o600)
    calls = Path.join(c.root, "calls")

    cp =
      fake_cp(c, "counting-cp", """
      [ -n "$TARGET" ] && echo x >> "#{calls}"
      real "$@"
      """)

    target = Path.join(c.root, "copy")
    assert {:ok, {:copied, :clone}, _} = Files.copy(c.old, target, cp, c.move.programs.sync)
    assert Files.digest(target) == Files.digest(c.old)
    for name <- names, do: assert(File.exists?(Path.join([target, "odd", name])))
    # One `cp` per directory that holds files, not one per file.
    dirs = Files.walk(c.old, 0, fn _, s, n -> if s.type == :directory, do: n + 1, else: n end)
    assert length(String.split(File.read!(calls), "\n", trim: true)) <= dirs
  end

  test "a cp that fails in a directory names its file and leaves nothing of the directory", c do
    odd = Path.join(c.old, "odd")
    File.mkdir_p!(odd)
    File.write!(Path.join(odd, "a"), "a")
    File.write!(Path.join(odd, "-bad"), "b")

    # The real `cp` copies them all, then this stand-in drops the copy of `-bad` and fails.
    cp =
      fake_cp(c, "drop-cp", """
      real "$@" || exit 1
      case "$TARGET" in */odd) rm -f -- "$TARGET/-bad"; echo "cp: failed on -bad"; exit 1;; esac
      """)

    target = Path.join(c.root, "copy")
    bad = Path.join(odd, "-bad")

    assert {:refused, {:clone_failed, ^bad, output}} =
             Files.copy(c.old, target, cp, c.move.programs.sync)

    assert output =~ "-bad"
    refute File.exists?(Path.join(target <> ".caf-move-partial", "odd"))
    refute File.exists?(target)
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
      c.move.group,
      "--host",
      "laptop"
    ]

    before = Files.digest(c.root)
    Mix.Tasks.Caf.Move.run(args)
    assert_received {:mix_shell, :info, ["move " <> _]}
    assert_received {:mix_shell, :info, ["counts: " <> counts]}
    assert counts =~ "2 move"
    assert_received {:mix_shell, :info, ["check: {:refused, {:not_root, " <> _]}
    assert Files.digest(c.root) == before

    assert_raise Mix.Error, ~r/not_root/, fn -> Mix.Tasks.Caf.Move.run(args ++ ["--apply"]) end

    assert_raise Mix.Error, ~r/--after needs --apply/, fn ->
      Mix.Tasks.Caf.Move.run(args ++ ["--after"])
    end

    assert_raise Mix.Error, ~r/--remove-old needs --after/, fn ->
      Mix.Tasks.Caf.Move.run(args ++ ["--apply", "--remove-old"])
    end

    assert Files.digest(c.root) == before
  end

  test "mix caf.move takes the host from its config file", c do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    Mix.Tasks.Caf.Move.run(["--config", config(c, %{host: "laptop"})])
    assert_received {:mix_shell, :info, ["counts: " <> _]}
  end

  test "mix caf.move names --host when its config file has no host", c do
    assert_raise Mix.Error, ~r/bad_host.*--host/, fn ->
      Mix.Tasks.Caf.Move.run(["--config", config(c, %{})])
    end
  end

  defp config(c, more) do
    json = %{
      home: %{old: c.old, new: c.new},
      trees: [%{old: c.account, new: c.new_account}],
      renames: [%{from: "checkouts", to: "projects"}],
      user: c.move.user,
      group: c.move.group
    }

    path = Path.join(c.root, "move.json")
    File.write!(path, JSON.encode!(Map.merge(json, more)))
    path
  end

  test "a copy never carries a setuid or setgid bit", c do
    tool = Path.join(c.old, "tool")
    File.write!(tool, "#!/bin/sh\n")
    File.chmod!(tool, 0o6755)
    assert Bitwise.band(File.lstat!(tool).mode, 0o7777) == 0o6755

    target = Path.join(c.root, "copy")

    assert {:ok, {:copied, _}, _} =
             Files.copy(c.old, target, c.move.programs.cp, c.move.programs.sync)

    assert Bitwise.band(File.lstat!(Path.join(target, "tool")).mode, 0o7777) == 0o755
  end

  test "the remove refuses, by name, anything at the old place the journal does not record", c do
    {:ok, _} = both(c.move, until: "chown")
    File.write!(Path.join(c.old, "later.txt"), "written at the old place after the move\n")
    sealed = HomeMove.sealed(c.old)

    assert both(c.move, remove_old: true) ==
             {:refused, {"remove", {:left_at_old, [{sealed, ["later.txt"]}]}}}

    assert File.read!(Path.join(sealed, "later.txt")) =~ "after the move"
    {:ok, %{done: done}} = Journal.read(Journal.path(c.new))
    refute "remove" in done
  end

  test "F-912: a copied home whose folder the move renames is removed after both calls", c do
    {:ok, [{"move 0", moved}]} = both(c.move, until: "move 0")
    names = for {name, _how} <- moved, do: name
    assert "checkouts" in names

    # As a copy across filesystems leaves the home: each name copied, its old place whole,
    # journaled by its copied name. The rename then gives `checkouts` its new name.
    for name <- names do
      {old, new} = {Path.join(c.old, name), Path.join(c.new, name)}
      {:ok, {:copied, _}, print} = Files.copy(new, old, c.move.programs.cp, c.move.programs.sync)
      entry = %{step: "move 0", kind: "copied", old: old, new: new, print: print}
      Journal.record(Journal.path(c.new), entry)
    end

    assert {:ok, steps} = both(c.move, remove_old: true)
    assert {"rename checkouts", :renamed} in steps
    {"remove", removed} = List.keyfind(steps, "remove", 0)
    assert HomeMove.sealed(c.old) in removed
    refute File.exists?(HomeMove.sealed(c.old))
    refute File.exists?(c.old)
  end

  test "the remove deletes a copy's old place only while it is as it was copied", c do
    {:ok, _} = both(c.move, until: "move 1")

    # As a copy across filesystems leaves it: the old place whole beside the new, journaled.
    {:ok, {:copied, _}, print} =
      Files.copy(c.new_account, c.account, c.move.programs.cp, c.move.programs.sync)

    entry = %{step: "move 1", kind: "copied", old: c.account, new: c.new_account, print: print}
    Journal.record(Journal.path(c.new), entry)
    {:ok, _} = both(c.move, until: "chown")
    File.write!(Path.join(c.account, "later.txt"), "written after the copy\n")
    sealed = HomeMove.sealed(c.account)

    assert both(c.move, remove_old: true) ==
             {:refused, {"remove", {:changed_since_copy, sealed}}}

    later = Path.join(sealed, "later.txt")
    assert File.exists?(later)

    File.rm!(later)
    assert {:ok, steps} = both(c.move, remove_old: true)
    {"remove", removed} = List.keyfind(steps, "remove", 0)
    assert sealed in removed
    refute File.exists?(sealed)
    refute File.exists?(c.account)
  end

  # As a copy across filesystems leaves it, with the list `moved/4` takes before the clone.
  defp copied_with_list(c, unreadable) do
    {:ok, _} = both(c.move, until: "move 1")

    {:ok, {:copied, _}, print} =
      Files.copy(c.new_account, c.account, c.move.programs.cp, c.move.programs.sync)

    # A file no one may read: a removal that read the old place's bytes would fail on it.
    if unreadable do
      names = c.account |> File.ls!() |> Enum.sort() |> Enum.map(&Path.join(c.account, &1))
      File.chmod!(Enum.find(names, &File.regular?/1), 0o000)
    end

    {:ok, list, []} = Listing.take(c.account, c.move.programs.find)
    entry = %{step: "move 1", kind: "copied", old: c.account, new: c.new_account, print: print}
    Journal.record(Journal.path(c.new), Map.put(entry, :list, list))
    {:ok, _} = both(c.move, until: "chown")
  end

  test "F-910: an old place whose list is as it was taken is removed with no file read", c do
    copied_with_list(c, true)
    assert {:ok, steps} = both(c.move, remove_old: true)
    {"remove", removed} = List.keyfind(steps, "remove", 0)
    assert HomeMove.sealed(c.account) in removed
    refute File.exists?(HomeMove.sealed(c.account))
    refute File.exists?(c.account)
  end

  test "F-910: a list that differs leaves it to the digest, which refuses a write", c do
    copied_with_list(c, false)
    File.write!(Path.join(c.account, "later.txt"), "written after the copy\n")
    sealed = HomeMove.sealed(c.account)

    assert both(c.move, remove_old: true) ==
             {:refused, {"remove", {:changed_since_copy, sealed}}}

    File.rm!(Path.join(sealed, "later.txt"))
    assert {:ok, steps} = both(c.move, remove_old: true)
    assert sealed in elem(List.keyfind(steps, "remove", 0), 1)
  end

  # A `find` that sees `apart` on another device, as GNU `find -xdev` sees a mount point or a
  # btrfs subvolume: it lists the entry with a device of its own and does not enter it, and its
  # delete leaves it whole. A test host cannot mount without root, so this stands in for the
  # device read. `late: true`: the entry is on another device only from the delete on, as a
  # mount made after the remove's look.
  defp find_apart(apart, late \\ false) do
    dir = disk_dir()
    find = Path.join(dir, "find")
    mounted = Path.join(dir, "mounted")
    if not late, do: File.write!(mounted, "")

    File.write!(find, """
    #!#{program!(:sh)}
    root=$1
    case "$*" in
      *-maxdepth* | *-regex*)
        exec #{program!(:find)} "$@";;
      *-delete*)
        : > #{mounted}
        exec #{program!(:find)} "$root" -xdev ! -path '#{apart}' ! -path '#{apart}/*' -delete;;
    esac
    fmt=$4
    [ -e #{mounted} ] || exec #{program!(:find)} "$root" -xdev -printf "$fmt"
    exec #{program!(:find)} "$root" -xdev -path '#{apart}' -printf "4294967295 ${fmt#* }" \\
      -prune -o -printf "$fmt"
    """)

    File.chmod!(find, 0o755)
    find
  end

  # A copied old place with `mnt/inner.txt` in it, journaled with a list or without one. Answers
  # where `mnt` is once the seal renamed its old place.
  defp copied_with_mount(c, list?) do
    inner = Path.join([c.account, "mnt", "inner.txt"])
    File.mkdir_p!(Path.dirname(inner))
    File.write!(inner, "on another device\n")
    if list?, do: copied_with_list(c, false), else: copied(c)
    Path.join(HomeMove.sealed(c.account), "mnt")
  end

  defp copied(c) do
    {:ok, _} = both(c.move, until: "move 1")

    {:ok, {:copied, _}, print} =
      Files.copy(c.new_account, c.account, c.move.programs.cp, c.move.programs.sync)

    entry = %{step: "move 1", kind: "copied", old: c.account, new: c.new_account, print: print}
    Journal.record(Journal.path(c.new), entry)
    {:ok, _} = both(c.move, until: "chown")
  end

  for list? <- [true, false] do
    test "F-910: an entry on another device refuses the remove by name (list: #{list?})", c do
      mnt = copied_with_mount(c, unquote(list?))
      move = %{c.move | programs: %{c.move.programs | find: find_apart(mnt)}}

      assert both(move, remove_old: true) ==
               {:refused, {"remove", {:not_copied, [mnt]}}}

      # Nothing was deleted, and the remove is not marked done.
      assert File.read!(Path.join(mnt, "inner.txt")) == "on another device\n"
      # A folder lists its names in no order.
      names = &Enum.sort(File.ls!(&1))
      assert names.(HomeMove.sealed(c.account)) == names.(c.new_account)
      {:ok, %{done: done}} = Journal.read(Journal.path(c.new))
      refute "remove" in done
    end
  end

  test "F-910: the remove never enters an entry mounted after its look, and names it", c do
    mnt = copied_with_mount(c, false)
    move = %{c.move | programs: %{c.move.programs | find: find_apart(mnt, true)}}

    assert both(move, remove_old: true) ==
             {:refused, {"remove", {:not_copied, [mnt]}}}

    # The rest of the old place is deleted; the mount's entry and the folders above it are not.
    assert File.read!(Path.join(mnt, "inner.txt")) == "on another device\n"
    assert File.ls!(HomeMove.sealed(c.account)) == ["mnt"]
    {:ok, %{done: done}} = Journal.read(Journal.path(c.new))
    refute "remove" in done
  end

  # A stand-in `stat` that gives the new accounts' folder a device of its own, so the account
  # tree reads as one to copy across filesystems: a test host makes no second filesystem
  # without root (F-939).
  defp stat_across(c) do
    stat = Path.join(disk_dir(), "stat")
    across = Path.join(c.root, "new/accounts")

    File.write!(stat, """
    #!#{program!(:sh)}
    [ "$*" = "-c %d -- #{across}" ] && { echo 4294967295; exit 0; }
    exec #{program!(:stat)} "$@"
    """)

    File.chmod!(stat, 0o755)
    stat
  end

  # The account tree with `mnt` in it, `mnt` on a device of its own, the tree to copy.
  defp apart_move(c, more \\ []) do
    mnt = Path.join(c.account, "mnt")
    File.mkdir_p!(mnt)
    File.write!(Path.join(mnt, "inner.txt"), "on another device\n")
    programs = %{c.move.programs | find: find_apart(mnt), stat: stat_across(c)}
    {struct!(c.move, [programs: programs] ++ more), mnt}
  end

  test "F-939: the check refuses a tree to copy with an entry on another device, by name", c do
    {move, mnt} = apart_move(c)

    assert {:ok, %{check: {:refused, {:on_another_device, [^mnt]}}}} = HomeMove.plan(move)
    assert both(move) == {:refused, {:on_another_device, [mnt]}}

    # Refused before the first step: no new home, no journal, the old tree as it was.
    refute File.exists?(c.new)
    assert File.read!(Path.join(mnt, "inner.txt")) == "on another device\n"
  end

  test "F-939: an entry on another device the plan leaves out lets the check through", c do
    {move, mnt} = apart_move(c, left_out: [Path.join(c.account, "mnt")])

    assert {:ok, %{check: :ok}} = HomeMove.plan(move)
    assert File.dir?(mnt)
    fields = [trees: [], renames: [], user: "caf", group: "caf", programs: c.move.programs]
    left_out = [home: {"/a", "/b"}, host: "laptop", left_out: ["mnt"]]
    assert HomeMove.new(left_out ++ fields) == {:refused, {:not_absolute, "mnt"}}
  end

  test "F-939: a tree moved by a rename keeps its entry on another device and is not walked",
       c do
    {move, _mnt} = apart_move(c)
    move = %{move | programs: %{move.programs | stat: c.move.programs.stat}}

    assert {:ok, %{check: :ok}} = HomeMove.plan(move)
  end

  test "a run holds both homes' locks from its check to its end", c do
    dir = disk_dir()
    {ready, go} = {Path.join(dir, "ready"), Path.join(dir, "go")}
    for fifo <- [ready, go], do: {_, 0} = System.cmd(program!(:mkfifo), [fifo])

    # A git that announces the repair and waits there, so the test looks at the run inside it.
    git = Path.join(dir, "git")

    File.write!(git, """
    #!#{program!(:sh)}
    case "$*" in *"worktree repair"*) echo ready > #{ready}; read go < #{go};; esac
    exec #{program!(:git)} "$@"
    """)

    File.chmod!(git, 0o755)
    move = %{c.move | programs: %{c.move.programs | git: git}}
    task = Task.async(fn -> both(move) end)

    # The read waits on the git above; a run that fails before its repair fails the test here.
    # The fifos are opened raw: Erlang's file server would wait on them for every caller.
    reader = Task.async(fn -> fifo(ready, [:read], &:file.read(&1, 64)) end)
    assert Task.await(reader, test_timeout()) == {:ok, "ready\n"}
    assert Store.hold(Path.join(c.old, "home.lock")) == {:refused, :held}
    assert Store.hold(Path.join(c.new, "home.lock")) == {:refused, :held}
    :ok = fifo(go, [:write], &:file.write(&1, "go\n"))

    assert {:ok, steps} = Task.await(task, test_timeout())
    assert {"verify", :passed} in steps

    {:ok, held} =
      CodingAgentFramework.TestHost.await(fn -> Store.hold(Path.join(c.new, "home.lock")) end)

    Store.let_go(held)
  end

  test "root never writes or chowns through a link", c do
    outside = Path.join(c.root, "outside.txt")
    File.write!(outside, "plain\n")
    File.chmod!(outside, 0o666)
    File.ln_s!(outside, Path.join(c.old, "out-link"))
    File.ln!(outside, Path.join(c.old, "out-hard"))

    named = Path.join(c.root, "named.txt")
    File.write!(named, "in #{c.old}/x\n")
    File.ln!(named, Path.join(c.old, "out-text"))

    {:ok, %{actions: actions}} = HomeMove.plan(c.move)
    assert {:hardlinked, Path.join(c.old, "out-hard")} in actions
    assert {:hardlinked, Path.join(c.old, "out-text")} in actions

    {:ok, _} = both(c.move)
    assert File.read!(named) == "in #{c.old}/x\n"
    assert File.read!(Path.join(c.new, "out-text")) == "in #{c.new}/x\n"

    {uid, gid} = ids()
    {:ok, owned} = Files.own(c.new, uid, gid, chown: program!(:chown))
    assert owned.skipped == [{:hardlinked, Path.join(c.new, "out-hard")}]
    assert owned.links == 2
    assert Bitwise.band(File.stat!(outside).mode, 0o777) == 0o666
    assert Bitwise.band(File.lstat!(Path.join(c.new, "notes.txt")).mode, 0o777) == 0o640
  end

  test "a tree the group may not read keeps the owner's bits alone", c do
    fields = Map.take(c.move, [:home, :renames, :user, :group, :host, :programs])
    trees = [{c.account, c.new_account, group_read: false}]
    {:ok, move} = HomeMove.new(Keyword.new(fields) ++ [trees: trees])
    assert move.private == [c.new_account]

    {:ok, %{actions: actions}} = HomeMove.plan(move)
    assert [{:chown, _, _, _, _, false}] = Enum.filter(actions, &(elem(&1, 1) == c.new_account))
    assert [{:chown, _, _, _, _, true}] = Enum.filter(actions, &(elem(&1, 1) == c.new))

    {uid, gid} = ids()
    {:ok, _} = Files.own(c.account, uid, gid, chown: program!(:chown), group_read: false)
    assert Bitwise.band(File.lstat!(c.account).mode, 0o777) == 0o700
  end

  test "an unknown --until step is refused, having changed nothing", c do
    assert both(c.move, until: "nope") == {:refused, {:unknown_step, "nope"}}
    refute File.exists?(c.new)
  end

  test "the digest reads git's objects too", c do
    assert Enum.any?(Map.keys(Files.digest(c.repo)), &String.starts_with?(&1, ".git/objects/"))
  end

  test "a prove that cannot read caf.db or run git answers unknown, never a pass", c do
    {:ok, _} = both(c.move, until: "chown")
    db = Path.join(c.new, Places.caf_db())
    File.rename!(db, db <> ".aside")
    assert HomeMove.first_problems(c.move) == {:unknown, {:no_db, db}}

    File.write!(db, "not a database")
    assert {:unknown, {:sqlite, ^db, _}} = HomeMove.first_problems(c.move)

    File.rename!(db <> ".aside", db)
    File.write!(Path.join(c.new, "projects/repo/.git/HEAD"), "garbage\n")
    assert {:unknown, {:git, _, _, _}} = HomeMove.first_problems(c.move)
  end

  test "a large text file is read and rewritten in pieces", c do
    line = "cd #{c.w1}\n"
    n = div(3_000_000, byte_size(line)) + 1
    File.write!(Path.join(c.old, "big.log"), String.duplicate(line, n))

    {:ok, %{actions: actions}} = HomeMove.plan(c.move)
    assert {:text, Path.join(c.old, "big.log"), n} in actions

    {:ok, _} = both(c.move)
    new_line = "cd #{Path.join(c.new, "worktrees/w1")}\n"
    assert File.read!(Path.join(c.new, "big.log")) == String.duplicate(new_line, n)
  end

  test "the prove holds only rows that may run or resume, inside the trees, to their folder",
       c do
    gone = &Path.join(c.old, "worktrees/gone-#{&1}")

    # A long-used home: rows that never resume, whose worktrees were removed on purpose, and a
    # row of another host's folder.
    db(Path.join(c.old, Places.caf_db()), [
      {"INSERT INTO agents VALUES ('e', NULL, NULL, ?1, NULL, 'ended', 's-e')", [gone.(1)]},
      {"INSERT INTO agents VALUES ('r', NULL, NULL, ?1, NULL, 'refused', NULL)", [gone.(2)]},
      {"INSERT INTO agents VALUES ('d', NULL, NULL, ?1, NULL, 'declared', NULL)", [gone.(3)]},
      {"INSERT INTO agents VALUES ('s', NULL, NULL, ?1, NULL, 'stopped', NULL)", [gone.(4)]},
      "INSERT INTO agents VALUES ('far', NULL, NULL, '/elsewhere/w', NULL, 'stopped', 's-f')",
      {"INSERT INTO agents VALUES ('keep', NULL, NULL, ?1, NULL, 'stopped', 's-k')", [gone.(5)]}
    ])

    {:ok, %{actions: actions}} = HomeMove.plan(c.move)

    assert Enum.filter(actions, &match?({:cwd_missing, _, _}, &1)) == [
             {:cwd_missing, "keep", gone.(5)}
           ]

    new_gone = Path.join(c.new, "worktrees/gone-5")

    assert both(c.move) ==
             {:refused, {"prove", {:prove_failed, [{:cwd_missing, "keep", new_gone}]}}}

    # The operator ends that agent, as the app's end does; the prove then passes.
    db(Path.join(c.new, Places.caf_db()), [
      "UPDATE agents SET status = 'ended' WHERE name = 'keep'"
    ])

    assert {:ok, steps} = both(c.move)
    assert {"verify", :passed} in steps
  end

  test "an open job refuses the move, and the refusal says how to end it", c do
    db(part_db(c.old, :jobs), [
      "INSERT INTO jobs VALUES ('j3', 'asked', NULL, '', 'run-9', NULL)",
      "INSERT INTO jobs VALUES ('j4', 'starting', NULL, 'pool-2', 'run-8', 1700000000000)"
    ])

    assert {:refused, {:not_drained, running}} = refused = both(c.move)

    assert running == [
             {:job, "j3", "asked", %{host: "", run: "run-9", deadline: nil, ends: :app_start}},
             {:job, "j4", "starting",
              %{host: "pool-2", run: "run-8", deadline: 1_700_000_000_000, ends: :cancel}}
           ]

    assert [asked, starting] = Mix.Tasks.Caf.Move.not_drained(refused)
    assert asked =~ "end job j3 (asked, run run-9): start the app once and stop it"
    assert starting =~ "end job j4 (starting, host pool-2, run run-8, deadline 1700000000000)"
    assert starting =~ "cancel it"
    refute File.exists?(c.new)
  end

  # B1: the app keeps its services in their part's own file, where the drain reads them.
  test "a service in its part's own file refuses the move", c do
    {start, 0} =
      System.cmd(program!(:ps), ["-o", "lstart=", "-p", "#{System.pid()}"],
        env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
      )

    File.mkdir_p!(Path.join(c.old, Places.part(:services)))

    db(part_db(c.old, :services), [
      "CREATE TABLE services (name TEXT PRIMARY KEY, pid INTEGER, started TEXT)",
      {"INSERT INTO services VALUES ('web', ?1, ?2)", [String.to_integer(System.pid()), start]},
      "INSERT INTO services VALUES ('done', NULL, NULL)"
    ])

    pid = String.to_integer(System.pid())
    assert both(c.move) == {:refused, {:not_drained, [{:service, "web", pid}]}}
    refute File.exists?(c.new)
  end

  # A part's directory with a database but not the one the app opens: the move cannot tell a
  # part that never ran from a table it looks for in the wrong place, so it does not judge.
  test "a part's database not where the app keeps it is unknown, not drained", c do
    dir = Path.join(c.old, Places.part(:services))
    File.mkdir_p!(dir)
    other = Path.join(dir, "other.db")
    db(other, ["CREATE TABLE services (name TEXT PRIMARY KEY, pid INTEGER, started TEXT)"])

    assert both(c.move) ==
             {:unknown, {:no_database, part_db(c.old, :services), [other]}}

    refute File.exists?(c.new)

    # A directory that holds no database is a part that never ran.
    File.rm!(other)
    File.write!(Path.join(dir, "notes.txt"), "none\n")
    assert {:ok, %{check: :ok}} = HomeMove.plan(c.move)
  end

  test "an agent's open move and a start not settled refuse the move, each named", c do
    db(Path.join(c.old, Places.caf_db()), [
      "ALTER TABLE agents ADD COLUMN move TEXT",
      "UPDATE agents SET move = 'draining' WHERE name = 'builder'",
      "CREATE TABLE main_starts (id INTEGER PRIMARY KEY, name TEXT, status TEXT)",
      "INSERT INTO main_starts VALUES (1, 'app-main', 'waiting'), (2, 'gone', 'refused')",
      "CREATE TABLE delegates (id INTEGER PRIMARY KEY, name TEXT, status TEXT)",
      "INSERT INTO delegates VALUES (3, 'app-fix', 'starting'), (4, 'app-old', 'finished')"
    ])

    assert {:refused, {:not_drained, running}} = refused = both(c.move)

    assert running == [
             {:move, "builder", "draining"},
             {:start, :main, 1, "app-main", "waiting"},
             {:start, :delegate, 3, "app-fix", "starting"}
           ]

    assert [move, main, delegate] = Mix.Tasks.Caf.Move.not_drained(refused)
    assert move =~ "end agent builder's move (draining)"
    assert main =~ "settle main start 1 of app-main (waiting)"
    assert delegate =~ "answer_wait/4 of Delegates"
    refute File.exists?(c.new)
  end

  # F-601's new-1: a stored transcript path names its project folder, an encoding the rewrite
  # renames; the pair holds when a run dies after the renames and before the database's write.
  test "a stored transcript path names the renamed project folder, also after a cut", c do
    transcript = Path.join([c.account, "projects", Files.encode(c.w1), "s.jsonl"])

    db(Path.join(c.old, Places.caf_db()), [
      "CREATE TABLE transcripts_sessions (id INTEGER PRIMARY KEY, path TEXT)",
      {"INSERT INTO transcripts_sessions VALUES (1, ?1)", [transcript]}
    ])

    new_w1 = Path.join(c.new, "worktrees/w1")
    moved = Path.join([c.new_account, "projects", Files.encode(new_w1), "s.jsonl"])

    assert {:ok, _} = both(c.move, until: "rename checkouts")
    news = [c.new, c.new_account]
    assert {:ok, [_ | _]} = Files.rename_folders(news, HomeMove.mapping(c.move))

    assert {:ok, _} = both(c.move)
    db = Path.join(c.new, Places.caf_db())
    assert rows(db, "SELECT path FROM transcripts_sessions") == [[moved]]
    assert File.exists?(moved)
  end

  test "a binary file that holds the old path is listed, kept and journaled", c do
    beam = Path.join(c.w1, "_build/dev/lib/app/ebin/app.beam")
    File.mkdir_p!(Path.dirname(beam))
    # The old path across the first megabyte's end, where a read in pieces must still find it.
    content = <<"FOR1", 0>> <> String.duplicate("x", 1_048_560) <> <<0>> <> c.w1 <> <<0>>
    File.write!(beam, content)
    File.write!(Path.join(c.w1, "plain.bin"), <<0, 1, 2>>)

    {:ok, %{actions: actions}} = HomeMove.plan(c.move)

    assert Enum.filter(actions, &match?({:binary, _, _}, &1)) == [
             {:binary, Path.join(c.w1, "_build"), 1}
           ]

    assert {:ok, steps} = both(c.move)
    new_build = Path.join(c.new, "worktrees/w1/_build")
    {"rewrite", rewrite} = List.keyfind(steps, "rewrite", 0)
    assert rewrite.binary_left == [{:binary, new_build, 1}]
    assert {"verify", :passed} in steps
    assert File.read!(Path.join(new_build, "dev/lib/app/ebin/app.beam")) == content

    {:ok, %{entries: entries}} = Journal.read(Journal.path(c.new))

    assert %{"kind" => "binary", "path" => ^new_build, "n" => 1} =
             List.last(for %{"kind" => "binary"} = e <- entries, do: e)

    assert Mix.Tasks.Caf.Move.line({:binary, new_build, 1}) =~ "mix compile --force"
  end

  test "the repair repacks a checkout whose objects are hard-linked, and the verify reads owners",
       c do
    source = Path.join(c.root, "source")
    clone = Path.join(c.old, "checkouts/clone")

    git = fn dir, args ->
      {_, 0} = System.cmd(program!(:git), ["-C", dir | args], env: @git_env)
    end

    File.mkdir_p!(source)
    git.(source, ["init", "-q", "-b", "main"])
    File.write!(Path.join(source, "README"), "a source\n")
    git.(source, ["add", "README"])
    git.(source, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"])
    git.(c.root, ["clone", "-q", source, clone])
    linked = Files.linked_objects(clone)
    assert linked > 0

    {:ok, %{actions: actions}} = HomeMove.plan(c.move)
    assert {:repack, clone, linked} in actions
    objects = Path.join(clone, ".git/objects")

    refute Enum.any?(
             actions,
             &(match?({:hardlinked, _}, &1) and String.starts_with?(elem(&1, 1), objects))
           )

    assert {:ok, steps} = both(c.move)
    new_clone = Path.join(c.new, "projects/clone")
    {"repair", repaired} = List.keyfind(steps, "repair", 0)
    assert {new_clone, 0, linked} in repaired
    assert Files.linked_objects(new_clone) == 0
    assert Files.linked_objects(source) == 0
    git.(new_clone, ["fsck", "--no-progress"])
    git.(source, ["fsck", "--no-progress"])

    # The verify reads each entry's owner (`Files.scan/5` with the ids): this VM's user and group
    # own them all, and another owner would be named.
    {uid, gid} = ids()
    assert Files.not_owned([c.new], uid, gid) == []
    readme = Path.join(new_clone, "README")
    assert {:not_owned, readme, uid, gid} in Files.not_owned([new_clone], uid + 1, gid)
  end

  defp fifo(path, modes, fun), do: File.open!(path, [:raw, :binary | modes], fun)

  defp ids do
    {uid, 0} = System.cmd(program!(:id), ["-u"])
    {gid, 0} = System.cmd(program!(:id), ["-g"])
    {String.to_integer(String.trim(uid)), String.to_integer(String.trim(gid))}
  end
end
