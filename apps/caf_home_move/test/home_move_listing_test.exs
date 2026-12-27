defmodule CodingAgentFramework.HomeMoveListingTest do
  @moduledoc """
  F-910: the list of an old place that proves it as it was cloned (`HomeMove.Listing`). Each
  change follows the list before it with no wait, so a ctime that moved only at a clock's tick
  would fail the test.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.HomeMove.Listing

  doctest Listing

  setup do
    root = Path.join(test_dir(), "tree")
    File.mkdir_p!(Path.join(root, "a"))
    File.write!(Path.join([root, "a", "one.txt"]), "one\n")
    File.write!(Path.join(root, "two.txt"), "two\n")
    File.ln_s!("two.txt", Path.join(root, "link"))
    %{root: root}
  end

  defp take(root) do
    {:ok, list, []} = Listing.take(root, program!(:find))
    list
  end

  test "an unchanged tree lists the same, a read between; each entry counts once", c do
    list = take(c.root)
    # The root, a, a/one.txt, two.txt and link.
    assert String.starts_with?(list, "5:")
    assert File.read!(Path.join(c.root, "two.txt")) == "two\n"
    assert take(c.root) == list
  end

  test "a rename of the root keeps the list, which the seal does (F-911)", c do
    list = take(c.root)
    sealed = c.root <> ".caf-moved"
    File.rename!(c.root, sealed)
    assert take(sealed) == list

    # A name made in the root still counts.
    File.write!(Path.join(sealed, "new.txt"), "")
    assert take(sealed) != list
  end

  test "each change makes another list", c do
    two = Path.join(c.root, "two.txt")

    changes = [
      same_size: fn -> File.write!(two, "TWO\n") end,
      mode: fn -> File.chmod!(two, 0o600) end,
      touched: fn -> File.touch!(two) end,
      new: fn -> File.write!(Path.join(c.root, "new.txt"), "") end,
      gone: fn -> File.rm!(Path.join([c.root, "a", "one.txt"])) end,
      renamed: fn -> File.rename!(two, Path.join(c.root, "three.txt")) end
    ]

    Enum.reduce(changes, take(c.root), fn {name, change}, before ->
      change.()
      now = take(c.root)
      assert now != before, "#{name} left the list as it was"
      now
    end)
  end

  test "the filesystem's type comes by its name, and a path not there is unknown", c do
    {:ok, type} = Listing.filesystem(c.root, program!(:stat))
    # GNU stat names ext4 "ext2/ext3".
    assert type =~ ~r{^[a-z0-9/]+$}
    assert {:unknown, {:stat, 1, _}} = Listing.filesystem("/no/such/place", program!(:stat))
  end

  # A stand-in `sync` that notes its words, then runs the real one.
  defp noting_sync(dir) do
    path = Path.join(dir, "noting-sync")
    log = path <> ".log"

    File.write!(path, """
    #!#{program!(:sh)}
    echo "$*" >> '#{log}'
    exec #{program!(:sync)} "$@"
    """)

    File.chmod!(path, 0o755)
    {path, log}
  end

  test "before a clone on an allowed filesystem: the list, then one sync of the old one", c do
    {:ok, type} = Listing.filesystem(c.root, program!(:stat))
    {sync, log} = noting_sync(test_dir())
    programs = %{find: program!(:find), stat: program!(:stat), sync: sync}

    assert {:ok, list} = Listing.before_clone(c.root, programs, [type])
    assert list == take(c.root)
    assert File.read!(log) == "-f -- #{c.root}\n"

    assert Listing.before_clone(c.root, programs, ["another"]) == {:ok, nil}
    assert File.read!(log) == "-f -- #{c.root}\n"
  end
end
