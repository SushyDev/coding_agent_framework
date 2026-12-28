defmodule CodingAgentFramework.HomeMovePrepareRewriteTest do
  # The prepare's rewrite of an early tree against today's rewrite at the new places (F-912).
  # A stand-in `stat` puts both new places on a device of their own, so the home and the
  # account are copied, and each gets an early tree. The prepare runs first and writes nothing in
  # the old trees; then today's move runs through its rewrite on the same trees.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.{Drain, Files, Journal, Listing, Prepare}
  alias CodingAgentFramework.Stream

  import CodingAgentFramework.TestHost, only: [program!: 1, disk_dir: 0, user: 0]

  setup do
    root = disk_dir()
    {gid, 0} = System.cmd(program!(:id), ["-g"])
    File.chgrp!(root, String.to_integer(String.trim(gid)))
    old = Path.join(root, "old/agents")
    new = Path.join(root, "new/agents")
    account = Path.join(root, "old/claude-a")
    new_account = Path.join(root, "new/accounts/a")
    File.mkdir_p!(Path.join(root, "new/accounts"))

    # A folder of the home that the move renames, and that an account's project folder encodes.
    x = Path.join(old, "checkouts/x")
    File.mkdir_p!(x)
    File.write!(Path.join(x, "file.txt"), "in #{x}\n")
    File.write!(Path.join(old, "notes.txt"), "the folder is #{x}\n")
    File.ln_s!(x, Path.join(old, "x-link"))

    # An event log the move keeps as it is, an old path in it and all.
    log = Stream.log(old, "s1")
    File.mkdir_p!(Path.dirname(log))
    File.write!(log, ~s({"cwd":"#{x}"}\n))

    # A transcript names its own project folder, an encoding: only a pair rewrites it.
    folder = Path.join([account, "projects", Files.encode(x)])
    File.mkdir_p!(folder)
    File.write!(Path.join(account, ".claude.json"), JSON.encode!(%{"projects" => %{x => %{}}}))

    File.write!(
      Path.join(folder, "s.jsonl"),
      ~s({"cwd":"#{x}","transcript":"#{Path.join(folder, "s.jsonl")}"}\n)
    )

    {:ok, type} = Listing.filesystem(root, program!(:stat))
    {group, 0} = System.cmd(program!(:id), ["-gn"])

    {:ok, move} =
      HomeMove.new(
        home: {old, new},
        trees: [{account, new_account}],
        renames: [{"checkouts", "projects"}],
        user: user(),
        group: String.trim(group),
        host: "laptop",
        programs: programs(root),
        chown: false,
        ctime_filesystems: [type]
      )

    %{old: old, new: new, account: account, new_account: new_account, move: move}
  end

  # Both new places on a device of their own: `root/new` holds the home, `root/new/accounts`
  # the account.
  defp programs(root) do
    stat = Path.join(disk_dir(), "stat")
    places = Enum.map(["new", "new/accounts"], &~s("-c %d -- #{Path.join(root, &1)}"))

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

  # Each entry under `root` by its name, type, link target and bytes: no time, owner or mode,
  # which the hold sets from the record.
  defp tree(root, leave_out) do
    {out, 0} = System.cmd(program!(:find), [root, "-printf", "%P\\0%y\\0%l\\0"])

    for [path, type, link] <- out |> String.split(<<0>>) |> Enum.chunk_every(3, 3, :discard),
        path not in leave_out,
        into: %{} do
      bytes = if type == "f", do: File.read!(Path.join(root, path))
      {path, {type, link, bytes}}
    end
  end

  test "F-912: the prepare's rewrite of the early trees gives today's trees, byte for byte, names included",
       c do
    assert {:ok, [{_, {:prepared, home}}, {_, {:prepared, account}}]} = Prepare.run(c.move)
    assert %{done: _} = home
    assert %{done: _} = account

    # The names and pairs the prepare read by `find` are those `Files`' walk reads.
    olds = [c.old, c.account]
    mapping = HomeMove.mapping(c.move)
    early = :erlang.binary_to_term(File.read!(Path.join(Prepare.early(c.new), "record")))
    assert early.names == Files.folder_names(olds, mapping)
    assert early.pairs == Files.folder_pairs(olds, mapping)

    # The early trees as the prepare left them; without them, the move is today's.
    early_home = tree(Path.join(Prepare.early(c.new), "tree"), [])
    early_account = tree(Path.join(Prepare.early(c.new_account), "tree"), [])
    record = :erlang.binary_to_term(File.read!(Path.join(Prepare.early(c.new_account), "record")))
    File.rm_rf!(Prepare.early(c.new))
    File.rm_rf!(Prepare.early(c.new_account))

    assert {:ok, _} = HomeMove.run(c.move, until: "rewrite")

    made = [Journal.path(c.new) | Drain.lock_files(c.new)]
    leave_out = Enum.map(made, &Path.relative_to(&1, c.new))

    assert early_home == tree(c.new, leave_out)
    assert early_account == tree(c.new_account, [])

    # Each part the fixture means to prove is in it.
    x = Path.join(c.new, "projects/x")
    folder = Path.join([c.new_account, "projects", Files.encode(x)])
    assert File.read!(Path.join(folder, "s.jsonl")) =~ Path.join(folder, "s.jsonl")
    assert File.read_link!(Path.join(c.new, "x-link")) == x
    assert File.read!(Stream.log(c.new, "s1")) =~ Path.join(c.old, "checkouts/x")

    assert %{at: at, stage: :done} =
             Enum.find(record.entries, &String.ends_with?(&1.path, ".jsonl"))

    assert at == Path.relative_to(Path.join(folder, "s.jsonl"), c.new_account)
    assert %{names: names, pairs: [_ | _]} = record
    assert map_size(names) > 0
  end

  test "F-912: the rewrite given the names and pairs it would read answers as without them", c do
    assert {:ok, _} = HomeMove.run(c.move, until: "rename checkouts")
    roots = [c.new, c.new_account]
    mapping = HomeMove.mapping(c.move)
    words = [names: Files.folder_names(roots, mapping), pairs: Files.folder_pairs(roots, mapping)]
    place = fn _ -> %{declared: [], ours: false} end

    assert {:ok, found} = Files.scan(roots, mapping, [], place, [])
    assert found != []
    assert Files.scan(roots, mapping, [], place, words) == {:ok, found}
  end

  # The stop's rewrite takes the names and `projects` folders its check read (F-912). A project
  # folder a person makes after that check, for a folder the names know, is renamed and gets
  # its pair: the pairs come from a listing after the renames, not from the check.
  test "F-912: a project folder made after the check is renamed and its transcript rewritten",
       c do
    y = Path.join(c.old, "checkouts/y")
    File.mkdir_p!(y)
    assert {:ok, _} = HomeMove.run(c.move, until: "rename checkouts")
    roots = [c.new, c.new_account]
    mapping = HomeMove.mapping(c.move)
    names = Files.folder_names(roots, mapping)
    projects = Path.join(c.new_account, "projects")

    made = Path.join(projects, Files.encode(y))
    File.mkdir_p!(made)
    # As Claude Code writes it: the folder at the account's old place.
    at_old = Path.join([c.account, "projects", Files.encode(y), "s.jsonl"])
    File.write!(Path.join(made, "s.jsonl"), ~s({"transcript":"#{at_old}"}\n))

    place = fn _ -> %{declared: [], ours: false} end
    opts = [names: names, projects: [projects]]
    assert {:ok, _} = Files.rewrite(roots, mapping, [], place, opts)

    renamed = Path.join(projects, Files.encode(Path.join(c.new, "projects/y")))
    refute File.exists?(made)
    assert File.read!(Path.join(renamed, "s.jsonl")) =~ ~s("#{Path.join(renamed, "s.jsonl")}")
  end

  test "F-912: the rewrite given its `projects` folders walks for none", c do
    assert {:ok, _} = HomeMove.run(c.move, until: "rename checkouts")
    roots = [c.new, c.new_account]
    mapping = HomeMove.mapping(c.move)
    names = Files.folder_names(roots, mapping)
    place = fn _ -> %{declared: [], ours: false} end

    # Given none, the account's project folder is not found: no walk looked for it.
    old_name =
      Path.join([c.new_account, "projects", Files.encode(Path.join(c.old, "checkouts/x"))])

    assert {:ok, _} = Files.rewrite(roots, mapping, [], place, names: names, projects: [])
    assert File.dir?(old_name)
  end
end
