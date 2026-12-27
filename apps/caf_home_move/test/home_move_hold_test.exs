defmodule CodingAgentFramework.HomeMoveHoldTest do
  # The hold of a prepared move (F-912, `model/tla/HomePrepare.tla`'s `Move`): what changed since
  # T0 is cloned again, the rest stays as the prepare cloned and rewrote it. The answer to compare
  # with is today's move. Two like homes are made, under `a` and `b`, whose paths have the same
  # length: `a` is prepared and moved by its hold, `b` is moved as today, and each gets the same
  # changes after T0. The trees must be equal once `a` is read as `b`.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.{Drain, Files, Hold, Journal, Listing, Prepare}
  alias CodingAgentFramework.Stream

  import CodingAgentFramework.TestHost, only: [program!: 1, test_dir: 0, user: 0]

  setup do
    root = test_dir()
    {gid, 0} = System.cmd(program!(:id), ["-g"])
    File.chgrp!(root, String.to_integer(String.trim(gid)))
    programs = programs(root)
    %{a: home(Path.join(root, "a"), programs), b: home(Path.join(root, "b"), programs)}
  end

  # A home that the move copies, an account it copies, a folder of the home the move renames
  # and an account's project folder encodes, a link, a kept event log, and a file of the home
  # that names a project folder of the account.
  defp home(root, programs) do
    old = Path.join(root, "old/agents")
    account = Path.join(root, "old/claude-a")
    File.mkdir_p!(Path.join(root, "new/accounts"))

    x = Path.join(old, "checkouts/x")
    File.mkdir_p!(x)
    File.write!(Path.join(x, "file.txt"), "in #{x}\n")
    File.write!(Path.join(old, "notes.txt"), "the folder is #{x}\n")
    File.ln_s!(x, Path.join(old, "x-link"))
    log = Stream.log(old, "s1")
    File.mkdir_p!(Path.dirname(log))
    File.write!(log, ~s({"cwd":"#{x}"}\n))

    folder = folder(account, x)
    File.mkdir_p!(folder)
    File.write!(Path.join(account, ".claude.json"), JSON.encode!(%{"projects" => %{x => %{}}}))
    File.write!(Path.join(folder, "s.jsonl"), ~s({"cwd":"#{x}","t":"#{folder}/s.jsonl"}\n))
    File.write!(Path.join(old, "see.txt"), "the transcripts are in #{folder}\n")

    {:ok, type} = Listing.filesystem(root, program!(:stat))
    {group, 0} = System.cmd(program!(:id), ["-gn"])

    {:ok, move} =
      HomeMove.new(
        home: {old, Path.join(root, "new/agents")},
        trees: [{account, Path.join(root, "new/accounts/a")}],
        renames: [{"checkouts", "projects"}],
        user: user(),
        group: String.trim(group),
        programs: programs,
        chown: false,
        ctime_filesystems: [type]
      )

    %{root: root, old: old, account: account, move: move, new: elem(move.home, 1)}
  end

  defp folder(account, path), do: Path.join([account, "projects", Files.encode(path)])

  # Each new place of both homes on a device of its own, so the move copies them.
  defp programs(root) do
    stat = Path.join(root, "stat")

    places =
      for side <- ["a", "b"],
          place <- ["new", "new/accounts"],
          do: ~s("-c %d -- #{Path.join([root, side, place])}")

    File.write!(stat, """
    #!#{program!(:sh)}
    for p in #{Enum.join(places, " ")}; do
      [ "$*" = "$p" ] && { echo 4294967295; exit 0; }
    done
    exec #{program!(:stat)} "$@"
    """)

    File.chmod!(stat, 0o755)

    for name <- [:git, :id, :ps, :chown, :sync, :cp, :find, :mkdir],
        into: %{stat: stat},
        do: {name, program!(name)}
  end

  # Each entry of both new places by its path, type, mode, link target and bytes, with `a`'s
  # root read as `b`'s, plain, encoded and as JSON writes it.
  defp trees(side, other) do
    swaps =
      for {from, to} <- [{side.root, other.root}],
          form <- [& &1, &Files.encode/1, &String.replace(&1, "/", "\\/")],
          do: {form.(from), form.(to)}

    as_other = fn text ->
      Enum.reduce(swaps, text, fn {f, t}, s -> String.replace(s, f, t) end)
    end

    leave_out = [Journal.path(side.new) | Drain.lock_files(side.new)]

    for place <- [side.new | Enum.map(side.move.trees, &elem(&1, 1))],
        {out, 0} = System.cmd(program!(:find), [place, "-printf", "%p\\0%y\\0%m\\0%l\\0"]),
        [path, type, mode, link] <- out |> String.split(<<0>>) |> Enum.chunk_every(4, 4, :discard),
        path not in leave_out,
        into: %{} do
      bytes = if type == "f", do: as_other.(File.read!(path))
      {as_other.(path), {type, mode, as_other.(link), bytes}}
    end
  end

  # `a` prepared, then `change` made to both, then both moved through the rewrite: `a` by its
  # hold, `b` as today.
  defp moved(c, change) do
    assert {:ok, [{_, {:prepared, _}}, {_, {:prepared, _}}]} = Prepare.run(c.a.move)
    change.(c.a)
    change.(c.b)
    assert {:ok, held} = HomeMove.run(c.a.move, until: "rewrite")
    assert {:ok, _} = HomeMove.run(c.b.move, until: "rewrite")
    {a, b} = {trees(c.a, c.b), trees(c.b, c.b)}

    assert for(k <- Enum.uniq(Map.keys(a) ++ Map.keys(b)), a[k] != b[k], do: {k, a[k], b[k]}) ==
             []

    held
  end

  defp ino(path), do: File.lstat!(path).inode

  test "F-912: a prepared move gives today's trees, and keeps what did not change", c do
    early = Path.join(Prepare.early(c.a.new), "tree")

    moved(c, fn side ->
      if side == c.a,
        do:
          send(
            self(),
            {:early, ino(Path.join(early, "projects/x/file.txt")),
             ino(Path.join(early, "notes.txt"))}
          )

      File.write!(Path.join(side.old, "notes.txt"), "now #{side.old}/checkouts/x\n")
    end)

    assert_received {:early, kept, written}
    assert ino(Path.join(c.a.new, "projects/x/file.txt")) == kept
    assert ino(Path.join(c.a.new, "notes.txt")) != written
  end

  test "F-912: a project folder made after T0, named by a file of the other tree and by its only mention",
       c do
    # Both files are there before T0; the folder they name is made after it.
    for side <- [c.a, c.b] do
      y = Path.join(side.old, "checkouts/y")
      File.write!(Path.join(side.account, "only.txt"), "#{folder(side.account, y)}\n")
      File.write!(Path.join(side.old, "later.txt"), "see #{folder(side.account, y)}/t.jsonl\n")
    end

    moved(c, fn side ->
      y = Path.join(side.old, "checkouts/y")
      File.mkdir_p!(y)
      File.mkdir_p!(folder(side.account, y))
    end)

    y = Path.join(c.a.new, "projects/y")
    assert File.read!(Path.join(c.a.new, "later.txt")) =~ folder(elem(hd(c.a.move.trees), 1), y)
  end

  test "F-912: two folders of one project folder name that map apart are refused by name", c do
    # `checkouts-x` encodes as `checkouts/x` does, and its new place encodes apart: the move
    # cannot tell whose the account's project folder is.
    ambiguous = fn side ->
      old = Path.join(side.old, "checkouts")
      name = Files.encode(Path.join(old, "x"))
      {:ambiguous_folders, [{name, [old <> "-x", Path.join(old, "x")]}]}
    end

    # Today's move: in the plan's check, in the prepare, and in the run, before it begins.
    File.mkdir!(Path.join(c.b.old, "checkouts-x"))
    assert HomeMove.check(c.b.move, nil) == {:refused, ambiguous.(c.b)}
    assert Prepare.run(c.b.move) == {:refused, ambiguous.(c.b)}
    assert HomeMove.run(c.b.move) == {:refused, ambiguous.(c.b)}
    refute File.exists?(c.b.new)

    # A prepared move whose folder came after its prepare: refused under the hold, nothing
    # changed but the old home's lock, which the run takes as today's does.
    assert {:ok, _} = Prepare.run(c.a.move)
    File.mkdir!(Path.join(c.a.old, "checkouts-x"))
    made = [c.a.new <> " ", c.a.new <> "/" | Drain.lock_files(c.a.old)]
    before = snapshot(c.a.root, made)
    assert HomeMove.run(c.a.move) == {:refused, ambiguous.(c.a)}
    after_run = snapshot(c.a.root, made)
    assert {before -- after_run, after_run -- before} == {[], []}
  end

  test "F-912: two folders of one project folder name whose new places encode alike move", c do
    # `a_b` and `a-b` encode alike, and so do their new places.
    moved(c, fn side ->
      File.mkdir_p!(Path.join(side.old, "checkouts/a_b"))
      File.mkdir_p!(Path.join(side.old, "checkouts/a-b"))
      File.mkdir_p!(folder(side.account, Path.join(side.old, "checkouts/a-b")))
    end)
  end

  test "F-912: two folders of one name with no project folder of it move", c do
    moved(c, fn side ->
      File.mkdir_p!(Path.join(side.old, "checkouts/y"))
      File.mkdir_p!(Path.join(side.old, "checkouts-y"))
    end)
  end

  test "F-912: a project folder's name gone after T0", c do
    moved(c, &File.rm_rf!(Path.join(&1.old, "checkouts/x")))
  end

  test "F-912: a home cut after some of its names went in goes on from there", c do
    # A folder moves to another parent only with write permission on itself: the hold gives
    # the early `streams` the old one's mode, so the home stops there, its names before it in.
    moved(c, fn side ->
      if side == c.a do
        streams = Path.join(side.old, "streams")
        File.chmod!(streams, 0o555)
        assert {:unknown, {"move 0", _}} = HomeMove.run(side.move, until: "move 0")
        assert File.exists?(Path.join(side.new, "see.txt"))
        refute File.exists?(Path.join(side.new, "streams"))
        File.chmod!(streams, 0o755)
        File.chmod!(Path.join(Prepare.early(side.new), "tree/streams"), 0o755)
      end
    end)
  end

  test "F-912: an early home that lacks a name, or has one the source lost, comes out as today's",
       c do
    early = Path.join(Prepare.early(c.a.new), "tree")

    moved(c, fn side ->
      if side == c.a do
        File.rm!(Path.join(early, "notes.txt"))
        File.write!(Path.join(early, "lost.txt"), "a name the source never had\n")
      end
    end)
  end

  test "F-912: a hold run again keeps what it cloned, and clones only what changed after", c do
    assert {:ok, _} = Prepare.run(c.a.move)
    File.write!(Path.join(c.a.old, "notes.txt"), "now\n")
    assert {:ok, ways} = HomeMove.ways(c.a.move)
    assert {:ok, words} = Prepare.words(c.a.move, ways)
    assert {:ok, held} = Hold.check(c.a.move, {c.a.old, c.a.new}, words)
    assert {:ok, %{again: again}} = Hold.run(held, nil)
    assert again > 0
    clone = Path.join(Prepare.early(c.a.new), "tree/notes.txt")
    first = ino(clone)

    assert {:ok, held} = Hold.check(c.a.move, {c.a.old, c.a.new}, words)
    assert {:ok, %{again: 0}} = Hold.run(held, nil)
    assert ino(clone) == first
  end

  describe "F-912: a prepared move refuses by name, and changes nothing" do
    setup c do
      assert {:ok, _} = Prepare.run(c.a.move)
      early = Prepare.early(c.a.new)
      %{early: early, record: Path.join(early, "record"), mark: Path.join(early, "mark")}
    end

    defp refuses(c, reason) do
      # The new home and its journal, which the run's begin makes before its first step.
      # The new home and its journal, which the run's begin makes before its first step, and
      # the old home's lock, which the run takes as today's does.
      made = [c.a.new <> " ", c.a.new <> "/" | Drain.lock_files(c.a.old)]
      before = snapshot(c.a.root, made)
      assert HomeMove.run(c.a.move, until: "rewrite") == {:refused, {"move 0", reason}}
      after_run = snapshot(c.a.root, made)
      assert {before -- after_run, after_run -- before} == {[], []}
    end

    # Each entry under `root` but `leave_out`, by path, type, inode and a file's size: a
    # folder's size changes with its names on some filesystems, and the run adds a lock.
    defp snapshot(root, leave_out) do
      args = [root, "-type", "d", "-printf", "%p d %i\\n", "-o", "-printf", "%p %y %s %i\\n"]
      {out, 0} = System.cmd(program!(:find), args)

      out
      |> String.split("\n", trim: true)
      |> Enum.reject(fn line -> Enum.any?(leave_out, &String.starts_with?(line, &1)) end)
      |> Enum.sort()
    end

    test "a record missing or cut", c do
      bytes = File.read!(c.record)
      File.rm!(c.record)
      refuses(c, {:prepared_record_missing, c.record})
      File.write!(c.record, binary_part(bytes, 0, div(byte_size(bytes), 2)))
      refuses(c, {:prepared_record_cut, c.record})
    end

    test "a mark of another move, or of another boot", c do
      mark = JSON.decode!(File.read!(c.mark))
      File.write!(c.mark, JSON.encode!(%{mark | "new" => "/elsewhere"}))
      refuses(c, {:prepared_mark, c.early})
      File.write!(c.mark, JSON.encode!(%{mark | "boot" => "another"}))
      refuses(c, {:prepared_before_boot, c.early})
    end

    test "a stamp written after T0", c do
      stamp = Prepare.stamp(c.a.old)
      File.write!(stamp, "")
      refuses(c, {:stamp_changed, stamp})
    end

    test "a pair whose old path begins with no moved tree's", c do
      record = :erlang.binary_to_term(File.read!(c.record))
      pair = {"/elsewhere/projects/-x", "/elsewhere/projects/-y"}
      File.write!(c.record, :erlang.term_to_binary(%{record | pairs: [pair | record.pairs]}))
      refuses(c, {:pair_outside, "/elsewhere/projects/-x"})
    end
  end
end
