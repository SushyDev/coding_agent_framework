defmodule CodingAgentFramework.HomeMove.Snapshot do
  @moduledoc """
  Writes a copy of a move's trees that the dry run can read without the live ones (F-602): the
  operator's user takes it, and `CodingAgentFramework.HomeMove.Report` dry-runs the move on it.
  A pure module over the file system: it starts no process.

  **The layout.** Under `out`, tree `i` (the home is 0) sits at `old/<i>`, and its new place is
  `new/<i>`, which the snapshot leaves absent, as the real new places are. The mapping from each
  real old place to its place in the snapshot is in `snapshot.json`, and the report prints it.

  **What is copied** is a positive list; everything else is a placeholder of the same type:

    * `caf.db`, through SQLite's `VACUUM INTO` from a read-only connection: a consistent copy of
      a database another process writes, as the backup API makes;
    * git's `.git` files, and in each `.git` directory and `.git/worktrees/<name>` the `HEAD`,
      `index`, `commondir` and `gitdir` files, and the `[core]` and `[extensions]` sections of
      `config`, so `git ls-files` and `git worktree list` answer as they would at the old place;
    * each other text file as one line per old prefix it holds, and nothing else, so the scan
      counts what it would count there; a binary file is empty;
    * each other SQLite file as tables holding, per column, as many rows naming an old prefix as
      the file has;
    * links with their targets, directories, sockets, and hard links as hard links.

  The home's lock files and `caf.db`'s `-wal`, `-shm` and `-journal` are left out: the copy of
  `caf.db` holds what its log held.

  **A Claude Code config folder** (one holding `.claude.json` or `.credentials.json`) is never
  walked. Its snapshot holds a `.claude.json` with the `projects` keys alone, each with `{}`,
  and an empty folder for each name in `projects/`. No other file or field reaches the snapshot.

  Every real prefix in the copy is then rewritten to its snapshot place (`Files.rewrite/3`), so
  the dry run's mapping finds there what the real one finds at the old places.

  **The manifest**, `manifest.jsonl`, has one line per entry of the trees: its real path, type,
  mode, size, links, a link's target, and what the snapshot made of it (`made`). It holds real
  paths; keep the snapshot outside every repository.
  """

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.{Drain, Files}
  alias Exqlite.Sqlite3

  import Bitwise

  @git_files ~w(HEAD index commondir gitdir)
  @config_sections ~w(core extensions)
  @claude_marks ~w(.claude.json .credentials.json)
  @db_files ~w(-wal -shm -journal)

  @doc """
  Takes the snapshot of `move`'s trees at their old places into `out`, which must be absolute,
  outside every tree, and absent or empty. Answers `{:ok, facts}` (what `snapshot.json` holds), or
  `{:refused, reason}`: `{:out_not_absolute, out}`, `{:out_nests, out, tree}`,
  `{:out_not_empty, out}`; or `{:unknown, {:rewrite, reason}}` when the copy's paths cannot be
  rewritten to the snapshot's places.
  """
  @spec take(HomeMove.t(), String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def take(%HomeMove{} = move, out) do
    with :ok <- usable(out, move) do
      for dir <- ~w(old new links tmp), do: File.mkdir_p!(Path.join(out, dir))
      pairs = pairs(move, out)
      to_snapshot = longest_first(for p <- pairs, do: {p.old, p.snap_old})
      {old_home, _} = move.home
      db = Path.join(old_home, "caf.db")

      state =
        File.open!(Path.join(out, "manifest.jsonl"), [:write, :binary], fn io ->
          state = %{
            io: io,
            out: out,
            mapping: to_snapshot,
            prefix: hd(pairs).snap_old,
            db: db,
            skip: Drain.lock_files(old_home) ++ for(suffix <- @db_files, do: db <> suffix),
            inodes: %{},
            device: nil,
            mounts: [],
            configs: [],
            made: %{}
          }

          for p <- pairs, File.dir?(p.old), reduce: state do
            state -> visit(p.old, p.snap_old, %{state | device: device(p.old)})
          end
        end)

      case Files.rewrite(Enum.map(pairs, & &1.snap_old), to_snapshot) do
        {:ok, _} ->
          File.rm_rf!(Path.join(out, "tmp"))
          facts = facts(move, pairs, state)
          File.write!(Path.join(out, "snapshot.json"), JSON.encode!(facts))
          {:ok, facts}

        other ->
          {:unknown, {:rewrite, other}}
      end
    end
  end

  defp usable(out, move) do
    {old, new} = move.home
    trees = [old, new | Enum.flat_map(move.trees, &Tuple.to_list/1)]
    inside? = fn a, b -> a == b or String.starts_with?(a, b <> "/") end

    cond do
      Path.type(out) != :absolute or Path.expand(out) != out ->
        {:refused, {:out_not_absolute, out}}

      tree = Enum.find(trees, &(inside?.(out, &1) or inside?.(&1, out))) ->
        {:refused, {:out_nests, out, tree}}

      File.exists?(out) and File.ls!(out) != [] ->
        {:refused, {:out_not_empty, out}}

      true ->
        :ok
    end
  end

  @doc "Each tree of `move` with its snapshot places under `out`, the home first."
  @spec pairs(HomeMove.t(), String.t()) :: [map]
  def pairs(%HomeMove{home: home, trees: trees}, out) do
    for {{old, new}, i} <- Enum.with_index([home | trees]) do
      %{
        old: old,
        new: new,
        snap_old: Path.join([out, "old", "#{i}"]),
        snap_new: Path.join([out, "new", "#{i}"])
      }
    end
  end

  @doc false
  def longest_first(mapping), do: Enum.sort_by(mapping, &(-byte_size(elem(&1, 0))))

  defp visit(path, snap, state) do
    case File.lstat(path) do
      {:ok, stat} ->
        cond do
          device(stat) != state.device ->
            note(%{state | mounts: state.mounts ++ [path]}, path, stat, "mount")

          stat.type == :directory ->
            directory(path, snap, stat, state)

          stat.type == :regular and stat.links > 1 ->
            hardlinked(path, snap, stat, state)

          true ->
            note(state, path, stat, make(path, snap, stat, state))
        end

      {:error, reason} ->
        note(state, path, nil, "unreadable", %{error: reason})
    end
  end

  defp directory(path, snap, stat, state) do
    File.mkdir!(snap)

    case File.ls(path) do
      {:ok, names} ->
        if Enum.any?(@claude_marks, &regular?(Path.join(path, &1))) do
          claude_config(path, snap, stat, state)
        else
          state = note(state, path, stat, "directory")

          Enum.reduce(Enum.sort(names), state, fn name, state ->
            child = Path.join(path, name)

            if child in state.skip,
              do: note(state, child, lstat(child), "left_out"),
              else: visit(child, Path.join(snap, name), state)
          end)
        end

      {:error, reason} ->
        note(state, path, stat, "unreadable", %{error: reason})
    end
  end

  # The positive list: the projects' keys and the project folders' names, nothing else.
  defp claude_config(path, snap, stat, state) do
    json = Path.join(path, ".claude.json")

    keys =
      with true <- regular?(json),
           {:ok, text} <- File.read(json),
           {:ok, %{"projects" => %{} = projects}} <- JSON.decode(text) do
        Map.keys(projects)
      else
        _ -> nil
      end

    if keys do
      projects = Map.new(keys, &{&1, %{}})
      File.write!(Path.join(snap, ".claude.json"), JSON.encode!(%{"projects" => projects}))
    end

    projects = Path.join(path, "projects")

    folders =
      if match?({:ok, %File.Stat{type: :directory}}, File.lstat(projects)),
        do: for(name <- File.ls!(projects), File.dir?(Path.join(projects, name)), do: name),
        else: []

    for name <- folders, do: File.mkdir_p!(Path.join([snap, "projects", name]))
    extra = %{project_keys: keys && length(keys), project_folders: length(folders)}
    note(%{state | configs: state.configs ++ [path]}, path, stat, "claude_config", extra)
  end

  # The first name of a hard-linked file is made, and linked from `links/`, so the snapshot's
  # file has more than one link too; each later name of the same inode is a link to it.
  defp hardlinked(path, snap, stat, state) do
    key = {device(stat), stat.inode}

    case state.inodes do
      %{^key => first} ->
        File.ln!(first, snap)
        note(state, path, stat, "hard_link")

      _ ->
        made = make(path, snap, stat, state)
        File.ln!(snap, Path.join([state.out, "links", "#{map_size(state.inodes)}"]))
        note(%{state | inodes: Map.put(state.inodes, key, snap)}, path, stat, made)
    end
  end

  defp make(path, snap, %File.Stat{type: :regular}, state) do
    name = Path.basename(path)
    in_git = path =~ ~r{/\.git/(worktrees/[^/]+/)?[^/]+$}

    cond do
      path == state.db ->
        case backup(path, snap) do
          :ok -> "backup"
          {:error, _} -> "unreadable"
        end

      name == ".git" or (in_git and name in @git_files) ->
        File.copy!(path, snap)
        "copied"

      in_git and name == "config" ->
        File.write!(snap, sections(File.read!(path)))
        "config_sections"

      true ->
        counted(path, snap, state)
    end
  end

  defp make(path, snap, %File.Stat{type: :symlink}, _state) do
    File.ln_s!(File.read_link!(path), snap)
    "link"
  end

  # A socket is made by listening on it; a pipe or a device is not made.
  defp make(_path, snap, %File.Stat{type: :other}, _state) do
    case :gen_tcp.listen(0, ifaddr: {:local, snap}) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        if Files.exists?(snap), do: "socket", else: "not_made"

      {:error, _} ->
        "not_made"
    end
  end

  defp make(_path, _snap, _stat, _state), do: "not_made"

  defp counted(path, snap, state) do
    case Files.kind(path) do
      :sqlite ->
        sqlite(path, snap, state)

      :binary ->
        File.write!(snap, "")
        "empty"

      :text ->
        {:ok, found} = Files.scan([path], state.mapping)
        n = Enum.sum(for {:text, _, n} <- found, do: n)
        File.write!(snap, String.duplicate(state.prefix <> "\n", n))
        if n > 0, do: "prefixes", else: "empty"
    end
  end

  # Another SQLite file: per column, as many rows naming an old prefix as it has.
  defp sqlite(path, snap, state) do
    tmp = Path.join([state.out, "tmp", "copy.db"])
    File.rm(tmp)

    with :ok <- backup(path, tmp),
         {:ok, found} <- Files.scan([tmp], state.mapping) do
      {:ok, db} = Sqlite3.open(snap)

      try do
        for {table, columns} <- Enum.group_by(found, &elem(&1, 2), &{elem(&1, 3), elem(&1, 4)}) do
          names = Enum.map_join(columns, ", ", &quote_name(elem(&1, 0)))
          :ok = Sqlite3.execute(db, "CREATE TABLE #{quote_name(table)} (#{names})")

          for {column, rows} <- columns do
            :ok =
              run(
                db,
                "INSERT INTO #{quote_name(table)} (#{quote_name(column)}) " <>
                  "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?2) " <>
                  "SELECT ?1 FROM n",
                [state.prefix, rows]
              )
          end
        end
      after
        Sqlite3.close(db)
      end

      File.rm!(tmp)
      "sqlite_rows"
    else
      _ ->
        File.write!(snap, "")
        "unreadable"
    end
  end

  @doc """
  Copies the SQLite database at `path` to `target` from a read-only connection, with `VACUUM
  INTO`: a consistent copy while another process writes it. Answers `:ok` or `{:error, reason}`.
  """
  @spec backup(String.t(), String.t()) :: :ok | {:error, term}
  def backup(path, target) do
    with {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
      try do
        run(db, "VACUUM INTO ?1", [target])
      after
        Sqlite3.close(db)
      end
    end
  end

  defp run(db, sql, args) do
    with {:ok, stmt} <- Sqlite3.prepare(db, sql) do
      try do
        with :ok <- Sqlite3.bind(stmt, args), :done <- Sqlite3.step(db, stmt), do: :ok
      after
        Sqlite3.release(db, stmt)
      end
    end
  end

  defp quote_name(name), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")

  # Only the sections git needs to read the repository: a remote's URL may hold a token.
  defp sections(text) do
    text
    |> String.split("\n")
    |> Enum.reduce({false, []}, fn line, {keep, acc} ->
      keep =
        case Regex.run(~r/^\s*\[\s*([A-Za-z.-]+)/, line) do
          [_, name] -> String.downcase(name) in @config_sections
          nil -> keep
        end

      {keep, if(keep, do: [line | acc], else: acc)}
    end)
    |> elem(1)
    |> Enum.reverse()
    |> Enum.map_join(&(&1 <> "\n"))
  end

  defp note(state, path, stat, made, extra \\ %{}) do
    facts =
      if stat,
        do: %{type: stat.type, mode: stat.mode &&& 0o7777, size: stat.size, links: stat.links},
        else: %{}

    target = if stat && stat.type == :symlink, do: %{target: File.read_link!(path)}, else: %{}
    entry = facts |> Map.merge(target) |> Map.merge(extra) |> Map.merge(%{path: path, made: made})
    IO.binwrite(state.io, JSON.encode!(entry) <> "\n")
    %{state | made: Map.update(state.made, made, 1, &(&1 + 1))}
  end

  # What the dry run needs of the real places, which the snapshot cannot hold.
  defp facts(move, pairs, state) do
    %{
      taken: DateTime.to_iso8601(DateTime.utc_now()),
      move: fields(move),
      trees:
        for p <- pairs do
          Map.merge(p, %{
            old_there: File.dir?(p.old),
            new_there: Files.exists?(p.new),
            new_entries: if(File.dir?(p.new), do: length(File.ls!(p.new)), else: 0),
            journal: Files.exists?(Path.join(p.new, "caf-move.journal")),
            parent_there: File.dir?(Path.dirname(p.new)),
            how: how(p.old, p.new)
          })
        end,
      mounts: state.mounts,
      configs: state.configs,
      made: state.made
    }
  end

  @doc "A move's fields as `snapshot.json` records them, to compare with the dry run's move."
  @spec fields(HomeMove.t()) :: map
  def fields(%HomeMove{} = move) do
    %{
      home: Tuple.to_list(move.home),
      trees: Enum.map(move.trees, &Tuple.to_list/1),
      private: move.private,
      renames: Enum.map(move.renames, &Tuple.to_list/1),
      user: move.user,
      group: move.group
    }
  end

  defp how(old, new) do
    cond do
      not File.dir?(old) -> "done"
      device(old) == device(existing(Path.dirname(new))) -> "rename"
      true -> "copy"
    end
  end

  defp existing(path), do: if(File.exists?(path), do: path, else: existing(Path.dirname(path)))

  defp device(%File.Stat{} = stat), do: {stat.major_device, stat.minor_device}
  defp device(path), do: device(File.stat!(path))

  defp lstat(path) do
    case File.lstat(path) do
      {:ok, stat} -> stat
      {:error, _} -> nil
    end
  end

  defp regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  @doc """
  Reads the snapshot at `dir` for `move`, which must be the move it was taken for. Answers
  `{:ok, %{move: snapshot_move, trees: trees, back: mapping, mounts: paths, configs: paths,
  taken: time}}`: the move on the snapshot's places, each tree's places and facts, and the
  mapping from each snapshot place back to its real one. Refuses `{:not_a_snapshot, dir}` or
  `{:snapshot_of_another_move, recorded}`.
  """
  @spec read(String.t(), HomeMove.t()) :: {:ok, map} | {:refused, term}
  def read(dir, %HomeMove{} = move) do
    with {:ok, text} <- File.read(Path.join(dir, "snapshot.json")),
         {:ok, facts} <- JSON.decode(text) do
      recorded = facts["move"]

      if recorded == JSON.decode!(JSON.encode!(fields(move))) do
        trees = for t <- facts["trees"], do: Map.new(t, fn {k, v} -> {String.to_atom(k), v} end)
        [home | others] = trees

        snapshot_move = %{
          move
          | home: {home.snap_old, home.snap_new},
            trees: for(t <- others, do: {t.snap_old, t.snap_new}),
            private: for(t <- trees, t.new in move.private, do: t.snap_new)
        }

        back =
          longest_first(Enum.flat_map(trees, &[{&1.snap_old, &1.old}, {&1.snap_new, &1.new}]))

        {:ok,
         %{
           move: snapshot_move,
           trees: trees,
           back: back,
           mounts: facts["mounts"],
           configs: facts["configs"],
           taken: facts["taken"]
         }}
      else
        {:refused, {:snapshot_of_another_move, recorded}}
      end
    else
      _ -> {:refused, {:not_a_snapshot, dir}}
    end
  end
end
