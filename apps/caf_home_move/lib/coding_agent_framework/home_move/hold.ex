defmodule CodingAgentFramework.HomeMove.Hold do
  @moduledoc """
  The hold of a prepared copy (F-912, `model/tla/HomePrepare.tla`'s `Move`): the early tree a
  prepare left (`HomeMove.Prepare`) made equal to the old place under the hold, so the move puts
  it in place by rename instead of copying the whole tree.

  **What stays.** A file stays as the prepare cloned and rewrote it when the old place still has
  it at the same path with the same inode, its ctime is before T0, its early path is the one the
  hold's names give, and either the project folders' names and pairs are the prepare's, or the
  prepare's rewrite did not change it. Each pair begins with a moved tree's old path (`check/3`
  refuses otherwise), and the early rewrite used every moved tree's prefix: so a file that names
  any project folder, one added after T0 too, was changed by it. A link stays on the same terms,
  with the names the prepare's. A folder stays at its early path; its mode and time are set from
  the old place.

  **The rest** is cloned again: a file new, changed since T0, moved to another early path, never
  cloned, a database or one of its side files (`Prepare.database?/1`). Its clone is compared with
  its source by digest, and a difference is `{:refused, {:bad_clone, path}}`: no agent writes
  under the hold. An entry the old place no longer has is removed from the early tree. A file
  cloned again is `:fresh` in the record, with the inode and ctime the hold read, and gets the
  full rewrite with the hold's names in the move's rewrite step; a stayed file is passed over
  there (`kept/1`).

  **A cut hold goes on.** Before its first removal or clone, the hold writes the record with
  each entry that does not stay marked `:again`: a cut then leaves no raw or half clone counted
  as rewritten. Once through, it writes the record whole, with the prepare's names, which the
  kept files were rewritten with, and its own (`:held`). A hold run again keeps each `:fresh`
  file whose inode and ctime are those it read, and clones again only what changed after.

  **After the hold**, each run compares the tree's whole old place with the record once, before
  its first name goes in or is passed over (`as_held/4`). A run that will not hold the tree
  again, as its placing began or `move 0` is done, compares the names with the hold's
  (`names/2`). Each refusal's doc gives the way on.
  """

  import Bitwise

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.{Drain, Files, Prepare}

  @doc """
  Whether the move to `new` has an early tree to hold. With none, the move copies as before.
  """
  @spec prepared?(String.t()) :: boolean
  def prepared?(new), do: Files.exists?(Prepare.early(new))

  @doc """
  The checks of the prepared tree `{old, new}` of `move`, before anything changes, with the
  hold's names and pairs `words` (`Prepare.words/2`). Each refusal names what it found:

    * `{:prepared_record_missing, path}` or `{:prepared_record_cut, path}`;
    * `{:prepared_mark, early}`, a mark of another move, missing, or with another T0;
    * `{:prepared_before_boot, early}`, a mark from another boot: a ctime proof does not
      outlive a reboot;
    * `{:stamp_changed, stamp}`, a stamp whose ctime is no longer T0, and `{:clock_back, old}`,
      a ctime made now that is not after T0;
    * `{:pair_outside, path}`, a pair whose old path begins with no moved tree's old path.

  The boot is read from Linux's `/proc`. Elsewhere it is nil in the mark and now, so a reboot
  between the prepare and the hold is not seen there. Answers `{:ok, held}`, what `run/2` takes.
  """
  @spec check(HomeMove.t(), {String.t(), String.t()}, map) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def check(move, {old, new}, words) do
    early = Prepare.early(new)
    find = move.programs.find

    with {:ok, record} <- record(early),
         :ok <- marked(early, {old, new}, record.t0),
         :ok <- stamped(Prepare.stamp(old), record.t0, find),
         :ok <- now_after(old, record.t0, find),
         :ok <-
           inside(record.pairs ++ words.pairs, Enum.map(HomeMove.mapping(move), &elem(&1, 0))),
         :ok <- renames(early, new) do
      {:ok, %{move: move, old: old, new: new, early: early, record: record, words: words}}
    end
  end

  defp record(early) do
    path = Path.join(early, "record")

    case File.read(path) do
      {:ok, bytes} ->
        try do
          {:ok, :erlang.binary_to_term(bytes, [:safe])}
        rescue
          ArgumentError -> {:refused, {:prepared_record_cut, path}}
        end

      {:error, :enoent} ->
        {:refused, {:prepared_record_missing, path}}

      {:error, reason} ->
        {:unknown, {:record, path, reason}}
    end
  end

  defp marked(early, {old, new}, t0) do
    boot = Prepare.boot()

    with {:ok, text} <- File.read(Path.join(early, "mark")),
         {:ok, %{"old" => ^old, "new" => ^new, "t0" => ^t0} = mark} <- JSON.decode(text) do
      if mark["boot"] == boot, do: :ok, else: {:refused, {:prepared_before_boot, early}}
    else
      _ -> {:refused, {:prepared_mark, early}}
    end
  end

  defp stamped(stamp, t0, find) do
    case Prepare.ctime(stamp, find) do
      {:ok, ^t0} -> :ok
      _ -> {:refused, {:stamp_changed, stamp}}
    end
  end

  # A clock stepped back would give a write after T0 a ctime before it.
  defp now_after(old, t0, find) do
    probe = Prepare.stamp(old) <> ".now"

    with :ok <- written(File.write(probe, ""), probe),
         {:ok, now} <- Prepare.ctime(probe, find),
         :ok <- written(File.rm(probe), probe) do
      if now > t0, do: :ok, else: {:refused, {:clock_back, old}}
    end
  end

  # The early tree goes in by rename, which a mount between it and the new place would refuse
  # after the hold's work: a probe renamed there and back first. The home's new place is made
  # before its hold; a tree's new place is beside its early tree.
  defp renames(early, new) do
    into = if File.dir?(new), do: new, else: Path.dirname(new)

    {probe, there} =
      {Path.join(early, "probe"), Path.join(into, Path.basename(early) <> ".probe")}

    with :ok <- written(File.write(probe, ""), probe) do
      case File.rename(probe, there) do
        :ok ->
          with :ok <- written(File.rename(there, probe), there),
               do: written(File.rm(probe), probe)

        {:error, :exdev} ->
          _ = File.rm(probe)
          {:refused, {:early_apart, early, into}}

        {:error, reason} ->
          _ = File.rm(probe)
          {:unknown, {:probe, there, reason}}
      end
    end
  end

  defp written(:ok, _path), do: :ok
  defp written({:error, reason}, path), do: {:unknown, {:probe, path, reason}}

  defp inside(pairs, olds) do
    case Enum.find(pairs, fn {old, _} ->
           not Enum.any?(olds, &String.starts_with?(old, &1 <> "/"))
         end) do
      nil -> :ok
      {old, _} -> {:refused, {:pair_outside, old}}
    end
  end

  @doc """
  The hold of a tree `check/3` passed: one `find` pass of the old place, the early tree made
  equal to it (see the module doc), its folders' modes and times set, synced, and the record
  written whole. Answers `{:ok, counts}`, the number of entries `:kept`, `:again` and `:gone`.
  """
  @spec run(map, HomeMove.Progress.t() | nil) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def run(%{move: move, old: old, early: early, record: record} = held, meter) do
    tree = Path.join(early, "tree")
    p = move.programs

    with {:ok, now} <- whole(Prepare.list(old, p.find, Drain.lock_files(old), meter), old),
         {:ok, there} <- whole(Prepare.list(tree, p.find, [], nil), tree) do
      stages = stages(held)
      same = Map.take(record, [:names, :pairs]) == Map.take(held.words, [:names, :pairs])
      was = Map.new(record.entries, &{&1.path, &1})
      there = Map.new(there, &{&1.path, &1.type})
      now = Enum.map(now, &%{&1 | at: Prepare.at(&1.path, stages)})
      {kept, again, stay} = split(now, {was, there}, record.t0, same)
      gone = for {at, _} <- there, at != "", at not in stay, do: at
      staying = MapSet.new(kept, & &1.path)

      marked =
        for r <- record.entries,
            do: if(MapSet.member?(staying, r.path), do: r, else: %{r | stage: :again})

      with :ok <- Prepare.write_record(early, %{record | entries: marked}, p.sync),
           :ok <- removed(gone, tree),
           {:ok, again} <- made(again, {old, early}, p.cp) do
        entries = Enum.sort_by(kept ++ again, &Path.split(&1.path))
        timed(entries, tree)
        whole = Map.put(%{record | entries: entries}, :held, words(held.words))
        rewrite = Files.compile(HomeMove.mapping(move) ++ record.pairs)

        with {:ok, listed} <- whole(Prepare.list(tree, p.find, [], nil), tree),
             :ok <- compare(entries, listed, rewrite),
             :ok <- Files.sync_filesystems(p.sync, [early]),
             :ok <- Prepare.write_record(early, whole, p.sync) do
          {:ok, %{kept: length(kept), again: length(again), gone: length(gone)}}
        end
      end
    end
  end

  defp words(words), do: Map.take(words, [:names, :pairs])

  # An entry `find` could not read would count as gone, and its good early copy be removed.
  defp whole({:ok, entries, :whole}, _path), do: {:ok, entries}
  defp whole({:ok, _entries, :incomplete}, path), do: {:unknown, {:find_incomplete, path}}
  defp whole(other, _path), do: other

  @doc """
  The early tree's list `there` (`Prepare.list/4`) against `entries`, the old place's entries
  under the hold with their early paths and stages, before the tree goes in. Each entry the move
  copies is there once, at its early path, of its type. A folder and a file have its mode. A
  link that stayed points where its old target points rewritten with `rewrite`, the prepare's
  mapping and pairs; a link made again points at its old target, which the rewrite step then
  rewrites. A file cloned again, or one the prepare's rewrite did not change, has its size.
  Nothing else is there. A socket, a pipe or a device is not copied, as `Files.copy/5` copies
  none. Answers `:ok` or the first difference, `{:refused, {:early_differs, at, what}}`, `what`
  being `:missing`, `:extra`, or `{:type | :mode | :link | :size, old, early}`.
  """
  @spec compare([map], [map], Files.compiled()) :: :ok | {:refused, term}
  def compare(entries, there, rewrite) do
    there = Map.new(there, &{&1.path, &1})
    copied = Enum.reject(entries, &(&1.type == :other))
    wanted = MapSet.new(copied, & &1.at)

    missing_or_unlike =
      Enum.find_value(copied, fn e ->
        case there[e.at] do
          nil -> {e.at, :missing}
          t -> unlike(e, t, rewrite)
        end
      end)

    extra = Enum.find(Map.keys(there), &(&1 not in wanted))

    case {missing_or_unlike, extra} do
      {{at, what}, _} -> {:refused, {:early_differs, at, what}}
      {nil, nil} -> :ok
      {nil, at} -> {:refused, {:early_differs, at, :extra}}
    end
  end

  defp unlike(e, t, rewrite) do
    target = if e.stage == :made, do: Files.replace(e.link, rewrite), else: e.link
    same_size = e.stage == :fresh or (e.stage == :done and e.digest == e.rewritten)

    cond do
      e.type != t.type ->
        {e.at, {:type, e.type, t.type}}

      e.type != :symlink and (e.mode &&& 0o777) != (t.mode &&& 0o777) ->
        {e.at, {:mode, e.mode, t.mode}}

      e.type == :symlink and target != t.link ->
        {e.at, {:link, target, t.link}}

      e.type == :regular and same_size and e.size != t.size ->
        {e.at, {:size, e.size, t.size}}

      true ->
        nil
    end
  end

  @doc """
  Whether the tree's old place `old` is as the hold of the tree whose early tree is `early` saw
  it: the same entries, each of the type the record holds, and each file and link with the same
  inode and ctime. A folder is compared by its presence and type alone: a folder's ctime may
  change with nothing in it lost. A socket, a pipe or a device is left out on both sides: none
  is copied, and a program may make one again after a cut. A run compares a held tree once,
  before it puts in or passes over the tree's first name (`HomePrepare.tla`'s `Place`): after a
  cut, agents may have written, made or removed any name, one already put in among them.

  Answers `:ok`, or `{:refused, {:copy_differs, path}}` with the first entry that differs. The
  old place is whole then, as the move copies and never removes before the seal. The way on:
  remove the move's new places that are there, the new home with its journal included, and
  each early tree (`<new>.caf-move-early`), by hand; then move as today, or prepare again first.
  """
  @spec as_held(String.t(), String.t(), String.t(), [String.t()]) ::
          :ok | {:refused, term} | {:unknown, term}
  def as_held(early, old, find, locks) do
    with {:ok, record} <- record(early),
         {:ok, now} <- whole(Prepare.list(old, find, locks, nil), old) do
      want = for e <- record.entries, e.type != :other, into: MapSet.new(), do: seen(e)
      have = for e <- now, e.type != :other, into: MapSet.new(), do: seen(e)
      differ = MapSet.union(MapSet.difference(want, have), MapSet.difference(have, want))

      case Enum.min_by(differ, &elem(&1, 0), fn -> nil end) do
        nil -> :ok
        {at, _, _, _} -> {:refused, {:copy_differs, Path.join(old, at)}}
      end
    end
  end

  defp seen(%{type: :directory} = e), do: {e.path, :directory, nil, nil}
  defp seen(e), do: {e.path, e.type, e.ino, e.ctime}

  @doc """
  Whether `words`, the names read now, are the ones the hold of the tree at `new` read
  (`HomePrepare.tla`'s `HoldStart`). The files kept as done were rewritten with those: a run after
  the tree's placing began, or after `move 0`, holds it no more, and refuses
  `{:names_changed, early}` when a project folder was made or removed since. The way on is to
  undo the change of the folders and run again. When every old place is still whole, it may
  also be `as_held/4`'s. A home that went by rename has no whole old place.
  """
  @spec names(String.t(), map) :: :ok | {:refused, term} | {:unknown, term}
  def names(new, words) do
    early = Prepare.early(new)

    with {:ok, record} <- record(early) do
      if record[:held] == words(words), do: :ok, else: {:refused, {:names_changed, early}}
    end
  end

  # The home's renames, then each pair of this tree from its old path to its new path, as the
  # prepare's rewrite renamed them, with the hold's pairs.
  defp stages(%{move: move, old: old, new: new, words: words}) do
    renames = if old == elem(move.home, 0), do: move.renames, else: []

    folders =
      for {from, to} <- words.pairs,
          String.starts_with?(from, old <> "/"),
          into: %{},
          do: {Path.relative_to(from, old), Path.relative_to(to, new)}

    Enum.map(renames, &Map.new([&1])) ++ [folders]
  end

  # Parents first: an entry stays only where the early tree has it, of its type, under a folder
  # that stays. So a removal of what does not stay never takes an entry that does.
  defp split(now, {was, there}, t0, same) do
    {kept, again, stay} =
      Enum.reduce(now, {[], [], MapSet.new()}, fn e, {kept, again, stay} ->
        r = was[e.path]

        parent =
          e.at == "" or Path.dirname(e.at) in stay or (Path.dirname(e.at) == "." and "" in stay)

        if parent and there[e.at] == e.type and stays?(e, r, t0, same) do
          e = if e.type == :directory, do: %{e | stage: :made}, else: r
          {[e | kept], again, MapSet.put(stay, e.at)}
        else
          {kept, [e | again], stay}
        end
      end)

    {Enum.reverse(kept), Enum.reverse(again), stay}
  end

  defp stays?(_e, nil, _t0, _same), do: false

  defp stays?(e, was, t0, same) do
    same_place = was.type == e.type and was.at == e.at

    case {e.type, was.stage} do
      {:directory, :made} ->
        same_place

      {:symlink, :made} ->
        same_place and same and unchanged?(e, was, t0)

      {:regular, :done} ->
        same_place and unchanged?(e, was, t0) and (same or was.digest == was.rewritten)

      {:regular, :fresh} ->
        same_place and e.ino == was.ino and e.ctime == was.ctime

      _ ->
        false
    end
  end

  defp unchanged?(e, was, t0), do: e.ino == was.ino and not Prepare.since_t0?(e.ctime, t0)

  # Each early path that does not stay, the deepest first: a folder's entries before it.
  defp removed(gone, tree) do
    for at <- Enum.sort_by(gone, &(-length(Path.split(&1)))) do
      path = Path.join(tree, at)

      if File.dir?(path) and not match?({:ok, %{type: :symlink}}, File.lstat(path)),
        do: File.rm_rf!(path),
        else: _ = File.rm(path)
    end

    case Enum.find(gone, &Files.exists?(Path.join(tree, &1))) do
      nil -> :ok
      at -> {:unknown, {:not_removed, Path.join(tree, at)}}
    end
  end

  # Folders and links in `find`'s order, parents first; then the files, cloned and compared
  # with their sources by digest.
  defp made(entries, {old, early}, cp) do
    tree = Path.join(early, "tree")

    with {:ok, entries} <- all(entries, &make(&1, Path.join(tree, &1.at))) do
      cloned(entries, {old, early}, cp)
    end
  end

  # A socket, a pipe or a device is not copied, as `Files.copy/5` copies none.
  defp make(%{type: :directory} = e, target) do
    case File.mkdir(target) do
      ok when ok in [:ok, {:error, :eexist}] -> {:ok, %{e | stage: :made}}
      {:error, reason} -> {:unknown, {:mkdir, target, reason}}
    end
  end

  defp make(%{type: :symlink} = e, target) do
    case File.ln_s(e.link, target) do
      :ok -> {:ok, %{e | stage: :fresh}}
      {:error, reason} -> {:unknown, {:ln_s, target, reason}}
    end
  end

  defp make(%{type: :regular} = e, _target), do: {:ok, %{e | stage: :copy}}
  defp make(e, _target), do: {:ok, %{e | stage: :again}}

  defp all(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, done} -> {:cont, {:ok, [done | acc]}}
        other -> {:halt, other}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      other -> other
    end)
  end

  defp cloned(entries, {old, early}, cp) do
    tree = Path.join(early, "tree")

    Prepare.clone(Enum.filter(entries, &(&1.stage == :copy)), {old, early}, cp, nil)

    Enum.reduce_while(entries, {:ok, []}, fn
      %{stage: :copy} = e, {:ok, acc} ->
        case {Prepare.sha(Path.join(tree, e.at)), Prepare.sha(Path.join(old, e.path))} do
          {{:ok, sum}, {:ok, sum}} -> {:cont, {:ok, [%{e | stage: :fresh, digest: sum} | acc]}}
          _ -> {:halt, {:refused, {:bad_clone, Path.join(old, e.path)}}}
        end

      e, {:ok, acc} ->
        {:cont, {:ok, [e | acc]}}
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      other -> other
    end)
  end

  # A folder's mode and time as the old place's, the deepest first, so a folder's time is set
  # after its entries changed.
  defp timed(entries, tree) do
    for %{type: :directory} = e <- Enum.reverse(entries) do
      path = Path.join(tree, e.at)
      with :ok <- File.chmod(path, e.mode &&& 0o777), do: File.touch(path, e.mtime)
    end

    :ok
  end

  @doc """
  The paths under `new` that a held tree's rewrite passes over: each file and link that stayed
  as the prepare rewrote it. Read from the record the hold wrote, or its refusal.
  """
  @spec kept(String.t()) :: {:ok, [String.t()]} | {:refused, term} | {:unknown, term}
  def kept(new) do
    with {:ok, record} <- record(Prepare.early(new)) do
      kept =
        for %{stage: stage, type: type, at: at} <- record.entries,
            {type, stage} in [{:regular, :done}, {:symlink, :made}],
            do: Path.join(new, at)

      {:ok, kept}
    end
  end
end
