defmodule CodingAgentFramework.Copies.UpkeepTest do
  # F-1012: git's own upkeep of a copy's .git, which the push starts, runs inside the push. One in
  # the background inherits the lock's file, so it would keep the copy's lock from the next step.
  # No remote machine: the ssh host's ssh is a stand-in that runs the command here.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Programs}

  # Seconds the upkeep waits before it packs, so one in the background is still there at the reset.
  @subject_upkeep 1

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    File.mkdir_p!(wt)
    git(wt, ["init", "-q"])
    commit(wt, "one\n")
    copies = start_supervised!({Copies, dir: Path.join(dir, "local"), programs: programs()})
    %{dir: dir, wt: wt, copies: copies}
  end

  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {out, 0} = System.cmd(program!(:git), ["-C", dir | args], env: env)
    out
  end

  defp commit(wt, text) do
    File.write!(Path.join(wt, "a.txt"), text)
    git(wt, ["add", "."])
    git(wt, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "next"])
  end

  defp script(path, text) do
    File.write!(path, text)
    File.chmod!(path, 0o755)
    path
  end

  # A copy on a host whose ssh first runs `before`, with the command for the host in `$*`.
  defp copy(c, name, before, overrides \\ %{}) do
    ssh =
      script(Path.join(c.dir, "ssh-#{name}"), """
      #!#{program!(:bash)}
      while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
      shift
      #{before}
      exec #{program!(:sh)} -c "$*"
      """)

    paths = Map.merge(programs().paths, overrides)
    {:ok, programs} = Programs.new(Host.ssh("box", ssh, "box", program!(:kill)), paths)
    %{programs: programs, dir: Path.join(c.dir, "box"), project: "p", name: name, tree: "p"}
  end

  defp synced(c, copy, run) do
    assert {:ok, :taken} = Copies.take(c.copies, copy, run)
    opts = [timeout: scaled(20_000), lock_wait: scaled(20_000)]
    assert {:ok, _} = Copies.sync(c.copies, copy, run, c.wt, opts)
    assert {:ok, :given} = Copies.give_back(c.copies, copy, run)
  end

  test "the push's host side keeps the upkeep in the push, and the seed's fetch starts none", c do
    ran = Path.join(c.dir, "ran")

    host_git =
      script(Path.join(c.dir, "host-git"), """
      #!#{program!(:sh)}
      echo "$*" >> "#{ran}"
      exec #{program!(:git)} "$@"
      """)

    # The second copy is seeded from the first.
    for name <- ["a", "b"], do: synced(c, copy(c, name, "", %{git: host_git}), "r-#{name}")
    lines = ran |> File.read!() |> String.split("\n", trim: true)

    assert [_, _] = pushes = Enum.filter(lines, &(&1 =~ "receive-pack"))
    set = "-c gc.autoDetach=false -c gc.bigPackThreshold=256m receive-pack "
    for push <- pushes, do: assert(String.starts_with?(push, set))

    assert [fetch] = Enum.filter(lines, &(&1 =~ " fetch "))
    assert fetch =~ " --no-auto-maintenance "
  end

  test "the copy's lock is free once a push with an upkeep due has answered", c do
    {:ok, {path, lock}} = Copies.tree(copy(c, "w", ""))
    [seen, upkeep] = for name <- ["seen", "upkeep"], do: Path.join(c.dir, name)

    # The reset is the first command after the push: is the lock free as it comes?
    copy =
      copy(c, "w", """
      case "$*" in *update-ref*)
        if #{program!(:flock)} -n "#{lock}" true; then echo free; else echo kept; fi > "#{seen}" ;;
      esac
      """)

    synced(c, copy, "r1")

    # One pack is there and the next push brings a second, over the limit of one. Git runs this
    # hook when an upkeep is due, before it packs. Newer gits have other upkeeps, so `gc` is named.
    git(path, ["repack", "-adq"])

    for {key, value} <- [
          {"gc.autoPackLimit", "1"},
          {"receive.unpackLimit", "1"},
          {"maintenance.strategy", "gc"}
        ],
        do: git(path, ["config", key, value])

    script(Path.join(path, ".git/hooks/pre-auto-gc"), """
    #!#{program!(:sh)}
    #{program!(:sleep)} #{@subject_upkeep}
    echo due >> "#{upkeep}"
    """)

    commit(c.wt, "two\n")
    synced(c, copy, "r2")

    assert File.read!(upkeep) =~ "due"
    assert File.read!(seen) == "free\n"
    assert [_one] = Path.wildcard(Path.join(path, ".git/objects/pack/*.pack"))
  end

  # Ages the list of leftovers, as if the push that wrote it had run `ago` seconds earlier.
  defp age(list, ago) do
    [second | names] = String.split(File.read!(list), "\n", trim: true)
    File.write!(list, Enum.join([String.to_integer(second) - ago | names], "\n") <> "\n")
  end

  test "what a cut upkeep or transfer left in a copy goes a day after a push saw it", c do
    copy = copy(c, "left", "")
    synced(c, copy, "r1")
    {:ok, {path, _lock}} = Copies.tree(copy)
    git = Path.join(path, ".git")
    list = Path.join(git, "caf-left")
    refute File.exists?(list)

    left =
      for n <- ["pack/tmp_pack_a", "tmp_objdir-incoming-a"], do: Path.join([git, "objects", n])

    [pack, folder] = left
    File.write!(pack, "cut")
    File.mkdir_p!(Path.join(folder, "pack"))
    File.write!(Path.join(folder, "pack/p"), "cut")
    there = fn -> Enum.filter(left, &File.exists?/1) end

    # Newer than a day: it may be of a job's own git, which takes no lock.
    commit(c.wt, "two\n")
    synced(c, copy, "r2")
    assert there.() == left
    age(list, 86_000)
    synced(c, copy, "r3")
    assert there.() == left

    # One that came after the list was made waits for a day of its own.
    age(list, 1_000)
    new = Path.join(git, "objects/pack/tmp_pack_b")
    File.write!(new, "cut")
    synced(c, copy, "r4")
    assert there.() == []
    assert File.exists?(new)
    age(list, 87_000)
    synced(c, copy, "r5")
    refute File.exists?(new)
    refute File.exists?(list)
    assert git(path, ["fsck", "--no-progress"]) == ""
  end
end
