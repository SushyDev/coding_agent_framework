defmodule CodingAgentFramework.PhysicalPathTest do
  # The resolver on real symlinks, each test in a directory of its own under the system's
  # temporary directory. caf_shell is below caf_test, so it makes its own.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.PhysicalPath

  setup do
    {:ok, tmp} = PhysicalPath.resolve(System.tmp_dir!())
    dir = Path.join(tmp, "caf-shell-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "a symlink is followed, its relative target read against the folder that holds it", c do
    File.mkdir_p!(Path.join(c.dir, "real/lib"))
    File.ln_s!("real", Path.join(c.dir, "link"))

    assert {:ok, Path.join(c.dir, "real/lib")} ==
             PhysicalPath.resolve(Path.join(c.dir, "link/lib"))
  end

  test "a .. after a symlink leaves the link's target, not the link", c do
    # `<dir>/link -> <dir>/a/b`, so `<dir>/link/..` is `<dir>/a`. Taking `..` out as written
    # first would answer `<dir>` instead.
    File.mkdir_p!(Path.join(c.dir, "a/b"))
    File.mkdir_p!(Path.join(c.dir, "a/sibling"))
    File.ln_s!(Path.join(c.dir, "a/b"), Path.join(c.dir, "link"))

    assert {:ok, Path.join(c.dir, "a")} == PhysicalPath.resolve(Path.join(c.dir, "link/.."))

    assert {:ok, Path.join(c.dir, "a/sibling")} ==
             PhysicalPath.resolve(Path.join(c.dir, "link/../sibling"))

    # A target's own `..` is read against the folder that holds the link, and after the
    # link it passes through, against that link's target.
    File.ln_s!("../../link/..", Path.join(c.dir, "a/sibling/up"))
    assert {:ok, Path.join(c.dir, "a")} == PhysicalPath.resolve(Path.join(c.dir, "a/sibling/up"))
  end

  test "a link loop answers an error, never a path resolved in part", c do
    File.ln_s!("two", Path.join(c.dir, "one"))
    File.ln_s!("one", Path.join(c.dir, "two"))
    assert {:error, :loop} == PhysicalPath.resolve(Path.join(c.dir, "one/lib"))

    File.ln_s!("self", Path.join(c.dir, "self"))
    assert {:error, :loop} == PhysicalPath.resolve(Path.join(c.dir, "self"))
  end

  test "a chain of 40 links resolves, and one of 41 answers an error", c do
    File.mkdir_p!(Path.join(c.dir, "end"))
    File.ln_s!("end", Path.join(c.dir, "l0"))
    for n <- 1..40, do: File.ln_s!("l#{n - 1}", Path.join(c.dir, "l#{n}"))

    assert {:ok, Path.join(c.dir, "end")} == PhysicalPath.resolve(Path.join(c.dir, "l39"))
    assert {:error, :loop} == PhysicalPath.resolve(Path.join(c.dir, "l40"))
  end

  test "a part that does not exist is kept as written", c do
    File.mkdir_p!(Path.join(c.dir, "real"))
    File.ln_s!("real", Path.join(c.dir, "link"))

    assert {:ok, Path.join(c.dir, "real/no/such")} ==
             PhysicalPath.resolve(Path.join(c.dir, "link/no/such"))
  end
end
