defmodule CodingAgentFramework.CopiesTest do
  # Each test is named for the Copy.tla invariant it checks. No remote machine: the ssh host's
  # ssh is a stand-in that drops ssh's own arguments and runs the command here.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Copies.Table
  doctest CodingAgentFramework.Copies.GitConfig
  doctest CodingAgentFramework.Copies, only: [git_env: 1, beside: 2, place: 1, tree: 1]

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Programs}
  @subject_lock_wait 300

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    # The test's own repository, apart from the person's git config.
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    git = fn args -> {_, 0} = System.cmd(program!(:git), ["-C", wt | args], env: env) end
    File.mkdir_p!(Path.join(wt, "lib"))
    git.(["init", "-q"])
    File.write!(Path.join(wt, ".gitignore"), "_build/\n")
    File.write!(Path.join(wt, "a.txt"), "one\n")
    File.write!(Path.join(wt, "lib/b.txt"), "b\n")
    git.(["add", "."])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"])

    ssh = Path.join(dir, "ssh")
    File.mkdir_p!(Path.join(dir, "ssh-pids"))
    sh = program!(:sh)

    File.write!(ssh <> ".new", """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{dir}/ssh-pids/$$" || exit 0
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    # A command naming the text in `cut-at` never reaches the host, as when the link drops. With
    # `cut-status` (F-1000), it ends with that status instead, as a host side that exited so.
    if [ -e "#{dir}/cut-at" ]; then
      s=255; [ -e "#{dir}/cut-status" ] && s=$(#{program!(:cat)} "#{dir}/cut-status")
      case "$*" in *"$(#{program!(:cat)} "#{dir}/cut-at")"*) exit $s ;; esac
    fi
    # A process on the host that changes the copy after its rsync, before its check (F-740).
    if [ -e "#{dir}/before-check" ]; then
      case "$*" in *caf-check*) #{sh} "#{dir}/before-check" ;; esac
    fi
    if [ -e "#{dir}/cut" ]; then
      #{sh} -c "$*" </dev/null >/dev/null 2>&1 &
      : > "#{dir}/ssh-pids/$!"
      exit 255
    fi
    exec #{sh} -c "$*"
    """)

    File.chmod!(ssh <> ".new", 0o755)
    File.rename!(ssh <> ".new", ssh)
    {:ok, remote} = Programs.new(Host.ssh("box", ssh, "box", program!(:kill)), programs().paths)
    copies = start_supervised!({Copies, dir: Path.join(dir, "local"), programs: programs()})

    copy = fn programs, name ->
      %{
        programs: programs,
        dir: Path.join(dir, programs.host.name),
        project: "p",
        name: name,
        tree: "p"
      }
    end

    %{
      dir: dir,
      wt: wt,
      git: git,
      git_env: env,
      copies: copies,
      local: copy.(programs(), "w"),
      remote: copy.(remote, "w"),
      copy: copy,
      remote_programs: remote
    }
  end

  defp sync(c, copy, run, opts \\ []),
    do:
      Copies.sync(
        c.copies,
        copy,
        run,
        c.wt,
        Keyword.merge([timeout: scaled(10_000), lock_wait: scaled(5_000)], opts)
      )

  defp files(copy) do
    {:ok, {path, _}} = Copies.tree(copy)

    for f <- Path.wildcard(Path.join(path, "**"), match_dot: true),
        File.regular?(f),
        rel = Path.relative_to(f, path),
        not String.starts_with?(rel, ".git/"),
        into: MapSet.new(),
        do: rel
  end

  # What git answers in `dir`, with the test's git config.
  defp git_in(c, dir, args) do
    {out, 0} = System.cmd(program!(:git), ["-C", dir | args], env: c.git_env)
    out
  end

  defp commit(c, message) do
    c.git.(["add", "-A"])
    c.git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", message])
  end

  defp synced(c, copy, run, opts \\ []) do
    assert {:ok, :taken} = Copies.take(c.copies, copy, run)
    assert {:ok, _} = sync(c, copy, run, opts)
    assert {:ok, :given} = Copies.give_back(c.copies, copy, run)
  end

  # The copy is a checkout of the worktree: its head and its status are the worktree's.
  defp assert_checkout(c, copy) do
    {:ok, {path, _}} = Copies.tree(copy)
    assert git_in(c, path, ["rev-parse", "HEAD"]) == git_in(c, c.wt, ["rev-parse", "HEAD"])
    status = git_in(c, c.wt, ["status", "--porcelain"])
    assert git_in(c, path, ["status", "--porcelain"]) == status
    status
  end

  # A stand-in that holds the copy's lock on its host, as the host side of another sync would.
  defp hold_lock(c, copy) do
    {:ok, {path, lock}} = Copies.tree(copy)
    File.mkdir_p!(Path.dirname(path))
    holder = Path.join(c.dir, "holder")
    File.mkdir_p!(holder)
    script = ~s(echo held > "$0"; ) <> echo_tail!(holder)
    args = [lock, program!(:sh), "-c", script, Path.join(holder, "held")]

    Task.start(fn ->
      CodingAgentFramework.Shell.run(host(), program!(:flock), args, timeout: scaled(30_000))
    end)

    {:ok, _} = read_when(Path.join(holder, "held"), "held")
    holder
  end

  for reach <- [:local, :remote] do
    test "StartsOnSyncedCopy: the #{reach} copy gets an edit of the same size in the same second",
         c do
      copy = c[unquote(reach)]
      file = Path.join(c.wt, "a.txt")
      assert {:ok, :taken} = Copies.take(c.copies, copy, "r1")
      assert {:ok, _} = sync(c, copy, "r1")
      {:ok, {path, _}} = Copies.tree(copy)
      assert File.read!(Path.join(path, "a.txt")) == "one\n"
      assert {:ok, :given} = Copies.give_back(c.copies, copy, "r1")

      # Same size, and the same whole second as the copy's file: the quick check of size and
      # whole-second time cannot see it. Only the nanoseconds differ.
      %{mtime: seconds} = File.stat!(file, time: :posix)
      File.write!(file, "six\n")
      File.touch!(file, seconds)

      assert {:ok, :taken} = Copies.take(c.copies, copy, "r2")
      assert {:ok, _} = sync(c, copy, "r2")
      assert File.read!(Path.join(path, "a.txt")) == "six\n"
    end
  end

  for reach <- [:local, :remote] do
    test "StartsOnItsTree: the #{reach} copy's check sees an edit made as its entry was written",
         c do
      copy = c[unquote(reach)]
      file = Path.join(c.wt, "a.txt")
      # The file, its entry and the index are of one past second, and git reads no change time,
      # so only the index's own time tells git to hash the file again (F-740, new-7).
      past = System.os_time(:second) - 100
      c.git.(["config", "core.trustctime", "false"])
      File.touch!(file, past)
      c.git.(["add", "a.txt"])
      File.touch!(Path.join(c.wt, ".git/index"), past)
      File.write!(file, "six\n")
      File.touch!(file, past)

      assert {:ok, :taken} = Copies.take(c.copies, copy, "r1")
      assert {:ok, _} = sync(c, copy, "r1")
      {:ok, {path, _}} = Copies.tree(copy)
      assert File.read!(Path.join(path, "a.txt")) == "six\n"
    end
  end

  for reach <- [:local, :remote] do
    test "StartsOnSyncedCopy: the #{reach} copy gets every file git does not ignore", c do
      copy = c[unquote(reach)]
      File.write!(Path.join(c.wt, "a.txt"), "edited\n")
      File.write!(Path.join(c.wt, "u.txt"), "untracked\n")
      File.mkdir_p!(Path.join(c.wt, "_build"))
      File.write!(Path.join(c.wt, "_build/x"), "ignored\n")

      assert {:ok, :taken} = Copies.take(c.copies, copy, "r1")
      assert {:ok, %{record: record}} = sync(c, copy, "r1", fetch: ["a.txt", "none.txt"])
      assert %{"a.txt" => %{size: 7, hash: _, mtime: _}, "none.txt" => :absent} = record
      assert files(copy) == MapSet.new(~w(.gitignore a.txt lib/b.txt u.txt))
      {:ok, {path, _}} = Copies.tree(copy)
      assert File.read!(Path.join(path, "a.txt")) == "edited\n"
      assert {:ok, :given} = Copies.give_back(c.copies, copy, "r1")

      # A build output in the copy stays; files gone from the worktree go.
      File.mkdir_p!(Path.join(path, "_build"))
      File.write!(Path.join(path, "_build/out"), "built\n")
      File.rm!(Path.join(c.wt, "u.txt"))
      File.rm!(Path.join(c.wt, "lib/b.txt"))
      assert {:ok, :taken} = Copies.take(c.copies, copy, "r2")
      assert {:ok, _} = sync(c, copy, "r2")
      assert files(copy) == MapSet.new(~w(.gitignore a.txt _build/out))
    end
  end

  for reach <- [:local, :remote] do
    test "StartsOnCheckout: the #{reach} copy is a checkout of the worktree's head and edits",
         c do
      copy = c[unquote(reach)]
      File.write!(Path.join(c.wt, "a.txt"), "edited\n")
      File.write!(Path.join(c.wt, "u.txt"), "untracked\n")
      synced(c, copy, "r1")
      assert assert_checkout(c, copy) == " M a.txt\n?? u.txt\n"

      # A new commit is sent by the next sync, and the copy's head moves to it.
      before = git_in(c, c.wt, ["rev-parse", "HEAD"])
      commit(c, "second")
      synced(c, copy, "r2")
      assert assert_checkout(c, copy) == ""
      {:ok, {path, _}} = Copies.tree(copy)
      assert git_in(c, path, ["rev-parse", "HEAD~1"]) == before
      assert git_in(c, path, ["log", "--format=%s"]) == "second\nfirst\n"
    end
  end

  for reach <- [:local, :remote] do
    test "StartsOnCheckout: the #{reach} copy has the worktree's index, staged apart from unstaged",
         c do
      copy = c[unquote(reach)]
      File.write!(Path.join(c.wt, "a.txt"), "staged\n")
      File.write!(Path.join(c.wt, "n.txt"), "new\n")
      c.git.(["add", "a.txt", "n.txt"])
      File.write!(Path.join(c.wt, "lib/b.txt"), "unstaged\n")
      File.write!(Path.join(c.wt, "u.txt"), "untracked\n")
      index = Path.join(c.wt, ".git/index")
      before = File.read!(index)

      synced(c, copy, "r1")
      # The worktree's own index is read, never written.
      assert File.read!(index) == before
      assert assert_checkout(c, copy) == "M  a.txt\n M lib/b.txt\nA  n.txt\n?? u.txt\n"
      {:ok, {path, _}} = Copies.tree(copy)
      assert git_in(c, path, ["diff", "--cached"]) == git_in(c, c.wt, ["diff", "--cached"])
      assert git_in(c, path, ["diff"]) == git_in(c, c.wt, ["diff"])
    end
  end

  # The commits the copy's own .git holds, referenced or not.
  defp commits(c, path) do
    args = ["cat-file", "--batch-all-objects", "--batch-check=%(objecttype)"]
    c |> git_in(path, args) |> String.split() |> Enum.count(&(&1 == "commit"))
  end

  defp index_ref?(c, path) do
    args = ["-C", path, "rev-parse", "-q", "--verify", "refs/heads/caf-sync-index"]
    match?({_, 0}, System.cmd(program!(:git), args, env: c.git_env))
  end

  test "StartsOnCheckout: an index equal to the head pushes no index commit", c do
    synced(c, c.remote, "r1")
    {:ok, {path, _}} = Copies.tree(c.remote)
    assert commits(c, path) == 1
    refute index_ref?(c, path)

    File.write!(Path.join(c.wt, "a.txt"), "staged\n")
    c.git.(["add", "a.txt"])
    synced(c, c.remote, "r2")
    assert assert_checkout(c, c.remote) == "M  a.txt\n"
    assert commits(c, path) == 2
    assert index_ref?(c, path)

    # The same index and head make the same commit, so a sync of it again sends none.
    synced(c, c.remote, "r3")
    assert commits(c, path) == 2

    # Once the index is the head's tree again, the ref an earlier sync pushed goes.
    commit(c, "second")
    synced(c, c.remote, "r4")
    assert assert_checkout(c, c.remote) == ""
    refute index_ref?(c, path)
  end

  test "StartsOnCheckout: an index with conflicts refuses the sync before anything is sent", c do
    a = Path.join(c.wt, "a.txt")
    c.git.(["checkout", "-q", "-b", "other"])
    File.write!(a, "other\n")
    commit(c, "other")
    c.git.(["checkout", "-q", "-"])
    File.write!(a, "this\n")
    commit(c, "this")
    args = ["-C", c.wt, "-c", "user.name=t", "-c", "user.email=t@t", "merge", "-q", "other"]
    assert {_, 1} = System.cmd(program!(:git), args, env: c.git_env, stderr_to_stdout: true)

    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r1")
    assert {:refused, {:index, 128, out}} = sync(c, c.remote, "r1")
    assert out =~ "a.txt"
    {:ok, {path, _}} = Copies.tree(c.remote)
    refute File.exists?(path)
  end

  test "StartsOnCheckout: a worktree with no commit leaves the copy's head unborn", c do
    wt = Path.join(c.dir, "fresh")
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: c.git_env)
    File.write!(Path.join(wt, "x.txt"), "x\n")
    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r1")

    assert {:ok, _} =
             Copies.sync(c.copies, c.remote, "r1", wt,
               timeout: scaled(10_000),
               lock_wait: scaled(5_000)
             )

    {:ok, {path, _}} = Copies.tree(c.remote)
    assert git_in(c, path, ["status", "--porcelain"]) == "?? x.txt\n"

    assert {_, 1} =
             System.cmd(program!(:git), ["-C", path, "rev-parse", "-q", "--verify", "HEAD"])

    # A file staged with no commit yet: its index's commit has no parent.
    File.write!(Path.join(wt, "y.txt"), "y\n")
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "add", "y.txt"], env: c.git_env)
    assert {:ok, :given} = Copies.give_back(c.copies, c.remote, "r1")
    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r2")

    assert {:ok, _} =
             Copies.sync(c.copies, c.remote, "r2", wt,
               timeout: scaled(10_000),
               lock_wait: scaled(5_000)
             )

    assert git_in(c, path, ["status", "--porcelain"]) == "A  y.txt\n?? x.txt\n"
  end

  # F-1000, `Copy.tla`'s `sideExit`: a reset whose host side exited by its own status (git's
  # 128, or 1) frees the turn with the sync's end. ssh's 255 and a signal's 129 to 159 say
  # nothing of the side: the turn is kept `cut` until `until`, and one log line names why.
  for {status, free} <- [{128, true}, {1, true}, {255, false}, {137, false}] do
    test "sideExit: a reset that ends #{status} frees the turn at once: #{free}", c do
      synced(c, c.remote, "r1")
      File.write!(Path.join(c.dir, "cut-at"), "update-ref")
      File.write!(Path.join(c.dir, "cut-status"), "#{unquote(status)}")
      assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r2")

      log =
        CodingAgentFramework.TestLog.capture_log([level: :info], fn ->
          assert {:refused, {:sync, {:git, :reset, unquote(status), _}}} =
                   sync(c, c.remote, "r2", timeout: scaled(20_000), lock_wait: scaled(20_000))
        end)

      if unquote(free) do
        assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r3")
        refute log =~ "kept for r2"
      else
        assert {:refused, {:turn_held, "r2", until}} = Copies.take(c.copies, c.remote, "r3")
        assert until > System.os_time(:millisecond) + scaled(10_000)

        assert log =~
                 ~r/turn of box\/\S+ kept for r2 until \S+ \(sync:git_reset #{unquote(status)}\)/
      end
    end
  end

  # F-1012: this machine's git takes longer than the 1 ms bound before the push is due.
  test "SendAtBound: a sync with no time left sends nothing, and its turn is back at once", c do
    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r1")

    assert {:refused, {:sync, {:timeout, %{ms: 0, step: :push, took: took}}}} =
             sync(c, c.remote, "r1", timeout: 1, lock_wait: scaled(20_000))

    assert Keyword.keys(took) == ~w(config head index list begin)a
    assert File.ls!(Path.join(c.dir, "ssh-pids")) == []
    # Kept as a cut one, the turn would be held for the lock wait.
    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r2")
  end

  for {step, at} <- [reset: "update-ref", rsync: "--server"] do
    test "TrustHead: a sync cut at its #{step} is repaired by the next one", c do
      synced(c, c.remote, "r1")
      commit_file = Path.join(c.wt, "lib/new.txt")
      File.write!(commit_file, "new\n")
      commit(c, "second")
      File.write!(Path.join(c.dir, "cut-at"), unquote(at))
      assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r2")

      assert {:refused, {:sync, reason}} =
               sync(c, c.remote, "r2", timeout: scaled(2_000), lock_wait: scaled(200))

      assert elem(reason, 0) in [:git, :status]
      {:ok, {path, _}} = Copies.tree(c.remote)

      refute File.exists?(Path.join(path, "lib/new.txt"))

      File.rm!(Path.join(c.dir, "cut-at"))
      # The cut sync keeps the turn until its host side can no longer take the lock.
      assert {:ok, :taken} =
               await(fn -> Copies.take(c.copies, c.remote, "r3") end, scaled(10_000))

      assert {:ok, _} = sync(c, c.remote, "r3")
      assert assert_checkout(c, c.remote) == ""
      assert File.read!(Path.join(path, "lib/new.txt")) == "new\n"
    end
  end

  test "StartsOnCheckout: the copy's .git stays through a sync that removes a file", c do
    synced(c, c.remote, "r1")
    File.rm!(Path.join(c.wt, "lib/b.txt"))
    synced(c, c.remote, "r2")
    {:ok, {path, _}} = Copies.tree(c.remote)
    refute File.exists?(Path.join(path, "lib/b.txt"))
    assert File.dir?(Path.join(path, ".git"))
    assert assert_checkout(c, c.remote) == " D lib/b.txt\n"

    commit(c, "removed")
    synced(c, c.remote, "r3")
    assert assert_checkout(c, c.remote) == ""
  end

  # The sync's check (F-740, CopyVerify.tla's StartsOnItsTree). A refused check frees the turn
  # at once: its host side has exited.
  defp refused_differs(c, copy, run) do
    assert {:ok, :taken} = Copies.take(c.copies, copy, run)
    assert {:refused, {:sync, {:copy_differs, paths}}} = sync(c, copy, run)
    assert {:ok, :taken} = Copies.take(c.copies, copy, run <> "-next")
    assert {:ok, :given} = Copies.give_back(c.copies, copy, run <> "-next")
    paths
  end

  test "StartsOnSyncedCopy: a file of the same size and time with another content is sent", c do
    for copy <- [c.local, c.remote] do
      synced(c, copy, "r1")
      {:ok, {path, _}} = Copies.tree(copy)
      # The same size and, from the worktree's file, the same time to the nanosecond: only its
      # content tells it apart (F-923).
      new = Path.join(path, "a.txt.new")
      File.write!(new, "two\n")
      same_time = ["-t", "--size-only", "--modify-window=-1", Path.join(c.wt, "a.txt"), new]
      {_, 0} = System.cmd(program!(:rsync), same_time)
      File.rename!(new, Path.join(path, "a.txt"))

      synced(c, copy, "r2")
      assert File.read!(Path.join(path, "a.txt")) == "one\n"
    end
  end

  test "StartsOnItsTree: a tracked file removed on the host after the rsync refuses the sync",
       c do
    synced(c, c.remote, "r1")
    {:ok, {path, _}} = Copies.tree(c.remote)
    File.write!(Path.join(c.dir, "before-check"), ~s(rm -f "#{path}/lib/b.txt"\n))
    assert refused_differs(c, c.remote, "r2") == ["lib/b.txt"]

    # Its content changed there instead: named the same way.
    File.write!(Path.join(c.dir, "before-check"), ~s(echo changed > "#{path}/a.txt"\n))
    assert refused_differs(c, c.remote, "r3") == ["a.txt"]

    # With nothing changing it, the next sync sends both back and its check passes.
    File.rm!(Path.join(c.dir, "before-check"))
    synced(c, c.remote, "r4")
    assert File.read!(Path.join(path, "lib/b.txt")) == "b\n"
    assert File.read!(Path.join(path, "a.txt")) == "one\n"
  end

  test "ChangeSaid: the compare names what a run changed, not leftovers or ignored files", c do
    opts = [timeout: scaled(10_000), lock_wait: scaled(5_000)]

    for copy <- [c.local, c.remote] do
      {:ok, {path, _}} = Copies.tree(copy)
      # Before any sync there is no tree to compare with.
      assert {:unknown, {:changed, _}} = Copies.changed(c.copies, copy, opts)
      synced(c, copy, "r1")
      assert Copies.changed(c.copies, copy, opts) == {:ok, %{count: 0, paths: []}}

      File.write!(Path.join(path, "a.txt"), "by the run\n")
      File.rm!(Path.join(path, "lib/b.txt"))
      File.mkdir_p!(Path.join(path, "out"))
      File.write!(Path.join(path, "out/new.txt"), "new\n")
      File.write!(Path.join(path, "report.json"), "fetched\n")
      File.mkdir_p!(Path.join(path, "_build"))
      File.write!(Path.join(path, "_build/x"), "ignored\n")

      paths = ["a.txt", "lib/b.txt", "out/new.txt"]
      except = [except: ["report.json"]]
      assert Copies.changed(c.copies, copy, except ++ opts) == {:ok, %{count: 3, paths: paths}}
      # The fetched folder covers what is under it, and no path that only begins as it does.
      assert {:ok, %{paths: ["a.txt", "lib/b.txt", "report.json"]}} =
               Copies.changed(c.copies, copy, [except: ["out", "rep"]] ++ opts)

      # The next sync puts the tracked files back, and its compare starts anew.
      File.touch!(Path.join(c.wt, "a.txt"))
      synced(c, copy, "r2")
      assert Copies.changed(c.copies, copy, opts) == {:ok, %{count: 0, paths: []}}
    end
  end

  test "ChangeSaid: a compare names at most 50 files, any name, and counts them all", c do
    synced(c, c.remote, "r1")
    {:ok, {path, _}} = Copies.tree(c.remote)
    for n <- 1..60, do: File.write!(Path.join(path, "a b\n#{n}"), "")

    assert {:ok, %{count: 60, paths: paths}} =
             Copies.changed(c.copies, c.remote, timeout: scaled(10_000), lock_wait: scaled(5_000))

    assert length(paths) == 50
    assert "a b\n1" in paths
  end

  test "StartsOnItsTree: edits, staged, deleted, intent to add and untracked all pass", c do
    File.write!(Path.join(c.wt, "a.txt"), "staged\n")
    c.git.(["add", "a.txt"])
    File.write!(Path.join(c.wt, "a.txt"), "staged, then edited\n")
    File.rm!(Path.join(c.wt, "lib/b.txt"))
    File.write!(Path.join(c.wt, "new.txt"), "intent\n")
    c.git.(["add", "-N", "new.txt"])
    File.write!(Path.join(c.wt, "loose.txt"), "untracked\n")

    for copy <- [c.local, c.remote] do
      synced(c, copy, "r1")
      synced(c, copy, "r2")
      {:ok, {path, _}} = Copies.tree(copy)
      assert File.read!(Path.join(path, "a.txt")) == "staged, then edited\n"
      assert File.read!(Path.join(path, "new.txt")) == "intent\n"
    end
  end

  # rsync answers 24, "vanished", for a named path whose folder is missing, and a cut sync keeps
  # its list, so a sync that named such a path would cut every later one.
  defp nested(c) do
    for p <- ["lib/deep/c.txt", "lib/deep/er/d.txt", "lib/other/e.txt"] do
      File.mkdir_p!(Path.dirname(Path.join(c.wt, p)))
      File.write!(Path.join(c.wt, p), p)
    end

    commit(c, "nested")
    synced(c, c.remote, "r1")
    {:ok, {path, _}} = Copies.tree(c.remote)
    # A build output on the copy, which no sync sent.
    File.mkdir_p!(Path.join(path, "lib/deep/_build"))
    File.write!(Path.join(path, "lib/deep/_build/out"), "out")
    File.write!(Path.join(path, "lib/other/out.log"), "out")
    path
  end

  test "a folder removed from the worktree goes from the copy, at each later sync", c do
    path = nested(c)
    File.rm_rf!(Path.join(c.wt, "lib"))
    synced(c, c.remote, "r2")
    refute File.exists?(Path.join(path, "lib"))
    assert files(c.remote) == MapSet.new([".gitignore", "a.txt"])
    synced(c, c.remote, "r3")
    assert assert_checkout(c, c.remote) =~ " D lib/deep/c.txt\n"
  end

  test "a folder removed beside a kept one goes alone, with the build outputs in it", c do
    path = nested(c)
    File.rm_rf!(Path.join(c.wt, "lib/deep"))
    synced(c, c.remote, "r2")
    refute File.exists?(Path.join(path, "lib/deep"))
    want = [".gitignore", "a.txt", "lib/b.txt", "lib/other/e.txt", "lib/other/out.log"]
    assert files(c.remote) == MapSet.new(want)
    synced(c, c.remote, "r3")
  end

  test "a folder replaced by a file in the worktree is replaced on the copy", c do
    path = nested(c)
    File.rm_rf!(Path.join(c.wt, "lib/deep"))
    File.write!(Path.join(c.wt, "lib/deep"), "file")
    synced(c, c.remote, "r2")
    assert File.read!(Path.join(path, "lib/deep")) == "file"
    synced(c, c.remote, "r3")
  end

  test "a copy whose sync was cut after a folder was removed recovers at the next sync", c do
    path = nested(c)
    File.rm_rf!(Path.join(c.wt, "lib"))
    # The cut keeps the earlier list and this one in the row, as a sync cut by rsync's 24 did.
    File.write!(Path.join(c.dir, "cut-at"), "--server")
    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r2")

    assert {:refused, {:sync, {:status, _, _}}} =
             sync(c, c.remote, "r2", timeout: scaled(2_000), lock_wait: scaled(200))

    assert File.exists?(Path.join(path, "lib/deep/er/d.txt"))
    File.rm!(Path.join(c.dir, "cut-at"))
    assert {:ok, :taken} = await(fn -> Copies.take(c.copies, c.remote, "r3") end, scaled(10_000))
    assert {:ok, _} = sync(c, c.remote, "r3")
    refute File.exists?(Path.join(path, "lib"))
  end

  # A host behind a narrow link (F-662): while `<dir>/link-limit` names a number, its stand-in
  # ssh carries at most that many bytes of each push to its host side, as the slow link and the
  # sync's timeout did. A push that needs more is cut.
  defp narrow_host(c) do
    ssh = Path.join(c.dir, "narrow-ssh")
    limit = Path.join(c.dir, "link-limit")

    File.write!(ssh, """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{c.dir}/ssh-pids/$$" || exit 0
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    case "$*" in *receive-pack*) if [ -e "#{limit}" ]; then
      #{program!(:head)} -c "$(#{program!(:cat)} "#{limit}")" | #{program!(:sh)} -c "$*"; exit $?
    fi ;; esac
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh, 0o755)
    host = Host.ssh("narrow", ssh, "narrow", program!(:kill))
    {:ok, programs} = Programs.new(host, programs().paths)
    {programs, limit}
  end

  # A commit with a blob that does not compress, so a push that sends it needs more bytes than
  # the narrow link carries.
  @big 256 * 1024

  defp big_commit(c) do
    File.write!(Path.join(c.wt, "big.bin"), :crypto.strong_rand_bytes(@big))
    commit(c, "big")
  end

  defp caf_sync_log(c, copy) do
    {:ok, {path, _}} = Copies.tree(copy)
    log = git_in(c, path, ["reflog", "show", "--format=%H %gs", "refs/heads/caf-sync"])
    String.split(log, "\n", trim: true)
  end

  defp head(c), do: String.trim(git_in(c, c.wt, ["rev-parse", "HEAD"]))

  test "a new copy's first push is seeded from a sibling copy on its host", c do
    {programs, limit} = narrow_host(c)
    big_commit(c)
    first = head(c)
    synced(c, c.copy.(programs, "a"), "r1")

    File.write!(Path.join(c.wt, "a.txt"), "second\n")
    commit(c, "second")
    File.write!(limit, "#{div(@big, 8)}")
    second = c.copy.(programs, "b")
    synced(c, second, "r2")

    # The new copy took the first copy's commit from it on the host, so its push carried only
    # what the new commit adds, never the blob.
    assert assert_checkout(c, second) == ""
    assert [pushed, seeded] = caf_sync_log(c, second)
    assert seeded =~ ~r/\A#{first} fetch/
    assert pushed =~ ~r/\A#{head(c)} push/
  end

  test "a copy with no usable sibling gets its whole history by its push", c do
    {programs, limit} = narrow_host(c)
    big_commit(c)
    # A sibling folder of the same tree that is no repository: its seed fails.
    {:ok, {junk, _}} = Copies.tree(c.copy.(programs, "junk"))
    File.mkdir_p!(junk)
    File.write!(Path.join(junk, "x.txt"), "x\n")

    # Over the narrow link, a push with nothing to seed from is cut, as before the seed.
    File.write!(limit, "#{div(@big, 8)}")
    cut = c.copy.(programs, "a")
    assert {:ok, :taken} = Copies.take(c.copies, cut, "r1")
    assert {:refused, {:sync, {:git, :push, _, _}}} = sync(c, cut, "r1")

    # The cut copy has no commit, so it seeds nothing either; the push sends everything.
    File.rm!(limit)
    copy = c.copy.(programs, "b")
    synced(c, copy, "r2")
    assert assert_checkout(c, copy) == ""
    assert [pushed] = caf_sync_log(c, copy)
    assert pushed =~ ~r/\A#{head(c)} push/
  end

  test "GitFallback: a host whose git fails the push refuses the sync, with no fallback", c do
    bad = Path.join(c.dir, "old-git")
    File.write!(bad, "#!#{program!(:sh)}\necho 'git: unknown command' >&2\nexit 1\n")
    File.chmod!(bad, 0o755)
    paths = Map.put(c.remote_programs.paths, :git, bad)
    {:ok, old} = Programs.new(c.remote_programs.host, paths)
    copy = c.copy.(old, "old")
    assert {:ok, :taken} = Copies.take(c.copies, copy, "r1")
    assert {:refused, {:sync, {:git, :push, _, out}}} = sync(c, copy, "r1")
    assert out =~ "unknown command"
    {:ok, {path, _}} = Copies.tree(copy)
    refute File.exists?(Path.join(path, "a.txt"))

    {:ok, none} = Programs.new(c.remote_programs.host, Map.delete(paths, :git))
    copy = c.copy.(none, "none")
    assert {:ok, :taken} = Copies.take(c.copies, copy, "r2")
    assert {:refused, {:no_program, [:git]}} = sync(c, copy, "r2")
  end

  test "each write cues copies, and the table is a Tracker source of every copy's turn", c do
    me = self()
    dir = Path.join(c.dir, "cued")

    copies =
      start_supervised!({Copies, dir: dir, programs: programs(), notify: &send(me, &1)},
        id: :cued
      )

    assert_receive %{topic: "copies"}
    assert {:ok, :taken} = Copies.take(copies, c.local, "r1")
    assert_receive %{topic: "copies"} = cue
    refute Map.has_key?(cue, :ids)

    alias CodingAgentFramework.{Copies.Table, Reader}
    meta = Table.meta()

    assert %{topic: "copies", scope: {"ws", "copies"}, kind: :copies} =
             Reader.describe(meta, host: "ws")

    {:ok, db} = Reader.open(meta, Path.join(dir, "copies.db"))
    {:ok, %{rows: [row]}} = Reader.source_read(meta, db, [host: "ws"], :all)
    assert %{holder: "r1", state: "taken", id: id} = row
    assert id == "#{row.host}/#{row.project}/#{row.name}"
    refute Map.has_key?(row, :sent)
  end

  test "NoTurn: a second take is refused, naming the holder", c do
    assert {:ok, :taken} = Copies.take(c.copies, c.local, "r1")
    assert {:refused, {:turn_held, "r1", nil}} = Copies.take(c.copies, c.local, "r2")
    assert {:refused, {:turn, "r1", "taken"}} = sync(c, c.local, "r2")
    assert {:ok, _} = sync(c, c.local, "r1")
    assert :ok = Copies.starting(c.copies, c.local, "r1")
    assert {:refused, {:turn_held, "r1", nil}} = Copies.take(c.copies, c.local, "r2")
    assert {:ok, :given} = Copies.give_back(c.copies, c.local, "r1")
    assert {:ok, :taken} = Copies.take(c.copies, c.local, "r2")
  end

  test "NoHostLock: a second sync waits for the lock, and is refused at its deadline", c do
    holder = hold_lock(c, c.remote)
    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r1")

    assert {:refused, {:sync, {:lock, @subject_lock_wait}}} =
             sync(c, c.remote, "r1", lock_wait: @subject_lock_wait)

    # Its host side exited without the lock, so the turn is back at once.
    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r2")
    pids = length(File.ls!(Path.join(c.dir, "ssh-pids")))
    task = Task.async(fn -> sync(c, c.remote, "r2") end)

    {:ok, _} =
      await(fn ->
        if length(File.ls!(Path.join(c.dir, "ssh-pids"))) > pids, do: {:ok, :waiting}
      end)

    end_recorded(holder)
    assert {:ok, _} = Task.await(task, scaled(15_000))
    assert "a.txt" in files(c.remote)
  end

  test "CutBeforeDeadline: a cut sync keeps the turn until its host side can no longer lock", c do
    hold_lock(c, c.remote)
    File.write!(Path.join(c.dir, "cut"), "")
    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r1")

    # The push is the sync's first command: its host side waits for the lock after the cut.
    assert {:refused, {:sync, {:git, :push, _, _}}} =
             sync(c, c.remote, "r1", timeout: scaled(1_000), lock_wait: scaled(1_000))

    assert {:refused, {:turn_held, "r1", until}} = Copies.take(c.copies, c.remote, "r2")
    assert {:refused, {:cut, ^until}} = Copies.give_back(c.copies, c.remote, "r1")
    # F-746: no write frees it; the wait is answered at its `until`.
    assert {:ok, :free} = Copies.await_free(c.copies, where(c.remote), scaled(10_000))
    assert System.os_time(:millisecond) >= until
    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "r2")
  end

  defp where(copy), do: %{host: copy.programs.host.name, project: copy.project, name: copy.name}

  test "await_free: free at once, then at the give-back, and the holder named at its bound", c do
    assert {:ok, :free} = Copies.await_free(c.copies, where(c.local), 1_000)
    assert {:ok, :taken} = Copies.take(c.copies, c.local, "r1")
    assert {:refused, {:turn_held, "r1", nil}} = Copies.await_free(c.copies, where(c.local), 100)
    waiter = Task.async(fn -> Copies.await_free(c.copies, where(c.local), scaled(10_000)) end)
    waiting = fn -> if state_of(c.copies).waiters != %{}, do: {:ok, :waiting} end
    assert {:ok, :waiting} = await(waiting)
    assert {:ok, :given} = Copies.give_back(c.copies, c.local, "r1")
    assert {:ok, :free} = Task.await(waiter, scaled(1_000))
    assert state_of(c.copies).waiters == %{}
  end

  # F-1000: a restart while a job of a run syncs. The reaper ended the host side with its
  # caller, but `Copies` cannot know that: the turn reads `cut` until `until`, held by the job,
  # so the run's next job is another holder and waits until then. One log line says so.
  test "F-1000: after a restart a run's next job waits out its earlier job's turn", c do
    hold_lock(c, c.remote)
    assert {:ok, :taken} = Copies.take(c.copies, c.remote, "run-x-1")
    pids = length(File.ls!(Path.join(c.dir, "ssh-pids")))
    reaper = start_supervised!({CodingAgentFramework.Shell.Reaper, programs: programs()})
    opts = [timeout: scaled(20_000), lock_wait: scaled(20_000), reaper: reaper]
    task = Task.async(fn -> sync(c, c.remote, "run-x-1", opts) end)

    {:ok, _} =
      await(fn ->
        if length(File.ls!(Path.join(c.dir, "ssh-pids"))) > pids, do: {:ok, :waiting}
      end)

    stop_supervised!(Copies)
    Task.shutdown(task, :brutal_kill)

    {copies, log} =
      CodingAgentFramework.TestLog.with_log([level: :info], fn ->
        start_supervised!({Copies, dir: Path.join(c.dir, "local"), programs: programs()})
      end)

    assert {:refused, {:turn_held, "run-x-1", until}} = Copies.take(copies, c.remote, "run-x-2")

    assert {:refused, {:turn_held, "run-x-1", ^until}} =
             Copies.await_free(copies, where(c.remote), 200)

    assert until > System.os_time(:millisecond) + 30_000
    assert log =~ ~r/turn of box\/\S+ kept for run-x-1 until \S+ \(restart\)/
  end

  test "TurnInMemory: a restart keeps a sync's and a start's turn, and frees the others", c do
    [synced, starting] = for n <- ~w(synced starting), do: c.copy.(programs(), n)

    for {copy, run} <- [{synced, "s"}, {starting, "t"}, {c.remote, "r"}],
        do: {:ok, :taken} = Copies.take(c.copies, copy, run)

    {:ok, _} = sync(c, synced, "s")
    {:ok, _} = sync(c, starting, "t")
    :ok = Copies.starting(c.copies, starting, "t")
    hold_lock(c, c.remote)
    pids = length(File.ls!(Path.join(c.dir, "ssh-pids")))
    # The reaper ends the local rsync and, here, its host side, with the killed caller.
    reaper = start_supervised!({CodingAgentFramework.Shell.Reaper, programs: programs()})
    opts = [timeout: scaled(20_000), lock_wait: scaled(20_000), reaper: reaper]
    task = Task.async(fn -> sync(c, c.remote, "r", opts) end)

    {:ok, _} =
      await(fn ->
        if length(File.ls!(Path.join(c.dir, "ssh-pids"))) > pids, do: {:ok, :waiting}
      end)

    stop_supervised!(Copies)
    Task.shutdown(task, :brutal_kill)
    copies = start_supervised!({Copies, dir: Path.join(c.dir, "local"), programs: programs()})
    assert {:ok, :taken} = Copies.take(copies, synced, "x")
    assert {:refused, {:turn_held, "t", nil}} = Copies.take(copies, starting, "x")
    assert {:refused, {:turn_held, "r", until}} = Copies.take(copies, c.remote, "x")
    assert is_integer(until)
    assert %{state: "cut"} = Enum.find(Copies.turns(copies), &(&1.holder == "r"))
    assert {:ok, :given} = Copies.give_back(copies, starting, "t")
  end

  # F-652: a `Copies` of its own that tells this test of each row it writes.
  defp cued(c) do
    me = self()
    opts = [dir: Path.join(c.dir, "cued"), programs: programs(), notify: &send(me, &1)]
    copies = start_supervised!({Copies, opts}, id: :cued)
    assert_receive %{topic: "copies"}
    copies
  end

  # A run's caller as a process of its own: it does `steps` with the copy's turn, tells the test,
  # then waits to be killed, as a client stopped in the middle of its run.
  defp holder(steps) do
    me = self()

    spawn(fn ->
      send(me, {:held, self(), steps.()})

      receive do
        :never -> :ok
      end
    end)
  end

  # Every cue `copies` sent before this call is in the mailbox once `turns/1` answers: one
  # sender's messages arrive in order. They are dropped, so the next cue is a new write's.
  defp drop_cues(copies) do
    Copies.turns(copies)
    drop_cues()
  end

  defp drop_cues do
    receive do
      %{topic: "copies"} -> drop_cues()
    after
      0 -> :ok
    end
  end

  defp state_of(copies, copy) do
    case Enum.find(Copies.turns(copies), &(&1.name == copy.name)) do
      %{state: state} -> state
      nil -> nil
    end
  end

  test "TurnFreesWithHolder: a turn taken or synced is free at once when its holder ends", c do
    copies = cued(c)
    [taken, synced] = for n <- ~w(taken synced), do: c.copy.(programs(), n)
    opts = [timeout: scaled(10_000), lock_wait: scaled(5_000)]

    held =
      holder(fn ->
        {:ok, :taken} = Copies.take(copies, taken, "r1")
        {:ok, :taken} = Copies.take(copies, synced, "r2")
        Copies.sync(copies, synced, "r2", c.wt, opts)
      end)

    assert_receive {:held, ^held, {:ok, _}}, scaled(15_000)
    assert {state_of(copies, taken), state_of(copies, synced)} == {"taken", "synced"}
    # Held between its steps: no time is known when it frees.
    assert {:refused, {:turn_held, "r1", nil}} = Copies.take(copies, taken, "x")
    drop_cues(copies)
    Process.exit(held, :kill)
    # One write for each turn the process held, and no other.
    assert_receive %{topic: "copies"}, scaled(5_000)
    assert_receive %{topic: "copies"}, scaled(5_000)
    assert {:ok, :taken} = Copies.take(copies, taken, "x")
    assert {:ok, :taken} = Copies.take(copies, synced, "y")
  end

  test "TurnFreesWithHolder: a sync under way is cut at its holder's end, free at its until", c do
    copies = cued(c)
    hold_lock(c, c.remote)
    reaper = start_supervised!({CodingAgentFramework.Shell.Reaper, programs: programs()})
    # The push's host side waits for the lock the stand-in holds, past the holder's end.
    opts = [timeout: scaled(2_000), lock_wait: scaled(2_000), reaper: reaper]

    held =
      holder(fn ->
        {:ok, :taken} = Copies.take(copies, c.remote, "r1")
        Copies.sync(copies, c.remote, "r1", c.wt, opts)
      end)

    syncing = fn ->
      case state_of(copies, c.remote) do
        "syncing" -> {:ok, :syncing}
        other -> {:not_yet, other}
      end
    end

    assert {:ok, :syncing} = await(syncing)
    drop_cues(copies)
    Process.exit(held, :kill)
    assert_receive %{topic: "copies"}, scaled(5_000)
    assert state_of(copies, c.remote) == "cut"
    assert {:refused, {:turn_held, "r1", until}} = Copies.take(copies, c.remote, "r2")
    assert is_integer(until)
    wait = max(until - System.os_time(:millisecond), 0) + scaled(5_000)
    assert {:ok, :taken} = await(fn -> Copies.take(copies, c.remote, "r2") end, wait)
    assert System.os_time(:millisecond) >= until
  end

  test "TurnFreesWithHolder: a start being sent is kept at its holder's end", c do
    copies = cued(c)
    opts = [timeout: scaled(10_000), lock_wait: scaled(5_000)]

    held =
      holder(fn ->
        {:ok, :taken} = Copies.take(copies, c.local, "r1")
        {:ok, _} = Copies.sync(copies, c.local, "r1", c.wt, opts)
        Copies.starting(copies, c.local, "r1")
      end)

    assert_receive {:held, ^held, :ok}, scaled(15_000)
    Process.exit(held, :kill)
    # Its end writes nothing, so the wait is on `Copies` having taken it in.
    seen = fn -> if state_of(copies).watched == %{}, do: {:ok, :seen}, else: :watched end
    assert {:ok, :seen} = await(seen)
    # The start may have reached the host: the run's row is settled by a read of it.
    assert {:refused, {:turn_held, "r1", nil}} = Copies.take(copies, c.local, "x")
    assert {:ok, :given} = Copies.give_back(copies, c.local, "r1")
    assert {:ok, :taken} = Copies.take(copies, c.local, "x")
  end

  test "TurnFreesWithHolder: a holder's end that meets a busy store is settled at the next take",
       c do
    held = holder(fn -> Copies.take(c.copies, c.local, "r1") end)
    assert_receive {:held, ^held, {:ok, :taken}}, scaled(15_000)

    {:ok, hold} =
      await(fn -> CodingAgentFramework.Store.hold(Path.join([c.dir, "local", "copies.db"])) end)

    CodingAgentFramework.TestLog.capture_log(fn ->
      Process.exit(held, :kill)
      key = {c.local.programs.host.name, c.local.project, c.local.name}
      # The end is kept, and `Copies` lives on. A state read waits out a busy write under way.
      kept = fn ->
        case :sys.get_state(c.copies, scaled(30_000)) do
          %{ended: %{^key => "r1"}} = s -> {:ok, s}
          _ -> :not_yet
        end
      end

      assert {:ok, %{busy: %{skipped: 1}}} = await(kept, scaled(30_000))
      assert {:unknown, :store_busy} = Copies.take(c.copies, c.local, "r2")
    end)

    :ok = CodingAgentFramework.Store.let_go(hold)
    assert {:ok, :taken} = Copies.take(c.copies, c.local, "r2")
    assert %{ended: ended} = state_of(c.copies)
    assert ended == %{}
  end

  # F-810: another connection holds the lock through a restart. `Copies` starts, as its start no
  # longer writes the turns the restart ended. An earlier start's `taken` turn reads so while the
  # lock is held; once it is gone, the `:settle` timer writes it free.
  test "a start under a held lock starts, and frees the earlier start's taken turn after", c do
    alias CodingAgentFramework.Copies.Table
    stop_supervised!(Copies)
    path = Path.join([c.dir, "local", "copies.db"])
    {:ok, db} = Table.open(path)
    key = {c.local.programs.host.name, c.local.project, c.local.name}
    :ok = Table.put(db, key, %{holder: "r1", state: "taken"})
    {:ok, lock} = await(fn -> CodingAgentFramework.Store.hold(path) end, scaled(10_000))

    {copies, log} =
      CodingAgentFramework.TestLog.with_log(fn ->
        copies = start_supervised!({Copies, dir: Path.join(c.dir, "local"), programs: programs()})
        assert %{busy: %{skipped: 1}, settles: [_]} = :sys.get_state(copies, scaled(30_000))
        copies
      end)

    assert log =~ "Copies skipped a tick"
    assert %{state: "taken", holder: "r1"} = Table.get(db, key)
    :ok = CodingAgentFramework.Store.let_go(lock)

    free = fn ->
      with %{state: "free", holder: nil} = row <- Table.get(db, key), do: {:ok, row}
    end

    assert {:ok, %{until: nil}} = await(free, scaled(15_000))
    assert {:ok, :taken} = Copies.take(copies, c.local, "r2")
  end

  test "a turn syncing past its until is free, as a cut one is", c do
    alias CodingAgentFramework.Copies.Table
    {:ok, db} = Table.open(Path.join([c.dir, "local", "copies.db"]))
    key = {c.local.programs.host.name, c.local.project, c.local.name}
    now = System.os_time(:millisecond)
    :ok = Table.put(db, key, %{holder: "r1", state: "syncing", until: now + 60_000})
    assert {:refused, {:turn_held, "r1", until}} = Copies.take(c.copies, c.local, "r2")
    assert until == now + 60_000
    :ok = Table.put(db, key, %{holder: "r1", state: "syncing", until: now - 1})
    assert {:ok, :taken} = Copies.take(c.copies, c.local, "r2")
  end

  test "a copy is removed with its worktree, and not while its turn is held", c do
    {:ok, :taken} = Copies.take(c.copies, c.remote, "r1")
    {:ok, _} = sync(c, c.remote, "r1")

    assert {:refused, {:turn_held, "r1", nil}} =
             Copies.remove(c.copies, c.remote, timeout: scaled(5_000))

    {:ok, :given} = Copies.give_back(c.copies, c.remote, "r1")
    assert {:ok, :removed} = Copies.remove(c.copies, c.remote, timeout: scaled(5_000))
    {:ok, {path, _}} = Copies.tree(c.remote)
    refute File.exists?(path)
    assert Copies.turns(c.copies) == []
  end

  # What a run of `fetch` leaves in the copy, and what `fetch/5` answers then.
  defp fetched(c, paths, left) do
    copy = c.remote
    assert {:ok, :taken} = Copies.take(c.copies, copy, "f")
    assert {:ok, %{record: record}} = sync(c, copy, "f", fetch: paths)
    {:ok, {path, _}} = Copies.tree(copy)
    left.(path)
    opts = [timeout: scaled(10_000), lock_wait: scaled(5_000)]
    answer = Copies.fetch(c.copies, copy, c.wt, record, opts)
    assert {:ok, :given} = Copies.give_back(c.copies, copy, "f")
    refute Enum.any?(File.ls!(c.wt), &String.starts_with?(&1, ".caf-fetch-"))
    answer
  end

  defp left(path, files) do
    for {name, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(path, name)))
      File.write!(Path.join(path, name), text)
    end
  end

  for name <- ["out", "out/"] do
    test "a fetch refuses a path that is a folder in the copy, and nothing comes in: #{name}",
         c do
      answer =
        fetched(
          c,
          ["a.txt", unquote(name)],
          &left(&1, %{"a.txt" => "run\n", "out/x.txt" => "x\n", "out/in/y.txt" => "y\n"})
        )

      assert {answer, File.ls(Path.join(c.wt, "out"))} ==
               {{:unknown, {:fetch, {:folder, unquote(name)}}}, {:error, :enoent}}

      assert File.read!(Path.join(c.wt, "a.txt")) == "one\n"
    end
  end

  test "a fetch brings a link back as a link", c do
    assert :done = fetched(c, ["l"], &File.ln_s!("a.txt", Path.join(&1, "l")))
    assert File.read_link(Path.join(c.wt, "l")) == {:ok, "a.txt"}
  end

  test "a fetch writes nothing through a linked folder that leads out of the worktree", c do
    outside = Path.join(c.dir, "outside")
    File.mkdir_p!(outside)

    # The agent makes the link while the run goes on.
    answer =
      fetched(c, ["a.txt", "way/in/x.txt"], fn path ->
        left(path, %{"a.txt" => "run\n", "way/in/x.txt" => "x\n"})
        File.ln_s!(outside, Path.join(c.wt, "way"))
      end)

    assert {answer, File.ls!(outside)} == {{:unknown, {:fetch, {:outside, "way/in/x.txt"}}}, []}
  end

  test "a fetch goes through a linked folder that stays in the worktree", c do
    File.ln_s!("lib", Path.join(c.wt, "way"))
    assert :done = fetched(c, ["way/x.txt"], &left(&1, %{"lib/x.txt" => "x\n"}))
    assert File.read!(Path.join(c.wt, "lib/x.txt")) == "x\n"
    assert File.read_link(Path.join(c.wt, "way")) == {:ok, "lib"}
  end

  # A fetch's temporary folder (`fetch/5`), as one being renamed into place, with files git lists.
  defp fetch_folder(c) do
    File.mkdir_p!(Path.join(c.wt, ".caf-fetch-7/lib"))
    File.write!(Path.join(c.wt, ".caf-fetch-7/x.txt"), "x\n")
    File.write!(Path.join(c.wt, ".caf-fetch-7/lib/y.txt"), "y\n")
  end

  test "the sweep answers the fetch folders it removed, and none for a missing worktree", c do
    fetch_folder(c)
    File.mkdir_p!(Path.join(c.wt, ".caf-fetch-x"))
    File.write!(Path.join(c.wt, "é.txt"), "")
    before = File.ls!(c.wt)

    assert Copies.sweep_fetch(c.wt) == [".caf-fetch-7"]
    assert Enum.sort(File.ls!(c.wt)) == Enum.sort(before -- [".caf-fetch-7"])
    assert Copies.sweep_fetch(c.wt) == []
    assert Copies.sweep_fetch(Path.join(c.dir, "no-such-worktree")) == []
  end

  test "a sync never sends a fetch's temporary folder", c do
    fetch_folder(c)
    synced(c, c.remote, "r1")
    assert files(c.remote) == MapSet.new([".gitignore", "a.txt", "lib/b.txt"])
  end

  test "a fetch folder removed after the list and before the rsync leaves the sync whole", c do
    fetch_folder(c)
    # This machine's rsync, after the sync has listed the worktree's files: the fetch's rename
    # into place has emptied its folder, as when a fetch ends while the next sync starts.
    rsync = Path.join(c.dir, "rsync-after-fetch")

    File.write!(rsync, """
    #!#{program!(:sh)}
    #{program!(:rm)} -rf "#{c.wt}/.caf-fetch-7"
    exec #{program!(:rsync)} "$@"
    """)

    File.chmod!(rsync, 0o755)
    local = programs(host(), %{rsync: rsync})
    copies = start_supervised!({Copies, dir: Path.join(c.dir, "local-2"), programs: local}, id: 2)
    copy = c.copy.(c.remote_programs, "w2")
    assert {:ok, :taken} = Copies.take(copies, copy, "r1")

    assert {:ok, %{files: 3}} =
             Copies.sync(copies, copy, "r1", c.wt,
               timeout: scaled(10_000),
               lock_wait: scaled(5_000)
             )

    refute File.exists?(Path.join(c.wt, ".caf-fetch-7"))
    assert files(copy) == MapSet.new([".gitignore", "a.txt", "lib/b.txt"])
  end

  test "a fetch folder's paths an earlier sync sent never cut the next sync", c do
    alias CodingAgentFramework.Copies.Table
    synced(c, c.remote, "r1")
    # The row as a sync during a fetch left it: its list named the fetch folder's files, and the
    # folder is gone since. rsync answers 24 for a named path whose folder is missing.
    {:ok, db} = Table.open(Path.join([c.dir, "local", "copies.db"]))
    key = {c.remote.programs.host.name, c.remote.project, c.remote.name}
    row = Table.get(db, key)
    stale = "p/.caf-fetch-60482/_build/test/r.txt"
    :ok = Table.put(db, key, %{row | sent: row.sent <> <<0>> <> stale})
    # The copy holds the file that sync sent; the next sync removes its folder whole.
    {:ok, {path, _}} = Copies.tree(c.remote)
    File.mkdir_p!(Path.join(path, ".caf-fetch-60482/_build/test"))
    File.write!(Path.join(path, ".caf-fetch-60482/_build/test/r.txt"), "r")

    synced(c, c.remote, "r2")
    refute Table.get(db, key).sent =~ ".caf-fetch-"
    refute File.exists?(Path.join(path, ".caf-fetch-60482"))
    assert files(c.remote) == MapSet.new([".gitignore", "a.txt", "lib/b.txt"])
  end
end
