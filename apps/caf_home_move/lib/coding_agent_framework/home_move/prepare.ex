defmodule CodingAgentFramework.HomeMove.Prepare do
  @moduledoc """
  The prepare of a move by copy (F-912, `model/tla/HomePrepare.tla`), run by `mix caf.move
  --prepare` while agents run, before the move's first call. It takes no hold and drains
  nothing. For each tree the move copies across filesystems (`HomeMove.ways/1`), it clones the
  old place into an early tree beside the new place, compares each clone with its source by
  digest, and writes a record of each entry. Under the hold, the move then clones again only
  what may have changed since T0. A tree the move renames needs nothing, and is answered with
  its way, `:rename`.

  **Who runs it.** It runs as root, as the move does, or as a user who may write beside both
  places: beside the old place for the stamp, and beside the new place for the early tree. A
  folder above the early tree that is missing is made, owned by whoever runs the prepare, with
  the default mode; the hold gives it to the move's user, as it does the new place. A parent
  that cannot be made or written is refused by name, `{:parent, parent, reason}`, before the
  stamp is made.

  **The early tree** is `<new>.caf-move-early` (`early/1`), made `0700` by `mkdir -m 700`, so
  no other user can read a clone at any moment. It holds `mark` (this move's old and new place,
  T0 and the boot), `tree` (the clones) and, once the prepare is whole, `record`. Nothing in the
  old tree is written. A cloned folder keeps the mode it was made with: the record holds its
  mode and time, and the hold sets them. So a folder without write permission at the old place
  does not keep its early clone from being emptied.

  **T0** is the ctime of a stamp the prepare makes beside the old place (`stamp/1`), on the
  same filesystem: a ctime comes from the kernel's coarse clock, which may lag the program's.
  A ctime equal to T0 counts as changed (`since_t0?/2`).

  **The steps**, for each tree to copy:

    1. An early tree there with this move's mark is removed, and the prepare starts anew; one
       without it is refused, `{:early_unmarked, early}`. An old record's marks were taken
       against an old T0, so the prepare never goes on with one. The removal takes the record
       and the clones first and the mark last, so a removal cut short is still marked.
    2. The old place's filesystem must be one the ctime proof holds on (`Listing`), else
       `{:unproven_filesystem, old, type}`. The early tree, then the stamp and T0, then the mark.
    3. The listing: one `find` pass, each entry's inode, ctime, time, size, type, mode and link
       target. It runs while agents write, so an entry that vanishes during it is passed over,
       and `find` ends with status 1. A folder it cannot read ends it so too. An entry not
       listed is cloned under the hold; the answer says `listing: :incomplete`. Then one
       `sync -f` of the old filesystem, so a page written through a mapping before it moves the
       ctime at its next write.
    4. The clone of each folder, link and file, as `Files.copy/5` makes it: by clone when a
       listed file clones (the probe passes over one that is gone), else by bytes; each path on
       its own, so two names of one file become two files. A SQLite file and its `-wal`, `-shm`
       and `-journal` are left for the hold (`database?/1`).
    5. The digest of each clone, then of its source, and only then one `find` pass for the
       sources' inodes and ctimes. A clone equal to its source is `:digested`. One that differs
       from a source changed since T0 is `:again`, cloned under the hold. One that differs from
       an unchanged source is a bad clone: `{:refused, {:bad_clone, path}}`, with the old tree
       and the early tree left as they are, so a person can look. A clone never made, or a
       source that is there and cannot be read, is `:not_cloned`, cloned under the hold too and
       counted apart, so that a full disk shows. A clone that is there and cannot be read, of an
       unchanged source, is `{:unknown, {:unread, clone}}`.
    6. The renames of the home (`checkouts` to `projects`), when the tree is the home, then
       the move's rewrite (`Files.rewrite/5`) on the early tree: no agent writes there. The
       project folders' names and pairs are read once for the whole move, from each tree where
       it is now, before any early tree is rewritten: the early tree stands nowhere the move
       maps. Two folders that encode as one project folder of a moved account, and whose new
       places encode apart, are refused by name, `{:ambiguous_folders, list}` (`words/2`): the
       names read here would not be those the rewrite reads at the new places. The home's event logs are kept as they are. Each entry gets its path in the early
       tree (`at`), and a `:digested` one its digest as rewritten (`rewritten`), and is `:done`.
    7. The record, written to `record` and synced, with the names and pairs it used.
  """

  import Bitwise

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.{Drain, Files, Journal, Listing, Progress}
  alias CodingAgentFramework.Stream

  @sides ["-wal", "-shm", "-journal"]

  @typedoc "Where an entry stands in the record."
  @type stage :: :made | :done | :again | :not_cloned | :held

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
  The priority the programs this VM starts run at: a child shell at `sh` replaced by `ps` at
  `ps`, which reads its own. A `renice` of the VM's pid changes one of its threads, not the
  programs it starts, so the operator starts the prepare under `nice -n 19`, and the task reads
  this. Answers `{:ok, niceness}` or `{:unknown, {:ps, status, output}}`.
  """
  @spec niceness(String.t(), String.t()) :: {:ok, integer} | {:unknown, term}
  def niceness(sh, ps) do
    case System.cmd(sh, ["-c", ~s(exec "$0" -o nice= -p $$), ps], stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.to_integer(String.trim(out))}
      {out, status} -> {:unknown, {:ps, status, out}}
    end
  end

  @doc """
  Prepares each tree of `move` to copy (see the module doc). Options: `progress`, a function a
  `Progress` meter calls with each phase's counts. Answers `{:ok, [{old, answer}]}`, where
  `answer` is `{:prepared, counts}` or the tree's way (`:rename`, `:done`), or the first
  tree's `{:refused, reason}` or `{:unknown, reason}`. `counts` holds the number of entries at
  each stage and `listing`, `:whole` or `:incomplete`. A move whose journal is there has begun,
  and is refused, `{:move_started, journal}`.
  """
  @spec run(HomeMove.t(), keyword) :: {:ok, list} | {:refused, term} | {:unknown, term}
  def run(%HomeMove{home: {_, new_home}} = move, opts \\ []) do
    meter = Progress.new(opts[:progress], Keyword.get(opts, :progress_every, 10_000))
    journal = Journal.path(new_home)

    with :ok <- if(Files.exists?(journal), do: {:refused, {:move_started, journal}}, else: :ok),
         {:ok, mkdir} <- program(move, :mkdir),
         {:ok, ways} <- HomeMove.ways(move) do
      with {:ok, words} <- words(move, ways), do: prepared(move, ways, {mkdir, words}, meter)
    end
  end

  defp prepared(move, ways, {mkdir, words}, meter) do
    ways
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn
      {{old, new, :copy}, i}, {:ok, acc} ->
        case tree(move, {old, new}, {mkdir, words}, {meter, "prepare #{i}"}) do
          {:ok, counts} -> {:cont, {:ok, acc ++ [{old, {:prepared, counts}}]}}
          other -> {:halt, other}
        end

      {{old, _new, how}, _i}, {:ok, acc} ->
        {:cont, {:ok, acc ++ [{old, how}]}}
    end)
  end

  defp program(move, name) do
    case move.programs do
      %{^name => path} when is_binary(path) -> {:ok, path}
      _ -> {:refused, {:missing, {:program, name}}}
    end
  end

  @doc """
  The project folders' names and pairs of `move`, read once for the whole move from every tree
  of `ways` (`HomeMove.ways/1`) where it is now: by the prepare before any early tree is
  rewritten, and by the hold (`HomeMove.Hold`) before anything moves. An old tree's folders map
  back to themselves, so these are what the rewrite reads at the new places. They are read by
  `find`, which passes over a folder it cannot read or that vanishes, where `Files`' walk would
  raise. The folders go in the walk's order, a folder before its entries, names sorted.
  Answers `{:ok, %{mapping: mapping, names: names, pairs: pairs, projects: projects}}`,
  `projects` each config folder's `projects` folder where it is now, `find`'s `{:unknown, …}`,
  or `{:refused, {:ambiguous_folders, list}}` (`Files.ambiguous_folders/3`) when two folders
  encode as one project folder of a moved account and their new places encode apart: the
  move could not tell which the project folder is. A person removes or renames one of them.
  """
  @spec words(HomeMove.t(), list) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def words(move, ways) do
    # A copy leaves its old place whole until the remove. A tree moved by renames may be half
    # in each place, its names in one or the other.
    places =
      for {old, new, how} <- ways,
          place <- if(how == :copy and Files.exists?(old), do: [old], else: [old, new]),
          Files.exists?(place),
          do: place

    mapping = HomeMove.mapping(move)

    with {:ok, all} <- entries_of(places, move.programs.find) do
      dirs = for {:directory, path} <- all, do: path
      configs = for {:config, path} <- all, do: Path.join(Path.dirname(path), "projects")
      projects = MapSet.intersection(MapSet.new(configs), MapSet.new(dirs))

      named =
        for {_, path} <- all, Path.dirname(path) in projects, uniq: true, do: path

      in_projects =
        named
        |> Enum.group_by(&Path.dirname/1, &Path.basename/1)
        |> Enum.sort()

      names = Files.folder_names_of(dirs, mapping)
      present = MapSet.new(Enum.flat_map(in_projects, &elem(&1, 1)))

      case Files.ambiguous_folders(dirs, mapping, present) do
        [] ->
          {:ok,
           %{
             mapping: mapping,
             names: names,
             pairs: Files.folder_pairs_of(in_projects, mapping, names),
             projects: Enum.sort(projects)
           }}

        ambiguous ->
          {:refused, {:ambiguous_folders, ambiguous}}
      end
    end
  end

  # Only what the names read: each folder, each `.claude.json`, and each entry directly in a
  # folder named `projects`. A tree's other files may be millions, as in a build folder.
  @wanted [
    "(",
    "-type",
    "d",
    "-o",
    "-name",
    ".claude.json",
    "-o",
    "-regex",
    ".*/projects/[^/]*",
    ")"
  ]

  defp entries_of(places, find) do
    Enum.reduce_while(places, {:ok, []}, fn place, {:ok, acc} ->
      args = [place, "-xdev" | @wanted] ++ ["-printf", "%D %y %p\\0"]

      case found(args, find, [0, 1]) do
        {:ok, out, _status} ->
          lines =
            for line <- String.split(out, <<0>>, trim: true),
                do: String.split(line, " ", parts: 3)

          device = with [[on | _] | _] <- lines, do: on

          entries =
            lines
            |> Enum.sort_by(fn [_, _, path] -> Path.split(path) end)
            |> Enum.flat_map(fn
              [^device, "d", path] ->
                [{:directory, path}]

              [^device, "f", path] ->
                if Path.basename(path) == ".claude.json",
                  do: [{:config, path}, {:entry, path}],
                  else: [{:entry, path}]

              [_, _, path] ->
                [{:entry, path}]
            end)

          {:cont, {:ok, acc ++ entries}}

        other ->
          {:halt, other}
      end
    end)
  end

  defp tree(move, {old, new}, {mkdir, words}, meter) do
    early = early(new)
    p = move.programs
    clones = Path.join(early, "tree")

    with :ok <- start_anew(early, {old, new}, p.find),
         :ok <- proven(move, old),
         :ok <- made(early, mkdir),
         {:ok, t0} <- stamped(old, p.find),
         :ok <- ok(File.write(Path.join(early, "mark"), mark(old, new, t0)), {:mark, early}),
         {:ok, entries, listing} <-
           list(old, p.find, Drain.lock_files(old), phase(meter, "list")),
         :ok <- Files.sync_filesystems(p.sync, [old]),
         :ok <- ok(File.mkdir(clones), {:mkdir, clones}),
         entries = cloned(entries, {old, early}, p.cp, phase(meter, "clone")),
         {:ok, entries} <- digested(entries, {old, clones}, {t0, p.find}, phase(meter, "digest")),
         {:ok, entries} <- rewritten(entries, {old, clones}, {move, words}, meter),
         record = Map.merge(%{t0: t0, entries: entries}, Map.take(words, [:names, :pairs])),
         :ok <- write_record(early, record, p.sync) do
      {:ok, Map.put(Enum.frequencies_by(entries, & &1.stage), :listing, listing)}
    end
  end

  defp phase({meter, step}, name, keys \\ [:entries]),
    do: Progress.begin(meter, "#{step} #{name}", keys)

  defp ok(:ok, _what), do: :ok
  defp ok({:error, reason}, what), do: {:unknown, Tuple.insert_at(what, tuple_size(what), reason)}

  # An empty early tree is one a cut left between its folder and its mark: nothing to keep.
  defp start_anew(early, {old, new}, find) do
    case File.read(Path.join(early, "mark")) do
      {:ok, text} ->
        case JSON.decode(text) do
          {:ok, %{"old" => ^old, "new" => ^new}} -> removed(early, find)
          _ -> {:refused, {:early_unmarked, early}}
        end

      {:error, :enoent} ->
        cond do
          not Files.exists?(early) -> :ok
          File.ls(early) == {:ok, []} -> ok(File.rmdir(early), {:remove, early})
          true -> {:refused, {:early_unmarked, early}}
        end

      {:error, reason} ->
        {:unknown, {:mark, early, reason}}
    end
  end

  # The mark goes last: a removal cut short leaves an early tree this move still knows.
  defp removed(early, find) do
    gone = fn path -> if Files.exists?(path), do: Files.remove(path, find), else: :ok end

    with :ok <- gone.(Path.join(early, "record")),
         :ok <- gone.(Path.join(early, "record.partial")),
         :ok <- gone.(Path.join(early, "probe")),
         :ok <- gone.(Path.join(early, "tree")),
         :ok <- gone.(Path.join(early, "mark")),
         do: ok(File.rmdir(early), {:remove, early})
  end

  defp proven(move, old) do
    with {:ok, type} <- Listing.filesystem(old, move.programs.stat) do
      if type in move.ctime_filesystems,
        do: :ok,
        else: {:refused, {:unproven_filesystem, old, type}}
    end
  end

  defp made(early, mkdir) do
    parent = Path.dirname(early)

    case File.mkdir_p(parent) do
      :ok ->
        case System.cmd(mkdir, ["-m", "700", "--", early], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {out, status} -> {:refused, {:parent, parent, {:mkdir, status, String.trim(out)}}}
        end

      {:error, reason} ->
        {:refused, {:parent, parent, reason}}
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
         {:ok, out, 0} <- found([stamp, "-maxdepth", "0", "-printf", "%C@"], find) do
      {:ok, ns(out)}
    else
      {:error, reason} -> {:refused, {:stamp, stamp, reason}}
      other -> other
    end
  end

  defp mark(old, new, t0),
    do: JSON.encode!(%{"old" => old, "new" => new, "t0" => t0, "boot" => boot()})

  @doc "This boot's id, which a mark holds: a reboot between the prepare and the hold shows."
  @spec boot() :: String.t() | nil
  def boot do
    case File.read("/proc/sys/kernel/random/boot_id") do
      {:ok, id} -> String.trim(id)
      {:error, _} -> nil
    end
  end

  @doc """
  The ctime of `path` in nanoseconds, by GNU `find` at `find`, as T0 is read. Answers
  `{:ok, ns}` or `{:unknown, {:find, status}}`.
  """
  @spec ctime(String.t(), String.t()) :: {:ok, integer} | {:unknown, term}
  def ctime(path, find) do
    with {:ok, out, 0} <- found([path, "-maxdepth", "0", "-printf", "%C@"], find),
         do: {:ok, ns(out)}
  end

  @format "%D %i %C@ %T@ %s %y %m %P\\0%l\\0"

  @doc """
  One `find` pass of `old` on its own filesystem, `locks` left out: each entry's path, inode,
  ctime, time, size, type, mode and link target, a folder before its entries. `find` exits 1
  when an entry vanishes under it, as a live tree's do, or when a folder cannot be read: the
  answer then says `:incomplete`, and what it could not list is cloned under the hold. Any
  other status is `{:unknown, {:find, status}}`. Answers `{:ok, entries, :whole | :incomplete}`.
  """
  @spec list(String.t(), String.t(), [String.t()], Progress.t() | nil) ::
          {:ok, [map], :whole | :incomplete} | {:unknown, term}
  def list(old, find, locks, meter) do
    with {:ok, out, status} <- found([old, "-xdev", "-printf", @format], find, [0, 1]) do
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
      {:ok, entries, if(status == 0, do: :whole, else: :incomplete)}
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
      at: nil,
      stage: nil,
      digest: nil,
      rewritten: nil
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
          do: {:ok, IO.iodata_to_binary(acc), status},
          else: {:unknown, {:find, status}}
    after
      quiet_ms ->
        Port.close(port)
        {:unknown, {:find, :silent, quiet_ms}}
    end
  end

  # Folders and links first, in `find`'s order, parents before children; then the files, a
  # folder's in one `cp` by clone. A file whose clone is not there afterwards, as one that
  # vanished, is judged by the digest step. A folder keeps the mode it was made with.
  defp cloned(entries, {old, early}, cp, meter) do
    clones = Path.join(early, "tree")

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

    clone(Enum.filter(entries, &(&1.stage == :copy)), {old, early}, cp, meter)
    Progress.finish(meter)
    Enum.map(entries, &if(&1.stage == :copy, do: %{&1 | stage: :cloned}, else: &1))
  end

  @doc """
  Clones each listed file of `files` from `old` into the early tree `early`'s `tree`, at its
  early path (`at`, or its own path when it has none), with its mode and time: by clone when a
  file clones, else by bytes. A file whose clone is not there afterwards, as one that vanished,
  is judged by the digest that follows.
  """
  @spec clone([map], {String.t(), String.t()}, String.t(), Progress.t() | nil) :: :ok
  def clone(files, {old, early}, cp, meter) do
    clones = Path.join(early, "tree")
    way = way(files, old, Path.join(early, "probe"), cp)

    files
    |> Enum.chunk_by(&Path.dirname(&1.at || &1.path))
    |> Enum.each(fn files ->
      copied(way, files, {old, clones}, cp)
      Progress.add(meter, :entries, length(files))
    end)

    # The time is set after the mode, as `Files.copy/5` does.
    for e <- files do
      target = Path.join(clones, e.at || e.path)
      with :ok <- File.chmod(target, e.mode &&& 0o777), do: File.touch(target, e.mtime)
    end

    :ok
  end

  # `Files.clone_probe/3` reads the live tree, which may raise; this takes its files from the
  # listing and passes over one that is gone or cannot be read, so one such file does not
  # send the whole tree by bytes.
  defp way(files, old, probe, cp) do
    Enum.find_value(files, :bytes, fn e ->
      source = Path.join(old, e.path)
      _ = File.rm(probe)

      {_, status} =
        System.cmd(cp, ["--reflink=always", "--preserve=timestamps", "--", source, probe],
          stderr_to_stdout: true
        )

      _ = File.rm(probe)

      cond do
        status == 0 -> :clone
        match?({:ok, _}, File.open(source, [:read], &IO.binread(&1, 1))) -> :bytes
        true -> nil
      end
    end)
  end

  defp copied(:clone, files, {old, clones}, cp) do
    dir = Path.join(clones, Path.dirname(hd(files).at || hd(files).path))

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
    do: Enum.each(files, &File.cp(Path.join(old, &1.path), Path.join(clones, &1.at || &1.path)))

  defp digested(entries, {old, clones}, {t0, find}, meter) do
    sums =
      for %{stage: :cloned, path: path} <- entries, into: %{} do
        Progress.add(meter, :entries, 1)
        {path, {sha(Path.join(clones, path)), sha(Path.join(old, path))}}
      end

    with {:ok, out, _status} <- found([old, "-xdev", "-printf", "%i %C@ %P\\0"], find, [0, 1]) do
      now =
        for line <- String.split(out, <<0>>, trim: true), into: %{} do
          [ino, ctime, path] = String.split(line, " ", parts: 3)
          {path, {String.to_integer(ino), ns(ctime)}}
        end

      Progress.finish(meter)
      judged(entries, sums, now, t0, {old, clones})
    end
  end

  defp judged(entries, sums, now, t0, {old, clones}) do
    Enum.reduce_while(entries, {:ok, []}, fn e, {:ok, acc} ->
      unchanged =
        case now[e.path] do
          {ino, ctime} -> ino == e.ino and not since_t0?(ctime, t0)
          nil -> false
        end

      there = now[e.path] != nil

      case {e.stage, sums[e.path]} do
        {:cloned, {{:ok, sum}, {:ok, sum}}} ->
          {:cont, {:ok, [%{e | stage: :digested, digest: sum} | acc]}}

        {:cloned, {{:ok, _}, {:ok, _}}} when unchanged ->
          {:halt, {:refused, {:bad_clone, Path.join(old, e.path)}}}

        {:cloned, {{:error, :enoent}, _}} when there ->
          {:cont, {:ok, [%{e | stage: :not_cloned} | acc]}}

        {:cloned, {_, {:error, _}}} when there ->
          {:cont, {:ok, [%{e | stage: :not_cloned} | acc]}}

        {:cloned, {{:error, _}, {:ok, _}}} when unchanged ->
          {:halt, {:unknown, {:unread, Path.join(clones, e.path)}}}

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

  # The home's renames, then today's rewrite on the early tree, with the move's names and
  # pairs: no agent writes there. The kept event logs are the early home's. Each entry gets its
  # path in the early tree, and a `:digested` one its digest as rewritten, and is `:done`.
  defp rewritten(entries, {old, clones}, {move, words}, meter) do
    renames = if old == elem(move.home, 0), do: move.renames, else: []
    kept = if old == elem(move.home, 0), do: Stream.logs(clones), else: []
    meter = phase(meter, "rewrite", [:entries, :files])

    opts = [
      kept: kept,
      sweep: false,
      syncs: Files.syncs(),
      sync: move.programs.sync,
      progress: meter,
      names: words.names,
      pairs: words.pairs
    ]

    with :ok <- renamed(clones, renames),
         {:ok, found} <- Files.rewrite([clones], words.mapping, [], &nowhere/1, opts) do
      Progress.finish(meter)
      folders = for {:folder, from, to} <- found, do: {rel(from, clones), rel(to, clones)}
      done(entries, clones, Enum.map(renames, &Map.new([&1])) ++ [Map.new(folders)])
    end
  end

  defp nowhere(_path), do: %{declared: [], ours: false}

  defp rel(path, root), do: Path.relative_to(path, root)

  defp renamed(clones, renames) do
    Enum.reduce_while(renames, :ok, fn {from, to}, :ok ->
      {source, target} = {Path.join(clones, from), Path.join(clones, to)}

      case {Files.exists?(source), Files.exists?(target)} do
        {true, false} -> {:cont, ok(File.rename(source, target), {:rename, source})}
        {false, _} -> {:cont, :ok}
        {true, true} -> {:halt, {:refused, {:target_exists, target}}}
      end
    end)
  end

  # `stages` are the renames in the order they ran, each a map from a folder to its new path:
  # an entry's path goes through each, at most one folder of a stage holding it.
  defp done(entries, clones, stages) do
    Enum.reduce_while(entries, {:ok, []}, fn e, {:ok, acc} ->
      e = %{e | at: at(e.path, stages)}

      case {e.stage, e.stage == :digested and sha(Path.join(clones, e.at))} do
        {:digested, {:ok, sum}} ->
          {:cont, {:ok, [%{e | stage: :done, rewritten: sum} | acc]}}

        {:digested, {:error, reason}} ->
          {:halt, {:unknown, {:unread, Path.join(clones, e.at), reason}}}

        _ ->
          {:cont, {:ok, [e | acc]}}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      other -> other
    end)
  end

  @doc """
  The path in the early tree of the old tree's `path`: each of `stages`, a map from a folder
  to its new path, applied in turn, at most one folder of a stage holding it.

      iex> stages = [%{"checkouts" => "projects"}, %{"c/-a" => "c/-b"}]
      iex> CodingAgentFramework.HomeMove.Prepare.at("checkouts/x/f", stages)
      "projects/x/f"
      iex> CodingAgentFramework.HomeMove.Prepare.at("c/-a/s.jsonl", stages)
      "c/-b/s.jsonl"
  """
  @spec at(String.t(), [map]) :: String.t()
  def at(path, stages), do: Enum.reduce(stages, path, &moved_to/2)

  # The entry's own path and each of its folders, nearest the root first, looked up in the
  # stage's map: a few look-ups an entry, where a test of each rename was one per rename.
  defp moved_to(stage, path) when map_size(stage) == 0, do: path

  defp moved_to(stage, path) do
    ends = for {i, 1} <- :binary.matches(path, "/"), do: i

    Enum.find_value(ends ++ [byte_size(path)], path, fn i ->
      case Map.fetch(stage, binary_part(path, 0, i)) do
        {:ok, to} -> to <> binary_part(path, i, byte_size(path) - i)
        :error -> nil
      end
    end)
  end

  @doc "The SHA-256 of the file at `path`, read in 64 KiB pieces: `{:ok, sum}` or `{:error, reason}`."
  @spec sha(String.t()) :: {:ok, binary} | {:error, term}
  def sha(path) do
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

  @doc """
  Writes `record` whole to the early tree `early`'s `record`: to `record.partial`, synced,
  renamed, synced again, so a record is never cut. Answers `:ok`, `{:unknown, {:record, path,
  reason}}` or a sync's `{:unknown, …}`.
  """
  @spec write_record(String.t(), map, String.t()) :: :ok | {:unknown, term}
  def write_record(early, record, sync) do
    partial = Path.join(early, "record.partial")

    with :ok <- ok(File.write(partial, :erlang.term_to_binary(record)), {:record, partial}),
         :ok <- Files.sync_filesystems(sync, [early]),
         :ok <- ok(File.rename(partial, Path.join(early, "record")), {:record, partial}),
         do: Files.sync_filesystems(sync, [early])
  end
end
