defmodule CodingAgentFramework.HomeMove.Prepare do
  @moduledoc """
  The prepare of a move by copy (F-912, `model/tla/HomePrepare.tla`), run by `mix caf.move
  --prepare` while agents run, before the move's first call. It takes no hold and drains
  nothing. For each tree the move copies across filesystems (`HomeMove.ways/1`), it clones the
  old place into an early tree beside the new place, compares each clone with its source by
  digest, and writes a record of each entry. Under the hold, the move then clones again only
  what may have changed since T0. A tree the move renames needs nothing, and is answered with
  its way, `:rename`.

  **The early tree** is `<new>.caf-move-early` (`early/1`), made `0700` by `mkdir -m 700`, so
  no other user can read a clone at any moment. It holds `mark` (this move's old and new place,
  T0 and the boot), `tree` (the clones) and, once the prepare is whole, `record`. Nothing in the
  old tree is written.

  **T0** is the ctime of a stamp the prepare makes beside the old place (`stamp/1`), on the
  same filesystem: a ctime comes from the kernel's coarse clock, which may lag the program's.
  A ctime equal to T0 counts as changed (`since_t0?/2`).

  **The steps**, for each tree to copy:

    1. An early tree there with this move's mark is removed, and the prepare starts anew; one
       without it is refused, `{:early_unmarked, early}`. An old record's marks were taken
       against an old T0, so the prepare never goes on with one.
    2. The old place's filesystem must be one the ctime proof holds on (`Listing`), else
       `{:unproven_filesystem, old, type}`. The stamp, then T0.
    3. The listing: one `find` pass, each entry's inode, ctime, time, size, type, mode and link
       target. It runs while agents write, so an entry that vanishes during it is passed over:
       an entry not listed is cloned under the hold. Then one `sync -f` of the old filesystem,
       so a page written through a mapping before it moves the ctime at its next write.
    4. The clone of each folder, link and file, by `Files.clone_probe/3`'s way, as `copy/5`
       makes it: each path on its own, so two names of one file become two files. A SQLite
       file and its `-wal`, `-shm` and `-journal` are left for the hold (`database?/1`).
    5. The digest of each clone, then of its source, and only then one `find` pass for the
       sources' inodes and ctimes. A clone equal to its source is `:digested`. One that differs
       from a source changed since T0 is `:again`, cloned under the hold. One that differs from
       an unchanged source is a bad clone: `{:refused, {:bad_clone, path}}`, with the old tree
       and the early tree left as they are, so a person can look.
    6. The record, written to `record` and synced.
  """

  import Bitwise

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.{Drain, Files, Journal, Listing, Progress}

  @sides ["-wal", "-shm", "-journal"]

  @typedoc "Where an entry stands in the record."
  @type stage :: :made | :digested | :again | :held

  @doc """
  The early tree of the new place `new`.

      iex> CodingAgentFramework.HomeMove.Prepare.early("/var/lib/caf/agents")
      "/var/lib/caf/agents.caf-move-early"
  """
  @spec early(String.t()) :: String.t()
  def early(new), do: new <> ".caf-move-early"

  @doc """
  The stamp beside the old place `old`, whose ctime is T0.

      iex> CodingAgentFramework.HomeMove.Prepare.stamp("/srv/old/agents")
      "/srv/old/agents.caf-move-t0"
  """
  @spec stamp(String.t()) :: String.t()
  def stamp(old), do: old <> ".caf-move-t0"

  @doc """
  Whether a ctime, in nanoseconds, is at or after T0. Equal counts as changed: a write just
  after the stamp may carry the stamp's own ctime.

      iex> CodingAgentFramework.HomeMove.Prepare.since_t0?(1_000, 1_000)
      true
      iex> CodingAgentFramework.HomeMove.Prepare.since_t0?(999, 1_000)
      false
  """
  @spec since_t0?(integer, integer) :: boolean
  def since_t0?(ctime, t0), do: ctime >= t0

  @doc """
  Whether the file at `path` is left for the hold: a SQLite file, by its header, or a name
  ending in `-wal`, `-shm` or `-journal`. An agent may write a SQLite file through a mapping,
  which can leave its ctime as it was.
  """
  @spec database?(String.t()) :: boolean
  def database?(path) do
    String.ends_with?(path, @sides) or
      match?({:ok, "SQLite format 3\0"}, File.open(path, [:read, :binary], &IO.binread(&1, 16)))
  end

  @doc """
  Prepares each tree of `move` to copy (see the module doc). Options: `progress`, a function a
  `Progress` meter calls with each phase's counts. Answers `{:ok, [{old, answer}]}`, where
  `answer` is `{:prepared, counts}` or the tree's way (`:rename`, `:done`), or the first
  tree's `{:refused, reason}` or `{:unknown, reason}`. A move whose journal is there has begun,
  and is refused, `{:move_started, journal}`.
  """
  @spec run(HomeMove.t(), keyword) :: {:ok, list} | {:refused, term} | {:unknown, term}
  def run(%HomeMove{home: {_, new_home}} = move, opts \\ []) do
    meter = Progress.new(opts[:progress], Keyword.get(opts, :progress_every, 10_000))
    journal = Journal.path(new_home)

    with :ok <- if(Files.exists?(journal), do: {:refused, {:move_started, journal}}, else: :ok),
         {:ok, mkdir} <- program(move, :mkdir),
         {:ok, ways} <- HomeMove.ways(move) do
      ways
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, fn
        {{old, new, :copy}, i}, {:ok, acc} ->
          case tree(move, {old, new}, mkdir, {meter, "prepare #{i}"}) do
            {:ok, counts} -> {:cont, {:ok, acc ++ [{old, {:prepared, counts}}]}}
            other -> {:halt, other}
          end

        {{old, _new, how}, _i}, {:ok, acc} ->
          {:cont, {:ok, acc ++ [{old, how}]}}
      end)
    end
  end

  defp program(move, name) do
    case move.programs do
      %{^name => path} when is_binary(path) -> {:ok, path}
      _ -> {:refused, {:missing, {:program, name}}}
    end
  end

  defp tree(move, {old, new}, mkdir, meter) do
    early = early(new)
    p = move.programs
    clones = Path.join(early, "tree")

    with :ok <- start_anew(early, {old, new}, p.find),
         :ok <- proven(move, old),
         {:ok, t0} <- stamped(old, p.find),
         :ok <- made(early, mkdir),
         :ok <- File.write(Path.join(early, "mark"), mark(old, new, t0)),
         {:ok, entries} <- listed(old, p.find, Drain.lock_files(old), phase(meter, "list")),
         :ok <- Files.sync_filesystems(p.sync, [old]),
         :ok <- File.mkdir(clones),
         entries = cloned(entries, {old, clones}, p.cp, phase(meter, "clone")),
         {:ok, entries} <- digested(entries, {old, clones}, {t0, p.find}, phase(meter, "digest")),
         :ok <- record(early, %{t0: t0, entries: entries}, p.sync) do
      {:ok, Enum.frequencies_by(entries, & &1.stage)}
    end
  end

  defp phase({meter, step}, name), do: Progress.begin(meter, "#{step} #{name}", [:entries])

  # An empty early tree is one a cut left between its folder and its mark: nothing to keep.
  defp start_anew(early, {old, new}, find) do
    case File.read(Path.join(early, "mark")) do
      {:ok, text} ->
        case JSON.decode(text) do
          {:ok, %{"old" => ^old, "new" => ^new}} -> Files.remove(early, find)
          _ -> {:refused, {:early_unmarked, early}}
        end

      {:error, :enoent} ->
        cond do
          not Files.exists?(early) -> :ok
          File.ls(early) == {:ok, []} -> File.rmdir(early)
          true -> {:refused, {:early_unmarked, early}}
        end

      {:error, reason} ->
        {:unknown, {:mark, early, reason}}
    end
  end

  defp proven(move, old) do
    with {:ok, type} <- Listing.filesystem(old, move.programs.stat) do
      if type in move.ctime_filesystems,
        do: :ok,
        else: {:refused, {:unproven_filesystem, old, type}}
    end
  end

  # The stamp sits beside the old place, so the old tree is never written; it must be on the
  # old place's filesystem, whose clock and granularity stamp the ctimes compared with it.
  defp stamped(old, find) do
    stamp = stamp(old)
    on = fn path -> with {:ok, s} <- File.lstat(path), do: {s.major_device, s.minor_device} end

    with true <- on.(Path.dirname(old)) == on.(old) || {:refused, {:stamp_device, old}},
         :ok <- File.rm(stamp) |> then(&if(&1 == {:error, :enoent}, do: :ok, else: &1)),
         :ok <- File.write(stamp, ""),
         {:ok, out} <- found([stamp, "-maxdepth", "0", "-printf", "%C@"], find) do
      {:ok, ns(out)}
    end
  end

  defp made(early, mkdir) do
    File.mkdir_p!(Path.dirname(early))

    case System.cmd(mkdir, ["-m", "700", "--", early], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, status} -> {:unknown, {:mkdir, status, out}}
    end
  end

  defp mark(old, new, t0) do
    boot =
      case File.read("/proc/sys/kernel/random/boot_id") do
        {:ok, id} -> String.trim(id)
        {:error, _} -> nil
      end

    JSON.encode!(%{"old" => old, "new" => new, "t0" => t0, "boot" => boot})
  end

  @format "%D %i %C@ %T@ %s %y %m %P\\0%l\\0"

  # `find` exits 1 when an entry vanishes under it, as a live tree's do: what it could not list
  # is cloned under the hold. Any other status is unknown.
  defp listed(old, find, locks, meter) do
    with {:ok, out} <- found([old, "-xdev", "-printf", @format], find, [0, 1]) do
      [root | _] = all = out |> String.split(<<0>>) |> Enum.chunk_every(2, 2, :discard)
      device = root |> hd() |> String.split(" ", parts: 2) |> hd()
      locks = MapSet.new(locks, &Path.relative_to(&1, old))

      entries =
        for [line, link] <- all,
            [on | fields] = String.split(line, " ", parts: 8),
            on == device,
            entry = entry(fields, link),
            entry.path not in locks,
            do: entry

      Progress.add(meter, :entries, length(entries))
      Progress.finish(meter)
      {:ok, entries}
    end
  end

  defp entry([ino, ctime, mtime, size, type, mode, path], link) do
    %{
      path: path,
      ino: String.to_integer(ino),
      ctime: ns(ctime),
      mtime: div(ns(mtime), 1_000_000_000),
      size: String.to_integer(size),
      type: %{"d" => :directory, "f" => :regular, "l" => :symlink}[type] || :other,
      mode: String.to_integer(mode, 8),
      link: link,
      stage: nil,
      digest: nil
    }
  end

  # `find` gives seconds and a fraction of up to 10 digits; the first 9 are the nanoseconds.
  defp ns(text) do
    [s | f] = String.split(String.trim(text), ".")

    String.to_integer(s) * 1_000_000_000 +
      String.to_integer(String.slice(hd(f ++ [""]) <> "000000000", 0, 9))
  end

  defp found(args, find, ok \\ [0], quiet_ms \\ 60_000) do
    port = Port.open({:spawn_executable, find}, [:binary, :exit_status, args: args])
    collect(port, [], ok, quiet_ms)
  end

  defp collect(port, acc, ok, quiet_ms) do
    receive do
      {^port, {:data, data}} ->
        collect(port, [acc | data], ok, quiet_ms)

      {^port, {:exit_status, status}} ->
        if status in ok,
          do: {:ok, IO.iodata_to_binary(acc)},
          else: {:unknown, {:find, status}}
    after
      quiet_ms ->
        Port.close(port)
        {:unknown, {:find, :silent, quiet_ms}}
    end
  end

  # Folders and links first, in `find`'s order, parents before children; then the files, a
  # folder's in one `cp` by clone. A file whose clone is not there afterwards, as one that
  # vanished, is judged by the digest step.
  defp cloned(entries, {old, clones}, cp, meter) do
    way = Files.clone_probe(old, clones, cp)

    entries =
      Enum.map(entries, fn e ->
        target = Path.join(clones, e.path)

        case e.type do
          :directory when e.path == "" -> %{e | stage: :made}
          :directory -> %{e | stage: if(File.mkdir(target) == :ok, do: :made, else: :again)}
          :symlink -> %{e | stage: if(File.ln_s(e.link, target) == :ok, do: :made, else: :again)}
          :regular -> %{e | stage: if(database?(Path.join(old, e.path)), do: :held, else: :copy)}
          :other -> %{e | stage: :again}
        end
      end)

    entries
    |> Enum.filter(&(&1.stage == :copy))
    |> Enum.chunk_by(&Path.dirname(&1.path))
    |> Enum.each(fn files ->
      copied(way, files, {old, clones}, cp)
      Progress.add(meter, :entries, length(files))
    end)

    # A folder's time is set after its entries, whose making moved it.
    for e <- Enum.reverse(entries), e.stage in [:copy, :made], e.type != :symlink do
      target = Path.join(clones, e.path)

      with :ok <- File.chmod(target, e.mode &&& 0o777),
           do: File.touch(target, e.mtime)
    end

    Progress.finish(meter)
    Enum.map(entries, &if(&1.stage == :copy, do: %{&1 | stage: :cloned}, else: &1))
  end

  defp copied(:clone, files, {old, clones}, cp) do
    dir = Path.join(clones, Path.dirname(hd(files).path))

    files
    |> Enum.map(&{Path.join(old, &1.path), nil})
    |> Files.batches()
    |> Enum.each(fn batch ->
      args = [
        "--reflink=always",
        "--preserve=timestamps",
        "-t",
        dir,
        "--" | Enum.map(batch, &elem(&1, 0))
      ]

      System.cmd(cp, args, stderr_to_stdout: true)
    end)
  end

  defp copied(:bytes, files, {old, clones}, _cp),
    do: Enum.each(files, &File.cp(Path.join(old, &1.path), Path.join(clones, &1.path)))

  defp digested(entries, {old, clones}, {t0, find}, meter) do
    sums =
      for %{stage: :cloned, path: path} <- entries, into: %{} do
        Progress.add(meter, :entries, 1)
        {path, {sha(Path.join(clones, path)), sha(Path.join(old, path))}}
      end

    with {:ok, out} <- found([old, "-xdev", "-printf", "%i %C@ %P\\0"], find, [0, 1]) do
      now =
        for line <- String.split(out, <<0>>, trim: true), into: %{} do
          [ino, ctime, path] = String.split(line, " ", parts: 3)
          {path, {String.to_integer(ino), ns(ctime)}}
        end

      Progress.finish(meter)
      judged(entries, sums, now, t0, old)
    end
  end

  defp judged(entries, sums, now, t0, old) do
    Enum.reduce_while(entries, {:ok, []}, fn e, {:ok, acc} ->
      unchanged =
        case now[e.path] do
          {ino, ctime} -> ino == e.ino and not since_t0?(ctime, t0)
          nil -> false
        end

      case {e.stage, sums[e.path]} do
        {:cloned, {{:ok, sum}, {:ok, sum}}} ->
          {:cont, {:ok, [%{e | stage: :digested, digest: sum} | acc]}}

        {:cloned, {{:ok, _}, {:ok, _}}} when unchanged ->
          {:halt, {:refused, {:bad_clone, Path.join(old, e.path)}}}

        {:cloned, _} when unchanged ->
          {:halt, {:unknown, {:unread, Path.join(old, e.path)}}}

        {:cloned, _} ->
          {:cont, {:ok, [%{e | stage: :again} | acc]}}

        _ ->
          {:cont, {:ok, [e | acc]}}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      other -> other
    end)
  end

  defp sha(path) do
    with {:ok, io} <- File.open(path, [:read, :binary, :raw]) do
      sum = summed(io, :crypto.hash_init(:sha256))
      File.close(io)
      sum
    end
  end

  defp summed(io, acc) do
    case :file.read(io, 65_536) do
      {:ok, data} -> summed(io, :crypto.hash_update(acc, data))
      :eof -> {:ok, :crypto.hash_final(acc)}
      {:error, _} = error -> error
    end
  end

  defp record(early, record, sync) do
    partial = Path.join(early, "record.partial")

    with :ok <- File.write(partial, :erlang.term_to_binary(record)),
         :ok <- Files.sync_filesystems(sync, [early]),
         :ok <- File.rename(partial, Path.join(early, "record")),
         do: Files.sync_filesystems(sync, [early])
  end
end
