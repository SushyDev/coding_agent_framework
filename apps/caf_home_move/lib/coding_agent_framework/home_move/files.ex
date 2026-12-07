defmodule CodingAgentFramework.HomeMove.Files do
  @moduledoc """
  The file work of a home's move (`CodingAgentFramework.HomeMove`): walk a tree without following
  a link, move or copy it, find and rewrite the old prefixes in its text files, links and SQLite
  files, rename Claude Code's project folders, and give it to a user. A pure module over the file
  system: it starts no process.

  **A mapping** is a list of `{old, new}` absolute paths, the longest old first, so a path inside
  a more specific old (`<old home>/checkouts`) takes that one's new. An old prefix counts only
  where no letter, digit, `.`, `_` or `-` follows it, so `/a/b` never rewrites `/a/bc`.

  **What is read.** A file whose first bytes are SQLite's header is read through SQL: every text
  value of every column of every table. Any other file is text when it holds no NUL byte and is
  valid UTF-8, and binary otherwise (git's objects, packs and index, compiled code), which is
  neither read nor rewritten. A link's target is read, and never followed. A directory named
  `objects` inside `.git` is not walked: it holds git's compressed objects alone.

  **What is written** is written whole: a text file to `<file>.caf-move-tmp`, synced, its mode
  set, then renamed over the file; a link made anew beside it and renamed over it; a SQLite file
  in one transaction. A run that dies leaves the old file or the new one, and at most a stray
  temporary file, which `remove_strays/1` removes.

      iex> alias CodingAgentFramework.HomeMove.Files
      iex> Files.replace("cd /a/b/x; ls /a/bc", [{"/a/b", "/n"}])
      "cd /n/x; ls /a/bc"
      iex> Files.encode("/home/me/.local/agents")
      "-home-me--local-agents"
  """

  alias Exqlite.Sqlite3

  import Bitwise

  @sqlite "SQLite format 3" <> <<0>>
  @tmp ".caf-move-tmp"
  @partial ".caf-move-partial"

  @type mapping :: [{String.t(), String.t()}]
  @type found ::
          {:text, String.t(), pos_integer}
          | {:link, String.t(), String.t(), String.t()}
          | {:sqlite, String.t(), String.t(), String.t(), pos_integer}
          | {:folder, String.t(), String.t()}

  @doc "The suffix of a text file or link being written whole."
  @spec tmp_suffix() :: String.t()
  def tmp_suffix, do: @tmp

  @doc """
  Each old prefix in `text` replaced by its new, by `mapping`.

      iex> CodingAgentFramework.HomeMove.Files.replace(~s({"/o/x": 1, "/o2": 2}), [{"/o", "/n"}])
      ~s({"/n/x": 1, "/o2": 2})
  """
  @spec replace(String.t(), mapping) :: String.t()
  def replace(text, mapping) do
    news = Map.new(mapping)
    Regex.replace(regex(mapping), text, &Map.fetch!(news, &1))
  end

  @doc "How many old prefixes `text` holds, by `mapping`."
  @spec count(String.t(), mapping) :: non_neg_integer
  def count(text, mapping), do: length(Regex.scan(regex(mapping), text))

  defp regex(mapping) do
    olds = mapping |> Enum.map(&Regex.escape(elem(&1, 0))) |> Enum.join("|")
    Regex.compile!("(?:#{olds})(?![A-Za-z0-9._-])")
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
  last `acc`, or `acc` for a `root` that is not there. `skip` names paths not visited.
  """
  @spec walk(String.t(), acc, (String.t(), File.Stat.t(), acc -> acc), [String.t()]) :: acc
        when acc: term
  def walk(root, acc, fun, skip \\ []) do
    case File.lstat(root) do
      {:ok, stat} -> if root in skip, do: acc, else: entry(root, stat, acc, fun, skip)
      {:error, :enoent} -> acc
      {:error, reason} -> raise File.Error, reason: reason, action: "read", path: root
    end
  end

  defp entry(path, %File.Stat{type: :directory} = stat, acc, fun, skip) do
    acc = fun.(path, stat, acc)

    if Path.basename(path) == "objects" and Path.basename(Path.dirname(path)) == ".git" do
      acc
    else
      path
      |> File.ls!()
      |> Enum.sort()
      |> Enum.reduce(acc, &walk(Path.join(path, &1), &2, fun, skip))
    end
  end

  defp entry(path, stat, acc, fun, _skip), do: fun.(path, stat, acc)

  @doc """
  What `path`, a regular file, is: `:sqlite`, `:text` or `:binary`, from its first 8 KiB; a
  file that passes as text there is read whole by the caller, which checks the rest.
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

  @doc """
  Everything under `roots` that still holds an old prefix of `mapping`: text files (with how
  many), links (with their target and its rewrite), SQLite columns (with how many rows), and
  Claude Code's project folders (with their new name). Changes nothing; `skip` names paths not
  read (the journal). Answers `{:ok, found}` or `{:unknown, {:sqlite, path, reason}}`.
  """
  @spec scan([String.t()], mapping, [String.t()]) ::
          {:ok, [found]} | {:unknown, {:sqlite, String.t(), term}}
  def scan(roots, mapping, skip \\ []), do: over(roots, mapping, skip, :scan)

  @doc """
  Rewrites what `scan/3` finds: each text file and link written whole with every old prefix
  replaced, each SQLite file's values updated in one transaction, and each project folder
  renamed (`rename_folders/2`, first). Answers `{:ok, done}`, `done` as `scan/3`'s, or
  `{:refused, {:target_exists, path}}` for a folder whose new name is taken, or `{:unknown,
  {:sqlite, path, reason}}`.
  """
  @spec rewrite([String.t()], mapping, [String.t()]) ::
          {:ok, [found]} | {:refused, term} | {:unknown, term}
  def rewrite(roots, mapping, skip \\ []) do
    remove_strays(roots)

    with {:ok, folders} <- rename_folders(roots, mapping),
         {:ok, done} <- over(roots, mapping, skip, :rewrite),
         do: {:ok, folders ++ done}
  end

  defp over(roots, mapping, skip, mode) do
    found =
      for root <- roots, reduce: [] do
        acc -> walk(root, acc, &visit(&1, &2, &3, mapping, mode), skip)
      end

    case Enum.find(found, &match?({:unknown, _}, &1)) do
      nil -> {:ok, Enum.reverse(found) ++ folders(roots, mapping)}
      unknown -> unknown
    end
  end

  defp visit(path, %File.Stat{type: :symlink}, acc, mapping, mode) do
    target = File.read_link!(path)

    case replace(target, mapping) do
      ^target ->
        acc

      new ->
        if mode == :rewrite, do: relink(path, new)
        [{:link, path, target, new} | acc]
    end
  end

  defp visit(path, %File.Stat{type: :regular} = stat, acc, mapping, mode) do
    case kind(path) do
      :binary -> acc
      :text -> text(path, stat, acc, mapping, mode)
      :sqlite -> sqlite(path, mapping, mode) ++ acc
    end
  end

  defp visit(_path, _stat, acc, _mapping, _mode), do: acc

  defp text(path, stat, acc, mapping, mode) do
    content = File.read!(path)

    case text?(content) and count(content, mapping) do
      n when is_integer(n) and n > 0 ->
        if mode == :rewrite, do: write_whole(path, replace(content, mapping), stat.mode)
        [{:text, path, n} | acc]

      _ ->
        acc
    end
  end

  defp write_whole(path, content, mode) do
    tmp = path <> @tmp
    File.write!(tmp, content, [:sync])
    File.chmod!(tmp, mode &&& 0o7777)
    File.rename!(tmp, path)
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
          walk(root, acc, fn path, _stat, acc ->
            if String.ends_with?(path, @tmp), do: [path | acc], else: acc
          end)
      end

    Enum.each(strays, &File.rm_rf!/1)
  end

  # Each table's text columns that hold an old prefix, as `{:sqlite, path, table, column,
  # rows}`, rewritten in one transaction under `:rewrite`.
  defp sqlite(path, mapping, mode) do
    open = if mode == :scan, do: :readonly, else: :readwrite

    case Sqlite3.open(path, mode: open) do
      {:ok, db} ->
        try do
          case in_transaction(db, mode, fn -> tables(db, path, mapping, mode) end) do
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
          with :ok <- Sqlite3.execute(db, "COMMIT"), do: {:ok, found}

        error ->
          Sqlite3.execute(db, "ROLLBACK")
          error
      end
    end
  end

  defp tables(db, path, mapping, mode) do
    with {:ok, rows} <- query(db, "SELECT name, sql FROM sqlite_master WHERE type = 'table'", []) do
      virtual = for [name, sql] <- rows, virtual?(sql), do: name

      # A virtual table's own shadow tables are its to write, through it.
      names =
        for [name, _sql] <- rows,
            not String.starts_with?(name, "sqlite_"),
            not Enum.any?(virtual, &String.starts_with?(name, &1 <> "_")),
            do: name

      collect(names, fn table -> columns(db, path, table, mapping, mode) end)
    end
  end

  defp virtual?(sql), do: is_binary(sql) and sql =~ ~r/\A\s*CREATE\s+VIRTUAL/i

  defp columns(db, path, table, mapping, mode) do
    with {:ok, rows} <- query(db, "SELECT name FROM pragma_table_info(?1)", [table]) do
      collect(rows, fn [column] -> column(db, path, table, column, mapping, mode) end)
    end
  end

  defp column(db, path, table, column, mapping, mode) do
    {t, c} = {quote_name(table), quote_name(column)}
    olds = Enum.map(mapping, &elem(&1, 0))

    any =
      olds
      |> Enum.with_index(1)
      |> Enum.map_join(" OR ", fn {_, i} -> "instr(#{c}, ?#{i}) > 0" end)

    sql = "SELECT #{c}, count(*) FROM #{t} WHERE typeof(#{c}) = 'text' AND (#{any}) GROUP BY #{c}"

    with {:ok, values} <- query(db, sql, olds) do
      changed = for [value, n] <- values, replace(value, mapping) != value, do: {value, n}
      update = "UPDATE #{t} SET #{c} = ?1 WHERE #{c} = ?2"

      result =
        if mode == :rewrite,
          do:
            collect(changed, fn {value, _} ->
              query(db, update, [replace(value, mapping), value])
            end),
          else: {:ok, []}

      with {:ok, _} <- result do
        rows = changed |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        {:ok, if(rows > 0, do: [{:sqlite, path, table, column, rows}], else: [])}
      end
    end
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
  `.claude.json`) whose name is an old prefix's encoding (`encode/1`), as `{:folder, path,
  new_path}`.
  """
  @spec folders([String.t()], mapping) :: [{:folder, String.t(), String.t()}]
  def folders(roots, mapping) do
    for root <- roots,
        dir <- config_dirs(root),
        projects = Path.join(dir, "projects"),
        File.dir?(projects),
        name <- Enum.sort(File.ls!(projects)),
        new = renamed(name, mapping),
        new != name,
        do: {:folder, Path.join(projects, name), Path.join(projects, new)}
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

  # Two paths can encode alike (`/a/b-c` and `/a/b/c`); the longest old prefix wins, as in text.
  defp renamed(name, mapping) do
    Enum.find_value(mapping, name, fn {old, new} ->
      prefix = encode(old)

      cond do
        name == prefix ->
          encode(new)

        String.starts_with?(name, prefix <> "-") ->
          encode(new) <> String.replace_prefix(name, prefix, "")

        true ->
          nil
      end
    end)
  end

  @doc """
  Renames each project folder `folders/2` finds. Answers `{:ok, renamed}` or `{:refused,
  {:target_exists, path}}` when a new name is already a folder's, having renamed those before.
  """
  @spec rename_folders([String.t()], mapping) :: {:ok, [found]} | {:refused, term}
  def rename_folders(roots, mapping) do
    roots
    |> folders(mapping)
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
      (`copy/2`), `{:ok, :copied}`;
    * `source` gone, `target` there: an earlier run renamed it, `{:ok, :moved_before}`;
    * both there: an earlier run copied it, `{:ok, :copied_before}` when the two compare equal
      (`digest/1`), else `{:refused, {:copy_differs, target}}`;
    * neither: `{:refused, {:missing, source}}`.
  """
  @spec move(String.t(), String.t()) :: {:ok, atom} | {:refused, term}
  def move(source, target) do
    case {exists?(source), exists?(target)} do
      {true, false} ->
        case File.rename(source, target) do
          :ok ->
            {:ok, :renamed}

          {:error, :exdev} ->
            copy(source, target)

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
        if digest(source) == digest(target),
          do: {:ok, :copied_before},
          else: {:refused, {:copy_differs, target}}

      {false, false} ->
        {:refused, {:missing, source}}
    end
  end

  @doc """
  Copies `source` to `target` across filesystems: into `<target>.caf-move-partial` (a partial
  copy an earlier run left removed first), compared with `source` (`digest/1`), then renamed to
  `target`. Each directory and file keeps its mode, and each link its target. A socket, a pipe
  or a device is not copied: the tree makes its sockets anew. Answers `{:ok, :copied}`, or
  `{:refused, {:copy_differs, partial}}`.
  """
  @spec copy(String.t(), String.t()) :: {:ok, :copied} | {:refused, term}
  def copy(source, target) do
    partial = target <> @partial
    File.rm_rf!(partial)
    copy_entry(source, partial)

    if digest(source) == digest(partial) do
      File.rename!(partial, target)
      {:ok, :copied}
    else
      {:refused, {:copy_differs, partial}}
    end
  end

  defp copy_entry(source, target) do
    stat = File.lstat!(source)

    case stat.type do
      :directory ->
        File.mkdir!(target)

        for name <- File.ls!(source),
            do: copy_entry(Path.join(source, name), Path.join(target, name))

        File.chmod!(target, stat.mode &&& 0o7777)

      :regular ->
        File.copy!(source, target)
        File.chmod!(target, stat.mode &&& 0o7777)

      :symlink ->
        File.ln_s!(File.read_link!(source), target)

      _other ->
        :skipped
    end
  end

  @doc """
  A tree's contents, to compare a copy with its source: each directory, file and link by its
  path inside the tree, with its type, its mode, and a file's SHA-256 or a link's target.
  """
  @spec digest(String.t()) :: %{String.t() => tuple}
  def digest(root) do
    walk(root, %{}, fn path, stat, acc ->
      key = Path.relative_to(path, root)

      case stat.type do
        :directory -> Map.put(acc, key, {:directory, stat.mode &&& 0o7777})
        :regular -> Map.put(acc, key, {:regular, stat.mode &&& 0o7777, hash(path)})
        :symlink -> Map.put(acc, key, {:symlink, File.read_link!(path)})
        _other -> acc
      end
    end)
  end

  defp hash(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
  end

  @doc """
  Gives every entry under `root` but a link to `uid` and `gid`, with the mode F-467's
  workstation role wants: the owner's bits kept, the group's read (and search, for a directory
  or a program), and nothing for others (`chmod -R g+rX,g-w,o-rwx`). A link is left alone: its
  own owner reaches nothing, and a chown through it would reach its target. Answers how many.
  """
  @spec own(String.t(), non_neg_integer, non_neg_integer) :: non_neg_integer
  def own(root, uid, gid) do
    walk(root, 0, fn path, stat, n ->
      if stat.type == :symlink do
        n
      else
        File.chown!(path, uid)
        File.chgrp!(path, gid)
        File.chmod!(path, role_mode(stat))
        n + 1
      end
    end)
  end

  @doc """
  The mode `own/3` gives an entry: the owner's bits, the group's read, and the group's search
  for a directory or a file anyone may run.

      iex> CodingAgentFramework.HomeMove.Files.role_mode(%File.Stat{type: :regular, mode: 0o100664})
      0o640
      iex> CodingAgentFramework.HomeMove.Files.role_mode(%File.Stat{type: :directory, mode: 0o40777})
      0o750
  """
  @spec role_mode(File.Stat.t()) :: non_neg_integer
  def role_mode(%File.Stat{type: type, mode: mode}) do
    search = if type == :directory or (mode &&& 0o111) != 0, do: 0o010, else: 0
    (mode &&& 0o700) ||| 0o040 ||| search
  end

  @doc "How many entries under `root`, links included."
  @spec entries(String.t()) :: non_neg_integer
  def entries(root), do: walk(root, 0, fn _path, _stat, n -> n + 1 end)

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
          do: gitdir |> String.trim() |> Path.dirname()
    else
      []
    end
  end
end
