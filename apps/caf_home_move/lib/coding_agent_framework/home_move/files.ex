defmodule CodingAgentFramework.HomeMove.Files do
  @moduledoc """
  The file work of a home's move (`CodingAgentFramework.HomeMove`): walk a tree without following
  a link, move or copy it, find and rewrite the old prefixes in its text files, links and SQLite
  files, rename Claude Code's project folders, and give it to a user. A pure module over the file
  system: it starts no process.

  **A mapping** is a list of `{old, new}` absolute paths, the longest old first, so a path inside
  a more specific old (`<old home>/checkouts`) takes that one's new. An old prefix counts only
  where no letter, digit, `.`, `_`, `/` or `-` comes before it and no letter, digit, `.`, `_` or
  `-` follows it, so `/a/b` never rewrites `/a/bc` or `/x/a/b`. A path written with JSON's `\\/`
  for each `/` counts too, and is rewritten in the same form.

  **The walk** stays on the device of the tree's root, as `find -xdev` does: a mount point under
  it is neither visited nor entered, and `mounts/1` lists them. It never follows a link.

  **What is read.** A file whose first bytes are SQLite's header is read through SQL: every text
  value of every column of every table, and the encoded values `HomeMove.Encoded` declares for
  that file, decoded (F-815). A value nobody declared that holds an old prefix in a form a text
  search cannot read is `{:opaque, …}` in a file of the framework's own, which refuses the move,
  and `{:foreign, path, table, column, rows}` in another, which is listed. In a file of the
  framework's own, a row of another host keeps its paths (`HomeMove.Encoded.own/3`, F-979), and
  `{:other_host, path, table, column, host, rows}` lists it. A walk is given a
  `place` function, `HomeMove.Encoded.place/2`'s, that tells it, for a SQLite file, what is
  declared there, whether the file is the framework's, and whose rows it may change. Any other file is text when it holds no NUL byte and is
  valid UTF-8, and binary otherwise (git's objects, packs and index, compiled code), which is
  neither read nor rewritten. A text file is read a megabyte at a time, cut after its last
  newline, so a large one is never held whole. A link's target is read, and never followed. The
  scan and the rewrite do not walk `.git/objects`, which holds git's compressed objects alone;
  the digest, the chown and the counts do.

  **What is written** is written whole: a text file to `<file>.caf-move-tmp`, made new (never
  opened if something is there), synced, its mode set, then renamed over the file; a link made
  anew beside it and renamed over it; a SQLite file in one transaction, and only when no other
  name links to it. A mode written is masked with `0o777`: no setuid, setgid or sticky bit is
  ever copied or set. A run that dies leaves the old file or the new one, and at most a stray
  temporary file, which `remove_strays/1` removes.

      iex> alias CodingAgentFramework.HomeMove.Files
      iex> Files.replace("cd /a/b/x; ls /a/bc /x/a/b", [{"/a/b", "/n"}])
      "cd /n/x; ls /a/bc /x/a/b"
      iex> Files.replace(~s({"cwd":"\\\\/a\\\\/b\\\\/x"}), [{"/a/b", "/n"}])
      ~s({"cwd":"\\\\/n\\\\/x"})
      iex> Files.encode("/home/me/.local/agents")
      "-home-me--local-agents"
  """

  alias CodingAgentFramework.HomeMove.{Encoded, Progress}
  alias Exqlite.Sqlite3

  import Bitwise

  @sqlite "SQLite format 3" <> <<0>>
  @tmp ".caf-move-tmp"
  @partial ".caf-move-partial"
  @chunk 1_048_576

  @type mapping :: [{String.t(), String.t()}]
  @type found ::
          {:text, String.t(), pos_integer}
          | {:link, String.t(), String.t(), String.t()}
          | {:sqlite, String.t(), String.t(), String.t(), pos_integer}
          | {:owner, String.t(), String.t(), String.t(), pos_integer}
          | {:foreign, String.t(), String.t(), String.t(), pos_integer}
          | {:other_host, String.t(), String.t(), String.t(), String.t(), pos_integer}
          | {:opaque, term}
          | {:hardlinked, String.t()}
          | {:folder, String.t(), String.t()}

  @doc "The suffix of a text file or link being written whole."
  @spec tmp_suffix() :: String.t()
  def tmp_suffix, do: @tmp

  @doc """
  Each old prefix in `text` replaced by its new, by `mapping`.

      iex> CodingAgentFramework.HomeMove.Files.replace(~s({"/o/x": 1, "/o2": 2}), [{"/o", "/n"}])
      ~s({"/n/x": 1, "/o2": 2})
  """
  @spec replace(String.t(), mapping | compiled) :: String.t()
  def replace(text, %{starts: _} = compiled), do: replaced(text, compiled, 0, [])

  def replace(text, mapping) when is_list(mapping), do: replace(text, compile(mapping))

  @doc "How many old prefixes `text` holds, by `mapping`."
  @spec count(String.t(), mapping | compiled) :: non_neg_integer
  def count(text, %{starts: _} = compiled), do: counted(text, compiled, 0, 0)
  def count(text, mapping) when is_list(mapping), do: count(text, compile(mapping))

  @typedoc "A mapping made ready once (`compile/1`), for `replace/2` and `count/2`."
  @type compiled :: %{
          mapping: mapping,
          olds: [String.t()],
          news: map,
          literals: mapping,
          parents: [String.t()],
          starts: Regex.t() | nil,
          filter: [String.t()]
        }

  @doc """
  `mapping` made ready for `replace/2` and `count/2`: its JSON forms added and its regex
  compiled. A walk compiles its mapping once and hands this down, as compiling it again for
  each value cost a pass over a database most of its time (F-896). `olds` are the old prefixes,
  JSON forms included, the longest first.

  An old prefix whose last name is made of `A-Za-z0-9._-` alone stands in the regex by its
  parent folder only, and its name is looked up in `news` (F-977). A home with thousands of
  Claude Code project folders has a pair for each, all in one folder: one regex of every old
  prefix was too large to compile, from a few hundred pairs on.

      iex> alias CodingAgentFramework.HomeMove.Files
      iex> compiled = Files.compile([{"/a/b", "/n"}])
      iex> {Files.replace("/a/b/x", compiled), Files.count("/a/b /a/bc", compiled), compiled.olds}
      {"/n/x", 1, ["\\\\/a\\\\/b", "/a/b"]}
  """
  @spec compile(mapping) :: compiled
  def compile(mapping) do
    expanded = expand(mapping)
    literals = Enum.reject(expanded, &named?(elem(&1, 0)))
    parents = for {old, _} <- expanded, named?(old), uniq: true, do: parent(old)

    %{
      mapping: mapping,
      olds: Enum.map(expanded, &elem(&1, 0)),
      news: Map.new(expanded),
      literals: literals,
      parents: parents,
      starts: starts(parents ++ Enum.map(literals, &elem(&1, 0))),
      filter: covering(Enum.map(expanded, &elem(&1, 0)))
    }
  end

  # The old prefixes no shorter one begins: a text holds one of `olds` exactly when it holds one
  # of these, and so does its base64 (`Encoded.fragments/1`), as a prefix's fragment begins the
  # longer one's. A database's rows are found by these alone (F-977): a project folder's pair
  # begins with its tree's own prefix, and SQLite refused an `OR` of thousands of terms.
  defp covering(olds) do
    olds
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1)
    |> Enum.reduce([], fn old, kept ->
      if Enum.any?(kept, &String.starts_with?(old, &1)), do: kept, else: [old | kept]
    end)
    |> Enum.reverse()
  end

  # Where an old prefix may begin: after a byte that cannot end a path's name, at a parent
  # folder or a literal old prefix. Whether one does is `hit/3`'s to say.
  defp starts([]), do: nil

  defp starts(heads) do
    alternatives = heads |> Enum.map(&Regex.escape/1) |> Enum.join("|")
    Regex.compile!("(?<![A-Za-z0-9._/-])(?:#{alternatives})")
  end

  defp named?(old) do
    case :binary.matches(old, "/") do
      [] ->
        false

      ends ->
        {at, 1} = List.last(ends)
        n = byte_size(old) - at - 1
        n > 0 and name_length(old, at + 1) == n
    end
  end

  defp parent(old) do
    {at, 1} = List.last(:binary.matches(old, "/"))
    binary_part(old, 0, at + 1)
  end

  # How many bytes from `at` on a path's name may hold.
  defp name_length(text, at), do: name_bytes(binary_part(text, at, byte_size(text) - at), 0)

  defp name_bytes(<<c, rest::binary>>, n)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?., ?_, ?-],
       do: name_bytes(rest, n + 1)

  defp name_bytes(_, n), do: n

  # The first old prefix in `text` from byte `from` on, as `{at, length, new}`, or `nil`. At
  # each place one may begin, the longest that ends where a name ends is it: a literal one, or
  # a parent folder with the whole name after it, if that name is one of `news`. This is what
  # one regex of every old prefix, the longest first, matched (F-977). Nothing else reads
  # `starts`.
  defp hit(_text, %{starts: nil}, _from), do: nil

  defp hit(text, compiled, from) do
    case Regex.run(compiled.starts, text, offset: from, return: :index) do
      [{at, _}] ->
        case longest_at(text, at, compiled) do
          nil -> hit(text, compiled, at + 1)
          {length, new} -> {at, length, new}
        end

      nil ->
        nil
    end
  end

  defp longest_at(text, at, compiled) do
    rest = binary_part(text, at, byte_size(text) - at)

    literal =
      for {old, new} <- compiled.literals,
          String.starts_with?(rest, old),
          name_length(rest, byte_size(old)) == 0,
          do: {byte_size(old), new}

    named =
      for parent <- compiled.parents,
          String.starts_with?(rest, parent),
          n = name_length(rest, byte_size(parent)),
          n > 0,
          {:ok, new} <- [Map.fetch(compiled.news, binary_part(rest, 0, byte_size(parent) + n))],
          do: {byte_size(parent) + n, new}

    Enum.max_by(literal ++ named, &elem(&1, 0), fn -> nil end)
  end

  defp replaced(text, compiled, from, acc) do
    case hit(text, compiled, from) do
      nil ->
        IO.iodata_to_binary(Enum.reverse([binary_part(text, from, byte_size(text) - from) | acc]))

      {at, length, new} ->
        replaced(text, compiled, at + length, [new, binary_part(text, from, at - from) | acc])
    end
  end

  defp counted(text, compiled, from, n) do
    case hit(text, compiled, from) do
      nil -> n
      {at, length, _} -> counted(text, compiled, at + length, n + 1)
    end
  end

  defp held?(text, compiled), do: hit(text, compiled, 0) != nil

  # Each pair, and each pair as JSON may write it (`\/` for `/`), the longest old first.
  defp expand(mapping) do
    escaped =
      for {old, new} <- mapping,
          do: {String.replace(old, "/", "\\/"), String.replace(new, "/", "\\/")}

    Enum.sort_by(Enum.uniq(mapping ++ escaped), &(-byte_size(elem(&1, 0))))
  end

  @doc """
  The name Claude Code gives the folder of a project's transcripts: its path with every
  character but a letter or a digit made `-`.
  """
  @spec encode(String.t()) :: String.t()
  def encode(path), do: Regex.replace(~r/[^A-Za-z0-9]/, path, "-")

  @doc """
  Calls `fun.(path, stat, acc)` for `root` and every entry under it, a directory before its
  entries, in name order, by `File.lstat/1`: a link is an entry, never followed. Answers the
  last `acc`, or `acc` for a `root` that is not there. Options: `skip`, paths not visited;
  `objects: true` walks `.git/objects` too; `on_mount`, `fun.(path, acc)` for an entry on
  another device than `root`, which is not visited. `progress`, a `Progress` meter, counts each
  entry visited as `:entries`. `live: true` passes over an entry that is gone by the time the
  walk reaches it, as one that agents remove while the walk runs (F-911).
  """
  @spec walk(String.t(), acc, (String.t(), File.Stat.t(), acc -> acc), keyword) :: acc
        when acc: term
  def walk(root, acc, fun, opts \\ []) do
    case File.lstat(root) do
      {:ok, stat} ->
        walker = %{
          fun: fun,
          skip: Keyword.get(opts, :skip, []),
          objects: Keyword.get(opts, :objects, false),
          on_mount: Keyword.get(opts, :on_mount, fn _path, acc -> acc end),
          progress: Keyword.get(opts, :progress),
          live: Keyword.get(opts, :live, false),
          device: device(stat)
        }

        if root in walker.skip, do: acc, else: entry(root, stat, acc, walker)

      {:error, :enoent} ->
        acc

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: root
    end
  end

  defp entry(path, stat, acc, walker) do
    Progress.add(walker.progress, :entries, 1)

    cond do
      device(stat) != walker.device -> walker.on_mount.(path, acc)
      stat.type == :directory -> directory(path, stat, acc, walker)
      true -> walker.fun.(path, stat, acc)
    end
  end

  defp directory(path, stat, acc, walker) do
    acc = walker.fun.(path, stat, acc)

    if not walker.objects and Path.basename(path) == "objects" and
         Path.basename(Path.dirname(path)) == ".git" do
      acc
    else
      path
      |> names(walker)
      |> Enum.sort()
      |> Enum.reduce(acc, fn name, acc ->
        child = Path.join(path, name)
        if child in walker.skip, do: acc, else: listed(child, acc, walker)
      end)
    end
  end

  defp names(path, %{live: true}) do
    case File.ls(path) do
      {:ok, names} -> names
      {:error, :enoent} -> []
      {:error, reason} -> raise File.Error, reason: reason, action: "list directory", path: path
    end
  end

  defp names(path, _walker), do: File.ls!(path)

  # SQLite removes a database's `-wal` and `-shm` files when the last connection to it closes,
  # and the walk's own connection to the database beside them is one: a side file listed before
  # the database was read may be gone when its turn comes, with nothing in it to read. Any other
  # entry that is gone is an error, as a drained tree changes under no one else, unless the walk
  # is `live`: agents run, and what is gone holds nothing to find.
  defp listed(child, acc, walker) do
    case File.lstat(child) do
      {:ok, stat} ->
        entry(child, stat, acc, walker)

      {:error, :enoent} ->
        if walker.live or String.ends_with?(child, ["-wal", "-shm"]),
          do: acc,
          else: raise(File.Error, reason: :enoent, action: "read file stats", path: child)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read file stats", path: child
    end
  end

  defp device(stat), do: {stat.major_device, stat.minor_device}

  @doc "Every mount point under `roots` the walk does not enter, as `{:mount_skipped, path}`."
  @spec mounts([String.t()]) :: [{:mount_skipped, String.t()}]
  def mounts(roots) do
    for root <- roots,
        found <-
          Enum.reverse(
            walk(root, [], fn _path, _stat, acc -> acc end,
              objects: true,
              on_mount: &[{:mount_skipped, &1} | &2]
            )
          ),
        do: found
  end

  @doc """
  Every regular file under `roots` that another name links to (more than one link), as
  `{:hardlinked, path}`: the chown leaves it alone, as its other name may lie outside the trees.
  """
  @spec hardlinked([String.t()]) :: [{:hardlinked, String.t()}]
  def hardlinked(roots) do
    for root <- roots,
        found <-
          Enum.reverse(
            walk(
              root,
              [],
              fn path, stat, acc ->
                if stat.type == :regular and stat.links > 1,
                  do: [{:hardlinked, path} | acc],
                  else: acc
              end,
              objects: true
            )
          ),
        do: found
  end

  @doc """
  What `path`, a regular file, is from its first 8 KiB: `:sqlite`, `:binary` (a NUL byte), or
  `:text`; a file that passes as text there is read whole by the caller, which checks the rest.
  """
  @spec kind(String.t()) :: :sqlite | :text | :binary
  def kind(path) do
    head = File.open!(path, [:read, :binary], &IO.binread(&1, 8192))

    cond do
      head == :eof -> :text
      String.starts_with?(head, @sqlite) -> :sqlite
      :binary.match(head, <<0>>) != :nomatch -> :binary
      true -> :text
    end
  end

  defp text?(content), do: String.valid?(content) and :binary.match(content, <<0>>) == :nomatch

  # Folds `fun` over `path`'s text in pieces that end at a newline (or at the end), a megabyte
  # read at a time. A newline never lies inside a UTF-8 sequence or an old prefix, so each piece
  # is checked and matched alone. Answers `{:ok, acc}`, or `:binary` at the first piece that is
  # not text.
  defp fold_text(path, acc, fun) do
    File.open!(path, [:read, :binary], &fold_text(&1, path, "", acc, fun))
  end

  defp fold_text(io, path, carry, acc, fun) do
    case IO.binread(io, @chunk) do
      :eof ->
        if carry == "", do: {:ok, acc}, else: piece(carry, acc, fun)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: path

      data ->
        buffer = carry <> data

        case :binary.matches(buffer, "\n") do
          [] ->
            fold_text(io, path, buffer, acc, fun)

          newlines ->
            {at, 1} = List.last(newlines)
            {head, rest} = :erlang.split_binary(buffer, at + 1)

            with {:ok, acc} <- piece(head, acc, fun),
                 do: fold_text(io, path, rest, acc, fun)
        end
    end
  end

  defp piece(text, acc, fun), do: if(text?(text), do: {:ok, fun.(text, acc)}, else: :binary)

  @doc """
  Everything under `roots` that still holds an old prefix of `mapping`: text files (with how
  many), links (with their target and its rewrite), SQLite columns (with how many rows), and
  Claude Code's project folders (with their new name). Changes nothing; `skip` names paths not
  read (the journal, the held locks). Answers `{:ok, found}` or `{:unknown, {:sqlite, path,
  reason}}`.

  Options, so the verify reads each file once (F-896):

    * `kept:`, paths not scanned, though their owners are still read;
    * `owners: {uid, gid}`, every entry `not_owned/4` would answer, `.git/objects` included, as
      `{:not_owned, path, uid, gid}` after the rest, in the walk's order;
    * `live: true`, an entry removed while the walk runs is passed over, with whatever its read
      gave (F-911): agents run during the scan of the move's second call.
  """
  @spec scan([String.t()], mapping, [String.t()], place, keyword) ::
          {:ok, [found]} | {:unknown, {:sqlite, String.t(), term}}
  def scan(roots, mapping, skip \\ [], place \\ &nowhere/1, opts \\ []),
    do: as_walk(:scan, mapping, opts, fn -> over(roots, mapping, skip, :scan, place, opts) end)

  @doc """
  Rewrites what `scan/3` finds: each text file and link written whole with every old prefix
  replaced, each SQLite file's values updated in one transaction (a file another name links to
  is `{:hardlinked, path}` and left alone, so the verify finds it), and each project folder
  renamed (`rename_folders/2`, first). Answers `{:ok, done}`, `done` as `scan/3`'s, or
  `{:refused, {:target_exists, path}}` for a folder whose new name is taken, or `{:unknown,
  {:sqlite, path, reason}}`.

  Options, so the rewrite reads each file once (F-896):

    * `kept:`, paths not rewritten, though they are still read for `binaries:`;
    * `binaries: true`, what `binaries/3` would answer, after the rest;
    * `sweep: false`, the strays not looked for: the caller knows no run before it began a
      rewrite there (the default, `true`, removes them, `remove_strays/1`);
    * `syncs: :filesystem` with `sync:` the `sync` program, the writes made durable in batches
      (below). The default, `:file`, syncs each file before its rename and leaves the folders'
      sync to the caller.
    * `batch: {files, bytes}`, a batch's bounds under `:filesystem`: by default `{1_000,
      256 * 1_048_576}`;
    * `names:` and `pairs:`, the project folders' names (`folder_names/2`) and pairs
      (`folder_pairs/2`), read elsewhere: the prepare (F-912) reads them from the old trees, as
      the early trees it rewrites stand nowhere the move maps. By default they are read from
      `roots`;
    * `projects:`, the `projects` folder of each Claude Code config folder under `roots`, read
      elsewhere: the move's check reads them with the names (F-912). By default they are found
      by a walk. The pairs are then read from a listing of each, after the renames, so a
      project folder made since the names were read is renamed and gets its pair. A config
      folder made since is not among them.

  **Batches** (F-896). One sync of a filesystem costs about what one file's own costs, so under
  `:filesystem` a text file's temporary is not synced alone. The temporaries of up to 1,000
  files, or 256 MB of them, are written; each filesystem they lie on is synced once
  (`sync_filesystems/2`); all are renamed over their files; and the filesystems are synced
  again. A name is never given bytes that are not durable, and at most one batch of
  temporaries stands at once. After the walk, every filesystem the rewrite wrote to, its
  databases' included, is synced once more. A sync that fails stops the rewrite before the
  batch's renames: `{:unknown, {:sync, status, output}}`, its temporaries left for the next
  run's sweep.
  """
  @spec rewrite([String.t()], mapping, [String.t()], place, keyword) ::
          {:ok, [found]} | {:refused, term} | {:unknown, term}
  def rewrite(roots, mapping, skip \\ [], place \\ &nowhere/1, opts \\ []) do
    with :ok <- swept(roots, opts) do
      as_walk(:rewrite, mapping, opts, fn ->
        names = Keyword.get_lazy(opts, :names, fn -> encodings(roots, mapping) end)
        projects = projects(roots, opts)
        opts = Keyword.merge(opts, names: names, projects: projects)

        with {:ok, folders} <- renamed_folders(projects, names),
             {:ok, done} <- over(roots, mapping, skip, :rewrite, place, opts) do
          case Enum.filter(done, &match?({:opaque, _}, &1)) do
            [] -> {:ok, folders ++ done}
            opaque -> {:refused, {:opaque, Enum.map(opaque, &elem(&1, 1))}}
          end
        end
      end)
    end
  end

  @typedoc "What a walk knows of a SQLite file: `HomeMove.Encoded.place/2`."
  @type info :: %{
          required(:declared) => [Encoded.column()],
          required(:ours) => boolean,
          optional(:host) => String.t() | nil
        }
  @type place :: (String.t() -> info)

  defp nowhere(_path), do: %{declared: [], ours: false}

  # The removals made durable before any new temporary: a power loss could otherwise bring a
  # stray back beside a batch's own.
  defp swept(roots, opts) do
    cond do
      not Keyword.get(opts, :sweep, true) -> :ok
      Keyword.get(opts, :syncs, :file) == :file -> remove_strays(roots)
      true -> with :ok <- remove_strays(roots), do: sync_filesystems(opts[:sync], roots)
    end
  end

  # The walk reads with the mapping and each project folder's pair (`folder_pairs/2`), so a
  # stored transcript path names the renamed folder.
  # The binaries are read with `mapping` alone, as `binaries/3` reads them, and the owners of
  # every entry, `.git/objects` included, as `not_owned/4` does: one walk answers all three.
  defp over(roots, mapping, skip, mode, place, opts) do
    names = Keyword.get_lazy(opts, :names, fn -> encodings(roots, mapping) end)
    projects = projects(roots, opts)
    folder_pairs = Keyword.get_lazy(opts, :pairs, fn -> pairs(projects, mapping, names) end)
    full = compile(longest_first(mapping ++ folder_pairs))

    # One kept log per delegate session the home ever had: thousands, read for millions of entries.
    kept = MapSet.new(Keyword.get(opts, :kept, []))
    owners = Keyword.get(opts, :owners)
    binaries = if Keyword.get(opts, :binaries, false), do: binary_pattern(mapping)
    syncs = if mode == :rewrite, do: Keyword.get(opts, :syncs, :file), else: :file
    cx = %{full: full, place: place, mode: mode, kept: kept, owners: owners, binaries: binaries}
    cx = Map.put(cx, :live, mode == :scan and Keyword.get(opts, :live, false))
    # At most this many temporaries, or bytes of them, stand at once under `:filesystem`.
    batch = Keyword.get(opts, :batch, {1_000, 256 * 1_048_576})

    cx =
      Map.merge(cx, %{syncs: syncs, sync: opts[:sync], batch: batch, progress: opts[:progress]})

    with {:ok, found} <- batched(roots, cx, fn -> walk_roots(roots, skip, cx) end),
         do: found_in(projects, names, found)
  end

  defp walk_roots(roots, skip, cx) do
    for root <- roots, reduce: {[], nil} do
      acc ->
        walk(root, acc, &entry_in(&1, &2, &3, cx),
          skip: skip,
          objects: cx.owners != nil,
          progress: cx.progress,
          live: cx.live
        )
    end
  end

  # A failed sync ends the walk at once (`flushed/2`), before its batch's renames.
  defp batched(roots, %{syncs: :filesystem} = cx, fun) do
    {found, batch} = fun.()

    with :ok <- flushed(batch, cx.sync),
         :ok <- sync_filesystems(cx.sync, roots),
         do: {:ok, found}
  catch
    {:sync_failed, unknown} -> unknown
  end

  defp batched(_roots, _cx, fun), do: {:ok, elem(fun.(), 0)}

  defp found_in(projects, names, found) do
    {extra, found} =
      Enum.split_with(found, &match?({:binary_file, _}, &1))

    {owned, found} = Enum.split_with(found, &match?({:not_owned, _, _, _}, &1))

    case Enum.find(found, &match?({:unknown, _}, &1)) do
      nil ->
        {:ok,
         Enum.reverse(found) ++
           named(projects, names) ++ grouped(Enum.reverse(extra)) ++ Enum.reverse(owned)}

      unknown ->
        unknown
    end
  end

  # The scan or rewrite named as a whole: the walks for the folders' names and the configs come
  # before the walk of the files, and an error in any of them is this one's.
  defp as_walk(mode, mapping, opts, fun) do
    binaries = if Keyword.get(opts, :binaries, false), do: binary_pattern(mapping)
    named_walk(walk_name(mode, binaries, Keyword.get(opts, :owners)), fun)
  end

  defp batch_with(nil, path, bytes, stat),
    do: batch_with(%{files: [], n: 0, bytes: 0, on: %{}}, path, bytes, stat)

  defp batch_with(batch, path, bytes, stat) do
    %{
      files: [path | batch.files],
      n: batch.n + 1,
      bytes: batch.bytes + bytes,
      on: Map.put_new(batch.on, device(stat), Path.dirname(path))
    }
  end

  # Each filesystem synced, every temporary renamed over its file, each filesystem synced again.
  defp flushed(nil, _sync), do: :ok

  defp flushed(batch, sync) do
    dirs = Map.values(batch.on)

    with :ok <- sync_filesystems(sync, dirs) do
      for path <- Enum.reverse(batch.files), do: File.rename!(path <> @tmp, path)
      sync_filesystems(sync, dirs)
    end
  end

  defp flush_full(%{n: n, bytes: bytes} = batch, %{batch: {files, temp_bytes}} = cx)
       when n >= files or bytes >= temp_bytes do
    case flushed(batch, cx.sync) do
      :ok -> nil
      unknown -> throw({:sync_failed, unknown})
    end
  end

  defp flush_full(batch, _cx), do: batch

  defp walk_name(:rewrite, nil, _), do: "the rewrite walk"
  defp walk_name(:rewrite, _, _), do: "the rewrite walk, binaries read in it"
  defp walk_name(:scan, _, nil), do: "the scan walk"
  defp walk_name(:scan, _, _), do: "the scan walk, owners read in it"

  # A file error inside a walk names the walk too, as one walk now does what three did.
  defp named_walk(name, fun) do
    fun.()
  rescue
    error in File.Error ->
      reraise %{error | action: "#{error.action} (#{name})"}, __STACKTRACE__
  end

  # A live scan passes over a file removed while it was read: whatever the read gave, an error
  # among it, the file holds nothing now.
  defp entry_in(path, stat, {found, batch}, %{live: true} = cx) do
    {entry_of(path, stat, found, cx), batch}
  rescue
    error in File.Error ->
      if exists?(path), do: reraise(error, __STACKTRACE__), else: {found, batch}
  else
    {now, batch} -> if exists?(path), do: {now, batch}, else: {found, batch}
  end

  # A text file whose temporary waits for its batch comes back as `{:temp, path, bytes}` first.
  defp entry_in(path, stat, {found, batch}, cx) do
    case entry_of(path, stat, found, cx) do
      [{:temp, file, bytes} | found] ->
        {found, flush_full(batch_with(batch, file, bytes, stat), cx)}

      found ->
        {found, batch}
    end
  end

  defp entry_of(path, stat, acc, cx) do
    acc = if cx.owners, do: owner_of(path, stat, acc, cx.owners), else: acc

    cond do
      # `.git/objects`, walked for its owners alone: the scan and rewrite never read it.
      cx.owners != nil and String.contains?(path, "/.git/objects/") -> acc
      inside?(path, cx.kept) -> binary_of(path, stat, acc, cx.binaries)
      true -> visit(path, stat, acc, cx)
    end
  end

  # `path` is a kept path or lies under one: the path and each of its parents looked up.
  defp inside?(path, kept) do
    cond do
      MapSet.member?(kept, path) -> true
      Path.dirname(path) == path -> false
      true -> inside?(Path.dirname(path), kept)
    end
  end

  defp owner_of(path, stat, acc, {uid, gid}) do
    if stat.uid == uid and stat.gid == gid,
      do: acc,
      else: [{:not_owned, path, stat.uid, stat.gid} | acc]
  end

  defp binary_of(_path, _stat, acc, nil), do: acc

  defp binary_of(path, %File.Stat{type: :regular}, acc, binaries) do
    if kind(path) == :binary, do: binary_held(path, acc, binaries), else: acc
  end

  defp binary_of(_path, _stat, acc, _binaries), do: acc

  defp binary_held(_path, acc, nil), do: acc

  defp binary_held(path, acc, {pattern, longest}) do
    if bytes_hold?(path, pattern, longest), do: [{:binary_file, path} | acc], else: acc
  end

  @doc """
  `mapping` with each Claude Code project folder's pair under `roots` (`folder_pairs/2`),
  longest first: the mapping a walk reads with. The move's check reads with it too, so a
  value the rewrite would refuse is refused before any step.
  """
  @spec full_mapping([String.t()], mapping) :: mapping
  def full_mapping(roots, mapping),
    do:
      full_mapping_of(mapping, pairs(project_folders(roots), mapping, encodings(roots, mapping)))

  @doc "`full_mapping/2` from pairs read elsewhere (`folder_pairs/2`), as the move's check reads them."
  @spec full_mapping_of(mapping, mapping) :: mapping
  def full_mapping_of(mapping, pairs), do: longest_first(mapping ++ pairs)

  @doc """
  What the SQLite file at `path` holds of `mapping`'s old prefixes, as `scan/4` finds it there,
  `info` being what its place declares (`HomeMove.Encoded.place/2`). Changes nothing: the
  move's check reads the framework's own files with it before any step, so a value it cannot
  read refuses the move before anything changes.
  """
  @spec database(String.t(), mapping, info) :: [found]
  def database(path, mapping, info), do: sqlite(path, compile(mapping), :scan, info)

  defp longest_first(mapping), do: Enum.sort_by(Enum.uniq(mapping), &(-byte_size(elem(&1, 0))))

  defp visit(path, %File.Stat{type: :symlink}, acc, cx) do
    target = File.read_link!(path)

    case replace(target, cx.full) do
      ^target ->
        acc

      new ->
        if cx.mode == :rewrite, do: relink(path, new)
        [{:link, path, target, new} | acc]
    end
  end

  # A file of up to one chunk is read once in a rewrite that syncs by filesystem (F-909): that
  # read gives its kind, its count, its new text and the binary check, where `chunked/4` opens
  # it two or three times. A read of other than the size `lstat` gave (the file grew, shrank,
  # or the read came back short) takes `chunked/4`, which reads it to its end in chunks: no
  # file is ever written from a read that may be cut short.
  defp visit(path, %File.Stat{type: :regular, size: size} = stat, acc, %{syncs: :filesystem} = cx)
       when size <= @chunk do
    case read_small(path) do
      content when byte_size(content) == size -> small(path, content, stat, acc, cx)
      _other -> chunked(path, stat, acc, cx)
    end
  end

  defp visit(path, %File.Stat{type: :regular} = stat, acc, cx), do: chunked(path, stat, acc, cx)
  defp visit(_path, _stat, acc, _cx), do: acc

  # At most one byte over the chunk, so a file that grew past it is never read whole.
  defp read_small(path) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, io} ->
        try do
          case :file.read(io, @chunk + 1) do
            {:ok, data} -> data
            :eof -> ""
            {:error, reason} -> raise File.Error, reason: reason, action: "read", path: path
          end
        after
          :file.close(io)
        end

      {:error, reason} ->
        raise File.Error, reason: reason, action: "open", path: path
    end
  end

  defp small(path, content, stat, acc, cx) do
    head = binary_part(content, 0, min(8192, byte_size(content)))

    cond do
      String.starts_with?(head, @sqlite) -> chunked(path, stat, acc, cx)
      :binary.match(head, <<0>>) != :nomatch -> binary_in(path, content, acc, cx.binaries)
      true -> text_in(path, content, stat, acc, cx)
    end
  end

  defp binary_in(_path, _content, acc, nil), do: acc

  defp binary_in(path, content, acc, {compiled, _longest}),
    do: if(held?(content, compiled), do: [{:binary_file, path} | acc], else: acc)

  defp text_in(path, content, stat, acc, cx) do
    n = if text?(content), do: count(content, cx.full), else: 0

    if n == 0 do
      acc
    else
      Progress.add(cx.progress, :files, 1)
      tmp = path <> @tmp

      case :file.write_file(tmp, replace(content, cx.full), [:exclusive, :raw]) do
        :ok -> File.chmod!(tmp, stat.mode &&& 0o777)
        {:error, reason} -> raise File.Error, reason: reason, action: "write", path: tmp
      end

      [{:temp, path, stat.size}, {:text, path, n} | acc]
    end
  end

  defp chunked(path, stat, acc, cx) do
    case kind(path) do
      :binary -> binary_held(path, acc, cx.binaries)
      :text -> text(path, stat, acc, cx)
      :sqlite when cx.mode == :rewrite and stat.links > 1 -> [{:hardlinked, path} | acc]
      :sqlite -> Enum.reverse(sqlite(path, cx.full, cx.mode, cx.place.(path))) ++ acc
    end
  end

  defp text(path, stat, acc, cx) do
    case fold_text(path, 0, fn piece, n -> n + count(piece, cx.full) end) do
      {:ok, n} when n > 0 and cx.mode == :scan ->
        [{:text, path, n} | acc]

      {:ok, n} when n > 0 and cx.syncs == :file ->
        Progress.add(cx.progress, :files, 1)
        File.rename!(written(path, cx.full, stat.mode, true), path)
        [{:text, path, n} | acc]

      {:ok, n} when n > 0 ->
        Progress.add(cx.progress, :files, 1)
        written(path, cx.full, stat.mode, false)
        [{:temp, path, stat.size}, {:text, path, n} | acc]

      _ ->
        acc
    end
  end

  # A temporary file made new (`:exclusive`), so a link or file already at its name is never
  # opened, let alone written through. Synced here only when no batch syncs it.
  defp written(path, mapping, mode, sync?) do
    tmp = path <> @tmp
    out = File.open!(tmp, [:write, :binary, :exclusive])

    try do
      {:ok, :ok} =
        fold_text(path, :ok, fn piece, :ok -> IO.binwrite(out, replace(piece, mapping)) end)

      if sync?, do: :ok = :file.sync(out)
    after
      File.close(out)
    end

    File.chmod!(tmp, mode &&& 0o777)
    tmp
  end

  defp relink(path, target) do
    tmp = path <> @tmp
    File.rm(tmp)
    File.ln_s!(target, tmp)
    File.rename!(tmp, path)
  end

  @doc "Removes every `.caf-move-tmp` entry a run that died left under `roots`."
  @spec remove_strays([String.t()]) :: :ok
  def remove_strays(roots) do
    strays =
      for root <- roots, reduce: [] do
        acc ->
          named_walk("the sweep walk", fn ->
            walk(root, acc, fn path, _stat, acc ->
              if String.ends_with?(path, @tmp), do: [path | acc], else: acc
            end)
          end)
      end

    Enum.each(strays, &File.rm_rf!/1)
  end

  # Each table's text columns that hold an old prefix, as `{:sqlite, path, table, column,
  # rows}`, and its encoded values (`column/3`), rewritten in one transaction under `:rewrite`.
  # A value it cannot read leaves the whole file as it was.
  defp sqlite(path, %{mapping: plain} = mapping, mode, info) do
    open = if mode == :scan, do: :readonly, else: :readwrite
    olds = covering(Enum.map(plain, &elem(&1, 0)))
    cx = %{path: path, mapping: mapping, mode: mode, info: info, hints: Encoded.fragments(olds)}

    case Sqlite3.open(path, mode: open) do
      {:ok, db} ->
        try do
          case in_transaction(db, mode, fn -> tables(db, cx) end) do
            {:ok, found} -> found
            {:error, reason} -> [{:unknown, {:sqlite, path, reason}}]
          end
        after
          Sqlite3.close(db)
        end

      {:error, reason} ->
        [{:unknown, {:sqlite, path, reason}}]
    end
  end

  defp in_transaction(_db, :scan, fun), do: fun.()

  defp in_transaction(db, :rewrite, fun) do
    with :ok <- Sqlite3.execute(db, "BEGIN IMMEDIATE") do
      case fun.() do
        {:ok, found} ->
          case Enum.filter(found, &match?({:opaque, _}, &1)) do
            [] ->
              with :ok <- Sqlite3.execute(db, "COMMIT"), do: {:ok, found}

            opaque ->
              Sqlite3.execute(db, "ROLLBACK")
              {:ok, opaque}
          end

        error ->
          Sqlite3.execute(db, "ROLLBACK")
          error
      end
    end
  end

  # A row of another host than `?1`; one with no host, NULL or empty, is this host's
  # (`Encoded.own/3`).
  @another "\"host\" NOT IN ('', ?1)"

  defp tables(db, cx) do
    # `wr`: the table is `WITHOUT ROWID`, as SQLite itself reads its schema.
    tables =
      "SELECT m.name, m.sql, l.wr FROM sqlite_master m JOIN pragma_table_list l " <>
        "ON l.schema = 'main' AND l.name = m.name WHERE m.type = 'table'"

    with {:ok, rows} <- query(db, tables, []) do
      virtual = for [name, sql, _wr] <- rows, virtual?(sql), do: name

      # A virtual table's own shadow tables are its to write, through it.
      tables =
        for [name, _sql, wr] <- rows,
            not String.starts_with?(name, "sqlite_"),
            not Enum.any?(virtual, &String.starts_with?(name, &1 <> "_")),
            do: {name, wr}

      collect(tables, fn {table, wr} -> columns(db, table, wr, cx) end)
    end
  end

  defp virtual?(sql), do: is_binary(sql) and sql =~ ~r/\A\s*CREATE\s+VIRTUAL/i

  defp columns(db, table, wr, cx) do
    with {:ok, rows} <- query(db, "SELECT name, pk FROM pragma_table_info(?1)", [table]) do
      key = row_key(wr, rows)
      names = for [name, _pk] <- rows, do: name

      with {:ok, others?} <- others?(db, table, names, cx) do
        collect(rows, fn [column, _pk] ->
          declared = Enum.find(cx.info.declared, &(&1.table == table and &1.column == column))
          here? = Encoded.here?(table, column)

          own =
            if here?, do: fn _at -> {"", []} end, else: &Encoded.own(names, cx.info[:host], &1)

          with {:ok, plain} <- text_column(db, {table, key}, column, own, cx),
               {:ok, more} <- column(db, {table, column, declared}, own, cx),
               {:ok, left} <- others(db, {table, column}, others? and not here?, cx),
               do: {:ok, plain ++ more ++ left}
        end)
      end
    end
  end

  # Whether `table` has a row of another host, asked once: most tables have none, and then no
  # column of them is read a second time.
  defp others?(db, table, names, cx) do
    case Encoded.own(names, cx.info[:host], 1) do
      {"", []} ->
        {:ok, false}

      {_own, host} ->
        sql = "SELECT 1 FROM #{quote_name(table)} WHERE #{@another} LIMIT 1"
        with {:ok, rows} <- query(db, sql, host), do: {:ok, rows != []}
    end
  end

  # The rows of another host that hold an old prefix, by host, as text, as bytes in a BLOB or in
  # base64: left as they are, and listed, so what the move did not change is seen (F-979). A
  # compressed term in such a row is not read.
  defp others(_db, _at, false, _cx), do: {:ok, []}

  defp others(db, {table, column}, true, cx) do
    c = quote_name(column)
    texts = cx.mapping.filter ++ cx.hints.base64
    blobs = Enum.map(cx.hints.bytes, &{:blob, &1})

    held = fn from, n ->
      or_false(Enum.map_join(from..(from + n - 1)//1, " OR ", &"instr(#{c}, ?#{&1}) > 0"))
    end

    sql =
      "SELECT \"host\", count(*) FROM #{quote_name(table)} WHERE #{@another} AND " <>
        "((typeof(#{c}) = 'text' AND (#{held.(2, length(texts))})) OR " <>
        "(typeof(#{c}) = 'blob' AND (#{held.(2 + length(texts), length(blobs))}))) " <>
        "GROUP BY \"host\" ORDER BY \"host\""

    with {:ok, rows} <- query(db, sql, [cx.info.host] ++ texts ++ blobs),
         do: {:ok, for([host, n] <- rows, do: {:other_host, cx.path, table, column, host, n})}
  end

  # A declared column: its values decoded, walked and encoded again (`encoded/4`).
  defp column(db, {table, column, %{} = declared}, own, cx),
    do: encoded(db, {table, column}, declared, own, cx)

  # A column nobody declared: a value holding an old prefix in a form a text search cannot read.
  # A BLOB holding the prefix's bytes, or a TEXT its base64, is counted as found. A BLOB that
  # starts as a compressed term does (131, 80) says nothing by its bytes, and random bytes, a
  # token's hash, start so once in 65,536: it is decoded, and counts only when it is a term
  # with an old path in it (`Encoded.left/2`).
  defp column(db, {table, column, nil}, own, cx) do
    {t, c} = {quote_name(table), quote_name(column)}
    {bytes, base64} = {cx.hints.bytes, cx.hints.base64}
    blob = Enum.map_join(1..length(bytes)//1, " OR ", &"instr(#{c}, ?#{&1}) > 0")
    at = length(bytes)
    text = Enum.map_join(1..length(base64)//1, " OR ", &"instr(#{c}, ?#{at + &1}) > 0")
    in_blob = "typeof(#{c}) = 'blob' AND (#{or_false(blob)})"
    {own_plain, host} = own.(at + length(base64) + 1)
    {own_zipped, ^host} = own.(at + 1)

    plain =
      "SELECT count(*) FROM #{t} WHERE ((#{in_blob}) OR " <>
        "(typeof(#{c}) = 'text' AND (#{or_false(text)})))" <> own_plain

    zipped =
      "SELECT #{c} FROM #{t} WHERE typeof(#{c}) = 'blob' AND substr(#{c}, 1, 2) = x'8350' " <>
        "AND NOT (#{in_blob})" <> own_zipped

    args = Enum.map(bytes, &{:blob, &1})

    with {:ok, [[n]]} <- query(db, plain, args ++ base64 ++ host),
         {:ok, values} <- query(db, zipped, args ++ host) do
      compressed = Enum.count(values, fn [value] -> holds_path?(value, cx.mapping) end)
      {:ok, hidden(cx, table, column, n, compressed)}
    end
  end

  defp holds_path?(value, mapping) do
    case Encoded.decode(:term, value) do
      {:ok, term} -> Encoded.left(term, &count(&1, mapping)) > 0
      :error -> false
    end
  end

  defp or_false(""), do: "0"
  defp or_false(terms), do: terms

  defp hidden(%{info: %{ours: false}} = cx, table, column, n, compressed) do
    if n + compressed > 0, do: [{:foreign, cx.path, table, column, n + compressed}], else: []
  end

  defp hidden(cx, table, column, n, compressed) do
    Enum.reject(
      [
        {:opaque, {:undeclared, cx.path, table, column, n}},
        {:opaque, {:compressed, cx.path, table, column, compressed}}
      ],
      &(elem(elem(&1, 1), 4) == 0)
    )
  end

  # The rows of a declared column a walk must read: those holding an old prefix as bytes or in
  # base64, and a compressed term, whose bytes say nothing; and every row of a column with an
  # owner's function, whose stored offset may point at moved bytes even where no path is left
  # (a run cut after the file was rewritten). The check reads the same rows the rewrite does,
  # so nothing the rewrite refuses is unseen by the check; only the rewrite runs the function.
  # `own` keeps all of it, the function too, to the rows of the move's own host (F-979).
  defp encoded(db, {table, column}, declared, own, cx) do
    c = quote_name(column)
    {extra, owner} = owner(declared, cx.mode)
    also = Enum.map_join(extra, &", #{quote_name(&1)}")
    {where, args} = rows_holding(c, declared, cx.hints)
    {mine, host} = own.(length(args) + 1)
    from = "FROM #{quote_name(table)} WHERE #{c} IS NOT NULL"
    sql = "SELECT rowid, #{c}#{also} #{from}#{where}#{mine}"

    with {:ok, rows} <- query(db, sql, args ++ host) do
      update = "UPDATE #{quote_name(table)} SET #{c} = ?1 WHERE rowid = ?2"
      seen = rows |> Enum.map(&row(&1, declared, owner, cx)) |> Enum.reject(&(&1 == :as_is))

      case for({:opaque, _} = o <- seen, do: o) do
        [] -> written(db, update, seen, declared, cx)
        opaque -> {:ok, opaque}
      end
    end
  end

  defp owner(%{owner: {m, f, extra}}, :rewrite), do: {extra, {m, f}}
  defp owner(_declared, _mode), do: {[], nil}

  defp rows_holding(_c, %{owner: {_m, _f, _extra}}, _hints), do: {"", []}
  defp rows_holding(c, %{codec: codec}, hints), do: rows_holding(c, codec, hints)

  defp rows_holding(_c, :integer, _hints), do: {" AND 0", []}

  defp rows_holding(c, :term, hints) do
    terms = Enum.map_join(1..length(hints.bytes)//1, " OR ", &"instr(#{c}, ?#{&1}) > 0")

    {" AND typeof(#{c}) = 'blob' AND (#{or_false(terms)} OR substr(#{c}, 1, 2) = x'8350')",
     Enum.map(hints.bytes, &{:blob, &1})}
  end

  defp rows_holding(c, :base64_term, hints) do
    terms = Enum.map_join(1..length(hints.base64)//1, " OR ", &"instr(#{c}, ?#{&1}) > 0")
    {" AND typeof(#{c}) = 'text' AND (#{or_false(terms)})", hints.base64}
  end

  # One row: decoded, walked, the owner's function run, and read for an old path left anywhere.
  # A value of a column with an owner's function that does not decode, holds no old prefix as
  # bytes and is no compressed term is left as it is, `:as_is`, in both modes: its owner reads
  # such a value as nothing kept (`Transcripts.Table.load_fold/1` gives a new fold).
  defp row([rowid, value | extra], declared, owner, cx) do
    where = {cx.path, declared.table, declared.column, rowid}

    if broken_alone?(declared, value, cx.hints) do
      :as_is
    else
      read_row(rowid, value, extra, declared, owner, cx, where)
    end
  end

  defp broken_alone?(%{owner: nil}, _value, _hints), do: false

  defp broken_alone?(declared, value, hints) do
    is_binary(value) and Encoded.decode(declared.codec, value) == :error and
      not String.contains?(value, hints.bytes) and not match?(<<131, 80, _::binary>>, value)
  end

  defp read_row(rowid, value, extra, declared, owner, cx, where) do
    with {:ok, term} <- decoded(declared.codec, value, where),
         {:ok, walked} <- walked(term, cx.mapping, where),
         owned = owned(walked, owner, extra),
         :ok <- nothing_left(owned, cx.mapping, where) do
      {rowid, value, term, walked, owned}
    end
  end

  defp decoded(codec, value, where) do
    case Encoded.decode(codec, value) do
      {:ok, term} -> {:ok, term}
      :error -> {:opaque, Tuple.insert_at(where, 0, :undecodable)}
    end
  end

  defp walked(term, mapping, where) do
    case Encoded.walk(term, &replace(&1, mapping)) do
      {:ok, walked} ->
        {:ok, walked}

      {:refused, {:key_clash, key}} ->
        {:opaque, Tuple.insert_at(Tuple.insert_at(where, 0, :key_clash), 5, key)}
    end
  end

  defp owned(term, nil, _extra), do: term
  defp owned(term, {m, f}, extra), do: apply(m, f, [term | extra])

  defp nothing_left(term, mapping, where) do
    if Encoded.left(term, &count(&1, mapping)) == 0,
      do: :ok,
      else: {:opaque, Tuple.insert_at(where, 0, :left)}
  end

  # The rows the walk changed, as `{:sqlite, …}`, and those only the owner's function changed,
  # as `{:owner, …}`; written under `:rewrite`.
  defp written(db, update, seen, declared, cx) do
    paths = for {_, _, term, walked, _} <- seen, walked !== term, do: 1
    owners = for {_, _, term, walked, owned} <- seen, walked === term, owned !== term, do: 1

    changed =
      for {rowid, value, term, _, owned} <- seen,
          owned !== term,
          do: [Encoded.encode(declared.codec, owned, value), rowid]

    result =
      if cx.mode == :rewrite,
        do: collect(changed, &query(db, update, &1)),
        else: {:ok, []}

    with {:ok, _} <- result do
      {:ok,
       Enum.reject(
         [
           {:sqlite, cx.path, declared.table, declared.column, length(paths)},
           {:owner, cx.path, declared.table, declared.column, length(owners)}
         ],
         &(elem(&1, 4) == 0)
       )}
    end
  end

  # How the text pass names a row (F-896): by its rowid, through the first of SQLite's three
  # names for it that no column of the table takes; in a table `WITHOUT ROWID` (`wr`, from
  # `pragma_table_list`), by its primary key, in the key's order. A table whose columns take all
  # three names has no key to name.
  defp row_key(wr, columns) do
    names = for [name, _pk] <- columns, do: String.downcase(name)

    cond do
      wr == 1 ->
        for [name, pk] <- Enum.sort_by(columns, &Enum.at(&1, 1)), pk > 0, do: quote_name(name)

      name = Enum.find(~w(rowid _rowid_ oid), &(&1 not in names)) ->
        [name]

      true ->
        nil
    end
  end

  # A column's text values that hold an old prefix, read a page at a time in the key's order and
  # each changed row written by its key (F-896): no value is held beyond its page, and an update
  # scans no table. A page is read whole, its statement released, before any row of it is
  # written, so no SELECT steps over the table while it changes.
  #
  # Each key value is read with its type and bound back as that type: a blob read back is a
  # binary, which would bind as text, and SQLite holds no text equal to a blob. Each update must
  # change exactly one row, else the file is `{:error, {:row_not_written, table}}`.
  #
  # A row whose key changed in its page may be read again in a later one. It is written once:
  # its value holds no old prefix any more, because the move refuses a new home inside the old
  # one or the old inside the new (`HomeMove.new/1`), so no new path holds an old prefix.
  # `rewrite/5` called alone does not check this. A write the table refuses, as a UNIQUE index
  # refuses a value another row has, is the file's `{:error, reason}`; its transaction is rolled
  # back.
  @page 500

  defp text_column(db, {table, key}, column, own, cx) do
    {t, c} = {quote_name(table), quote_name(column)}
    olds = cx.mapping.filter

    any =
      olds
      |> Enum.with_index(1)
      |> Enum.map_join(" OR ", fn {_, i} -> "instr(#{c}, ?#{i}) > 0" end)

    {mine, host} = own.(length(olds) + 1)
    holding = "typeof(#{c}) = 'text' AND (#{or_false(any)})" <> mine
    olds = olds ++ host

    case key do
      nil ->
        with {:ok, [[0]]} <- query(db, "SELECT count(*) FROM #{t} WHERE #{holding}", olds),
             do: {:ok, []},
             else: (
               {:ok, _} -> {:error, {:no_row_key, table}}
               error -> error
             )

      key ->
        q = %{name: table, table: t, column: c, holding: holding, olds: olds, key: key}

        with {:ok, rows} <- text_pages(db, q, nil, 0, cx) do
          {:ok, if(rows > 0, do: [{:sqlite, cx.path, table, column, rows}], else: [])}
        end
    end
  end

  defp text_pages(db, q, last, changed, cx) do
    {sql, args} = text_page(q, last)

    with {:ok, rows} <- query(db, sql, args) do
      k = length(q.key)
      keys = for row <- rows, do: typed(Enum.take(row, 2 * k))

      writes =
        for {row, at} <- Enum.zip(rows, keys),
            value = List.last(row),
            new = replace(value, cx.mapping),
            new != value,
            do: [new | at]

      written =
        if cx.mode == :rewrite,
          do: collect(writes, &write_row(db, q, &1)),
          else: {:ok, []}

      with {:ok, _} <- written do
        if length(rows) < @page,
          do: {:ok, changed + length(writes)},
          else: text_pages(db, q, List.last(keys), changed + length(writes), cx)
      end
    end
  end

  # `[value, type, value, type, ...]` as values to bind: a blob as `{:blob, value}`.
  defp typed(pairs) do
    for [value, type] <- Enum.chunk_every(pairs, 2),
        do: if(type == "blob", do: {:blob, value}, else: value)
  end

  defp write_row(db, q, args) do
    with {:ok, _} <- query(db, text_update(q), args) do
      case Sqlite3.changes(db) do
        {:ok, 1} -> {:ok, []}
        {:ok, _} -> {:error, {:row_not_written, q.name}}
        error -> error
      end
    end
  end

  defp text_page(q, last) do
    keys = Enum.join(q.key, ", ")
    read = Enum.map_join(q.key, ", ", &"#{&1}, typeof(#{&1})")
    select = "SELECT #{read}, #{q.column} FROM #{q.table} WHERE "
    tail = " ORDER BY #{keys} LIMIT #{@page}"

    case last do
      nil ->
        {select <> q.holding <> tail, q.olds}

      last ->
        n = length(q.olds)
        after_last = Enum.map_join(1..length(last), ", ", &"?#{n + &1}")
        {select <> "(#{keys}) > (#{after_last}) AND " <> q.holding <> tail, q.olds ++ last}
    end
  end

  defp text_update(q) do
    at = Enum.map_join(2..(length(q.key) + 1), ", ", &"?#{&1}")
    "UPDATE #{q.table} SET #{q.column} = ?1 WHERE (#{Enum.join(q.key, ", ")}) = (#{at})"
  end

  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, found} -> {:cont, {:ok, acc ++ found}}
        error -> {:halt, error}
      end
    end)
  end

  defp quote_name(name), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")

  defp query(db, sql, args) do
    with {:ok, stmt} <- Sqlite3.prepare(db, sql) do
      try do
        with :ok <- Sqlite3.bind(stmt, args), do: Sqlite3.fetch_all(db, stmt)
      after
        Sqlite3.release(db, stmt)
      end
    end
  end

  @doc """
  The project folders of every Claude Code config folder under `roots` (one that holds a
  `.claude.json`) whose name is exactly the encoding (`encode/1`) of a folder in the trees at its
  old place, as `{:folder, path, new_path}`, `new_path` named by that folder's new place. A
  folder's old place is its own path before the move, and its path mapped back after it. A name
  is never matched by its beginning alone: `/o-x` and `/o/x` encode alike, and only a folder
  that is there decides.
  """
  @spec folders([String.t()], mapping) :: [{:folder, String.t(), String.t()}]
  def folders(roots, mapping), do: named(project_folders(roots), encodings(roots, mapping))

  defp named(projects, names) do
    for projects <- projects,
        name <- Enum.sort(File.ls!(projects)),
        {:ok, new} <- [Map.fetch(names, name)],
        new != name,
        do: {:folder, Path.join(projects, name), Path.join(projects, new)}
  end

  @doc """
  Each Claude Code project folder `folders/2` renames, or renamed, as its full path at its old
  place and at its new, `{old, new}`, the pairs the rewrite adds to `mapping`: a stored
  transcript path names its project folder, an encoding and not a path (F-601's new-1, F-817).
  The folders are read as they are, under either name, so a run cut after the renames finds
  the same pairs.
  """
  @spec folder_pairs([String.t()], mapping) :: mapping
  def folder_pairs(roots, mapping),
    do: pairs(project_folders(roots), mapping, encodings(roots, mapping))

  defp pairs(projects, mapping, names),
    do: folder_pairs_of(for(p <- projects, do: {p, File.ls!(p)}), mapping, names)

  # The `projects` folder of each Claude Code config folder under `roots`, found by a walk.
  defp project_folders(roots) do
    for root <- roots,
        dir <- config_dirs(root),
        projects = Path.join(dir, "projects"),
        File.dir?(projects),
        do: projects
  end

  # Those given as `projects:` that are folders now, else those a walk finds.
  defp projects(roots, opts) do
    case Keyword.fetch(opts, :projects) do
      {:ok, given} -> Enum.filter(given, &File.dir?/1)
      :error -> project_folders(roots)
    end
  end

  @doc """
  `folder_pairs/2` from lists read elsewhere, as the prepare (F-912) reads them from a live tree
  with `find`: `projects`, each config folder's `projects` folder with the names in it, and
  `names`, `folder_names_of/2`'s answer.
  """
  @spec folder_pairs_of([{String.t(), [String.t()]}], mapping, %{String.t() => String.t()}) ::
          mapping
  def folder_pairs_of(projects, mapping, names) do
    olds = Map.new(names, fn {old, new} -> {new, old} end)
    back = compile(longest_first(for {old, new} <- mapping, do: {new, old}))
    forth = compile(mapping)

    for {projects, entries} <- projects,
        name <- Enum.sort(entries),
        {old, new} <- renamed(name, names, olds),
        at = replace(projects, back),
        uniq: true,
        do: {Path.join(at, old), Path.join(replace(at, forth), new)}
  end

  defp renamed(name, names, olds) do
    case {Map.fetch(names, name), Map.fetch(olds, name)} do
      {{:ok, new}, _} when new != name -> [{name, new}]
      {_, {:ok, old}} when old != name -> [{old, name}]
      _ -> []
    end
  end

  @doc """
  The project folders' names: each folder under `roots` at its old place, encoded (`encode/1`),
  to the encoding of its new place, for each that differs. The prepare (F-912) reads them from
  the old trees, where they are before the move, and passes them to `rewrite/5` as `names:`.
  """
  @spec folder_names([String.t()], mapping) :: %{String.t() => String.t()}
  def folder_names(roots, mapping), do: encodings(roots, mapping)

  defp encodings(roots, mapping), do: folder_names_of(Enum.flat_map(roots, &dirs/1), mapping)

  @doc """
  `folder_names/2` from a list of folders read elsewhere, in the walk's order, as the prepare
  (F-912) reads them from a live tree with `find`.
  """
  @spec folder_names_of([String.t()], mapping) :: %{String.t() => String.t()}
  def folder_names_of(dirs, mapping) do
    back = compile(longest_first(for {old, new} <- mapping, do: {new, old}))
    forth = compile(mapping)

    for dir <- dirs,
        old <- Enum.uniq([dir, replace(dir, back)]),
        new = replace(old, forth),
        new != old,
        into: %{},
        do: {encode(old), encode(new)}
  end

  @doc """
  The project folder names that two or more folders of `dirs` encode to (`encode/1`) while
  their new places encode apart, for each name in `present`, the names of the project folders
  in the moved accounts: `[{name, paths}]`, each path at its old place, sorted, at most 100
  names. The move cannot tell which folder such a project folder belongs to. Two paths with
  one encoded name whose new places encode alike too, as `a_b` beside `a-b` in one folder, are
  harmless: the folder maps the same either way. A person removes or renames one of the
  folders, and the move then reads one.

      iex> mapping = [{"/h/old", "/h/new"}, {"/h/old/checkouts", "/h/new/projects"}]
      iex> dirs = ["/h/old/checkouts/x", "/h/old/checkouts-x", "/h/old/a_b", "/h/old/a-b"]
      iex> present = MapSet.new(["-h-old-checkouts-x", "-h-old-a-b"])
      iex> CodingAgentFramework.HomeMove.Files.ambiguous_folders(dirs, mapping, present)
      [{"-h-old-checkouts-x", ["/h/old/checkouts-x", "/h/old/checkouts/x"]}]
  """
  @spec ambiguous_folders([String.t()], mapping, MapSet.t()) :: [{String.t(), [String.t()]}]
  def ambiguous_folders(dirs, mapping, present) do
    back = compile(longest_first(for {old, new} <- mapping, do: {new, old}))
    forth = compile(longest_first(mapping))

    for dir <- dirs,
        old = replace(dir, back),
        name = encode(old),
        MapSet.member?(present, name),
        uniq: true do
      {name, old, encode(replace(old, forth))}
    end
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.filter(fn {_, all} -> length(Enum.uniq_by(all, &elem(&1, 2))) > 1 end)
    |> Enum.map(fn {name, all} -> {name, all |> Enum.map(&elem(&1, 1)) |> Enum.sort()} end)
    |> Enum.sort()
    |> Enum.take(100)
  end

  defp dirs(root) do
    root
    |> walk([], fn path, stat, acc -> if stat.type == :directory, do: [path | acc], else: acc end)
    |> Enum.reverse()
  end

  defp config_dirs(root) do
    root
    |> walk([], fn path, stat, acc ->
      if stat.type == :regular and Path.basename(path) == ".claude.json",
        do: [Path.dirname(path) | acc],
        else: acc
    end)
    |> Enum.reverse()
  end

  @doc """
  Renames each project folder `folders/2` finds. Answers `{:ok, renamed}` or `{:refused,
  {:target_exists, path}}` when a new name is already a folder's, having renamed those before.
  """
  @spec rename_folders([String.t()], mapping, %{String.t() => String.t()} | nil) ::
          {:ok, [found]} | {:refused, term}
  def rename_folders(roots, mapping, names \\ nil) do
    renamed_folders(project_folders(roots), names || encodings(roots, mapping))
  end

  defp renamed_folders(projects, names) do
    projects
    |> named(names)
    |> Enum.reduce_while({:ok, []}, fn {:folder, from, to} = found, {:ok, acc} ->
      if exists?(to) do
        {:halt, {:refused, {:target_exists, to}}}
      else
        File.rename!(from, to)
        {:cont, {:ok, acc ++ [found]}}
      end
    end)
  end

  @doc "Whether `path` is there, a link counted as itself."
  @spec exists?(String.t()) :: boolean
  def exists?(path), do: match?({:ok, _}, File.lstat(path))

  @doc """
  Moves `source` to `target`, idempotent, so a run that died is started again on it:

    * `source` there, `target` not: a rename, `{:ok, :renamed}`; across filesystems a copy
      with the `cp` and `sync` programs at `cp` and `sync` (`copy/4`), `{:ok, {:copied, way},
      print}`;
    * `source` gone, `target` there: an earlier run renamed it, `{:ok, :moved_before}`;
    * both there: an earlier run copied it, `{:ok, :copied_before, print}` when the two compare
      equal (`digest/1`), else `{:refused, {:copy_differs, target}}`;
    * neither: `{:refused, {:missing, source}}`.

  `print` is `fingerprint/1` of `source` as it was copied, for the remove to compare again.
  """
  @spec move(String.t(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, :renamed | :moved_before}
          | {:ok, {:copied, way} | :copied_before, String.t()}
          | {:refused, term}
          | {:unknown, term}
  def move(source, target, cp, sync, opts \\ []) do
    case {exists?(source), exists?(target)} do
      {true, false} ->
        case File.rename(source, target) do
          :ok ->
            {:ok, :renamed}

          {:error, :exdev} ->
            copy(source, target, cp, sync, opts)

          {:error, reason} ->
            raise File.RenameError,
              reason: reason,
              action: "rename",
              source: source,
              destination: target
        end

      {false, true} ->
        {:ok, :moved_before}

      {true, true} ->
        digest = digest(source, opts)

        if digest == digest(target, opts),
          do: {:ok, :copied_before, print(digest)},
          else: {:refused, {:copy_differs, target}}

      {false, false} ->
        {:refused, {:missing, source}}
    end
  end

  @doc """
  Copies `source` to `target` across filesystems: into `<target>.caf-move-partial` (a partial
  copy an earlier run left removed first), compared with `source` (`digest/1`), made durable,
  then renamed to `target`. A rename can last through a power loss while the bytes do not, so the
  copy is synced before its rename (F-896), and a tree at its new name is always whole: one
  `sync -f` of the target's filesystem on Linux, each file and directory synced elsewhere
  (`syncs/0`). A sync that fails answers `{:unknown, {:sync, status, output}}`, with nothing
  at `target`. Each directory and file keeps its mode, masked with `0o777`, and each link its
  target. A socket, a pipe, a device or a mount point is not copied: the tree makes its sockets
  anew.

  **The way** is `clone_probe/3`'s, chosen once before the first file. `:clone` copies a
  directory's files with one `cp --reflink=always -t dir -- files...` per 100 KB of their paths,
  which shares the files' blocks and takes no space; `:bytes` copies each file's bytes. A clone
  that fails is refused with its file named, `{:refused, {:clone_failed, path, output}}`, and
  never becomes a byte copy partway. Its file is the first of its `cp` whose copy is missing or
  of another size, or its directory when none is; nothing of that directory is left copied.
  Either way keeps each file's and directory's modification time, as a rename does; a link's is
  not kept. Answers `{:ok, {:copied, way}, print}`, or `{:refused, {:copy_differs, partial}}`.
  """
  @spec copy(String.t(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, {:copied, way}, String.t()} | {:refused, term} | {:unknown, term}
  def copy(source, target, cp, sync, opts \\ []) do
    partial = target <> @partial
    File.rm_rf!(partial)
    way = clone_probe(source, target, cp)

    with :ok <-
           copy_entry(source, partial, device(File.lstat!(source)), {way, cp, opts[:progress]}) do
      digest = digest(source, opts)

      if digest == digest(partial, opts) do
        with :ok <- durable(partial, sync, syncs()) do
          File.rename!(partial, target)
          {:ok, {:copied, way}, print(digest)}
        end
      else
        {:refused, {:copy_differs, partial}}
      end
    end
  end

  @typedoc "How `copy/4` copies a file: by a clone of its blocks, or by its bytes."
  @type way :: :clone | :bytes

  @doc """
  How `copy/4` copies `source` to `target`: `:clone` when the `cp` program at `cp` clones one
  regular file of `source` beside `target` (as `<target>.caf-move-probe`, removed after) with
  `--reflink=always`, else `:bytes`. A clone works within one btrfs or XFS filesystem, across
  its subvolumes and mounts, so the probe tests the very pair the copy uses. A `source` with no
  regular file answers `:bytes`: there is nothing to clone.

  `--reflink=always` is GNU `cp`'s, on Linux and macOS alike. macOS's own `cp` refuses the
  flag, so the probe answers `:bytes` there. Its `-c` is not used: it falls back to a byte copy
  without saying so.
  """
  @spec clone_probe(String.t(), String.t(), String.t()) :: way
  def clone_probe(source, target, cp) do
    stat = File.lstat!(source)

    case first_file(source, stat, device(stat)) do
      nil ->
        :bytes

      file ->
        probe = target <> ".caf-move-probe"
        File.rm_rf!(probe)

        {_, status} =
          System.cmd(cp, ["--reflink=always", "--preserve=timestamps", "--", file, probe],
            stderr_to_stdout: true
          )

        File.rm_rf!(probe)
        if status == 0, do: :clone, else: :bytes
    end
  end

  defp first_file(path, %File.Stat{type: :regular}, _device), do: path

  defp first_file(path, %File.Stat{type: :directory} = stat, device) do
    if device(stat) == device do
      path
      |> File.ls!()
      |> Enum.sort()
      |> Enum.find_value(fn name ->
        child = Path.join(path, name)
        first_file(child, File.lstat!(child), device)
      end)
    end
  end

  defp first_file(_path, _stat, _device), do: nil

  # A copy keeps each file's and directory's modification time, as a rename does (F-896): git
  # and rsync take a file whose size and time changed as one to read again. Erlang's file API
  # keeps the seconds. A link keeps none: setting it would follow it. The time is set after the
  # mode, because Erlang's chmod sets it to now, also after a `cp` that kept it.
  defp kept_as(target, stat) do
    File.chmod!(target, stat.mode &&& 0o777)
    File.touch!(target, stat.mtime)
  end

  defp copy_entry(source, target, device, how) do
    stat = File.lstat!(source)
    if device(stat) == device, do: copy_kind(source, target, stat, device, how), else: :ok
  end

  defp copy_kind(source, target, stat, device, how) do
    case stat.type do
      :directory ->
        File.mkdir!(target)

        entries =
          for name <- File.ls!(source),
              path = Path.join(source, name),
              do: {name, path, File.lstat!(path)}

        # Counted as listed, before their copy: a clone copies a folder's files in one `cp`.
        Progress.add(elem(how, 2), :entries, length(entries))

        Progress.add(
          elem(how, 2),
          :bytes,
          Enum.sum(for {_, _, s} <- entries, s.type == :regular, do: s.size)
        )

        result =
          with :ok <- copy_files(entries, source, target, device, how),
               do: copy_rest(entries, target, device, how)

        # A refused batch removed `target`: there is nothing left to chmod. The time is set
        # after the entries, whose making changed it.
        with :ok <- result, do: kept_as(target, stat)

      :regular ->
        with :ok <- copy_file(source, target, how), do: kept_as(target, stat)

      :symlink ->
        File.ln_s!(File.read_link!(source), target)

      _other ->
        :ok
    end
  end

  # A directory's regular files on the copy's device. By clone, one `cp` takes many of them
  # (F-896): a process per file cost 3.4 ms, the clone itself next to nothing.
  defp copy_files(entries, source, target, device, {:clone, cp, _meter}) do
    files =
      for {_name, path, %File.Stat{type: :regular} = stat} <- entries,
          device(stat) == device,
          do: {path, stat}

    files
    |> batches()
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case clone_batch(batch, source, target, cp) do
        :ok -> {:cont, :ok}
        refused -> {:halt, refused}
      end
    end)
  end

  defp copy_files(_entries, _source, _target, _device, {:bytes, _cp, _meter}), do: :ok

  # The rest of a directory: by clone, what `copy_files/5` did not take; by bytes, everything.
  defp copy_rest(entries, target, device, how) do
    Enum.reduce_while(entries, :ok, fn {name, path, stat}, :ok ->
      if match?({:clone, _, _}, how) and stat.type == :regular do
        {:cont, :ok}
      else
        case copy_entry(path, Path.join(target, name), device, how) do
          :ok -> {:cont, :ok}
          refused -> {:halt, refused}
        end
      end
    end)
  end

  # Far under Linux's 2 MB for arguments and environment together.
  @batch_bytes 100_000

  @doc """
  `files`, `[{path, any}]`, cut in order into batches whose paths take at most 100 KB of a
  program's arguments, one `cp` each.

      iex> CodingAgentFramework.HomeMove.Files.batches([{"/a", 1}, {"/b", 2}])
      [[{"/a", 1}, {"/b", 2}]]
  """
  @spec batches([{String.t(), term}]) :: [[{String.t(), term}]]
  def batches(files) do
    files
    |> Enum.chunk_while(
      {[], 0},
      fn {path, _} = file, {batch, bytes} ->
        size = byte_size(path) + 1

        if batch != [] and bytes + size > @batch_bytes,
          do: {:cont, Enum.reverse(batch), {[file], size}},
          else: {:cont, {[file | batch], bytes + size}}
      end,
      fn
        {[], _} -> {:cont, {[], 0}}
        {batch, _} -> {:cont, Enum.reverse(batch), {[], 0}}
      end
    )
  end

  # The names come after `--`, so a name that starts with `-` is a name. A failed `cp` leaves
  # nothing of the directory: its copy is removed, and the refusal names the first file of the
  # batch whose copy is missing or of another size, or the directory when every copy looks whole.
  defp clone_batch(batch, source, target, cp) do
    args = [
      "--reflink=always",
      "--preserve=timestamps",
      "-t",
      target,
      "--" | Enum.map(batch, &elem(&1, 0))
    ]

    case System.cmd(cp, args, stderr_to_stdout: true) do
      {_, 0} ->
        for {path, stat} <- batch,
            do: kept_as(Path.join(target, Path.basename(path)), stat)

        :ok

      {output, _} ->
        failed = Enum.find_value(batch, source, &unmatched(&1, target))
        File.rm_rf!(target)
        {:refused, {:clone_failed, failed, output}}
    end
  end

  defp unmatched({path, stat}, target) do
    case File.lstat(Path.join(target, Path.basename(path))) do
      {:ok, %File.Stat{type: :regular, size: size}} when size == stat.size -> nil
      _ -> path
    end
  end

  defp copy_file(source, target, {:bytes, _cp, _meter}), do: File.copy!(source, target) && :ok

  # A regular file copied alone: a root that is a file, not a directory.
  defp copy_file(source, target, {:clone, cp, _meter}) do
    case System.cmd(cp, ["--reflink=always", "--preserve=timestamps", "--", source, target],
           stderr_to_stdout: true
         ) do
      {_, 0} -> :ok
      {output, _} -> {:refused, {:clone_failed, source, output}}
    end
  end

  @doc """
  A tree's contents, to compare a copy with its source: each directory, file and link by its
  path inside the tree, with its type, its mode (masked with `0o777`, as a copy keeps it), and a
  file's SHA-256 or a link's target. It walks everything on the root's device, `.git/objects`
  included. Option: `progress`, a `Progress` meter, counts the entries.
  """
  @spec digest(String.t(), keyword) :: %{String.t() => tuple}
  def digest(root, opts \\ []) do
    walk(
      root,
      %{},
      fn path, stat, acc ->
        key = Path.relative_to(path, root)

        case stat.type do
          :directory -> Map.put(acc, key, {:directory, stat.mode &&& 0o777})
          :regular -> Map.put(acc, key, {:regular, stat.mode &&& 0o777, hash(path)})
          :symlink -> Map.put(acc, key, {:symlink, File.read_link!(path)})
          _other -> acc
        end
      end,
      objects: true,
      progress: Keyword.get(opts, :progress)
    )
  end

  @doc """
  Deletes the tree at `root` by GNU `find` at `find`, with `-xdev -delete`: it never enters an
  entry on another device than `root` (a mount point, a btrfs subvolume), so it never deletes
  what a copy did not copy, even one mounted after a look before. Such an entry, and the
  directories above it, are left; `find` then fails, and answers `{:unknown, {:find, status,
  output}}`, as any other failure does. Answers `:ok` once all of it is deleted.
  """
  @spec remove(String.t(), String.t()) :: :ok | {:unknown, {:find, pos_integer, String.t()}}
  def remove(root, find) do
    case System.cmd(find, [root, "-xdev", "-delete"], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {output, status} -> {:unknown, {:find, status, output}}
    end
  end

  @doc "A short text for a tree's `digest/1`, to keep in the journal and compare later."
  @spec fingerprint(String.t(), keyword) :: String.t()
  def fingerprint(root, opts \\ []), do: print(digest(root, opts))

  defp print(digest) do
    digest
    |> Enum.sort()
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp hash(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
  end

  @doc """
  Gives every entry under `root` (`.git/objects` included) to `uid` and `gid`, with the mode
  F-467's workstation role wants (`role_mode/2`). Options: `chown`, the `chown` program's path,
  for the links; `group_read` (`true` unless given).

  It never reaches through a link. A link is given with `chown -h`, which changes the link
  alone. A regular file another name links to is left alone and listed, `{:hardlinked, path}`,
  as that name may lie outside the tree. Each entry's device and inode are read again just
  before its chown and chmod; one that changed since the walk read it is left alone and listed,
  `{:changed, path}`. Answers `{:ok, %{owned: n, links: n, skipped: list}}` or `{:unknown,
  {:chown, status, output}}`.
  """
  @spec own(String.t(), non_neg_integer, non_neg_integer, keyword) ::
          {:ok, %{owned: non_neg_integer, links: non_neg_integer, skipped: list}}
          | {:unknown, term}
  def own(root, uid, gid, opts) do
    group_read = Keyword.get(opts, :group_read, true)

    {owned, links, skipped} =
      walk(
        root,
        {0, [], []},
        fn path, stat, {n, links, skipped} ->
          cond do
            stat.type == :symlink ->
              {n, [path | links], skipped}

            stat.type == :regular and stat.links > 1 ->
              {n, links, [{:hardlinked, path} | skipped]}

            not same?(path, stat) ->
              {n, links, [{:changed, path} | skipped]}

            true ->
              # One write, with the entry's own times: Erlang's chown, chgrp and chmod each set
              # the modification time to now (F-896). The seconds are kept, not the nanoseconds.
              mode = role_mode(stat, group_read)
              File.write_stat!(path, %{stat | uid: uid, gid: gid, mode: mode})
              {n + 1, links, skipped}
          end
        end,
        objects: true,
        progress: Keyword.get(opts, :progress)
      )

    with :ok <- chown_links(Keyword.fetch!(opts, :chown), Enum.reverse(links), uid, gid) do
      {:ok, %{owned: owned, links: length(links), skipped: Enum.reverse(skipped)}}
    end
  end

  defp same?(path, stat) do
    case File.lstat(path) do
      {:ok, now} ->
        now.type == stat.type and now.inode == stat.inode and device(now) == device(stat)

      {:error, _} ->
        false
    end
  end

  defp chown_links(chown, links, uid, gid) do
    links
    |> Enum.chunk_every(200)
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case System.cmd(chown, ["-h", "#{uid}:#{gid}", "--" | batch], stderr_to_stdout: true) do
        {_, 0} -> {:cont, :ok}
        {out, status} -> {:halt, {:unknown, {:chown, status, out}}}
      end
    end)
  end

  @doc """
  The mode `own/4` gives an entry: the owner's bits; with `group_read`, the group's read, and
  the group's search for a directory or a file anyone may run; nothing for others, and no
  setuid, setgid or sticky bit.

      iex> CodingAgentFramework.HomeMove.Files.role_mode(%File.Stat{type: :regular, mode: 0o104664})
      0o640
      iex> CodingAgentFramework.HomeMove.Files.role_mode(%File.Stat{type: :directory, mode: 0o40777})
      0o750
      iex> CodingAgentFramework.HomeMove.Files.role_mode(%File.Stat{type: :directory, mode: 0o40755}, false)
      0o700
  """
  @spec role_mode(File.Stat.t(), boolean) :: non_neg_integer
  def role_mode(%File.Stat{type: type, mode: mode}, group_read \\ true) do
    search = if type == :directory or (mode &&& 0o111) != 0, do: 0o010, else: 0
    if group_read, do: (mode &&& 0o700) ||| 0o040 ||| search, else: mode &&& 0o700
  end

  @doc "How many entries under `root`, links and `.git/objects` included."
  @spec entries(String.t()) :: non_neg_integer
  def entries(root), do: walk(root, 0, fn _path, _stat, n -> n + 1 end, objects: true)

  @doc """
  Syncs each directory in `dirs` with the `sync` program at `sync`, so the renames and the
  files made in them last through a crash of the host. Answers `:ok` or `{:unknown, {:sync,
  status, output}}`.
  """
  @spec sync_dirs(String.t(), [String.t()]) :: :ok | {:unknown, term}
  def sync_dirs(sync, dirs) do
    dirs
    |> Enum.uniq()
    |> Enum.filter(&File.dir?/1)
    |> Enum.chunk_every(200)
    |> Enum.reduce_while(:ok, fn batch, :ok ->
      case System.cmd(sync, ["--" | batch], stderr_to_stdout: true) do
        {_, 0} -> {:cont, :ok}
        {out, status} -> {:halt, {:unknown, {:sync, status, out}}}
      end
    end)
  end

  @typedoc "How a write is made durable: one sync per filesystem, or one per file."
  @type syncs :: :filesystem | :file

  @doc """
  How this host makes a write durable. Linux's `sync -f` (`syncfs`) returns once the
  filesystem's writes are on the disk, so one call covers every file written there:
  `:filesystem`. Elsewhere, as on macOS, a whole sync may return before the writes are done,
  so each file is synced: `:file`.
  """
  @spec syncs() :: syncs
  def syncs, do: if(match?({:unix, :linux}, :os.type()), do: :filesystem, else: :file)

  @doc """
  Syncs the filesystem of each path in `paths` once, with `sync -f` at `sync`: one call for
  all, each filesystem named by one path on it. A path not there (`:enoent`) is passed over;
  a path that cannot be read otherwise is never taken as synced. Answers `:ok`, `{:unknown,
  {:sync, path, reason}}` for that path, or `{:unknown, {:sync, status, output}}`.
  """
  @spec sync_filesystems(String.t(), [String.t()]) :: :ok | {:unknown, term}
  def sync_filesystems(sync, paths) do
    on =
      Enum.reduce_while(Enum.uniq(paths), %{}, fn path, on ->
        case File.lstat(path) do
          {:ok, stat} -> {:cont, Map.put_new(on, device(stat), path)}
          {:error, :enoent} -> {:cont, on}
          {:error, reason} -> {:halt, {:unknown, {:sync, path, reason}}}
        end
      end)

    case on do
      {:unknown, _} = unknown ->
        unknown

      on when on == %{} ->
        :ok

      on ->
        reps = Map.values(on)

        case System.cmd(sync, ["-f", "--" | reps], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {out, status} -> {:unknown, {:sync, status, out}}
        end
    end
  end

  # The copy's parent folder names the target's filesystem: the copy itself may be a link,
  # which `sync` would follow, to nothing or to another filesystem. The walk reads each entry
  # by `lstat`, so a link inside is never followed either.
  defp durable(tree, sync, :filesystem), do: sync_filesystems(sync, [Path.dirname(tree)])

  defp durable(tree, sync, :file) do
    {files, dirs} =
      walk(tree, {[], []}, fn path, stat, {files, dirs} ->
        case stat.type do
          :regular -> {[path | files], dirs}
          :directory -> {files, [path | dirs]}
          _ -> {files, dirs}
        end
      end)

    Enum.each(files, &file_synced/1)
    sync_dirs(sync, [Path.dirname(tree) | dirs])
  end

  defp file_synced(path) do
    {:ok, io} = :file.open(path, [:read, :raw, :binary])

    try do
      :ok = :file.sync(io)
    after
      :file.close(io)
    end
  end

  @doc """
  The binary files under `roots` that hold an old prefix of `mapping` as bytes, which the move
  neither rewrites nor verifies (F-601): a compiled build's files and manifests, or a native
  library. Grouped by the nearest folder named `_build` or `deps`, as `{:binary, folder, n}`
  with how many of its files hold one (rebuilt by `mix deps.get` and `mix compile --force`);
  any other is `{:binary, path, 1}`. `skip` names paths not read. Reads each file a megabyte at
  a time and stops at the first prefix found; `.git/objects` is not read.

      CodingAgentFramework.HomeMove.Files.binaries(["/var/lib/caf/agents"], mapping)
      #=> [{:binary, "/var/lib/caf/agents/projects/app/_build", 412}]
  """
  @spec binaries([String.t()], mapping, [String.t()]) :: [{:binary, String.t(), pos_integer}]
  def binaries(roots, mapping, skip \\ []) do
    binaries = binary_pattern(mapping)

    found =
      for root <- roots, reduce: [] do
        acc -> walk(root, acc, &binary_of(&1, &2, &3, binaries), skip: skip)
      end

    grouped(Enum.reverse(found))
  end

  defp binary_pattern(mapping) do
    compiled = compile(mapping)
    {compiled, compiled.olds |> Enum.map(&byte_size/1) |> Enum.max(fn -> 0 end)}
  end

  # Each binary file that holds an old prefix, as `{:binary_file, path}`, counted by the build
  # folder it lies in.
  defp grouped(found) do
    found
    |> Enum.map(fn {:binary_file, path} -> path end)
    |> Enum.group_by(&build_folder/1)
    |> Enum.map(fn {folder, paths} -> {:binary, folder, length(paths)} end)
    |> Enum.sort()
  end

  # A match may cross a megabyte's end: each read keeps the last bytes before it, as many as the
  # longest prefix and its two boundary bytes.
  defp bytes_hold?(path, pattern, longest) do
    File.open!(path, [:read, :binary], fn io -> bytes_hold?(io, pattern, longest + 2, "") end)
  end

  defp bytes_hold?(io, pattern, keep, carry) do
    case IO.binread(io, @chunk) do
      data when is_binary(data) ->
        buffer = carry <> data

        held?(buffer, pattern) or bytes_hold?(io, pattern, keep, tail(buffer, keep))

      :eof ->
        false

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: inspect(io)
    end
  end

  defp tail(buffer, keep) when byte_size(buffer) <= keep, do: buffer
  defp tail(buffer, keep), do: binary_part(buffer, byte_size(buffer) - keep, keep)

  defp build_folder(path) do
    parts = Path.split(path)

    case Enum.find_index(Enum.reverse(parts), &(&1 in ["_build", "deps"])) do
      nil -> path
      i -> Path.join(Enum.take(parts, length(parts) - i))
    end
  end

  @doc """
  Every entry under `roots` (`.git/objects` included, a link as itself) whose owner is not `uid`
  and `gid`, as `{:not_owned, path, uid, gid}` with the entry's own: what the chown left alone,
  or what was made after it. `skip` names paths not read.
  """
  @spec not_owned([String.t()], non_neg_integer, non_neg_integer, [String.t()]) :: [
          {:not_owned, String.t(), non_neg_integer, non_neg_integer}
        ]
  def not_owned(roots, uid, gid, skip \\ []) do
    for root <- roots,
        found <-
          Enum.reverse(
            walk(
              root,
              [],
              fn path, stat, acc ->
                if stat.uid == uid and stat.gid == gid,
                  do: acc,
                  else: [{:not_owned, path, stat.uid, stat.gid} | acc]
              end,
              objects: true,
              skip: skip
            )
          ),
        do: found
  end

  @doc """
  How many files under `repo`'s `.git/objects` another name links to: a checkout cloned from a
  local path shares its objects so, with a folder the move may not own. `git repack -a -d` gives
  each object one name again.
  """
  @spec linked_objects(String.t()) :: non_neg_integer
  def linked_objects(repo) do
    walk(
      Path.join([repo, ".git", "objects"]),
      0,
      fn _path, stat, n -> if stat.type == :regular and stat.links > 1, do: n + 1, else: n end,
      objects: true
    )
  end

  @doc """
  Every git checkout under `roots` (a directory with a `.git` directory) with the worktrees its
  `.git/worktrees/*/gitdir` names, each worktree's folder.
  """
  @spec checkouts([String.t()]) :: [{String.t(), [String.t()]}]
  def checkouts(roots) do
    for root <- roots,
        repo <- repos(root),
        do: {repo, worktrees(repo)}
  end

  defp repos(root) do
    root
    |> walk([], fn path, stat, acc ->
      if stat.type == :directory and Path.basename(path) == ".git",
        do: [Path.dirname(path) | acc],
        else: acc
    end)
    |> Enum.reverse()
  end

  defp worktrees(repo) do
    dir = Path.join([repo, ".git", "worktrees"])

    if File.dir?(dir) do
      for name <- Enum.sort(File.ls!(dir)),
          {:ok, gitdir} <- [File.read(Path.join([dir, name, "gitdir"]))],
          do: gitdir |> String.trim_trailing("\n") |> Path.dirname()
    else
      []
    end
  end
end
