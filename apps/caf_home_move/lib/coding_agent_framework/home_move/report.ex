defmodule CodingAgentFramework.HomeMove.Report do
  @moduledoc """
  The dry run of a move on its snapshot (F-602, `CodingAgentFramework.HomeMove.Snapshot`), and
  the list of problems the run would meet. A pure module: it starts no process.

  `dry_run/2` runs `HomeMove.plan/1` on the snapshot's places and maps every path in its actions
  back to the real one, so the actions read as the dry run at the old places would print them.
  What the snapshot cannot hold comes from `snapshot.json`: whether each move is a rename or a
  copy, the mount points, and what is at each new place now.

  **A problem** is `%{kind: kind, path: path, at: row_or_file, then: what_the_run_does}`:

    * `:old_missing`, `:target_exists`, `:no_parent`, `:journal_there`: the check's places;
    * `:no_user`, `:not_primary_group`, `:check_unknown`: the check's user and group, on this host;
    * `:agent_running`, `:service_running`, `:job_open`: the drain, judged now on this host from
      the copy of `caf.db`;
    * `:copy`: a tree on another filesystem than its new place;
    * `:hardlinked`, `:hardlinked_db`, `:tracked_text`, `:mount`: what the run leaves or changes;
    * `:worktree_outside`, `:prunable`, `:cwd_missing`, `:cwd_outside`, `:folder_kept`: what the
      verify or a resumed agent would meet;
    * `:unreadable`, `:not_made`: an entry the snapshot could not read or make, which this dry
      run does not see.

  **Notes** say what this dry run cannot tell: the root check and the hold, made at the run, and
  each Claude Code config folder, of which only the project keys and folder names are known.
  """

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.{Drain, Files, Snapshot}
  alias Exqlite.Sqlite3

  @type problem :: %{kind: atom, path: String.t() | nil, at: String.t() | nil, then: String.t()}

  @doc """
  Dry-runs `move` on the snapshot in `dir`. Answers `{:ok, %{taken:, mapping:, actions:,
  problems:, notes:}}`, `mapping` as `[{snapshot_place, real_place}]`; the snapshot's refusal
  (`Snapshot.read/2`); or the plan's `{:unknown, reason}`.
  """
  @spec dry_run(HomeMove.t(), String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def dry_run(%HomeMove{} = move, dir) do
    with {:ok, snap} <- Snapshot.read(dir, move),
         {:ok, %{actions: found}} <- HomeMove.plan(snap.move) do
      {removes, rest} =
        found
        |> Enum.reject(&match?({:mount_skipped, _}, &1))
        |> Enum.map(&real(&1, snap))
        |> Enum.split_with(&match?({:remove, _}, &1))

      actions = rest ++ Enum.map(snap.mounts, &{:mount_skipped, &1}) ++ removes

      problems =
        places(snap) ++
          checked(snap) ++
          drain(snap) ++
          from_actions(actions, snap) ++
          prunable(snap) ++ agents(snap) ++ kept_folders(snap) ++ unseen(dir)

      {:ok,
       %{
         taken: snap.taken,
         mapping: snap.back,
         actions: actions,
         problems: problems,
         notes: notes(snap)
       }}
    end
  end

  # An action with each snapshot path made real again; a move takes its kind from the facts.
  defp real({:move, old, _new, _how}, snap) do
    tree = Enum.find(snap.trees, &(&1.snap_old == old))
    {:move, tree.old, tree.new, String.to_existing_atom(tree.how)}
  end

  defp real({:folder, from, to}, snap), do: {:folder, folder(from, snap), folder(to, snap)}
  defp real(action, snap), do: back(action, snap)

  defp back(text, snap) when is_binary(text), do: Files.replace(text, snap.back)

  defp back(tuple, snap) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> back(snap) |> List.to_tuple()

  defp back(list, snap) when is_list(list), do: Enum.map(list, &back(&1, snap))
  defp back(other, _snap), do: other

  # A project folder's name is its path encoded, so its prefix maps back encoded.
  defp folder(path, snap) do
    name = Path.basename(path)

    real =
      Enum.find_value(snap.back, name, fn {from, to} ->
        prefix = Files.encode(from)
        if String.starts_with?(name, prefix), do: Files.encode(to) <> drop(name, prefix)
      end)

    Path.join(back(Path.dirname(path), snap), real)
  end

  defp drop(text, prefix),
    do: binary_part(text, byte_size(prefix), byte_size(text) - byte_size(prefix))

  defp problem(kind, path, at, then), do: %{kind: kind, path: path, at: at, then: then}

  defp places(snap) do
    [home | _] = snap.trees

    Enum.flat_map(snap.trees, fn t ->
      taken = t.new_there and (t != home or t.new_entries > 0)

      [
        !t.old_there && problem(:old_missing, t.old, nil, "refused at the check: {:missing, old}"),
        t.journal &&
          problem(:journal_there, t.new, "caf-move.journal", "the run goes on from that journal"),
        (taken and not t.journal) &&
          problem(:target_exists, t.new, nil, "refused at the check: {:target_exists, new}"),
        !t.parent_there &&
          problem(
            :no_parent,
            t.new,
            nil,
            "refused at the check: {:no_parent, new}; make it first"
          ),
        t.how == "copy" &&
          problem(:copy, t.old, t.new, "copied across filesystems, compared, then renamed")
      ]
      |> Enum.filter(& &1)
    end)
  end

  # The check's user and group on this host; the places and the drain are listed apart.
  defp checked(snap) do
    case HomeMove.check(%{snap.move | chown: false}, nil) do
      {:refused, {:no_user, user}} ->
        [problem(:no_user, nil, user, "refused at the check: the user does not exist")]

      {:refused, {:not_primary_group, facts}} ->
        [problem(:not_primary_group, nil, inspect(facts), "refused at the check")]

      {:unknown, reason} ->
        [problem(:check_unknown, nil, inspect(back(reason, snap)), "the check cannot tell")]

      _ ->
        []
    end
  end

  defp drain(snap) do
    {home, _} = snap.move.home
    real_home = hd(snap.trees).old

    case Drain.running(home, snap.move.programs.ps) do
      :ok ->
        []

      {:refused, {:not_drained, running}} ->
        for item <- running, do: running(item, real_home)

      {:unknown, reason} ->
        [problem(:check_unknown, real_home, inspect(back(reason, snap)), "the drain cannot tell")]
    end
  end

  defp running({:job, id, state}, home),
    do: problem(:job_open, home, "jobs row #{id} (#{state})", "refused until the job ends")

  defp running({kind, name, pid}, home) when kind in [:agent, :service],
    do: running({kind, name, pid, :live}, home)

  defp running({kind, name, pid, how}, home) do
    then = "refused while it runs (#{how}, judged now on this host)"
    problem(:"#{kind}_running", home, "#{kind}s row #{name}, pid #{pid}", then)
  end

  defp from_actions(actions, snap) do
    dbs = for {:sqlite, path, _, _, _} <- actions, uniq: true, do: path
    olds = Enum.map(snap.trees, & &1.old)

    Enum.flat_map(actions, fn
      {:hardlinked, path} ->
        if path in dbs,
          do: [problem(:hardlinked_db, path, nil, "not rewritten, so the verify fails")],
          else: [
            problem(
              :hardlinked,
              path,
              nil,
              "the chown leaves it; in a checkout, git repack -a -d"
            )
          ]

      {:text, path, n, :tracked} ->
        [problem(:tracked_text, path, "old paths: #{n}", "rewritten; git shows the file changed")]

      {:mount_skipped, path} ->
        [problem(:mount, path, nil, "not walked: not moved, rewritten or given")]

      {:repair, repo, worktrees} ->
        for w <- worktrees, not inside?(w, olds) do
          then = "not repaired: its .git file keeps naming the old checkout"
          problem(:worktree_outside, w, "checkout #{repo}", then)
        end

      _ ->
        []
    end)
  end

  defp inside?(path, roots),
    do: Enum.any?(roots, &(path == &1 or String.starts_with?(path, &1 <> "/")))

  # Worktrees git already finds prunable at the old place stay so; the verify refuses them.
  defp prunable(snap) do
    roots = Enum.map(snap.trees, & &1.snap_old)
    git = snap.move.programs.git

    for {repo, _} <- Files.checkouts(roots),
        {out, 0} <- [
          System.cmd(
            git,
            ["-c", "safe.directory=*", "-C", repo, "worktree", "list", "--porcelain"],
            stderr_to_stdout: true
          )
        ],
        block <- String.split(out, "\n\n", trim: true),
        lines = String.split(block, "\n"),
        Enum.any?(lines, &String.starts_with?(&1, "prunable")),
        "worktree " <> worktree <- Enum.take(lines, 1) do
      then = "the verify fails until git worktree prune removes it"
      problem(:prunable, back(worktree, snap), "checkout #{back(repo, snap)}", then)
    end
  end

  # Each agent row that can still resume, whose folder is gone or lies outside the trees.
  defp agents(snap) do
    {home, _} = snap.move.home
    db = Path.join(home, "caf.db")
    roots = Enum.map(snap.trees, & &1.snap_old)

    sql =
      "SELECT name, status, cwd FROM agents " <>
        "WHERE cwd IS NOT NULL AND status NOT IN ('ended', 'failed') ORDER BY name"

    case rows(db, sql) do
      {:ok, rows} ->
        for [name, status, cwd] <- rows, found = cwd_problem(cwd, roots), found != nil do
          {kind, then} = found
          problem(kind, back(cwd, snap), "agents row #{name} (#{status})", then)
        end

      {:error, reason} ->
        [problem(:check_unknown, back(db, snap), inspect(reason), "the verify cannot read it")]
    end
  end

  defp cwd_problem(cwd, roots) do
    cond do
      not inside?(cwd, roots) -> {:cwd_outside, "not moved: the agent resumes at its old folder"}
      File.dir?(cwd) -> nil
      true -> {:cwd_missing, "the verify fails ({:cwd_missing, …}), so --remove-old is refused"}
    end
  end

  defp rows(path, sql) do
    with {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
      try do
        with {:ok, stmt} <- Sqlite3.prepare(db, sql), do: Sqlite3.fetch_all(db, stmt)
      after
        Sqlite3.close(db)
      end
    end
  end

  # A project folder named by an old place that no folder in the trees has now keeps its name.
  defp kept_folders(snap) do
    to_snapshot = for {from, to} <- snap.back, do: {to, from}
    olds = Enum.map(snap.trees, &Files.encode(&1.old))

    for config <- snap.configs,
        projects = Path.join(Files.replace(config, to_snapshot), "projects"),
        File.dir?(projects),
        name <- Enum.sort(File.ls!(projects)),
        Enum.any?(olds, &(name == &1 or String.starts_with?(name, &1 <> "-"))) do
      then = "keeps its name: no folder of the trees has that path, so no new path reaches it"
      problem(:folder_kept, Path.join([config, "projects", name]), nil, then)
    end
  end

  # What the manifest says the snapshot could not read or make.
  defp unseen(dir) do
    Path.join(dir, "manifest.jsonl")
    |> File.stream!()
    |> Stream.filter(&(&1 =~ ~s("made":"unreadable") or &1 =~ ~s("made":"not_made")))
    |> Enum.map(fn line ->
      entry = JSON.decode!(line)

      then =
        if entry["made"] == "unreadable",
          do: "the snapshot could not read it; the run as root can, and this dry run misses it",
          else: "not in the snapshot (a pipe, a device or a long socket path); the run moves it"

      kind = if entry["made"] == "unreadable", do: :unreadable, else: :not_made
      problem(kind, entry["path"], entry["type"], then)
    end)
  end

  defp notes(snap) do
    [
      "the check that the run is root, and its hold of both homes' locks, are made at the run",
      "agents, services and jobs are judged now on this host, from caf.db as it was at #{snap.taken}"
    ] ++
      for config <- snap.configs do
        "#{config}: only the project keys of .claude.json and the names in projects/ are known; " <>
          "the run rewrites its other text files too, and the chown counts their entries"
      end
  end

  @doc """
  The report as text: the mapping, the problems with their counts, the notes, and every action
  as `mix caf.move` prints it (`line`, its line function).
  """
  @spec format(map, (tuple -> String.t())) :: String.t()
  def format(report, line) do
    counts =
      report.problems
      |> Enum.frequencies_by(& &1.kind)
      |> Enum.sort()
      |> Enum.map_join(", ", fn {kind, n} -> "#{n} #{kind}" end)

    [
      "dry run on a snapshot taken #{report.taken}",
      "mapping (snapshot place -> real place):",
      for({from, to} <- report.mapping, do: "  #{from} -> #{to}"),
      "",
      "problems (#{length(report.problems)}): #{counts}",
      for(
        p <- report.problems,
        do: "  #{p.kind}  #{p.path}#{if p.at, do: "  [#{p.at}]"}  -> #{p.then}"
      ),
      "",
      "notes:",
      for(n <- report.notes, do: "  #{n}"),
      "",
      "actions:",
      for(a <- report.actions, do: "  " <> line.(a))
    ]
    |> List.flatten()
    |> Enum.map_join(&(&1 <> "\n"))
  end
end
