defmodule CodingAgentFramework.HomeMovePrepareTest do
  # A temp home moves by rename, and a temp account tree by copy: a stand-in `stat` gives the
  # new accounts' folder a device of its own, as a test host makes no second filesystem without
  # root (F-939). The prepare runs as this VM's user, as the operator runs it.
  use ExUnit.Case, async: true

  import Bitwise

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.{Journal, Listing, Prepare}
  alias Exqlite.Sqlite3

  import CodingAgentFramework.TestHost, only: [program!: 1, test_dir: 0, user: 0]

  doctest Prepare

  setup do
    root = test_dir()
    old = Path.join(root, "old/agents")
    account = Path.join(root, "old/claude-a")
    new_account = Path.join(root, "new/accounts/a")
    File.mkdir_p!(Path.join(root, "new/accounts"))
    File.mkdir_p!(Path.join(old, "checkouts"))
    File.mkdir_p!(Path.join(account, "projects"))
    File.write!(Path.join(old, "notes.txt"), "a note\n")
    File.write!(Path.join(account, "x.txt"), "x\n")
    File.write!(Path.join(account, "projects/y.txt"), "y\n")
    File.chmod!(Path.join(account, "projects/y.txt"), 0o640)
    File.ln_s!("x.txt", Path.join(account, "l"))
    {:ok, db} = Sqlite3.open(Path.join(account, "db.sqlite"))
    :ok = Sqlite3.execute(db, "CREATE TABLE t (a TEXT)")
    Sqlite3.close(db)
    File.write!(Path.join(account, "db.sqlite-wal"), "")

    {:ok, type} = Listing.filesystem(root, program!(:stat))
    {group, 0} = System.cmd(program!(:id), ["-gn"])

    {:ok, move} =
      HomeMove.new(
        home: {old, Path.join(root, "new/agents")},
        trees: [{account, new_account}],
        renames: [{"checkouts", "projects"}],
        user: user(),
        group: String.trim(group),
        programs: programs(root),
        chown: false,
        ctime_filesystems: [type]
      )

    %{
      root: root,
      old: old,
      new: move.home |> elem(1),
      account: account,
      new_account: new_account,
      move: move,
      early: Prepare.early(new_account)
    }
  end

  defp programs(root) do
    stat = Path.join(test_dir(), "stat")

    File.write!(stat, """
    #!#{program!(:sh)}
    [ "$*" = "-c %d -- #{Path.join(root, "new/accounts")}" ] && { echo 4294967295; exit 0; }
    exec #{program!(:stat)} "$@"
    """)

    File.chmod!(stat, 0o755)

    for name <- [:git, :id, :ps, :chown, :sync, :cp, :find, :mkdir],
        into: %{stat: stat},
        do: {name, program!(name)}
  end

  defp listed(c),
    do: {Listing.take(c.old, program!(:find)), Listing.take(c.account, program!(:find))}

  defp record(c), do: :erlang.binary_to_term(File.read!(Path.join(c.early, "record")))

  defp entry(c, path), do: Enum.find(record(c).entries, &(&1.path == path))

  test "F-912: a prepare clones a tree to copy, records each file, and writes nothing in the old trees",
       c do
    before = listed(c)

    assert {:ok, [{old, :rename}, {account, {:prepared, counts}}]} = Prepare.run(c.move)
    assert {old, account} == {c.old, c.account}
    assert %{digested: 2, held: 2, made: 3, listing: :whole} = counts

    # The home moves by a rename: it has no early tree.
    refute File.exists?(Prepare.early(c.new))
    assert listed(c) == before
    assert File.exists?(Prepare.stamp(c.account))

    assert (File.stat!(c.early).mode &&& 0o777) == 0o700
    clones = Path.join(c.early, "tree")
    assert File.read!(Path.join(clones, "projects/y.txt")) == "y\n"
    assert (File.stat!(Path.join(clones, "projects/y.txt")).mode &&& 0o777) == 0o640
    assert File.read_link!(Path.join(clones, "l")) == "x.txt"
    refute File.exists?(Path.join(clones, "db.sqlite"))
    refute File.exists?(Path.join(clones, "db.sqlite-wal"))

    assert %{stage: :digested, digest: digest} = entry(c, "x.txt")
    assert digest == :crypto.hash(:sha256, "x\n")
    assert %{stage: :held} = entry(c, "db.sqlite")
    assert %{type: :symlink, link: "x.txt", stage: :made} = entry(c, "l")
    assert is_integer(record(c).t0)
  end

  test "F-912: a file changed after its clone is cloned again under the hold", c do
    x = Path.join(c.account, "x.txt")

    changed = fn
      %{step: "prepare 1 digest", phase: :begin} -> File.write!(x, "changed\n")
      _ -> :ok
    end

    assert {:ok, [_, {_, {:prepared, %{again: 1, digested: 1}}}]} =
             Prepare.run(c.move, progress: changed)

    assert %{stage: :again} = entry(c, "x.txt")
  end

  test "F-912: a clone that differs from an unchanged source refuses by name and is left as it is",
       c do
    clone = Path.join(c.early, "tree/projects/y.txt")
    before = listed(c)

    damaged = fn
      %{step: "prepare 1 digest", phase: :begin} -> File.write!(clone, "damaged\n")
      _ -> :ok
    end

    assert Prepare.run(c.move, progress: damaged) ==
             {:refused, {:bad_clone, Path.join(c.account, "projects/y.txt")}}

    assert File.read!(clone) == "damaged\n"
    refute File.exists?(Path.join(c.early, "record"))
    assert listed(c) == before
  end

  test "F-912: a prepare stopped at any phase leaves the old trees as they were; run again, it starts anew",
       c do
    before = listed(c)

    for phase <- ["list", "clone", "digest"] do
      step = "prepare 1 #{phase}"

      stop = fn
        %{step: ^step, phase: :begin} -> Process.exit(self(), :kill)
        _ -> :ok
      end

      {_pid, ref} = spawn_monitor(fn -> Prepare.run(c.move, progress: stop) end)
      assert_receive {:DOWN, ^ref, :process, _, :killed}
      assert listed(c) == before
      refute File.exists?(Path.join(c.early, "record"))
    end

    assert {:ok, [_, {_, {:prepared, %{digested: 2}}}]} = Prepare.run(c.move)
    assert %{stage: :digested} = entry(c, "projects/y.txt")
  end

  test "F-912: an early tree without this move's mark refuses by name; an empty one is the prepare's",
       c do
    File.mkdir_p!(c.early)
    assert {:ok, _} = Prepare.run(c.move)

    File.rm!(Path.join(c.early, "mark"))
    assert Prepare.run(c.move) == {:refused, {:early_unmarked, c.early}}

    File.mkdir_p!(c.new)
    File.write!(Journal.path(c.new), "")
    assert Prepare.run(c.move) == {:refused, {:move_started, Journal.path(c.new)}}
  end

  test "F-912: a prepare refuses a filesystem the ctime proof was not measured on", c do
    {:ok, type} = Listing.filesystem(c.account, program!(:stat))

    assert Prepare.run(%{c.move | ctime_filesystems: []}) ==
             {:refused, {:unproven_filesystem, c.account, type}}
  end

  test "F-912: a parent of the early tree that cannot be written refuses by name before the stamp",
       c do
    parent = Path.dirname(c.early)
    File.chmod!(parent, 0o555)
    answer = Prepare.run(c.move)
    File.chmod!(parent, 0o755)

    assert {:refused, {:parent, ^parent, {:mkdir, _, _}}} = answer
    refute File.exists?(Prepare.stamp(c.account))
  end

  test "F-912: an early tree whose removal was cut short, with its mark and half a tree, starts anew",
       c do
    assert {:ok, _} = Prepare.run(c.move)
    File.rm!(Path.join(c.early, "record"))
    File.rm_rf!(Path.join(c.early, "tree/projects"))

    assert {:ok, [_, {_, {:prepared, %{digested: 2}}}]} = Prepare.run(c.move)
    assert File.read!(Path.join(c.early, "tree/projects/y.txt")) == "y\n"
  end

  test "F-912: a folder without write permission is cloned writable, so a rerun empties it", c do
    projects = Path.join(c.account, "projects")
    File.chmod!(projects, 0o555)
    first = Prepare.run(c.move)
    second = Prepare.run(c.move)
    File.chmod!(projects, 0o755)

    assert {:ok, [_, {_, {:prepared, %{digested: 2}}}]} = first
    assert {:ok, [_, {_, {:prepared, %{digested: 2}}}]} = second
    assert %{type: :directory, mode: 0o555} = entry(c, "projects")
  end

  test "F-912: an entry removed after the listing is passed over by the probe and cloned under the hold",
       c do
    gone = fn
      %{step: "prepare 1 clone", phase: :begin} ->
        File.rm!(Path.join(c.account, "x.txt"))
        File.rm!(Path.join(c.account, "projects/y.txt"))

      _ ->
        :ok
    end

    assert {:ok, [_, {_, {:prepared, %{again: 2}}}]} = Prepare.run(c.move, progress: gone)
    assert %{stage: :again} = entry(c, "x.txt")
  end

  test "F-912: a source that cannot be read is not cloned, and is counted apart", c do
    y = Path.join(c.account, "projects/y.txt")
    File.chmod!(y, 0o000)
    answer = Prepare.run(c.move)
    File.chmod!(y, 0o640)

    assert {:ok, [_, {_, {:prepared, %{not_cloned: 1, digested: 1}}}]} = answer
    assert %{stage: :not_cloned} = entry(c, "projects/y.txt")
  end

  test "F-912: a clone that is there and cannot be read, of an unchanged source, is unknown", c do
    clone = Path.join(c.early, "tree/projects/y.txt")

    unread = fn
      %{step: "prepare 1 digest", phase: :begin} -> File.chmod!(clone, 0o000)
      _ -> :ok
    end

    assert Prepare.run(c.move, progress: unread) == {:unknown, {:unread, clone}}
    File.chmod!(clone, 0o640)
  end

  test "F-912: a folder the listing cannot read makes the answer say the listing is incomplete",
       c do
    projects = Path.join(c.account, "projects")
    File.chmod!(projects, 0o000)
    answer = Prepare.run(c.move)
    File.chmod!(projects, 0o755)

    assert {:ok, [_, {_, {:prepared, %{listing: :incomplete}}}]} = answer
    refute entry(c, "projects/y.txt")
  end

  test "F-912: the priority is read from a program the VM starts", c do
    ps = Path.join(c.root, "ps")
    File.write!(ps, "#!#{program!(:sh)}\n[ \"$*\" = \"-o nice= -p $$\" ] && echo ' 19'\n")
    File.chmod!(ps, 0o755)
    assert Prepare.niceness(program!(:sh), ps) == {:ok, 19}

    assert {:ok, nice} = Prepare.niceness(program!(:sh), program!(:ps))
    assert nice in -20..19
  end
end
