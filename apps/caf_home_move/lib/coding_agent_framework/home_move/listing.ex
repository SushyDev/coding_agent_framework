defmodule CodingAgentFramework.HomeMove.Listing do
  @moduledoc """
  The removal's proof that a tree's old place is as it was cloned, without reading its bytes
  again (F-910, `model/tla/HomeMove.tla`).

  Before a tree's first clone across filesystems, the move lists its old place: each entry's
  path, inode, ctime with its fraction, size and type. It then syncs the old filesystem
  (`sync -f`), and only then clones. The removal lists the old place again. Equal lists prove it
  as it was cloned, with no file read. When an entry is new, gone or different, the old place's
  digest decides, as before: a changed ctime never comes back, so a tree the operator has dealt
  with is still removed.

  **Why the sync.** The kernel moves a file's ctime when a write makes a clean page writable,
  not at every write. A program that keeps a shared writable mapping writes to a page already
  dirty without moving ctime. A sync writes the page back and protects it, so its next write
  moves ctime again. That was measured on btrfs, and not on tmpfs, which has no writeback. So
  the proof is taken only on a filesystem named in `filesystems/0`; on any other the removal
  compares the old place's digest with the copy's, as before.

  **What is kept.** A list of millions of entries is too large for the journal. It is kept as
  `<count>:<sum>`: the number of entries and the sum, modulo 2^256, of each entry's SHA-256. A
  sum does not depend on the order `find` reads a directory in. Two lists that differ give the
  same text only by a collision of SHA-256 sums, which no change by chance makes. The text does
  not say which entry differs: the refusal names the tree.
  """

  import Bitwise

  alias CodingAgentFramework.HomeMove.Files

  @filesystems ["btrfs"]
  @modulus 1 <<< 256

  @doc """
  The filesystem types the ctime proof is taken on, by the name `stat -f -c %T` gives. Each was
  measured: a sync makes a page written through a mapping move ctime at its next write.

      iex> CodingAgentFramework.HomeMove.Listing.filesystems()
      ["btrfs"]
  """
  @spec filesystems() :: [String.t()]
  def filesystems, do: @filesystems

  @doc """
  The type of the filesystem `path` is on, by GNU `stat -f -c %T` at `stat`. GNU `find`'s `%F`
  reads the mount table and may answer `unknown`; `stat -f` asks the kernel. Answers
  `{:ok, name}` or `{:unknown, {:stat, status, output}}`.
  """
  @spec filesystem(String.t(), String.t()) :: {:ok, String.t()} | {:unknown, term}
  def filesystem(path, stat) do
    case System.cmd(stat, ["-f", "-c", "%T", "--", path], stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, status} -> {:unknown, {:stat, status, out}}
    end
  end

  @doc """
  The list of the tree at `root`, as `<count>:<sum>` (see the module doc), by GNU `find` at
  `find`: every entry on the root's filesystem (`-xdev`), the root included, a link counted as
  itself. Each entry is its inode, its ctime to the nanosecond, its size, its type and its path
  inside the root; the root's own entry has no ctime, so a rename of the root keeps the list
  (F-911). Answers `{:ok, list, apart}`, where `apart` is each entry on another device
  than the root (a mount point, a btrfs subvolume), by its path, which `find` lists but does not
  enter and a copy does not copy. A `find` that fails answers `{:unknown, {:find, status}}`, one
  silent for `quiet_ms` `{:unknown, {:find, :silent, quiet_ms}}`.
  """
  @spec take(String.t(), String.t(), pos_integer) ::
          {:ok, String.t(), [String.t()]} | {:unknown, term}
  def take(root, find, quiet_ms \\ 60_000) do
    port =
      Port.open({:spawn_executable, find}, [
        :binary,
        :exit_status,
        args: [root, "-xdev", "-printf", "%D %i %C@ %s %y %P\\0"]
      ])

    read(port, "", {0, 0, nil, []}, root, quiet_ms)
  end

  defp read(port, rest, acc, root, quiet_ms) do
    receive do
      {^port, {:data, data}} ->
        [rest | entries] = data |> then(&(rest <> &1)) |> String.split(<<0>>) |> Enum.reverse()
        # Back in `find`'s order: the root comes first, and its device is the one compared.
        acc = entries |> Enum.reverse() |> Enum.reduce(acc, &add(&1, &2, root))
        read(port, rest, acc, root, quiet_ms)

      {^port, {:exit_status, 0}} when rest == "" ->
        {count, sum, _device, apart} = acc
        {:ok, "#{count}:#{Base.encode16(<<sum::256>>, case: :lower)}", Enum.sort(apart)}

      {^port, {:exit_status, status}} ->
        {:unknown, {:find, status}}
    after
      quiet_ms ->
        Port.close(port)
        {:unknown, {:find, :silent, quiet_ms}}
    end
  end

  # The device is not in the sum, so a list keeps its text. `find` prints the root first, and its
  # device is the one every other entry is compared with.
  #
  # The root's own line is summed without its ctime (F-911): the seal renames the root, which
  # moves that ctime alone. Its inode and type still compare, and a name made or removed in it
  # still changes the line of that name.
  defp add(entry, {count, sum, device, apart}, root) do
    [on, rest] = String.split(entry, " ", parts: 2)
    [inode, _ctime, size, type, path] = String.split(rest, " ", parts: 5)
    line = if path == "", do: Enum.join([inode, size, type, path], " "), else: rest
    hash = :binary.decode_unsigned(:crypto.hash(:sha256, line))
    device = device || on
    apart = if on == device, do: apart, else: [Path.join(root, path) | apart]
    {count + 1, rem(sum + hash, @modulus), device, apart}
  end

  @doc """
  The step before a clone of `old` (F-910): on a filesystem in `filesystems`, the list of `old`
  (`take/3`), and then one `sync -f` of its filesystem at `sync`. Answers `{:ok, list}`, `{:ok,
  nil}` on any other filesystem, where the removal compares digests, or `{:unknown, reason}`.
  The list is taken before the sync, so a page written through a mapping before the list is
  written back and protected before the clone reads it.
  """
  @spec before_clone(String.t(), %{find: String.t(), stat: String.t(), sync: String.t()}, [
          String.t()
        ]) :: {:ok, String.t() | nil} | {:unknown, term}
  def before_clone(old, programs, filesystems) do
    with {:ok, type} <- filesystem(old, programs.stat) do
      if type in filesystems do
        with {:ok, list, _apart} <- take(old, programs.find),
             :ok <- Files.sync_filesystems(programs.sync, [old]),
             do: {:ok, list}
      else
        {:ok, nil}
      end
    end
  end
end
