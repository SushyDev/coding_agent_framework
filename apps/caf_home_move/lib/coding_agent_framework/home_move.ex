defmodule CodingAgentFramework.HomeMove do
  @moduledoc """
  Moves a workstation's framework data to the `caf` user (F-470, `model/tla/HomeMove.tla`): the
  framework home with `caf.db`, and each other tree the move names (the Claude account homes,
  the agents' database's data directory), to their new places, with every stored path rewritten.
  The operator runs it as root, once, with the tree stopped, through `mix caf.move`; an agent
  never does. Nothing is made anew: the data is moved.

  **A move** (`new/1`) names the old and new framework home, the other trees as `{old, new}`
  pairs, the folders inside the home renamed on the way (`{"checkouts", "projects"}`), and the
  user and group the trees go to. No two of its paths may be one or hold the other: a tree inside
  the old home moves with it. The mapping from old prefixes to new (`mapping/1`) holds each pair
  and each renamed folder, the longest old first.

  **The steps**, in order, each idempotent, each one's end written to the journal
  (`CodingAgentFramework.HomeMove.Journal`) in the new home after its work:

    1. `move 0`: each entry of the old home renamed into the new home, which the run makes with
       the old one's mode; `move 1` … each other tree renamed to its new place. Across
       filesystems, a copy, compared, then renamed into place (`Files.move/2`).
    2. `rename <folder>`: a folder inside the new home renamed, `checkouts` to `projects`.
    3. `rewrite`: every old prefix in the new trees' text files, links and SQLite values
       replaced, and each Claude Code project folder renamed (`Files.rewrite/3`).
    4. `repair`: `git worktree repair` in each checkout, with its worktrees inside the trees.
    5. `chown`: each tree given to the user and group, with the group's read
       (`Files.own/3`). It comes after the rewrite and the repair, which write as root.
    6. `verify`: no old prefix under the new trees (`Files.scan/3`), no prunable worktree in any
       checkout, and every agent row's `cwd` is there. A verify that fails is refused, and not
       journaled.
    7. `remove`: only with `remove_old: true`, after a verify passed: what is left at the old
       places (an emptied home, a tree copied across filesystems) is removed.

  **The check** runs at each start, a resume included, before any step: the running user is
  root (unless `chown: false`), the user exists with the group as its primary group, each
  home is drained (`CodingAgentFramework.HomeMove.Drain`), and the places fit the journal. With
  no journal: every old place is there, no new tree is, and the new home is absent or empty;
  with one: it was written for this same move.

  **The dry run** (`plan/1`) runs the check and lists every move, rename, rewrite, repair,
  chown and removal, changing nothing.

      {:ok, move} =
        HomeMove.new(home: {"/home/me/agents", "/var/lib/caf/agents"},
          trees: [{"/home/me/.claude-a", "/var/lib/caf/accounts/a"}],
          renames: [{"checkouts", "projects"}], user: "caf", group: "caf",
          programs: %{git: "/run/current-system/sw/bin/git", id: "…/id", ps: "…/ps"})
      HomeMove.plan(move)
      #=> {:ok, %{check: :ok, actions: [{:move, "/home/me/agents", …}, …]}}
      HomeMove.run(move, remove_old: true)
      #=> {:ok, [{"move 0", :renamed}, …, {"verify", :passed}, {"remove", […]}]}
  """

  alias CodingAgentFramework.HomeMove.{Drain, Files, Journal}

  @enforce_keys [:home, :trees, :renames, :user, :group, :programs]
  defstruct [:home, :trees, :renames, :user, :group, :programs, chown: true]

  @type pair :: {String.t(), String.t()}
  @type t :: %__MODULE__{
          home: pair,
          trees: [pair],
          renames: [pair],
          user: String.t(),
          group: String.t(),
          programs: %{git: String.t(), id: String.t(), ps: String.t()},
          chown: boolean
        }

  @doc """
  A move from `fields`: `home` (`{old, new}`), `trees` (`[{old, new}]`), `renames` (`[{from,
  to}]`, single folder names inside the home), `user`, `group`, `programs` (`%{git:, id:, ps:}`,
  absolute paths) and `chown` (`true` unless given; `false` leaves the owners and modes alone
  and lets a run go on as another user, for a test). Answers `{:ok, move}` or `{:refused,
  reason}`: `{:not_absolute, path}` for a path that is not absolute and plain (no `..`, no
  trailing `/`), `{:nested, a, b}` when `b` is `a` or inside it, `{:bad_rename, name}`,
  `{:missing, field}`.

      iex> CodingAgentFramework.HomeMove.new(home: {"/a", "/a/b"}, trees: [], renames: [],
      ...>   user: "caf", group: "caf", programs: %{git: "/g", id: "/i", ps: "/p"})
      {:refused, {:nested, "/a", "/a/b"}}
  """
  @spec new(keyword) :: {:ok, t} | {:refused, term}
  def new(fields) do
    with {:ok, move} <- build(fields),
         :ok <- absolute(paths(move) ++ Map.values(move.programs)),
         :ok <- not_nested(paths(move)),
         :ok <- renames(move.renames),
         do: {:ok, move}
  end

  defp build(fields) do
    missing =
      Enum.find(
        [:home, :trees, :renames, :user, :group, :programs],
        &(not Keyword.has_key?(fields, &1))
      )

    cond do
      missing -> {:refused, {:missing, missing}}
      not match?(%{git: _, id: _, ps: _}, fields[:programs]) -> {:refused, {:missing, :programs}}
      true -> {:ok, struct!(__MODULE__, fields)}
    end
  end

  defp paths(%{home: {old, new}, trees: trees}),
    do: [old, new | Enum.flat_map(trees, &Tuple.to_list/1)]

  defp absolute(paths) do
    case Enum.find(
           paths,
           &(not is_binary(&1) or Path.type(&1) != :absolute or Path.expand(&1) != &1)
         ) do
      nil -> :ok
      path -> {:refused, {:not_absolute, path}}
    end
  end

  defp not_nested(paths) do
    pairs =
      for {a, i} <- Enum.with_index(paths), {b, j} <- Enum.with_index(paths), i != j, do: {a, b}

    case Enum.find(pairs, fn {a, b} -> a == b or String.starts_with?(b, a <> "/") or a == "/" end) do
      nil -> :ok
      {a, b} -> {:refused, {:nested, a, b}}
    end
  end

  defp renames(renames) do
    names = Enum.flat_map(renames, &Tuple.to_list/1)

    case Enum.find(
           names,
           &(not is_binary(&1) or &1 in ["", ".", ".."] or String.contains?(&1, "/"))
         ) do
      nil -> :ok
      name -> {:refused, {:bad_rename, name}}
    end
  end

  @doc """
  The mapping from each old prefix to its new, the longest old first: each renamed folder of
  the home, each tree, and the home.

      iex> {:ok, move} = CodingAgentFramework.HomeMove.new(home: {"/o", "/n"}, trees: [{"/c", "/d"}],
      ...>   renames: [{"checkouts", "projects"}], user: "caf", group: "caf",
      ...>   programs: %{git: "/g", id: "/i", ps: "/p"})
      iex> CodingAgentFramework.HomeMove.mapping(move)
      [{"/o/checkouts", "/n/projects"}, {"/c", "/d"}, {"/o", "/n"}]
  """
  @spec mapping(t) :: [pair]
  def mapping(%__MODULE__{home: {old, new}} = move) do
    renamed = for {from, to} <- move.renames, do: {Path.join(old, from), Path.join(new, to)}
    Enum.sort_by(renamed ++ move.trees ++ [move.home], &(-byte_size(elem(&1, 0))))
  end

  @doc "The steps of `move`, in order; `remove` only with `remove_old`."
  @spec steps(t, boolean) :: [String.t()]
  def steps(%__MODULE__{} = move, remove_old) do
    moves = for i <- 0..length(move.trees), do: "move #{i}"
    renames = for {from, _} <- move.renames, do: "rename #{from}"

    moves ++
      renames ++ ~w(rewrite repair chown verify) ++ if(remove_old, do: ["remove"], else: [])
  end

  # Each tree's pair, the home first.
  defp pairs(%__MODULE__{home: home, trees: trees}), do: [home | trees]
  defp news(move), do: Enum.map(pairs(move), &elem(&1, 1))
  defp journal(%__MODULE__{home: {_, new}}), do: Journal.path(new)

  # The move as the journal's first line records it.
  defp plan_line(%__MODULE__{} = move) do
    JSON.encode!(%{
      home: Tuple.to_list(move.home),
      trees: Enum.map(move.trees, &Tuple.to_list/1),
      renames: Enum.map(move.renames, &Tuple.to_list/1),
      user: move.user,
      group: move.group
    })
  end

  @doc """
  The dry run: the check's answer, and every move, rename, rewrite, repair, chown and removal
  the run would make, read from where each tree is now. Changes nothing.

  Each action is `{:move, old, new, how}` (`how` is `:rename`, `:copy` across filesystems, or
  `:done`), `{:rename, from, to}`, what `Files.scan/3` finds, `{:repair, checkout, worktrees}`,
  `{:chown, tree, user, group, entries}` (`{:chown_skipped, tree}` with `chown: false`), and
  `{:remove, old}`.
  """
  @spec plan(t) :: {:ok, %{check: term, actions: list}} | {:unknown, term}
  def plan(%__MODULE__{} = move) do
    {:ok, journal} = with({:refused, _} <- Journal.read(journal(move)), do: {:ok, nil})
    check = check(move, journal)
    {old_home, new_home} = move.home

    moves =
      for {old, new} <- pairs(move) do
        {:move, old, new, how(old, new)}
      end

    renames =
      for {from, to} <- move.renames do
        {:rename, Path.join(old_home, from), Path.join(new_home, to)}
      end

    sources = for {old, new} <- pairs(move), do: if(Files.exists?(old), do: old, else: new)

    with {:ok, found} <- Files.scan(sources, mapping(move), [journal(move)]) do
      repairs = for {repo, worktrees} <- Files.checkouts(sources), do: {:repair, repo, worktrees}

      chowns =
        for {source, {_, new}} <- Enum.zip(sources, pairs(move)) do
          if move.chown,
            do: {:chown, new, move.user, move.group, Files.entries(source)},
            else: {:chown_skipped, new}
        end

      removes = for {old, _} <- pairs(move), do: {:remove, old}
      {:ok, %{check: check, actions: moves ++ renames ++ found ++ repairs ++ chowns ++ removes}}
    end
  end

  defp how(old, new) do
    cond do
      not Files.exists?(old) -> :done
      device(old) == device(existing(Path.dirname(new))) -> :rename
      true -> :copy
    end
  end

  defp device(path) do
    {:ok, stat} = File.stat(path)
    {stat.major_device, stat.minor_device}
  end

  defp existing(path), do: if(File.exists?(path), do: path, else: existing(Path.dirname(path)))

  @doc """
  Runs the move: the check, then each step the journal does not hold, in order. Options:
  `remove_old` (`false` unless given) adds the `remove` step; `until` names the last step to
  run, so the operator can go one step at a time. Answers `{:ok, [{step, what}]}`, `what` being
  `:journaled` for a step an earlier run did; the check's refusal; or the first step's
  `{:refused, {step, reason}}` or `{:unknown, {step, reason}}`, its work kept and not journaled.
  """
  @spec run(t, keyword) :: {:ok, [{String.t(), term}]} | {:refused, term} | {:unknown, term}
  def run(%__MODULE__{} = move, opts \\ []) do
    path = journal(move)

    with {:ok, journal} <- Journal.read(path),
         :ok <- check(move, journal),
         :ok <- begin(move, journal) do
      {:ok, %{done: done}} = Journal.read(path)

      steps(move, Keyword.get(opts, :remove_old, false))
      |> until(opts[:until])
      |> each(move, done)
    end
  end

  defp until(steps, nil), do: steps

  defp until(steps, last) do
    case Enum.find_index(steps, &(&1 == last)) do
      nil -> steps
      i -> Enum.take(steps, i + 1)
    end
  end

  defp each(steps, move, done) do
    Enum.reduce_while(steps, {:ok, []}, fn step, {:ok, acc} ->
      if MapSet.member?(done, step) do
        {:cont, {:ok, acc ++ [{step, :journaled}]}}
      else
        case attempt(move, step) do
          {:ok, what} ->
            Journal.mark(journal(move), step)
            {:cont, {:ok, acc ++ [{step, what}]}}

          {kind, reason} ->
            {:halt, {kind, {step, reason}}}
        end
      end
    end)
  end

  # A file error inside a step is its answer, not a crash: the step is not journaled, and the
  # next run does it again.
  defp attempt(move, step) do
    step(move, step)
  rescue
    error in [File.Error, File.RenameError, File.CopyError, File.LinkError] ->
      {:unknown, Exception.message(error)}
  end

  defp step(%__MODULE__{home: {old, new}}, "move 0") do
    names = if File.dir?(old), do: Enum.sort(File.ls!(old)), else: []

    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      case Files.move(Path.join(old, name), Path.join(new, name)) do
        {:ok, how} -> {:cont, {:ok, acc ++ [{name, how}]}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp step(move, "move " <> i) do
    {old, new} = Enum.at(move.trees, String.to_integer(i) - 1)
    Files.move(old, new)
  end

  # A folder gone is one an earlier run renamed, or one the home never had.
  defp step(%__MODULE__{home: {_, home}} = move, "rename " <> from) do
    {^from, to} = List.keyfind(move.renames, from, 0)
    {source, target} = {Path.join(home, from), Path.join(home, to)}

    case {Files.exists?(source), Files.exists?(target)} do
      {true, false} -> {:ok, renamed(source, target)}
      {false, _} -> {:ok, :nothing}
      {true, true} -> {:refused, {:target_exists, target}}
    end
  end

  defp step(move, "rewrite") do
    with {:ok, done} <- Files.rewrite(news(move), mapping(move), [journal(move)]),
         do: {:ok, summary(done)}
  end

  defp step(move, "repair") do
    roots = news(move)

    Files.checkouts(roots)
    |> Enum.reduce_while({:ok, []}, fn {repo, worktrees}, {:ok, acc} ->
      inside = Enum.filter(worktrees, &inside?(&1, roots))

      case git(move, repo, ["worktree", "repair" | inside]) do
        {_, 0} -> {:cont, {:ok, acc ++ [{repo, length(inside)}]}}
        {out, status} -> {:halt, {:refused, {:git, repo, status, out}}}
      end
    end)
  end

  defp step(%__MODULE__{chown: false}, "chown"), do: {:ok, :skipped}

  defp step(move, "chown") do
    with {:ok, %{uid: uid, gid: gid}} <- ids(move) do
      {:ok, Enum.map(news(move), &{&1, Files.own(&1, uid, gid)})}
    end
  end

  defp step(move, "verify") do
    with {:ok, problems} <- problems(move) do
      if problems == [], do: {:ok, :passed}, else: {:refused, {:verify_failed, problems}}
    end
  end

  defp step(move, "remove") do
    removed =
      for {old, _} <- pairs(move), Files.exists?(old) do
        File.rm_rf!(old)
        old
      end

    {:ok, removed}
  end

  defp renamed(source, target) do
    File.rename!(source, target)
    :renamed
  end

  defp inside?(path, roots),
    do: Enum.any?(roots, &(path == &1 or String.starts_with?(path, &1 <> "/")))

  defp git(move, repo, args),
    do:
      System.cmd(move.programs.git, ["-c", "safe.directory=*", "-C", repo | args],
        stderr_to_stdout: true
      )

  defp summary(done) do
    Enum.frequencies_by(done, &elem(&1, 0))
  end

  @doc """
  What the verify finds wrong under the new trees: `{:old_prefix, found}` (`Files.scan/3`),
  `{:prunable, checkout, lines}`, `{:cwd_missing, agent, cwd}`. Answers `{:ok, problems}`.
  """
  @spec problems(t) :: {:ok, list} | {:unknown, term}
  def problems(%__MODULE__{home: {_, home}} = move) do
    roots = news(move)

    with {:ok, found} <- Files.scan(roots, mapping(move), [journal(move)]) do
      prefix = if found == [], do: [], else: [{:old_prefix, found}]

      prunable =
        for {repo, _} <- Files.checkouts(roots),
            {out, _} = git(move, repo, ["worktree", "list", "--porcelain"]),
            lines = Enum.filter(String.split(out, "\n"), &String.starts_with?(&1, "prunable")),
            lines != [],
            do: {:prunable, repo, lines}

      {:ok, prefix ++ prunable ++ missing_cwds(Path.join(home, "caf.db"))}
    end
  end

  defp missing_cwds(db) do
    for [name, cwd] <- agent_cwds(db), not File.dir?(cwd), do: {:cwd_missing, name, cwd}
  end

  defp agent_cwds(path) do
    with true <- File.exists?(path),
         {:ok, db} <- Exqlite.Sqlite3.open(path, mode: :readonly) do
      try do
        with {:ok, stmt} <-
               Exqlite.Sqlite3.prepare(db, "SELECT name, cwd FROM agents WHERE cwd IS NOT NULL"),
             {:ok, rows} <- Exqlite.Sqlite3.fetch_all(db, stmt),
             do: rows,
             else: (_ -> [])
      after
        Exqlite.Sqlite3.close(db)
      end
    else
      _ -> []
    end
  end

  @doc """
  The check (see the moduledoc), with the journal as `Journal.read/1` gave it. Answers `:ok` or
  the first refusal: `{:not_root, uid}`, `{:no_user, user}`, `{:not_primary_group, facts}`,
  `{:not_drained, running}`, `{:journal_differs, path}`, `{:missing, old}`, `{:target_exists,
  new}`, `{:no_parent, new}`.
  """
  @spec check(t, nil | map) :: :ok | {:refused, term} | {:unknown, term}
  def check(%__MODULE__{} = move, journal) do
    with :ok <- root(move),
         {:ok, _ids} <- ids(move),
         :ok <- drained(move),
         do: places(move, journal)
  end

  defp root(%__MODULE__{chown: false}), do: :ok

  defp root(move) do
    case System.cmd(move.programs.id, ["-u"], stderr_to_stdout: true) do
      {"0\n", 0} -> :ok
      {out, _} -> {:refused, {:not_root, String.trim(out)}}
    end
  end

  # The user's uid and its primary group's gid, from `id`.
  defp ids(%__MODULE__{programs: %{id: id}, user: user, group: group}) do
    with {:ok, uid} <- id(id, ["-u", user]),
         {:ok, gid} <- id(id, ["-g", user]),
         {name, 0} <- System.cmd(id, ["-gn", user], stderr_to_stdout: true) do
      if String.trim(name) == group,
        do: {:ok, %{uid: uid, gid: gid}},
        else:
          {:refused,
           {:not_primary_group, %{user: user, group: group, primary: String.trim(name)}}}
    else
      _ -> {:refused, {:no_user, user}}
    end
  end

  defp id(id, args) do
    with {out, 0} <- System.cmd(id, args, stderr_to_stdout: true),
         {n, ""} <- Integer.parse(String.trim(out)),
         do: {:ok, n}
  end

  defp drained(%__MODULE__{home: {old, new}} = move) do
    Enum.reduce_while([old, new], :ok, fn home, :ok ->
      case Drain.check(home, move.programs.ps) do
        :ok -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end

  defp places(move, nil) do
    {_, new_home} = move.home
    [_home | trees] = pairs(move)

    cond do
      old = Enum.find(pairs(move), fn {old, _} -> not File.dir?(old) end) ->
        {:refused, {:missing, elem(old, 0)}}

      File.exists?(new_home) and File.ls!(new_home) != [] ->
        {:refused, {:target_exists, new_home}}

      tree = Enum.find(trees, fn {_, new} -> Files.exists?(new) end) ->
        {:refused, {:target_exists, elem(tree, 1)}}

      tree = Enum.find(pairs(move), fn {_, new} -> not File.dir?(Path.dirname(new)) end) ->
        {:refused, {:no_parent, elem(tree, 1)}}

      true ->
        :ok
    end
  end

  defp places(move, %{plan: plan}) do
    if plan == plan_line(move), do: :ok, else: {:refused, {:journal_differs, journal(move)}}
  end

  # The new home, made with the old one's mode, and the journal's plan, unless a run before
  # this one wrote them.
  defp begin(%__MODULE__{home: {old, new}} = move, nil) do
    if not File.exists?(new) do
      File.mkdir!(new)
      File.chmod!(new, Bitwise.band(File.stat!(old).mode, 0o7777))
    end

    Journal.start(journal(move), plan_line(move))
  end

  defp begin(_move, _journal), do: :ok
end
