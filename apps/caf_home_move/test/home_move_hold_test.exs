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

  import CodingAgentFramework.TestHost, only: [program!: 1, disk_dir: 0, user: 0]

  # Times long past: of what was there before the prepare, and of what a test changed after it.
  @pinned 946_684_800
  @changed 1_000_000_000

  setup do
    root = disk_dir()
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
        host: "laptop",
        programs: programs,
        chown: false,
        ctime_filesystems: [type]
      )

    %{root: root, old: old, account: account, move: move, new: elem(move.home, 1)}
    |> tap(&pinned/1)
  end

  # Every entry of the old places at one time long past, so that a time kept is told from one
  # set now, whatever second each home was made in.
  defp pinned(side), do: aged(side, @pinned, fn _time -> true end)

  # What a test changed after the prepare, at another time long past: a rewrite in the same second
  # as the change would look like a time kept. All else keeps its ctime, by which the hold knows it.
  defp changed(side), do: aged(side, @changed, &(&1 != @pinned))

  defp aged(side, to, which) do
    for {old, _} <- [side.move.home | side.move.trees],
        path <-
          Enum.sort_by(
            [old | Path.wildcard(Path.join(old, "**"), match_dot: true)],
            &(-byte_size(&1))
          ),
        {:ok, stat} = File.lstat(path, time: :posix),
        stat.type != :symlink and which.(stat.mtime),
        do: File.touch!(path, to)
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

    # A `cp` that clones as the real one copies, and spoils each `zz.txt` it clones into a folder
    # while `bad-clone` is in the test's folder (`spoiled/2`).
    cp = Path.join(root, "cp")

    File.write!(cp, """
    #!#{program!(:sh)}
    t=""; prev=""; args=""
    for a in "$@"; do
      [ "$a" = "--reflink=always" ] && continue
      [ "$prev" = "-t" ] && t="$a"
      prev="$a"; args="$args $a"
    done
    #{program!(:cp)} $args || exit $?
    if [ -e #{Path.join(root, "bad-clone")} ] && [ -n "$t" ] && [ -e "$t/zz.txt" ]; then
      printf x >> "$t/zz.txt"
    fi
    """)

    File.chmod!(cp, 0o755)

    for name <- [:git, :id, :ps, :chown, :sync, :find, :mkdir],
        into: %{stat: stat, cp: cp},
        do: {name, program!(name)}
  end

  # Each entry of both new places by its path, type, mode, link target and bytes, with `a`'s
  # root read as `b`'s, plain, encoded and as JSON writes it; and whether its time in seconds is
  # its old place's (a link's and a new place's own aside), as the two homes were made at
  # different times.
  defp trees(side, other, times) do
    swaps =
      for {from, to} <- [{side.root, other.root}],
          form <- [& &1, &Files.encode/1, &String.replace(&1, "/", "\\/")],
          do: {form.(from), form.(to)}

    as_other = fn text ->
      Enum.reduce(swaps, text, fn {f, t}, s -> String.replace(s, f, t) end)
    end

    leave_out = [Journal.path(side.new) | Drain.lock_files(side.new)]

    for place <- [side.new | Enum.map(side.move.trees, &elem(&1, 1))],
        {out, 0} = System.cmd(program!(:find), [place, "-printf", "%p\\0%y\\0%m\\0%l\\0%Ts\\0"]),
        [path, type, mode, link, time] <-
          out |> String.split(<<0>>) |> Enum.chunk_every(5, 5, :discard),
        path not in leave_out,
        into: %{} do
      bytes = if type == "f", do: as_other.(File.read!(path))
      kept = if type != "l" and path != place, do: time == old_time(side, times, path)
      {as_other.(path), {type, mode, as_other.(link), bytes, kept}}
    end
  end

  # The time in seconds of the old place of `path`, a path of a new place, as `times` holds it:
  # the move's mapping read back, the longest prefix first, each encoded and plain.
  defp old_time(side, times, path) do
    back =
      side.move
      |> HomeMove.mapping()
      |> Enum.sort_by(&(-String.length(elem(&1, 1))))
      |> Enum.flat_map(fn {old, new} -> [{Files.encode(new), Files.encode(old)}, {new, old}] end)

    times[Enum.reduce(back, path, fn {from, to}, p -> String.replace(p, from, to) end)]
  end

  # Each old place's entries by their times in seconds, read before a move: `b`'s goes by
  # renames, and leaves no old place to read after.
  defp times(side) do
    for {old, _} <- [side.move.home | side.move.trees],
        {out, 0} = System.cmd(program!(:find), [old, "-printf", "%p\\0%Ts\\0"]),
        [path, time] <- out |> String.split(<<0>>) |> Enum.chunk_every(2, 2, :discard),
        into: %{},
        do: {path, time}
  end

  # `a` prepared, then `change` made to both, then both moved through the rewrite: `a` by its
  # hold, `b` as today.
  defp moved(c, change) do
    Enum.each([c.a, c.b], &pinned/1)
    assert {:ok, [{_, {:prepared, _}}, {_, {:prepared, _}}]} = Prepare.run(c.a.move)
    change.(c.a)
    change.(c.b)
    Enum.each([c.a, c.b], &changed/1)
    {at, bt} = {times(c.a), times(c.b)}
    assert {:ok, held} = HomeMove.run(c.a.move, until: "rewrite")
    assert {:ok, _} = HomeMove.run(c.b.move, until: "rewrite")
    {a, b} = {trees(c.a, c.b, at), trees(c.b, c.b, bt)}

    # Today's rewrite sets the time of a folder it writes a file in. The hold sets each early
    # folder's time from its old place after the prepare's rewrite, and its kept files are not
    # written again: such a folder keeps its old time.
    differ =
      for k <- Enum.uniq(Map.keys(a) ++ Map.keys(b)),
          a[k] != b[k],
          not match?({{"d", m, l, nil, true}, {"d", m, l, nil, false}}, {a[k], b[k]}),
          do: {k, a[k], b[k]}

    assert differ == []

    held
  end

  defp ino(path), do: File.lstat!(path).inode

  # Erlang's chmod sets the time to now. A mode that is set for the test alone changes no time.
  defp mode(path, mode) do
    File.chmod!(path, mode)
    File.touch!(path, @pinned)
  end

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

    # The rename probes left nothing.
    for side <- [c.a.new, elem(hd(c.a.move.trees), 1)],
        do: assert(Path.wildcard(Path.join(Path.dirname(side), "*.probe")) == [])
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
        mode(streams, 0o555)
        assert {:unknown, {"move 0", _}} = HomeMove.run(side.move, until: "move 0")
        assert File.exists?(Path.join(side.new, "see.txt"))
        refute File.exists?(Path.join(side.new, "streams"))
        mode(streams, 0o755)
        mode(Path.join(Prepare.early(side.new), "tree/streams"), 0o755)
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

  # A hold cut after its clones (`cp`'s stand-in spoils `zz.txt` while `bad-clone` is there).
  defp spoiled(side, fun) do
    bad = Path.join(Path.dirname(side.root), "bad-clone")
    File.write!(bad, "")

    try do
      fun.()
    after
      File.rm!(bad)
    end
  end

  # The home cut after some of its names went in: `streams` cannot move to another parent while
  # its mode is 0555, so the run stops there, `notes.txt` and `see.txt` in.
  defp cut(side) do
    streams = Path.join(side.old, "streams")
    mode(streams, 0o555)
    assert {:unknown, {"move 0", _}} = HomeMove.run(side.move, until: "move 0")
    assert File.exists?(Path.join(side.new, "notes.txt"))
    mode(streams, 0o755)
    mode(Path.join(Prepare.early(side.new), "tree/streams"), 0o755)
  end

  # The way on after a refusal of a half-placed move, as the refusals' docs give it: each new
  # place and each early tree removed, by hand. The next run moves as today.
  defp way_on(side) do
    for {_, new} <- [side.move.home | side.move.trees] do
      File.rm_rf!(new)
      File.rm_rf!(Prepare.early(new))
    end
  end

  test "F-912: a hold cut after its clones keeps none of them as rewritten", c do
    for side <- [c.a, c.b], do: File.write!(Path.join(side.old, "zz.txt"), "zz #{side.old}\n")

    moved(c, fn side ->
      if side == c.a do
        # A folder made after T0 changes the names: the hold clones again, raw, each file the
        # early rewrite changed, and refuses at the spoiled one. Then the folder goes again, and
        # the names are the prepare's.
        y = Path.join(side.old, "checkouts/y")
        File.mkdir_p!(y)

        spoiled(side, fn ->
          assert {:refused, {"move 0", {:bad_clone, _}}} =
                   HomeMove.run(side.move, until: "move 0")
        end)

        File.rmdir!(y)
      end
    end)
  end

  test "F-912: a tree held before a refusal at another is held again in the next run", c do
    moved(c, fn side ->
      # A file of the account made after T0, which its hold clones; then the home written after
      # its hold, as agents started again would.
      File.write!(Path.join(side.account, "zz.txt"), "zz\n")

      if side == c.a do
        spoiled(side, fn ->
          assert {:refused, {"move 0", {:bad_clone, _}}} =
                   HomeMove.run(side.move, until: "move 0")
        end)

        assert {:ok, %{entries: entries}} = Journal.read(Journal.path(side.new))

        assert Enum.any?(
                 entries,
                 &match?(%{"kind" => "held", "new" => new} when new == side.new, &1)
               )
      end

      File.write!(Path.join(side.old, "notes.txt"), "after the hold #{side.old}\n")
    end)
  end

  describe "F-912: after a cut of a half-placed home" do
    test "a write in a name put in is refused, and the way on moves as today", c do
      moved(c, fn side ->
        if side == c.a, do: cut(side)
        notes = Path.join(side.old, "notes.txt")
        File.write!(notes, "written after the cut\n")

        if side == c.a do
          assert HomeMove.run(side.move, until: "rewrite") ==
                   {:refused, {"move 0", {:copy_differs, notes}}}

          way_on(side)
        end
      end)
    end

    test "a write in a name not yet put in is refused, and the way on moves as today", c do
      moved(c, fn side ->
        if side == c.a, do: cut(side)
        log = Stream.log(side.old, "s1")
        File.write!(log, "{}\n", [:append])

        if side == c.a do
          assert HomeMove.run(side.move, until: "rewrite") ==
                   {:refused, {"move 0", {:copy_differs, log}}}

          way_on(side)
        end
      end)
    end

    test "a project folder made is refused, and the way on moves as today", c do
      moved(c, fn side ->
        if side == c.a, do: cut(side)
        File.mkdir_p!(Path.join(side.old, "checkouts/z"))

        if side == c.a do
          assert HomeMove.run(side.move, until: "rewrite") ==
                   {:refused, {:names_changed, Prepare.early(side.new)}}

          way_on(side)
        end
      end)
    end

    test "a name put in and then removed from the old place is refused, and the way on moves as today",
         c do
      moved(c, fn side ->
        if side == c.a, do: cut(side)
        notes = Path.join(side.old, "notes.txt")
        File.rm!(notes)

        if side == c.a do
          assert HomeMove.run(side.move, until: "rewrite") ==
                   {:refused, {"move 0", {:copy_differs, notes}}}

          way_on(side)
        end
      end)
    end

    test "a name made at the top of the old place is refused, and the way on moves as today", c do
      moved(c, fn side ->
        if side == c.a, do: cut(side)
        made = Path.join(side.old, "made.txt")
        File.write!(made, "made after the cut\n")

        if side == c.a do
          assert HomeMove.run(side.move, until: "rewrite") ==
                   {:refused, {"move 0", {:copy_differs, made}}}

          way_on(side)
        end
      end)
    end

    test "a socket made at the top of the old place is no change", c do
      moved(c, fn side ->
        if side == c.a, do: cut(side)
        path = Path.join(side.old, "sock")
        {:ok, socket} = :gen_tcp.listen(0, ifaddr: {:local, String.to_charlist(path)})
        :ok = :gen_tcp.close(socket)
      end)
    end

    test "a name put in whose journal entry the cut lost is journaled again", c do
      moved(c, fn side ->
        if side == c.a do
          cut(side)
          journal = Journal.path(side.new)
          notes = Path.join(side.new, "notes.txt")
          lines = String.split(File.read!(journal), "\n", trim: true)
          lost = Enum.reject(lines, &(&1 =~ ~s("kind":"copied") and &1 =~ ~s("#{notes}")))
          assert length(lost) == length(lines) - 1
          File.write!(journal, Enum.map_join(lost, &(&1 <> "\n")))
        end
      end)

      assert {:ok, %{entries: entries}} = Journal.read(Journal.path(c.a.new))
      notes = Path.join(c.a.new, "notes.txt")
      assert Enum.any?(entries, &match?(%{"kind" => "copied", "new" => ^notes}, &1))
    end
  end

  test "F-912: a project folder made after move 0, in a move whose home goes by rename, is refused until undone",
       c do
    # Only the account's new place is on another filesystem: the home goes by rename, and only
    # the account is prepared and held.
    stat = Path.join(Path.dirname(c.a.root), "stat")
    apart = Path.join(c.a.root, "new/accounts")

    File.write!(stat, """
    #!#{program!(:sh)}
    [ "$*" = "-c %d -- #{apart}" ] && { echo 4294967295; exit 0; }
    exec #{program!(:stat)} "$@"
    """)

    assert {:ok, [{_, _, :rename}, {_, _, :copy}]} = HomeMove.ways(c.a.move)
    assert {:ok, _} = Prepare.run(c.a.move)
    assert {:ok, _} = HomeMove.run(c.a.move, until: "move 0")

    # After move 0 the hold runs no more: the names now differ from the account's hold's.
    z = Path.join(c.a.new, "checkouts/z")
    File.mkdir_p!(z)
    early = Prepare.early(elem(hd(c.a.move.trees), 1))
    assert HomeMove.run(c.a.move, until: "rewrite") == {:refused, {:names_changed, early}}

    # The way on: the change of the folders undone.
    File.rmdir!(z)
    assert {:ok, _} = HomeMove.run(c.a.move, until: "rewrite")
  end

  test "F-912: a hold whose find could not read the whole old place changes nothing", c do
    assert {:ok, _} = Prepare.run(c.a.move)
    x = Path.join(c.a.old, "checkouts/x")
    File.chmod!(x, 0o000)

    try do
      assert {:ok, ways} = HomeMove.ways(c.a.move)
      assert {:ok, words} = Prepare.words(c.a.move, ways)
      assert {:ok, held} = Hold.check(c.a.move, {c.a.old, c.a.new}, words)
      early = Prepare.early(c.a.new)
      before = snapshot(early, [])
      assert Hold.run(held, nil) == {:unknown, {:find_incomplete, c.a.old}}
      assert snapshot(early, []) == before
    after
      File.chmod!(x, 0o755)
    end
  end

  test "F-912: a socket in a folder is left out, and one in the home goes as today's move takes it",
       c do
    assert {:ok, _} = Prepare.run(c.a.move)

    for path <- [Path.join(c.a.old, "sock"), Path.join(c.a.old, "checkouts/x/sock")] do
      {:ok, socket} = :gen_tcp.listen(0, ifaddr: {:local, String.to_charlist(path)})
      :ok = :gen_tcp.close(socket)
      assert {:ok, %{type: :other}} = File.lstat(path)
    end

    assert {:ok, _} = HomeMove.run(c.a.move, until: "rewrite")
    # The hold copies no socket, as `Files.copy/5` copies none.
    refute Files.exists?(Path.join(c.a.new, "projects/x/sock"))
    # A name of the home that is a socket goes by `Files.move/5`, as today: here by a rename, as
    # the test's places share one device.
    assert {:ok, %{type: :other}} = File.lstat(Path.join(c.a.new, "sock"))
  end

  test "F-912: the changes that decide what stays give today's tree, times included", c do
    for side <- [c.a, c.b] do
      outside = Path.join(side.root, "outside/in")
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "old.txt"), "made before T0 in #{side.old}\n")
      for at <- ["old.txt", "."], do: File.touch!(Path.join(outside, at), @pinned)
      File.mkdir_p!(Path.join(side.old, "d"))
      File.write!(Path.join(side.old, "d/f.txt"), "in d\n")
      File.write!(Path.join(side.old, "mode.txt"), "a mode\n")
      File.write!(Path.join(side.old, "other.txt"), "the other #{side.old}\n")

      File.ln_s!(
        folder(side.account, Path.join(side.old, "checkouts/x")),
        Path.join(side.old, "p-link")
      )

      File.mkdir_p!(Path.join(side.old, "data"))
      {:ok, db} = Exqlite.Sqlite3.open(Path.join(side.old, "data/state.db"))
      :ok = Exqlite.Sqlite3.execute(db, "CREATE TABLE t (a TEXT)")
      :ok = Exqlite.Sqlite3.execute(db, "INSERT INTO t VALUES ('#{side.old}/checkouts/x')")
      Exqlite.Sqlite3.close(db)
    end

    moved(c, fn side ->
      old = side.old
      # Another file renamed over one, a folder moved in with its old ctimes, a file removed.
      File.rename!(Path.join(old, "other.txt"), Path.join(old, "see.txt"))
      File.rename!(Path.join(side.root, "outside/in"), Path.join(old, "in"))
      File.rm!(Path.join(old, "checkouts/x/file.txt"))
      # A mode of a file and of a folder; a file become a folder, and a folder become a file.
      File.chmod!(Path.join(old, "x-link") |> File.read_link!() |> Path.dirname(), 0o700)
      File.chmod!(Path.join(old, "mode.txt"), 0o600)
      File.rm!(Path.join(old, "notes.txt"))
      File.mkdir_p!(Path.join(old, "notes.txt"))
      File.write!(Path.join(old, "notes.txt/inside.txt"), "#{old}\n")
      File.rm_rf!(Path.join(old, "d"))
      File.write!(Path.join(old, "d"), "#{old}\n")
      # A row written, and a folder made, so the names differ: the link is made again.
      {:ok, db} = Exqlite.Sqlite3.open(Path.join(old, "data/state.db"))
      :ok = Exqlite.Sqlite3.execute(db, "INSERT INTO t VALUES ('#{old}/checkouts/y')")
      Exqlite.Sqlite3.close(db)
      File.mkdir_p!(Path.join(old, "checkouts/y"))
    end)
  end

  describe "F-912: the early tree's list against the old place's" do
    defp entry(at, type, more \\ []) do
      base = %{path: at, at: at, type: type, mode: 0o644, size: 3, link: "", stage: :fresh}
      Map.merge(base, Map.new([digest: nil, rewritten: nil] ++ more))
    end

    defp listed(at, type, more \\ []),
      do: Map.merge(%{path: at, type: type, mode: 0o644, size: 3, link: ""}, Map.new(more))

    setup do
      entries = [
        entry("", :directory, mode: 0o755, stage: :made),
        entry("f", :regular),
        entry("r", :regular, stage: :done, digest: "a", rewritten: "b"),
        entry("l", :symlink, link: "/r/old/x", stage: :made),
        entry("m", :symlink, link: "/r/old/y"),
        entry("s", :other, stage: :again)
      ]

      there = [
        listed("", :directory, mode: 0o755),
        listed("f", :regular),
        listed("r", :regular, size: 9),
        listed("l", :symlink, mode: 0o777, link: "/r/new/x"),
        listed("m", :symlink, mode: 0o777, link: "/r/old/y")
      ]

      %{entries: entries, there: there, rewrite: Files.compile([{"/r/old", "/r/new"}])}
    end

    defp with_there(c, at, fun),
      do: Enum.flat_map(c.there, &if(&1.path == at, do: List.wrap(fun.(&1)), else: [&1]))

    test "a list as the old place's passes: a rewritten file's size and a socket aside", c do
      assert Hold.compare(c.entries, c.there, c.rewrite) == :ok
    end

    test "an entry missing, or one more", c do
      there = with_there(c, "f", fn _ -> [] end)

      assert Hold.compare(c.entries, there, c.rewrite) ==
               {:refused, {:early_differs, "f", :missing}}

      there = [listed("g", :regular) | c.there]

      assert Hold.compare(c.entries, there, c.rewrite) ==
               {:refused, {:early_differs, "g", :extra}}
    end

    test "another type, mode, link target or size", c do
      cases = [
        {"f", &%{&1 | type: :directory}, {:type, :regular, :directory}},
        {"f", &%{&1 | mode: 0o600}, {:mode, 0o644, 0o600}},
        {"l", &%{&1 | link: "/r/old/x"}, {:link, "/r/new/x", "/r/old/x"}},
        {"m", &%{&1 | link: "/r/new/y"}, {:link, "/r/old/y", "/r/new/y"}},
        {"f", &%{&1 | size: 4}, {:size, 3, 4}}
      ]

      for {at, change, what} <- cases do
        there = with_there(c, at, change)
        assert Hold.compare(c.entries, there, c.rewrite) == {:refused, {:early_differs, at, what}}
      end
    end
  end
end
