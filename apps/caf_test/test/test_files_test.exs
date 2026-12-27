defmodule CodingAgentFramework.TestFilesTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.TestFiles

  doctest TestFiles

  describe "choose/1" do
    # The test's own directory, said to be a `tmpfs` with these mount options.
    defp choose(dir, options, more \\ []) do
      mounts = "disk / ext4 rw 0 0\ntmpfs #{dir} tmpfs #{options} 0 0\n"
      TestFiles.choose([env: %{}, dir: dir, mounts: mounts, room: 0] ++ more)
    end

    @tag :linux_proc
    test "memory, where a tmpfs that runs scripts can be written to" do
      dir = test_dir()
      assert choose(dir, "rw,nosuid,nodev") == {:memory, dir}
    end

    test "the disk where scripts may not run, no tmpfs is mounted or no write is allowed" do
      dir = test_dir()
      assert choose(dir, "rw,noexec") == {:disk, :no_memory}
      assert choose(Path.join(dir, "none"), "rw") == {:disk, :no_memory}
      assert choose(dir, "rw", mounts: "") == {:disk, :no_memory}

      # The later mount hides the first.
      hidden = "tmpfs #{dir} tmpfs rw 0 0\ndisk #{dir} ext4 rw 0 0\n"
      assert TestFiles.choose(env: %{}, dir: dir, mounts: hidden) == {:disk, :no_memory}

      File.chmod!(dir, 0o500)
      on_exit(fn -> File.chmod!(dir, 0o700) end)
      assert choose(dir, "rw") == {:disk, :no_memory}
    end

    @tag :linux_proc
    test "the disk where too little room is left, with the bytes that are free" do
      assert {:disk, {:little_room, free}} = choose(test_dir(), "rw", room: 2 ** 80)
      assert is_integer(free) and free > 0
    end

    test "the disk when the environment asks for it or keeps the sessions" do
      assert TestFiles.choose(env: %{"CAF_TEST_FILES" => "disk"}) == {:disk, :asked}
      assert TestFiles.choose(env: %{"CAF_KEEP_SESSIONS" => "1"}) == {:disk, :kept}

      assert_raise ArgumentError, ~r/the one value it takes is disk/, fn ->
        TestFiles.choose(env: %{"CAF_TEST_FILES" => "memory"})
      end
    end
  end

  describe "sweep/2" do
    @describetag :linux_proc

    test "removes a gone VM's directory alone, and through no link" do
      dir = test_dir()
      root = Path.join(dir, "root")
      kept = ~w(caf-2 caf-03 caf-3x xcaf-3 caf-shell-3-1 other)
      for name <- ["caf-1" | kept], do: File.mkdir_p!(Path.join([root, name, "t1"]))
      File.write!(Path.join(root, "caf-4"), "a file")
      File.mkdir_p!(Path.join([root, "other", "caf-1"]))

      # A link by the exact name, and one inside a directory that goes.
      target = Path.join(dir, "target")
      File.mkdir_p!(target)
      File.write!(Path.join(target, "kept.txt"), "")
      File.ln_s!(target, Path.join(root, "caf-5"))
      File.ln_s!(target, Path.join([root, "caf-1", "link"]))

      assert TestFiles.sweep(root, &(&1 == "2")) == ["caf-1"]
      assert Enum.sort(File.ls!(root)) == Enum.sort(["caf-4", "caf-5" | kept])
      assert File.exists?(Path.join([root, "other", "caf-1"]))
      assert File.exists?(Path.join(target, "kept.txt"))
    end

    test "a process that lives keeps its directory, by /proc" do
      root = test_dir()
      own = "caf-#{System.pid()}"
      File.mkdir_p!(Path.join(root, own))
      # Linux gives no pid above 2^22.
      File.mkdir_p!(Path.join(root, "caf-99999999"))

      assert TestFiles.sweep(root) == ["caf-99999999"]
      assert File.ls!(root) == [own]
    end

    test "several VMs sweep one directory at once, and none fails" do
      root = test_dir()
      for n <- 1..50, m <- 1..5, do: File.mkdir_p!(Path.join([root, "caf-#{n}", "t#{m}"]))

      sweeps = for _ <- 1..8, do: Task.async(fn -> TestFiles.sweep(root, fn _ -> false end) end)
      Task.await_many(sweeps, scaled(20_000))

      # What two of them held up for each other goes at the next sweep.
      TestFiles.sweep(root, fn _ -> false end)
      assert File.ls!(root) == []
    end

    test "a directory that is not there has nothing to sweep" do
      assert TestFiles.sweep(Path.join(test_dir(), "none")) == []
    end
  end

  test "a test's directory is in this VM's own, and a disk one under the temporary directory" do
    pid = "caf-#{System.pid()}"
    assert Path.basename(vm_dir()) == pid
    assert Path.dirname(vm_dir()) in [TestFiles.memory(), physical!(System.tmp_dir!())]
    assert Path.dirname(test_dir()) == vm_dir()
    assert Path.dirname(disk_dir()) == Path.join(physical!(System.tmp_dir!()), pid)
  end
end
