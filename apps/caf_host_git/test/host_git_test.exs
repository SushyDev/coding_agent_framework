defmodule CodingAgentFramework.HostGitTest do
  # Each test is named for the HostGit.tla invariant, or the rule of its header, that it checks.
  # No remote machine: each host is a folder here, and its ssh a stand-in that drops ssh's own
  # arguments and runs the command. The git is real on both sides.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.HostGit

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Host, HostGit, Programs, Store}
  alias CodingAgentFramework.HostGit.Starts

  @subject_cut 500
  @subject_lock_wait 100

  @author ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git(repo, ["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, ".gitignore"), "_build/\n*.log\n")
    first = commit(repo, "a.txt", "one\n")
    git(repo, ["update-ref", "refs/remotes/origin/main", first])
    {:ok, db} = Starts.open(Path.join(dir, "starts.db"))
    project = %{name: "p", repo: repo, trunk: "main", remote: "origin"}
    c = %{dir: dir, repo: repo, db: db, project: project, first: first}
    Map.merge(c, %{box: host(c, "box"), laptop: host(c, "laptop")})
  end

  # `at` for a host reached by the stand-in. Files in its folder steer it, each holding a text a
  # command is matched with: `cut`, the link drops before the command; `silent`, no answer ever
  # comes; `late`, the link drops, and the host's side begins only once `go` is written to. The
  # host's git dies before or after a command that has the text in `die-before` or `die-after`,
  # with the shell that called it, as a host that lost its power there.
  defp host(c, name) do
    dir = Path.join(c.dir, name)
    pids = Path.join(dir, "pids")
    File.mkdir_p!(pids)
    for fifo <- ~w(go never), do: {_, 0} = System.cmd(program!(:mkfifo), [Path.join(dir, fifo)])
    sh = program!(:sh)

    has = """
    has() { [ -e "#{dir}/$1" ] || return 1; t=$(#{program!(:cat)} "#{dir}/$1")
      case "$2" in *"$t"*) return 0 ;; esac; return 1; }
    """

    ssh =
      script(dir, "ssh", """
      : 2>/dev/null > "#{pids}/$$" || exit 0
      while :; do case $1 in -o) shift 2 ;; --) shift; break ;; *) break ;; esac; done
      shift
      #{has}
      has cut "$*" && exit 255
      if has silent "$*"; then read x < "#{dir}/never"; exit 255; fi
      if has late "$*"; then
        #{program!(:rm)} "#{dir}/late"
        { read x < "#{dir}/go"; #{sh} -c "$*" > "#{dir}/out" 2>&1
          #{program!(:mv)} "#{dir}/out" "#{dir}/late-out"; } </dev/null >/dev/null 2>&1 &
        : > "#{pids}/$!"
        exit 255
      fi
      exec #{sh} -c "$*"
      """)

    host_git =
      script(dir, "git", """
      #{has}
      has die-before "$*" && kill -9 "$PPID"
      if has die-after "$*"; then "#{program!(:git)}" "$@"; kill -9 "$PPID"; exit 1; fi
      exec "#{program!(:git)}" "$@"
      """)

    paths = Map.put(programs().paths, :git, host_git)
    {:ok, host} = Programs.new(Host.ssh(name, ssh, name, program!(:kill)), paths)
    %{local: programs(), host: host, dir: Path.join(dir, "caf"), project: c.project}
  end

  # Under a new name first, so no other test's fork holds it open for writing as it starts.
  defp script(dir, name, text) do
    path = Path.join(dir, name)
    File.write!(path <> ".new", "#!#{program!(:bash)}\n" <> text)
    File.chmod!(path <> ".new", 0o755)
    File.rename!(path <> ".new", path)
    path
  end

  defp steer(at, name, text), do: File.write!(Path.join(Path.dirname(at.dir), name), text)
  defp free(at, name), do: File.rm!(Path.join(Path.dirname(at.dir), name))

  # Lets the late command go, and answers what it printed on its host once it ended.
  defp late_end(at) do
    dir = Path.dirname(at.dir)
    write_pipe!(Path.join(dir, "go"), "go\n")
    out = Path.join(dir, "late-out")

    {:ok, text} =
      await(fn -> if File.exists?(out), do: File.read(out), else: {:not_yet, :running} end)

    text
  end

  # git as a person or an agent runs it, apart from this machine's own config.
  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

    case System.cmd(program!(:git), ["-C", dir | args], env: env, stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      {out, status} -> flunk("git #{Enum.join(args, " ")} answered #{status}: #{out}")
    end
  end

  defp commit(dir, file, text) do
    File.write!(Path.join(dir, file), text)
    git(dir, ["add", "-A"])
    git(dir, @author ++ ["commit", "-qm", file])
    git(dir, ["rev-parse", "HEAD"])
  end

  defp opts, do: [timeout: scaled(20_000)]
  defp checkout_dir(at), do: Path.join(at.dir, "checkouts/p.git")
  defp host_refs(at), do: git(checkout_dir(at), ["for-each-ref", "--format=%(refname)"])

  defp ask(c, host, fields \\ %{}) do
    given = %{project: "p", agent: "p-one", branch: "fix/1", host: host, base: c.first}
    {:ok, row} = Starts.ask(c.db, Map.merge(given, fields))
    row
  end

  defp made(at, row) do
    {:ok, _} = HostGit.checkout(at, opts())
    {:ok, _} = HostGit.push_base(at, row, opts())
    {:ok, path} = HostGit.make(at, row, opts())
    path
  end

  # `told/3` writes in its caller's transaction.
  defp tell(db, id, commit), do: Store.transaction(db, fn -> Starts.told(db, id, commit) end)

  # The start's end told, at the commit its branch has, and that commit fetched.
  defp ended(c, at, row) do
    tip = git(checkout_dir(at), ["rev-parse", "refs/heads/" <> row.branch])
    {:ok, row} = tell(c.db, row.id, tip)
    {:ok, ^tip} = HostGit.fetch(at, row, opts())
    {:ok, row} = Starts.fetched(c.db, row.id, tip)
    row
  end

  defp here(c, ref), do: git(c.repo, ["rev-parse", ref])

  test "a checkout is bare, syncs its commits, and names no remote and no hook", c do
    assert {:ok, dir} = HostGit.checkout(c.box, opts())
    assert dir == checkout_dir(c.box)
    assert {:ok, ^dir} = HostGit.checkout(c.box, opts())
    made(c.box, ask(c, "box"))
    {:ok, _} = HostGit.push_trunk(c.box, opts())
    assert git(dir, ["config", "core.bare"]) == "true"
    assert git(dir, ["config", "core.fsync"]) == "committed"
    assert git(dir, ["remote"]) == ""
    refute git(dir, ["config", "--local", "--list"]) =~ ~r/url|remote|credential/
    refute File.exists?(Path.join(dir, "hooks"))
  end

  test "a worktree is told only for the start it was made for", c do
    row = ask(c, "box")
    # Before the first start there, the host has no checkout.
    assert HostGit.tree(c.box, row, opts()) == {:refused, :not_made}
    assert HostGit.head(c.box, row, opts()) == {:refused, :not_made}
    {:ok, _} = HostGit.checkout(c.box, opts())
    assert HostGit.tree(c.box, row, opts()) == {:refused, :not_made}
    path = made(c.box, row)
    # What a node knows is enough.
    at = %{host: c.box.host, dir: c.box.dir, project: %{name: "p"}}
    known = Map.take(row, [:id, :agent, :branch])
    assert HostGit.tree(at, known, opts()) == {:ok, path}
    # Another start of the same agent has the same folder.
    assert HostGit.tree(at, %{known | id: row.id + 1}, opts()) == {:refused, :not_made}

    File.rm!(Path.join(path, ".git"))
    assert HostGit.tree(at, known, opts()) == {:refused, {:path, path}}
  end

  test "the head is the branch's own, with the branches beside it", c do
    {:ok, _} = HostGit.checkout(c.box, opts())
    row = ask(c, "box")
    assert HostGit.head(c.box, row, opts()) == {:refused, :not_made}
    path = made(c.box, row)
    first = c.first
    assert {:ok, %{commit: ^first, branches: [], more: 0}} = HostGit.head(c.box, row, opts())

    second = commit(path, "b.txt", "two\n")
    for n <- 10..61, do: git(path, ["branch", "aside/#{n}"])
    assert {:ok, read} = HostGit.head(c.box, row, opts())
    assert %{commit: ^second, branches: [{"aside/10", ^second} | _], more: 2} = read
    assert length(read.branches) == 50

    git(path, ["branch", "-m", "other"])
    assert HostGit.head(c.box, row, opts()) == {:refused, {:no_branch, "fix/1"}}
  end

  test "a worktree that was removed is told as gone", c do
    row = ask(c, "box")
    made(c.box, row)
    {:ok, _} = HostGit.remove(c.box, ended(c, c.box, row), opts())
    assert HostGit.tree(c.box, row, opts()) == {:refused, :gone}
    assert HostGit.head(c.box, row, opts()) == {:refused, :gone}
  end

  test "a host without flock is refused by name, and nothing is written there", c do
    lacks = update_in(c.box, [:host, Access.key!(:paths)], &Map.delete(&1, :flock))
    row = ask(c, "box")
    assert {:refused, {:missing, [:flock]}} = HostGit.checkout(lacks, opts())
    assert {:refused, {:missing, [:flock]}} = HostGit.push_base(lacks, row, opts())
    assert {:refused, {:missing, [:flock]}} = HostGit.make(lacks, row, opts())
    refute File.exists?(c.box.dir)
  end

  test "TrunkForward: a host's trunk follows, and a push that arrives late never moves it back",
       c do
    {:ok, _} = HostGit.checkout(c.box, opts())
    first = c.first
    assert {:ok, ^first} = HostGit.push_trunk(c.box, opts())
    second = commit(c.repo, "b.txt", "two\n")
    git(c.repo, ["update-ref", "refs/remotes/origin/main", second])
    trunk = fn -> git(checkout_dir(c.box), ["rev-parse", "refs/remotes/origin/main"]) end

    steer(c.box, "cut", "receive-pack")
    assert {:unknown, {:git, :push, _, _}} = HostGit.push_trunk(c.box, opts())
    assert trunk.() == first
    free(c.box, "cut")
    assert {:ok, ^second} = HostGit.push_trunk(c.box, opts())
    assert {:ok, ^second} = HostGit.push_trunk(c.box, opts())

    # The older push, after the newer one.
    git(c.repo, ["update-ref", "refs/remotes/origin/main", first])
    assert {:refused, {:rejected, words}} = HostGit.push_trunk(c.box, opts())
    assert words =~ "non-fast-forward"
    assert trunk.() == second
  end

  test "TrunkForward: git on the host compares the value a late push was sent for", c do
    # The host's half of a push, begun when the host was at `first`, ends after a newer one.
    {:ok, dir} = HostGit.checkout(c.box, opts())
    {:ok, _} = HostGit.push_trunk(c.box, opts())
    second = commit(c.repo, "b.txt", "two\n")
    third = commit(c.repo, "c.txt", "three\n")
    git(c.repo, ["push", "-q", dir, third <> ":refs/remotes/origin/main"])
    line = "#{c.first} #{second} refs/remotes/origin/main"
    pkt = fn text -> String.pad_leading(Integer.to_string(byte_size(text) + 4, 16), 4, "0") end
    first_line = line <> <<0>> <> " report-status"
    input = Path.join(c.dir, "late-push")
    pack = Path.join(c.dir, "empty-pack")
    # `second` is on the host already, so the pack it comes with holds nothing.
    header = "PACK" <> <<2::32, 0::32>>
    File.write!(pack, header <> :crypto.hash(:sha, header))
    File.write!(input, [pkt.(first_line), first_line, "0000", File.read!(pack)])
    script = ~S("$1" receive-pack "$2" < "$3")
    args = ["-c", script, "sh", program!(:git), dir, input]
    {out, _} = System.cmd(program!(:sh), args, stderr_to_stdout: true)
    assert out =~ "ng refs/remotes/origin/main"
    assert git(dir, ["rev-parse", "refs/remotes/origin/main"]) == third
  end

  test "RightBase: a worktree begins at the commit asked, on no trunk, with all it needs", c do
    # A builder stacked on another branch that no trunk and no host has.
    git(c.repo, ["checkout", "-q", "-b", "stack/1"])
    commit(c.repo, "s1.txt", "s1\n")
    base = commit(c.repo, "s2.txt", "s2\n")
    {:ok, _} = HostGit.checkout(c.box, opts())
    {:ok, _} = HostGit.push_trunk(c.box, opts())
    row = ask(c, "box", %{base: base})

    assert {:refused, :no_base} = HostGit.make(c.box, row, opts())
    assert {:refused, :not_made} = HostGit.fetch(c.box, row, opts())
    assert {:ok, ^base} = HostGit.push_base(c.box, row, opts())
    assert {:ok, ^base} = HostGit.push_base(c.box, row, opts())
    assert {:ok, path} = HostGit.make(c.box, row, opts())
    assert path == HostGit.path(c.box, row)
    assert git(path, ["rev-parse", "HEAD"]) == base
    assert git(path, ["branch", "--show-current"]) == "fix/1"
    assert git(path, ["status", "--porcelain"]) == ""
    assert File.read!(Path.join(path, "s1.txt")) == "s1\n"

    absent = %{row | base: String.duplicate("a", 40)}
    assert {:refused, {:no_commit, _}} = HostGit.push_base(c.box, absent, opts())
  end

  for {name, text} <- [
        branch: "update-ref --stdin",
        worktree: "worktree add",
        index: "index.lock",
        reset: "reset -q --hard",
        mark: "/made c"
      ],
      side <- ["die-before", "die-after"] do
    test "a make cut at its #{name} step (#{side}) goes on when it is asked again", c do
      row = ask(c, "box")
      {:ok, _} = HostGit.checkout(c.box, opts())
      {:ok, _} = HostGit.push_base(c.box, row, opts())
      # The mark's own command ends with the commit's id.
      text = String.replace(unquote(text), "/made c", "/made " <> c.first)
      steer(c.box, unquote(side), text)

      case HostGit.make(c.box, row, opts()) do
        {:unknown, {:no_answer, _, _}} -> :ok
        {:refused, {:git, _, _}} -> :ok
      end

      free(c.box, unquote(side))
      # What a git that died left.
      git_dir = Path.join(checkout_dir(c.box), "worktrees/p-one")
      if File.dir?(git_dir), do: File.write!(Path.join(git_dir, "index.lock"), "")

      assert {:ok, path} = HostGit.make(c.box, row, opts())
      assert git(path, ["status", "--porcelain"]) == ""
      assert git(path, ["rev-parse", "HEAD"]) == c.first

      # Whole once, it is never reset again: an agent works there.
      File.write!(Path.join(path, "a.txt"), "edited\n")
      assert {:ok, ^path} = HostGit.make(c.box, row, opts())
      assert File.read!(Path.join(path, "a.txt")) == "edited\n"
    end
  end

  test "a folder that is not the start's own is left as it is", c do
    row = ask(c, "box")
    path = HostGit.path(c.box, row)
    File.mkdir_p!(path)
    File.write!(Path.join(path, "mine"), "a person's\n")
    {:ok, _} = HostGit.checkout(c.box, opts())
    {:ok, _} = HostGit.push_base(c.box, row, opts())
    assert {:refused, {:path, ^path}} = HostGit.make(c.box, row, opts())
    refute host_refs(c.box) =~ "refs/heads/"
    assert File.read!(Path.join(path, "mine")) == "a person's\n"
  end

  test "a make held back until a second one ended, and an agent worked, changes nothing", c do
    row = ask(c, "box")
    {:ok, _} = HostGit.checkout(c.box, opts())
    {:ok, _} = HostGit.push_base(c.box, row, opts())
    steer(c.box, "late", "worktree add")
    assert {:unknown, {:no_answer, 255, _}} = HostGit.make(c.box, row, opts())
    assert {:ok, path} = HostGit.make(c.box, row, opts())
    tip = commit(path, "w.txt", "work\n")
    File.write!(Path.join(path, "a.txt"), "edited\n")
    assert late_end(c.box) =~ "caf-host-git made"
    assert git(path, ["rev-parse", "HEAD"]) == tip
    assert File.read!(Path.join(path, "a.txt")) == "edited\n"
  end

  test "a make held back until its start was removed makes nothing", c do
    row = ask(c, "box")
    {:ok, _} = HostGit.checkout(c.box, opts())
    {:ok, _} = HostGit.push_base(c.box, row, opts())
    steer(c.box, "late", "worktree add")
    assert {:unknown, _} = HostGit.make(c.box, row, opts())
    path = made(c.box, row)
    row = ended(c, c.box, row)
    assert {:ok, _} = HostGit.remove(c.box, row, opts())
    # Even its base may arrive again.
    assert {:ok, _} = HostGit.push_base(c.box, row, opts())
    assert late_end(c.box) =~ "caf-host-git gone"
    assert {:refused, :gone} = HostGit.make(c.box, row, opts())
    assert {:refused, :gone} = HostGit.fetch(c.box, row, opts())
    refute File.exists?(path)
    refute host_refs(c.box) =~ "refs/heads/"
  end

  test "OneTree: a start waits until the older worktree on its host is removed", c do
    old = ask(c, "box")
    path = made(c.box, old)
    commit(path, "w.txt", "old\n")
    {:ok, _} = Starts.give_up(c.db, old.id)
    new = ask(c, "box", %{agent: "p-two"})
    {:ok, _} = HostGit.push_base(c.box, new, opts())
    assert {:refused, :branch_held} = HostGit.make(c.box, new, opts())
    old = ended(c, c.box, old)
    assert {:ok, _} = HostGit.remove(c.box, old, opts())
    assert {:ok, two} = HostGit.make(c.box, new, opts())
    assert git(two, ["rev-parse", "HEAD"]) == c.first
  end

  test "rule 4: a host given up comes back with commits, and each start keeps its own", c do
    old = ask(c, "box")
    path = made(c.box, old)
    steer(c.box, "cut", "")
    assert {:unknown, {:no_answer, 255, _}} = HostGit.fetch(c.box, old, opts())
    {:ok, old} = Starts.give_up(c.db, old.id)

    new = ask(c, "laptop")
    two = made(c.laptop, new)
    theirs = commit(two, "n.txt", "new\n")
    late = commit(path, "w.txt", "late\n")
    free(c.box, "cut")

    new = ended(c, c.laptop, new)
    old = ended(c, c.box, old)
    assert here(c, "refs/caf/hosts/box/#{old.id}/fix/1") == late
    assert here(c, "refs/caf/hosts/laptop/#{new.id}/fix/1") == theirs
    assert {:refused, :given_up} = Starts.land(c.db, old.id)
    assert {:ok, _} = Starts.land(c.db, new.id)
    assert {:ok, _} = HostGit.remove(c.box, old, opts())
    refute File.exists?(path)
    assert git(two, ["rev-parse", "HEAD"]) == theirs
  end

  test "a branch and a branch in a folder of its name are fetched side by side", c do
    one = ask(c, "box", %{branch: "a"})
    two = ask(c, "laptop", %{branch: "a/#{one.id}"})
    made(c.box, one)
    made(c.laptop, two)
    assert {:ok, _} = HostGit.fetch(c.box, one, opts())
    assert {:ok, _} = HostGit.fetch(c.laptop, two, opts())

    assert {:ok, _} =
             HostGit.fetch(c.box, %{two | host: "box", id: one.id + 9}, opts()) |> not_made

    assert here(c, HostGit.ref(one)) == c.first
    assert here(c, HostGit.ref(two)) == c.first
  end

  defp not_made({:refused, :not_made}), do: {:ok, :not_made}

  test "a fetch that is cut moves no ref, and the next one brings it all", c do
    row = ask(c, "box")
    path = made(c.box, row)
    tip = commit(path, "w.txt", "work\n")
    steer(c.box, "cut", "upload-pack")
    assert {:unknown, {:git, :fetch, _, _}} = HostGit.fetch(c.box, row, opts())
    assert git(c.repo, ["for-each-ref", "refs/caf"]) == ""
    free(c.box, "cut")
    assert {:ok, ^tip} = HostGit.fetch(c.box, row, opts())
    assert {:ok, ^tip} = HostGit.fetch(c.box, row, opts())
    assert here(c, HostGit.ref(row)) == tip
    refute File.exists?(Path.join(c.repo, ".git/FETCH_HEAD"))
  end

  test "a branch its agent rewrote is followed, and what was here stays under a ref", c do
    row = ask(c, "box")
    path = made(c.box, row)
    old = commit(path, "w.txt", "work\n")
    {:ok, ^old} = HostGit.fetch(c.box, row, opts())
    next = commit(path, "x.txt", "more\n")
    {:ok, ^next} = HostGit.fetch(c.box, row, opts())
    # Forward needs no second ref.
    assert git(c.repo, ["for-each-ref", "refs/caf/was"]) == ""

    git(path, @author ++ ["commit", "-q", "--amend", "-m", "again"])
    new = git(path, ["rev-parse", "HEAD"])
    assert {:ok, ^new} = HostGit.fetch(c.box, row, opts())
    assert here(c, HostGit.ref(row)) == new
    assert here(c, "refs/caf/was/box/#{row.id}/#{next}") == next
  end

  test "a commit that is not on its host's disk is lost, and a landing says so", c do
    row = ask(c, "box")
    path = made(c.box, row)
    tip = commit(path, "w.txt", "work\n")
    next = %{row | id: row.id + 1}
    {:ok, _} = HostGit.push_base(c.box, next, opts())
    <<two::binary-size(2), rest::binary>> = tip
    File.rm!(Path.join([checkout_dir(c.box), "objects", two, rest]))
    {:ok, row} = tell(c.db, row.id, tip)
    assert {:refused, {:lost, ^tip}} = HostGit.fetch(c.box, row, opts())
    {:ok, _} = Starts.fetched(c.db, row.id, :lost)
    assert {:refused, {:lost, ^tip}} = Starts.land(c.db, row.id)
    # The branch is still seen as held, and nothing is removed.
    assert {:refused, :branch_held} = HostGit.make(c.box, next, opts())
    # git there takes no push while a ref names a commit it does not have.
    third = %{row | id: row.id + 2}
    assert {:refused, {:rejected, words}} = HostGit.push_base(c.box, third, opts())
    assert words =~ "missing necessary objects"
    assert {:refused, {:lost, ^tip}} = HostGit.remove(c.box, %{row | lost: true}, opts())
  end

  test "a ref that git cannot read on the host is refused, never read as none", c do
    row = ask(c, "box")
    made(c.box, row)
    File.write!(Path.join(checkout_dir(c.box), "refs/heads/fix/1"), "")
    assert {:refused, {:git, "read refs/heads/fix/1", _}} = HostGit.fetch(c.box, row, opts())
  end

  test "NoneLost: nothing goes before the end is told and its commit is here", c do
    row = ask(c, "box")
    path = made(c.box, row)
    commit(path, "w.txt", "work\n")
    assert {:refused, :not_told} = HostGit.remove(c.box, row, opts())
    row = ended(c, c.box, row)
    # Another commit came after the fetch.
    moved = commit(path, "x.txt", "more\n")
    assert {:refused, {:moved, ^moved}} = HostGit.remove(c.box, row, opts())
    assert git(path, ["rev-parse", "HEAD"]) == moved
  end

  test "uncommitted work is never deleted: the removal is refused and names it", c do
    row = ask(c, "box")
    path = made(c.box, row)
    row = ended(c, c.box, row)
    File.write!(Path.join(path, "a.txt"), "edited\n")
    File.mkdir_p!(Path.join(path, "new"))
    for n <- 11..30, do: File.write!(Path.join(path, "new/#{n}.txt"), "new\n")
    assert {:refused, {:dirty, dirty}} = HostGit.remove(c.box, row, opts())
    assert %{count: 21, first: ["a.txt", "new/11.txt" | _]} = dirty
    assert length(dirty.first) == 10
    assert File.read!(Path.join(path, "a.txt")) == "edited\n"
    assert host_refs(c.box) =~ "refs/heads/fix/1"
  end

  test "a worktree off its branch is not removed, since its commits were not fetched", c do
    row = ask(c, "box")
    path = made(c.box, row)
    row = ended(c, c.box, row)
    git(path, ["checkout", "-q", "--detach"])
    commit(path, "w.txt", "work\n")
    assert {:refused, :detached} = HostGit.remove(c.box, row, opts())
    git(path, ["checkout", "-q", "-b", "other/1"])
    assert {:refused, {:on, "other/1"}} = HostGit.remove(c.box, row, opts())
    assert File.exists?(Path.join(path, "w.txt"))
  end

  test "a removal takes the branch and the ignored files with it, and tells of them", c do
    row = ask(c, "box")
    path = made(c.box, row)
    File.mkdir_p!(Path.join(path, "_build/dev"))
    for n <- 1..20, do: File.write!(Path.join(path, "_build/dev/#{n}"), "x")
    File.write!(Path.join(path, "run.log"), "x")
    row = ended(c, c.box, row)
    assert {:ok, %{ignored: ignored}} = HostGit.remove(c.box, row, opts())
    assert ignored == %{count: 2, first: ["_build/", "run.log"]}
    refute File.exists?(path)
    assert host_refs(c.box) == "refs/caf/starts/#{row.id}/gone"
    assert {:ok, %{ignored: %{count: 0, first: []}}} = HostGit.remove(c.box, row, opts())
  end

  for {name, text} <- [worktree: "worktree remove", branch: "update-ref --stdin"],
      side <- ["die-before", "die-after"] do
    test "a removal cut at its #{name} step (#{side}) goes on when it is asked again", c do
      row = ask(c, "box")
      path = made(c.box, row)
      row = ended(c, c.box, row)
      steer(c.box, unquote(side), unquote(text))

      case HostGit.remove(c.box, row, opts()) do
        {:unknown, {:no_answer, _, _}} -> :ok
        {:refused, {:git, _, _}} -> :ok
      end

      free(c.box, unquote(side))
      assert {:ok, _} = HostGit.remove(c.box, row, opts())
      refute File.exists?(path)
      assert host_refs(c.box) == "refs/caf/starts/#{row.id}/gone"
    end
  end

  test "NoneLost: a removal held back never takes the next start's tree of the same name", c do
    old = ask(c, "box")
    made(c.box, old)
    old = ended(c, c.box, old)
    steer(c.box, "late", "worktree remove")
    assert {:unknown, {:no_answer, 255, _}} = HostGit.remove(c.box, old, opts())
    assert {:ok, _} = HostGit.remove(c.box, old, opts())
    {:ok, _} = Starts.release(c.db, old.id)

    # The same agent, branch, path and commit.
    new = ask(c, "box")
    path = made(c.box, new)
    assert late_end(c.box) =~ "caf-host-git removed 0"
    assert git(path, ["rev-parse", "HEAD"]) == old.ended
    assert host_refs(c.box) =~ "refs/heads/fix/1"
    # Nor does a late fetch of the old start read the new one's branch.
    assert {:refused, :gone} = HostGit.fetch(c.box, old, opts())
  end

  test "a start given up before it was made goes, and is never made after", c do
    row = ask(c, "box")
    {:ok, _} = HostGit.checkout(c.box, opts())
    {:ok, _} = HostGit.push_base(c.box, row, opts())
    steer(c.box, "die-after", "worktree add")
    assert {:unknown, _} = HostGit.make(c.box, row, opts())
    free(c.box, "die-after")
    {:ok, given} = Starts.give_up(c.db, row.id)
    assert {:refused, :given_up} = HostGit.make(c.box, given, opts())
    assert {:ok, _} = HostGit.remove(c.box, given, opts())
    refute File.exists?(HostGit.path(c.box, row))
    # The make that was sent before the give-up.
    assert {:refused, :gone} = HostGit.make(c.box, row, opts())
    assert host_refs(c.box) == "refs/caf/starts/#{row.id}/gone"
  end

  test "a start given up while its agent may work is not removed before its end is told", c do
    row = ask(c, "box")
    path = made(c.box, row)
    {:ok, given} = Starts.give_up(c.db, row.id)
    assert {:refused, :live} = HostGit.remove(c.box, given, opts())
    assert File.dir?(path)
  end

  test "TreeStays: a removal of an earlier use never takes a tree that was taken up again", c do
    row = ask(c, "box")
    path = made(c.box, row)
    old = ended(c, c.box, row)
    {:ok, row} = Starts.again(c.db, row.id)
    assert row.use == 2
    # Its answer may be lost, so it is asked twice. An older one that comes late changes nothing.
    assert :ok = HostGit.use_again(c.box, row, opts())
    assert :ok = HostGit.use_again(c.box, row, opts())
    assert :ok = HostGit.use_again(c.box, %{row | use: 1}, opts())
    assert {:refused, {:used, 2}} = HostGit.remove(c.box, old, opts())
    assert File.dir?(path)

    assert {:ok, _} = HostGit.remove(c.box, %{old | use: 2}, opts())
    assert host_refs(c.box) == "refs/caf/starts/#{row.id}/gone"
    assert {:refused, :gone} = HostGit.use_again(c.box, row, opts())
  end

  test "a removal goes through when the mark of a newer use never arrived", c do
    row = ask(c, "box")
    assert {:refused, :not_made} = HostGit.use_again(c.box, row, opts())
    path = made(c.box, row)
    row = ended(c, c.box, row)
    assert {:ok, _} = HostGit.remove(c.box, %{row | use: 2}, opts())
    refute File.exists?(path)
  end

  test "a setup is owed once for each worktree, and its mark goes with the start", c do
    row = ask(c, "box")
    assert {:refused, :not_made} = HostGit.setup(c.box, row, opts())
    path = made(c.box, row)
    assert {:ok, :owed} = HostGit.setup(c.box, row, opts())

    # What git ignores is no harm.
    File.mkdir_p!(Path.join(path, "_build"))
    File.write!(Path.join(path, "_build/x"), "built")
    assert :ok = HostGit.set_up(c.box, row, opts())
    assert {:ok, :done} = HostGit.setup(c.box, row, opts())

    # The mark stands, whatever the agent did since.
    File.write!(Path.join(path, "new.txt"), "work")
    assert :ok = HostGit.set_up(c.box, row, opts())
    File.rm!(Path.join(path, "new.txt"))

    row = ended(c, c.box, row)
    assert {:ok, _} = HostGit.remove(c.box, row, opts())
    assert {:refused, :gone} = HostGit.setup(c.box, row, opts())
    assert {:refused, :gone} = HostGit.set_up(c.box, row, opts())
    assert host_refs(c.box) == "refs/caf/starts/#{row.id}/gone"
    {:ok, _} = Starts.release(c.db, row.id)

    # A tree made again at the same place finds no old mark.
    new = ask(c, "box")
    assert made(c.box, new) == path
    assert {:ok, :owed} = HostGit.setup(c.box, new, opts())
  end

  test "a setup that leaves changed files or a commit gets no mark", c do
    row = ask(c, "box")
    path = made(c.box, row)
    File.write!(Path.join(path, "a.txt"), "changed\n")
    for n <- 10..34, do: File.write!(Path.join(path, "n#{n}"), "")
    assert {:refused, {:dirty, %{count: 26, first: first}}} = HostGit.set_up(c.box, row, opts())
    assert first == ["a.txt" | for(n <- 10..28, do: "n#{n}")]
    assert {:ok, :owed} = HostGit.setup(c.box, row, opts())

    commit(path, "b.txt", "by the setup\n")
    assert {:refused, :moved} = HostGit.set_up(c.box, row, opts())
    git(path, ["checkout", "-q", "--detach", c.first])
    assert {:refused, :moved} = HostGit.set_up(c.box, row, opts())
    assert {:ok, :owed} = HostGit.setup(c.box, row, opts())
  end

  test "rule 13: a removal clears what a setup that is not done left", c do
    row = ask(c, "box")
    path = made(c.box, row)
    assert :ok = HostGit.begin_setup(c.box, row, opts())
    assert {:setting, ^path} = HostGit.tree(c.box, row, opts())
    assert {:ok, :owed} = HostGit.setup(c.box, row, opts())
    File.write!(Path.join(path, "a.txt"), "changed\n")
    File.write!(Path.join(path, "new.txt"), "")
    git(path, ["add", "new.txt"])
    # A setup that was cut begins again among its own files.
    assert :ok = HostGit.begin_setup(c.box, row, opts())
    assert {:refused, {:dirty, %{count: 2}}} = HostGit.set_up(c.box, row, opts())

    row = ended(c, c.box, row)
    assert {:ok, %{ignored: %{count: 2}}} = HostGit.remove(c.box, row, opts())
    refute File.exists?(path)
    assert host_refs(c.box) == "refs/caf/starts/#{row.id}/gone"
  end

  test "rule 13: the end of a setup takes its word away, and an agent's files are kept", c do
    row = ask(c, "box")
    path = made(c.box, row)
    assert :ok = HostGit.begin_setup(c.box, row, opts())
    assert :ok = HostGit.set_up(c.box, row, opts())
    refute host_refs(c.box) =~ "/setting"
    assert {:ok, ^path} = HostGit.tree(c.box, row, opts())
    # Asked again, it writes nothing.
    assert :ok = HostGit.begin_setup(c.box, row, opts())
    refute host_refs(c.box) =~ "/setting"

    File.write!(Path.join(path, "work.txt"), "work")
    row = ended(c, c.box, row)
    assert {:refused, {:dirty, %{count: 1}}} = HostGit.remove(c.box, row, opts())
    assert File.exists?(Path.join(path, "work.txt"))
  end

  test "rule 13: with no word of a setup, files are an agent's, and no setup begins there", c do
    row = ask(c, "box")
    path = made(c.box, row)
    File.write!(Path.join(path, "work.txt"), "work")
    assert {:refused, {:dirty, %{count: 1}}} = HostGit.begin_setup(c.box, row, opts())
    assert {:refused, {:dirty, _}} = HostGit.remove(c.box, ended(c, c.box, row), opts())
    commit(path, "work.txt", "work")
    assert {:refused, :moved} = HostGit.begin_setup(c.box, row, opts())
    refute host_refs(c.box) =~ "/setting"
    assert File.exists?(Path.join(path, "work.txt"))
  end

  test "rule 13: files are kept where a setup is done, whatever else is said there", c do
    row = ask(c, "box")
    path = made(c.box, row)
    assert :ok = HostGit.begin_setup(c.box, row, opts())
    assert :ok = HostGit.set_up(c.box, row, opts())
    # No step leaves both refs.
    ref = "refs/caf/starts/#{row.id}/setting"
    git(checkout_dir(c.box), ["update-ref", ref, "refs/heads/" <> row.branch])
    File.write!(Path.join(path, "work.txt"), "work")
    row = ended(c, c.box, row)
    assert {:refused, {:dirty, %{count: 1}}} = HostGit.remove(c.box, row, opts())
    assert File.exists?(Path.join(path, "work.txt"))
  end

  test "rule 13: a setup that made a commit keeps its files", c do
    row = ask(c, "box")
    path = made(c.box, row)
    assert :ok = HostGit.begin_setup(c.box, row, opts())
    commit(path, "b.txt", "by the setup\n")
    File.write!(Path.join(path, "new.txt"), "")
    row = ended(c, c.box, row)
    assert {:refused, {:dirty, %{count: 1}}} = HostGit.remove(c.box, row, opts())
    assert File.exists?(Path.join(path, "new.txt"))
  end

  test "a tree whose folder is gone is not taken up again", c do
    row = ask(c, "box")
    path = made(c.box, row)
    File.rm_rf!(path)
    assert {:refused, {:path, ^path}} = HostGit.use_again(c.box, %{row | use: 2}, opts())
  end

  test "a host that never answers is unknown within the bound, and is never read as empty", c do
    row = ask(c, "box")
    path = made(c.box, row)
    row = ended(c, c.box, row)
    steer(c.box, "silent", "")

    for call <- [
          &HostGit.checkout(c.box, &1),
          &HostGit.push_trunk(c.box, &1),
          &HostGit.push_base(c.box, row, &1),
          &HostGit.make(c.box, row, &1),
          &HostGit.use_again(c.box, row, &1),
          &HostGit.fetch(c.box, row, &1),
          &HostGit.remove(c.box, row, &1)
        ] do
      assert {:unknown, {:timeout, @subject_cut}} = call.(timeout: @subject_cut)
    end

    free(c.box, "silent")
    assert git(path, ["rev-parse", "HEAD"]) == c.first
  end

  test "a step that finds the lock held is refused within its wait", c do
    row = ask(c, "box")
    {:ok, _} = HostGit.checkout(c.box, opts())
    {:ok, _} = HostGit.push_base(c.box, row, opts())
    held = Path.join(c.dir, "held")
    lock = Path.join(c.box.dir, "checkouts/p.lock")
    File.mkdir_p!(held)
    script = ~s(echo held > "$0"; ) <> echo_tail!(held)
    args = [lock, program!(:sh), "-c", script, Path.join(held, "up")]

    Task.start(fn ->
      CodingAgentFramework.Shell.run(host(), program!(:flock), args, timeout: scaled(30_000))
    end)

    up = Path.join(held, "up")
    {:ok, _} = await(fn -> if File.exists?(up), do: {:ok, :up}, else: {:not_yet, :starting} end)
    assert {:refused, :busy} = HostGit.make(c.box, row, opts() ++ [lock_wait: @subject_lock_wait])
    refute host_refs(c.box) =~ "refs/heads/"
  end
end
