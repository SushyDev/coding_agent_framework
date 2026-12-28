defmodule CodingAgentFramework.HomeMove do
  @moduledoc """
  Moves a workstation's framework data to the `caf` user (F-470, `model/tla/HomeMove.tla`): the
  framework home with `caf.db`, and each other tree the move names (the Claude account homes,
  the agents' database's data directory), to their new places, with every stored path rewritten.
  The operator runs it as root, once, with the tree stopped, through `mix caf.move`; an agent
  never does. Nothing is made anew: the data is moved.

  **A move** (`new/1`) names the old and new framework home, the other trees as `{old, new}`
  pairs (or `{old, new, group_read: false}` for a tree the group may not read), the folders
  inside the home renamed on the way (`{"checkouts", "projects"}`), and the user and group the
  trees go to. No two of its paths may be one or hold the other: a tree inside the old home
  moves with it. The mapping from old prefixes to new (`mapping/1`) holds each pair and each
  renamed folder, the longest old first. `first` names files in the new trees that an agent
  reads the moment it starts, such as an account's settings with a hook's program in them: the
  `prove` scans them (F-911). `mountinfo` is where the check reads the mount table
  (`mount_table/0` when not given). `host` is the name this machine has in the store's rows, the
  app's `workstation` (F-979). Several hosts share one store, and only this one's data moves: the
  drain waits for this host's agents, starts and services, and the rewrite changes this host's
  rows (`HomeMove.Encoded`, which says what `host` means in each table).

  **The hold.** A first call takes both homes' `home.lock` (`HomeMove.Drain.hold/1`) before its
  check and keeps them to its end, the `seal`, so no app starts under the move; the new home's
  is taken as soon as the run makes it. The old home's lock stays in the old home, which the
  seal renames with it, and the remove deletes it. No walk opens a held lock: the operating
  system gives a process's lock back when the process
  closes any descriptor of that file.

  **The steps**, in order, each idempotent, each one's end written to the journal
  (`CodingAgentFramework.HomeMove.Journal`) in the new home after its work:

    1. `move 0`: each entry of the old home but its lock's files renamed into the new home, which the
       run makes with the old one's mode; `move 1` … each other tree renamed to its new place.
       Across filesystems, a copy, compared, synced, then renamed into place (`Files.move/4`); the
       journal records each copy with its fingerprint and its way, `clone` or `bytes`.
    2. `rename <folder>`: a folder inside the new home renamed, `checkouts` to `projects`.
    3. `rewrite`: every old prefix in the new trees' text files, links and SQLite values
       replaced, each declared encoded value decoded, walked and encoded again, each owner's
       function run on its column (`HomeMove.Encoded`), and each Claude Code project folder
       renamed (`Files.rewrite/4`). `Stream`'s event logs are kept as they are (`Stream.logs/1`):
       `Stream` reads them by byte offset and could not tell their bytes moved. The journal
       records each kept log, and each SQLite column of a file not the framework's that holds
       an old prefix it cannot read (`{:foreign, …}`), both listed in the step's answer, and each
       column whose rows of another host keep an old prefix (`{:other_host, …}`, F-979). A binary
       file that holds an old prefix is left as it is and listed (`Files.binaries/3`), in the
       step's answer and the journal: a build's `_build` and `deps` are rebuilt by their user,
       and nothing is removed.
    4. `repair`: `git worktree repair` in each checkout, with its worktrees inside the trees;
       and `git repack -a -d --keep-unreachable` in each checkout whose objects another name
       links to (a clone from a local path), so each object has one name the chown reaches.
       It loses no object, an unreachable one included. A file still linked after it refuses
       the step, `{:still_linked, checkout, n}`.
    5. `chown`: each tree given to the user and group, with the group's read unless the tree
       says not (`Files.own/4`); each file it leaves alone is recorded in the journal. It comes
       after the rewrite and the repair, which write as root.
    6. `prove` (F-911): what an app reads the moment it starts. Every value of the framework's
       own databases in the new home holds no old prefix and reads, each file `first` names
       is there and holds no old prefix, no worktree is prunable, and the `cwd` of every
       agent row that may run or resume is there (`first_problems/1`). A prove that fails is
       refused as
       `{:prove_failed, problems}`, and not journaled.
    7. `seal` (F-911): the old home and each copy's old place renamed to `<old>.caf-moved`
       (`sealed/1`), on its own filesystem, with its parent synced. Anything that still uses
       an old path then fails at once, and cannot read or write there unseen. An old place made
       again after the rename refuses the step as `{:remade_at_old, old}`: something still
       writes the old path, such as an app started with the old home.
    8. `verify`, in the second call (`after: true`), while agents run: no old prefix under the
       new trees (`Files.scan/3`, `live: true`, so an entry removed during the walk is passed
       over), no value the move cannot read, and every entry the user's and the group's
       (unless `chown: false`). The rows and the worktrees the `prove` read under the hold.
       Each finding's file is dated by its ctime to the nanosecond against the seal's stamp
       (`seal_stamp/1`): one written after it is an agent's, listed as `{:written_after_start,
       finding}` and passed (`{:passed, list}`); one at the same time or before counts as the
       move's and refuses the step. An opaque value always refuses. A verify that fails is
       refused, and not journaled; one that cannot read a file or the stamp is `{:unknown, …}`,
       never a pass. A passed list is journaled (`written_after_start/1`), so every second call
       shows it, one the remove refuses too.
    9. `remove`: only with `remove_old: true`, once the journal holds a passed verify, which it
       does not run again (F-910). It looks for the old places first: one made again refuses
       it as `{:remade_at_old, old}`. It deletes only what the journal records, at the renamed
       places: each copy's old place, while it is as it was copied (by its list taken before
       the clone, `Listing`, else by its fingerprint), and the old home's lock files. Then each
       renamed place, which must be empty, is removed with `rmdir`; anything left there refuses
       the remove by name and stays.

  **Two calls** (F-911). The first call runs the steps through the `seal` under the hold, and
  lets go: the app may start at the new home. What it reads at its start the `prove` passed,
  and the `seal` makes any old path fail at once. The second call, `after: true`, runs the
  `verify` and, with `remove_old: true`, the `remove`, while agents run: it is refused as
  `{:not_sealed, journal}` until the journal holds the `seal`, and it takes no hold and drains
  nothing. Once the journal holds the `seal`, the first call takes no hold either: each of its
  steps is journaled. An app's own configuration names the new home before it is started; one
  started with the old home makes the old place again.

  **Going back.** Before the `seal`, nothing at the old places was renamed aside. After the
  `rewrite`, a tree moved by a rename holds files and databases rewritten in place, so it goes
  back only by a move with the pairs swapped. A copied tree still has its old place, as it was
  copied: it goes back by a rename of `<old>.caf-moved` to `<old>`, and the new place is
  removed. Once an app started at the new home, agents have written there, and going back would
  lose their writes: that start is the point after which there is no way back.

  **The check** runs at each start, a resume included, before any step: the running user is
  root (unless `chown: false`), the user exists with the group as its primary group, the places
  fit the journal, each home is drained (`CodingAgentFramework.HomeMove.Drain`), and every
  value of the framework's own databases that holds an old prefix can be read (F-815): one that
  does not decode, two map keys the rewrite would make one, an old path the walk cannot reach,
  or an undeclared column or compressed term holding one is `{:refused, {:opaque, list}}`. With no
  journal: every old place is there, no new tree is, and the new home is absent or empty; with
  one: it was written for this same move. With no journal, no `<old>.caf-moved` stands
  (`{:sealed_exists, path}`), and each file `first` names is at its old path
  (`{:first_missing, path}`). With no journal, too, no tree to copy across
  filesystems holds an entry on another device (a mount, a btrfs subvolume), which the copy
  would leave behind, unless `left_out` names it (F-939): one `find` pass of the tree
  (`Listing.take/3`), refused as `{:on_another_device, paths}`. At each start, too, no old
  place is a mount point, which no rename moves (`{:mount_point, old}`, F-911).

  **The dry run** (`plan/1`) runs the check and lists every move, rename, rewrite (a text file
  git tracks marked so), binary file left, repair, repack, chown, file the chown leaves alone,
  mount point skipped, agent row the verify will refuse, and removal, changing nothing.

      {:ok, move} =
        HomeMove.new(home: {"/home/me/agents", "/var/lib/caf/agents"},
          trees: [{"/home/me/.claude-a", "/var/lib/caf/accounts/a"}],
          renames: [{"checkouts", "projects"}], user: "caf", group: "caf", host: "laptop",
          programs: %{git: "/run/current-system/sw/bin/git", id: "…/id", ps: "…/ps",
            chown: "…/chown", sync: "…/sync", cp: "…/cp", find: "…/find", stat: "…/stat"})
      HomeMove.plan(move)
      #=> {:ok, %{check: :ok, actions: [{:move, "/home/me/agents", …}, …]}}
      HomeMove.run(move)
      #=> {:ok, [{"move 0", [...]}, …, {"prove", :passed}, {"seal", […]}]}
      HomeMove.run(move, after: true, remove_old: true)
      #=> {:ok, [{"verify", :passed}, {"remove", […]}]}
  """

  alias CodingAgentFramework.HomeMove.{
    Drain,
    Encoded,
    Files,
    Hold,
    Journal,
    Listing,
    Prepare,
    Progress
  }

  alias CodingAgentFramework.{Sessions, Store, Stream}
  alias CodingAgentFramework.Store.Places

  @programs [:git, :id, :ps, :chown, :sync, :cp, :find, :stat]

  @enforce_keys [:home, :trees, :renames, :user, :group, :host, :programs]
  # `meter` is the run's own (`Progress`), set by `run/2`: no caller gives it.
  defstruct [
    :home,
    :trees,
    :renames,
    :user,
    :group,
    :host,
    :programs,
    :meter,
    :mountinfo,
    :words,
    chown: true,
    private: [],
    left_out: [],
    first: [],
    ctime_filesystems: Listing.filesystems()
  ]

  @type pair :: {String.t(), String.t()}
  @type t :: %__MODULE__{
          home: pair,
          trees: [pair],
          renames: [pair],
          user: String.t(),
          group: String.t(),
          host: String.t(),
          programs: %{
            git: String.t(),
            id: String.t(),
            ps: String.t(),
            chown: String.t(),
            sync: String.t(),
            cp: String.t(),
            find: String.t(),
            stat: String.t()
          },
          chown: boolean,
          ctime_filesystems: [String.t()],
          private: [String.t()],
          left_out: [String.t()],
          first: [String.t()],
          mountinfo: String.t() | nil,
          meter: Progress.t() | nil,
          words: map | nil
        }

  @doc """
  A move from `fields`: `home` (`{old, new}`), `trees` (`[{old, new}]`, or `{old, new,
  group_read: false}` for a tree that keeps the owner's bits alone), `renames` (`[{from, to}]`,
  single folder names inside the home), `user`, `group`, `host` (this machine's name in the
  store's rows), `programs` (`%{git:, id:, ps:, chown:,
  sync:, cp:, find:, stat:}`, absolute paths; `cp` is GNU `cp`, for a clone, and `find` and `stat`
  are GNU's, for the removal's list, `Listing`), `ctime_filesystems` (the filesystem types the
  removal proves an old place by its list on; `Listing.filesystems/0` unless given) and `chown` (`true` unless given;
  `false` leaves the owners and modes alone and lets a run go on as another user, for a test),
  and `left_out` (`[]` unless given: the absolute paths of entries on another device the move
  leaves at their old place, which the check then lets through). Answers `{:ok, move}` or `{:refused,
  reason}`: `{:not_absolute, path}` for a path that is not absolute and plain (no `..`, no
  trailing `/`), `{:nested, a, b}` when `b` is `a` or inside it, `{:bad_rename, name}`,
  `{:bad_host, host}` for a `host` that is no name, `{:missing, field}`.

      iex> CodingAgentFramework.HomeMove.new(home: {"/a", "/a/b"}, trees: [], renames: [],
      ...>   user: "caf", group: "caf", host: "laptop",
      ...>   programs: %{git: "/g", id: "/i", ps: "/p", chown: "/c", sync: "/s", cp: "/cp",
      ...>     find: "/f", stat: "/st"})
      {:refused, {:nested, "/a", "/a/b"}}
  """
  @spec new(keyword) :: {:ok, t} | {:refused, term}
  def new(fields) do
    fields = Keyword.put_new_lazy(fields, :mountinfo, &mount_table/0)

    with {:ok, move} <- build(fields),
         :ok <- host(move.host),
         :ok <- absolute(paths(move) ++ move.left_out ++ move.first ++ Map.values(move.programs)),
         :ok <- not_nested(paths(move)),
         :ok <- renames(move.renames),
         :ok <- first_inside(move),
         do: {:ok, move}
  end

  defp host(host) when is_binary(host) and host != "", do: :ok
  defp host(host), do: {:refused, {:bad_host, host}}

  defp first_inside(move) do
    case Enum.find(move.first, &(not inside?(&1, news(move)))) do
      nil -> :ok
      path -> {:refused, {:first_outside, path}}
    end
  end

  defp build(fields) do
    missing =
      Enum.find(
        [:home, :trees, :renames, :user, :group, :host, :programs],
        &(not Keyword.has_key?(fields, &1))
      )

    cond do
      missing ->
        {:refused, {:missing, missing}}

      not is_map(fields[:programs]) or
          Enum.any?(@programs, &(not Map.has_key?(fields[:programs], &1))) ->
        {:refused, {:missing, :programs}}

      true ->
        trees = Enum.map(fields[:trees], &{elem(&1, 0), elem(&1, 1)})

        private =
          for {_old, new, opts} <- fields[:trees],
              Keyword.get(opts, :group_read) == false,
              do: new

        {:ok, struct!(__MODULE__, Keyword.merge(fields, trees: trees, private: private))}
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
      ...>   renames: [{"checkouts", "projects"}], user: "caf", group: "caf", host: "laptop",
      ...>   programs: %{git: "/g", id: "/i", ps: "/p", chown: "/c", sync: "/s", cp: "/cp",
      ...>     find: "/f", stat: "/st"})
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
      renames ++
      ~w(rewrite repair chown prove seal verify) ++ if(remove_old, do: ["remove"], else: [])
  end

  # Each tree's pair, the home first.
  defp pairs(%__MODULE__{home: home, trees: trees}), do: [home | trees]
  defp news(move), do: Enum.map(pairs(move), &elem(&1, 1))
  defp journal(%__MODULE__{home: {_, new}}), do: Journal.path(new)

  # What no walk reads: the journal, and the locks a run holds.
  defp skips(%__MODULE__{home: {old, new}} = move),
    do: [journal(move), seal_stamp(move) | Drain.lock_files(old) ++ Drain.lock_files(new)]

  @doc """
  The file the `seal` writes last, in the new home (F-911): its ctime is the time the hold ended
  at the earliest, so an entry changed after it was written by an agent, not by the move.
  """
  @spec seal_stamp(t) :: String.t()
  def seal_stamp(%__MODULE__{home: {_, new}}), do: Path.join(new, "caf-move.sealed")

  # The move as the journal's first line records it.
  defp plan_line(%__MODULE__{} = move) do
    JSON.encode!(
      %{
        home: Tuple.to_list(move.home),
        trees: Enum.map(move.trees, &Tuple.to_list/1),
        private: move.private,
        renames: Enum.map(move.renames, &Tuple.to_list/1),
        user: move.user,
        group: move.group
      }
      # A journal written before F-939 has no `left_out`, so an empty one is left out of the line.
      |> Map.merge(if move.left_out == [], do: %{}, else: %{left_out: move.left_out})
      |> Map.merge(if move.host == nil, do: %{}, else: %{host: move.host})
    )
  end

  @doc """
  The dry run: the check's answer, and every move, rename, rewrite, repair, chown and removal
  the run would make, read from where each tree is now. Changes nothing.

  Each action is `{:move, old, new, how}` (`how` is `:rename`, `:copy` across filesystems, or
  `:done`), `{:rename, from, to}`, what `Files.scan/3` finds (a text file git tracks as
  `{:text, path, n, :tracked}`), `{:repair, checkout, worktrees}`, `{:chown, tree, user, group,
  entries, group_read}` (`{:chown_skipped, tree}` with `chown: false`), `{:hardlinked, path}`
  for a file the chown leaves alone, `{:mount_skipped, path}`, and `{:remove, old}`. It also
  lists `{:binary, folder, n}` (`Files.binaries/3`); `{:repack, checkout, n}` for a checkout
  with `n` hard-linked objects, whose files are then not listed as `:hardlinked`; and
  `{:cwd_missing, agent, cwd}` for an agent row whose folder is gone already, which the
  verify would refuse, so the operator ends that agent first. It lists `{:kept, path}` for each
  `Stream` log the rewrite keeps, `{:foreign, path, table, column, rows}` for a column of a
  file not the framework's that holds an old prefix the move cannot read, `{:other_host, path,
  table, column, host, rows}` for a column whose rows of another host hold an old prefix, which
  the move leaves as they are (F-979), and the check names each value that refuses the move.
  """
  @spec plan(t) :: {:ok, %{check: term, actions: list}} | {:unknown, term}
  def plan(%__MODULE__{} = move) do
    {:ok, journal} = with({:refused, _} <- Journal.read(journal(move)), do: {:ok, nil})
    check = check(move, journal)
    {old_home, new_home} = move.home

    moves =
      for {old, new} <- pairs(move) do
        {:move, old, new, how(move, old, new)}
      end

    renames =
      for {from, to} <- move.renames do
        {:rename, Path.join(old_home, from), Path.join(new_home, to)}
      end

    sources = sources(move)
    kept = Stream.logs(hd(sources))

    with {:ok, found} <- Files.scan(sources, mapping(move), skips(move) ++ kept, place(move)),
         {:ok, tracked} <- tracked(move, sources),
         {:ok, missing} <-
           missing_cwds(Path.join(hd(sources), Places.caf_db()), sources ++ news(move), move) do
      found =
        Enum.map(found, fn
          {:text, path, n} = text ->
            if path in tracked, do: {:text, path, n, :tracked}, else: text

          other ->
            other
        end)

      repairs = for {repo, worktrees} <- Files.checkouts(sources), do: {:repair, repo, worktrees}

      repacks =
        for {repo, _} <- Files.checkouts(sources),
            n = Files.linked_objects(repo),
            n > 0,
            do: {:repack, repo, n}

      objects = for {:repack, repo, _} <- repacks, do: Path.join([repo, ".git", "objects"])
      hardlinked = Enum.reject(Files.hardlinked(sources), &inside?(elem(&1, 1), objects))

      chowns =
        for {source, {_, new}} <- Enum.zip(sources, pairs(move)) do
          if move.chown,
            do:
              {:chown, new, move.user, move.group, Files.entries(source), new not in move.private},
            else: {:chown_skipped, new}
        end

      removes = for {old, _} <- pairs(move), do: {:remove, old}

      {:ok,
       %{
         check: check,
         actions:
           moves ++
             renames ++
             found ++
             Files.binaries(sources, mapping(move), skips(move)) ++
             Enum.map(kept, &{:kept, &1}) ++
             repairs ++
             repacks ++
             chowns ++ hardlinked ++ Files.mounts(sources) ++ missing ++ removes
       }}
    end
  end

  @doc """
  How each tree of `move` moves, the home first: `{old, new, how}`, where `how` is `:rename`
  on one filesystem, `:copy` across filesystems, or `:done` when the old place is gone. Answers
  `{:ok, list}`, or `{:unknown, reason}` when a device cannot be read.
  """
  @spec ways(t) :: {:ok, [{String.t(), String.t(), :rename | :copy | :done}]} | {:unknown, term}
  def ways(%__MODULE__{home: home, trees: trees} = move) do
    Enum.reduce_while([home | trees], {:ok, []}, fn {old, new}, {:ok, acc} ->
      case how(move, old, new) do
        how when how in [:rename, :copy, :done] -> {:cont, {:ok, acc ++ [{old, new, how}]}}
        other -> {:halt, other}
      end
    end)
  end

  defp how(move, old, new) do
    with true <- Files.exists?(old) || :done,
         {:ok, from} <- device(old, move.programs.stat),
         {:ok, to} <- device(existing(Path.dirname(new)), move.programs.stat) do
      if from == to, do: :rename, else: :copy
    end
  end

  # The device by GNU `stat`, a program of the move, as `Listing` reads filesystems: so a test
  # with no second filesystem stands in for it (F-939).
  defp device(path, stat) do
    case System.cmd(stat, ["-c", "%d", "--", path], stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, status} -> {:unknown, {:stat, status, out}}
    end
  end

  defp existing(path), do: if(File.exists?(path), do: path, else: existing(Path.dirname(path)))

  # Every file git tracks in the checkouts and worktrees under `sources`, by its absolute path.
  defp tracked(move, sources) do
    dirs =
      for {repo, worktrees} <- Files.checkouts(sources),
          dir <- [repo | worktrees],
          File.dir?(dir),
          do: dir

    Enum.reduce_while(dirs, {:ok, MapSet.new()}, fn dir, {:ok, acc} ->
      case System.cmd(move.programs.git, ["-c", "safe.directory=*", "-C", dir, "ls-files", "-z"]) do
        {out, 0} ->
          files = for name <- String.split(out, <<0>>, trim: true), do: Path.join(dir, name)
          {:cont, {:ok, MapSet.union(acc, MapSet.new(files))}}

        {out, status} ->
          {:halt, {:unknown, {:git, dir, status, out}}}
      end
    end)
  end

  @doc """
  Runs the move: the hold and the check, then each step through the `seal` the journal does
  not hold, in order. With `after: true`, the second call: the `verify`, refused as
  `{:refused, {:not_sealed, journal}}` until the journal holds the `seal`, with no hold and no
  drain. Options: `remove_old` (`false` unless given) adds the `remove` step to the second call,
  and is refused in the first (`{:refused, :remove_old_needs_after}`); `until` names the last
  step to run, so the operator can go one step at a time (a name that is no step is refused,
  `{:unknown_step, name}`). `progress`, a function of one map, hears how far each step is
  (`Progress`): at its begin and end, and from its walks at most once every `progress_every` ms
  (10,000 unless given). Answers `{:ok, [{step, what}]}`, `what` being `:journaled` for a step
  an earlier run did; the check's refusal, `{:refused, {:git, checkout, status, output}}` for a
  checkout git cannot read on a first run among them; or the first step's `{:refused, {step, reason}}` or
  `{:unknown, {step, reason}}`, its work kept and not journaled.
  """
  @spec run(t, keyword) :: {:ok, [{String.t(), term}]} | {:refused, term} | {:unknown, term}
  def run(%__MODULE__{} = move, opts \\ []) do
    path = journal(move)

    move = %{
      move
      | meter: Progress.new(opts[:progress], Keyword.get(opts, :progress_every, 10_000))
    }

    second = Keyword.get(opts, :after, false)
    remove_old = Keyword.get(opts, :remove_old, false)
    {held, live} = Enum.split_while(steps(move, remove_old), &(&1 != "verify"))

    with :ok <- if(remove_old and not second, do: {:refused, :remove_old_needs_after}, else: :ok),
         {:ok, steps} <- until(if(second, do: live, else: held), opts[:until]),
         {:ok, journal} <- Journal.read(path),
         :ok <- root(move),
         {:ok, _ids} <- ids(move),
         :ok <- places(move, journal) do
      cond do
        # Agents may run once the seal is journaled: no hold, and no drain (`HomeMove.tla`'s
        # Check).
        journal != nil and "seal" in journal.done -> each(steps, move, journal.done)
        second -> {:refused, {:not_sealed, path}}
        true -> held_run(move, journal, steps)
      end
    end
  end

  defp held_run(move, journal, steps) do
    path = journal(move)

    with :ok <- firsts(move, journal),
         :ok <- not_mounted(move) do
      holding(move, journal, fn ->
        with :ok <- running(move),
             {:ok, move} <- worded(move, journal),
             :ok <- readable(move),
             :ok <- repositories(move, journal),
             :ok <- apart(move, journal),
             {:ok, more} <- begin(move, journal) do
          try do
            {:ok, %{done: done}} = Journal.read(path)
            each(steps, move, done)
          after
            Enum.each(more, &Store.let_go/1)
          end
        end
      end)
    end
  end

  # A first run reads each checkout with git before its first step (F-907, `HomeMove.tla`'s
  # `bare`): the repair runs git in each, hours later, after the copy and the rewrite. A run that
  # goes on from the journal finds them moved, and its first run read them.
  defp repositories(move, journal) do
    if journal != nil and MapSet.size(journal.done) > 0 do
      :ok
    else
      Enum.find_value(Files.checkouts(sources(move)), :ok, fn {repo, _} ->
        case git(move, repo, ["rev-parse", "--git-dir"]) do
          {_, 0} -> nil
          {out, status} -> {:refused, {:git, repo, status, out}}
        end
      end)
    end
  end

  defp until(steps, nil), do: {:ok, steps}

  defp until(steps, last) do
    case Enum.find_index(steps, &(&1 == last)) do
      nil -> {:refused, {:unknown_step, last}}
      i -> {:ok, Enum.take(steps, i + 1)}
    end
  end

  # Both homes' locks, held while `fun` runs. With no journal, the new home is not there yet or
  # empty, and `begin/2` takes its lock once it has made it.
  defp holding(%__MODULE__{home: {old, new}}, journal, fun) do
    homes = if journal, do: [old, new], else: [old]

    case take(homes, []) do
      {:ok, held} ->
        try do
          fun.()
        after
          Enum.each(held, &Store.let_go/1)
        end

      other ->
        other
    end
  end

  defp take([], held), do: {:ok, held}

  defp take([home | rest], held) do
    case Drain.hold(home) do
      {:ok, nil} ->
        take(rest, held)

      {:ok, db} ->
        take(rest, [db | held])

      other ->
        Enum.each(held, &Store.let_go/1)
        other
    end
  end

  defp running(%__MODULE__{home: {old, new}} = move) do
    Enum.reduce_while([old, new], :ok, fn home, :ok ->
      case Drain.running(home, move.programs.ps, move.host) do
        :ok -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end

  defp each(steps, move, done) do
    Enum.reduce_while(steps, {:ok, []}, fn step, {:ok, acc} ->
      if MapSet.member?(done, step) do
        {:cont, {:ok, acc ++ [{step, :journaled}]}}
      else
        meter = Progress.begin(move.meter, step, counts(step))
        result = attempt(%{move | meter: meter}, step)
        Progress.finish(meter)

        case result do
          {:ok, what} ->
            Journal.mark(journal(move), step)
            {:cont, {:ok, acc ++ [{step, what}]}}

          {kind, reason} ->
            {:halt, {kind, {step, reason}}}
        end
      end
    end)
  end

  # The counts a step's walks keep: a copy counts each pass, the copy and the digests of both
  # sides. A rename, the repair and the remove's own removals report their begin and end alone.
  defp counts("move " <> _), do: [:entries, :bytes]
  defp counts("rewrite"), do: [:entries, :files]
  defp counts(step) when step in ["chown", "verify", "remove"], do: [:entries]
  defp counts(_step), do: []

  # A file error inside a step is its answer, not a crash: the step is not journaled, and the
  # next run does it again.
  defp attempt(move, step) do
    step(move, step)
  rescue
    error in [File.Error, File.RenameError, File.CopyError, File.LinkError] ->
      {:unknown, Exception.message(error)}
  end

  # Every prepared tree is held first (`Hold`), before anything moves: the hold reads the
  # project folders' names from the old places, as the prepare read them. A held home is then
  # compared whole with its hold's record, once, and its names go in from its early tree, each
  # by its early name (`checkouts` as `projects`).
  defp step(%__MODULE__{home: {old, new}} = move, "move 0") do
    locks = Drain.lock_files(old)
    names = if File.dir?(old), do: Enum.sort(File.ls!(old)), else: []
    names = Enum.reject(names, &(Path.join(old, &1) in locks))

    with :ok <- holds(move, move.words),
         held = held?(move, new),
         :ok <- if(held, do: as_held(move, {old, new}), else: :ok) do
      for lock <- locks,
          Files.exists?(lock),
          do: Journal.record(journal(move), %{step: "move 0", kind: "lock", old: lock})

      stages = Enum.map(move.renames, &Map.new([&1]))

      result =
        Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
          at = if held, do: Prepare.at(name, stages), else: name
          places = {Path.join(old, name), Path.join(new, at)}
          early = Path.join([Prepare.early(new), "tree", at])

          # A socket, a pipe or a device the hold did not copy: today's move deals with it.
          case if(held and not match?({:ok, %{type: :other}}, File.lstat(elem(places, 0))),
                 do: placed(move, "move 0", places, early, new),
                 else: moved(move, "move 0", places)
               ) do
            {:ok, how} -> {:cont, {:ok, acc ++ [{name, how}]}}
            refused -> {:halt, refused}
          end
        end)

      with {:ok, _} <- result,
           :ok <- if(held, do: left(new), else: :ok),
           :ok <- synced(move, [old, new]),
           do: result
    end
  end

  defp step(move, "move " <> i = step) do
    {old, new} = Enum.at(move.trees, String.to_integer(i) - 1)

    moved =
      if held?(move, new) do
        with :ok <- as_held(move, {old, new}),
             do: placed(move, step, {old, new}, Path.join(Prepare.early(new), "tree"), new)
      else
        moved(move, step, {old, new})
      end

    with {:ok, how} <- moved,
         :ok <- synced(move, [Path.dirname(old), Path.dirname(new)]),
         do: {:ok, how}
  end

  # A folder gone is one an earlier run renamed, or one the home never had.
  defp step(%__MODULE__{home: {_, home}} = move, "rename " <> from) do
    {^from, to} = List.keyfind(move.renames, from, 0)
    {source, target} = {Path.join(home, from), Path.join(home, to)}

    case {Files.exists?(source), Files.exists?(target)} do
      {true, false} ->
        File.rename!(source, target)
        with :ok <- synced(move, [home]), do: {:ok, :renamed}

      {false, _} ->
        {:ok, :nothing}

      {true, true} ->
        {:refused, {:target_exists, target}}
    end
  end

  # The kept logs are journaled before the walk, so a verify after a cut allows them. A run
  # looks for the strays of an earlier one only when the journal says one began (F-896): the
  # record is written, synced, before the first temporary, and a first run walks no more.
  defp step(move, "rewrite") do
    with {:ok, held} <- held_kept(move), do: rewrite(move, Enum.concat(held))
  end

  defp step(move, "repair") do
    roots = news(move)

    Files.checkouts(roots)
    |> Enum.reduce_while({:ok, []}, fn {repo, worktrees}, {:ok, acc} ->
      inside = Enum.filter(worktrees, &inside?(&1, roots))

      with {_, 0} <- git(move, repo, ["worktree", "repair" | inside]),
           {:ok, linked} <- repack(move, repo) do
        {:cont, {:ok, acc ++ [{repo, length(inside), linked}]}}
      else
        {:refused, _} = refused -> {:halt, refused}
        {out, status} -> {:halt, {:refused, {:git, repo, status, out}}}
      end
    end)
  end

  defp step(%__MODULE__{chown: false}, "chown"), do: {:ok, :skipped}

  defp step(move, "chown") do
    with {:ok, %{uid: uid, gid: gid}} <- ids(move) do
      Enum.reduce_while(news(move), {:ok, []}, fn tree, {:ok, acc} ->
        opts = [chown: move.programs.chown, group_read: tree not in move.private]
        opts = [progress: move.meter] ++ opts

        case Files.own(tree, uid, gid, opts) do
          {:ok, owned} ->
            for {why, path} <- owned.skipped,
                do: Journal.record(journal(move), %{step: "chown", kind: why, path: path})

            {:cont, {:ok, acc ++ [{tree, owned}]}}

          unknown ->
            {:halt, unknown}
        end
      end)
    end
  end

  defp step(move, "prove") do
    with {:ok, problems} <- first_problems(move) do
      if problems == [], do: {:ok, :passed}, else: {:refused, {:prove_failed, problems}}
    end
  end

  # Each old place renamed aside, on its own filesystem, so that whatever still holds an old
  # path fails at once, or makes the place again where the remove sees it (F-911,
  # `HomeMove.tla`'s Seal). A place there under both names was made again after its rename.
  defp step(move, "seal") do
    {:ok, %{entries: entries}} = Journal.read(journal(move))

    result =
      Enum.reduce_while(sealable(move, entries), {:ok, []}, fn old, {:ok, acc} ->
        case {Files.exists?(old), Files.exists?(sealed(old))} do
          {true, false} ->
            File.rename!(old, sealed(old))
            {:cont, {:ok, acc ++ [old]}}

          {false, true} ->
            {:cont, {:ok, acc}}

          {true, true} ->
            {:halt, {:refused, {:remade_at_old, old}}}

          {false, false} ->
            {:halt, {:refused, {:missing, old}}}
        end
      end)

    # Every place's parent, not only this run's renames: a run cut between a rename and its
    # sync finds the place renamed, and a power loss would bring its old name back. The stamp is
    # made anew after every rename, each run again, so its ctime is this run's: a later time only
    # counts more as the move's.
    with {:ok, renamed} <- result,
         :ok <- stamp(seal_stamp(move)),
         parents = Enum.map(sealable(move, entries), &Path.dirname/1),
         :ok <- synced(move, [Path.dirname(seal_stamp(move)) | parents]),
         do: {:ok, renamed}
  end

  # Agents run (F-911): what the app reads at its start the prove passed under the hold. A
  # finding in an entry changed after the seal's stamp is an agent's, listed and passed; one at
  # the very same time counts as the move's, so the doubt blocks. A passed list is journaled
  # before the mark, the empty one too, so a later call shows it, and a run again after a cut
  # writes the list that counts last.
  defp step(move, "verify") do
    with {:ok, since} <- seal_time(move),
         {:ok, found} <- scanned(move),
         {:ok, later, blocking} <- after_seal(move, found, since) do
      later = Enum.map(later, &{:written_after_start, &1})

      if blocking != [] do
        {:refused, {:verify_failed, grouped(blocking)}}
      else
        # A term, not JSON: a path may be any bytes.
        items = Base.encode64(:erlang.term_to_binary(later))

        Journal.record(journal(move), %{step: "verify", kind: "written_after_start", items: items})

        {:ok, if(later == [], do: :passed, else: {:passed, later})}
      end
    end
  end

  # The verify the journal holds is trusted: the remove runs only once it is marked, and each
  # call reads only the sealed places, where no agent writes (F-910, F-911).
  # Each old place is read where the seal renamed it, and one made again since refuses the remove
  # by name (F-911).
  defp step(move, "remove") do
    with {:ok, %{entries: entries}} <- Journal.read(journal(move)),
         places = sealable(move, entries),
         :ok <- not_remade(places),
         at = &at_sealed(&1, places),
         copies =
           for(
             copy <- copies(entries),
             do: copy |> Map.update!("old", at) |> Map.update!("new", &renamed(move, &1))
           ),
         :ok <- unchanged(move, copies),
         {:ok, copied} <- remove_copies(move, copies) do
      locks =
        for %{"kind" => "lock", "old" => lock} <- entries,
            lock <- [at.(lock)],
            match?({:ok, %File.Stat{type: :regular}}, File.lstat(lock)),
            do: rm(lock)

      {removed, left} =
        for {old, _} <- pairs(move), old <- [at.(old)], Files.exists?(old), reduce: {[], []} do
          {removed, left} ->
            case File.rmdir(old) do
              :ok -> {removed ++ [old], left}
              {:error, _} -> {removed, left ++ [{old, listing(old)}]}
            end
        end

      dirs = Enum.map(copied ++ locks ++ removed, &Path.dirname/1)

      with :ok <- synced(move, dirs) do
        if left == [],
          do: {:ok, copied ++ locks ++ removed},
          else: {:refused, {:left_at_old, left}}
      end
    end
  end

  # A copy's new place as the renames left it (F-912): `move 0` journals each name of the home
  # by the name it was copied as, and a rename step later gives it its new name.
  defp renamed(%__MODULE__{home: {_, home}} = move, path) do
    Enum.find_value(move.renames, path, fn {from, to} ->
      source = Path.join(home, from)

      if path == source or String.starts_with?(path, source <> "/"),
        do: Path.join(home, to) <> String.replace_prefix(path, source, "")
    end)
  end

  # The places the seal renames: the old home, which keeps its lock's files, and each copy's old
  # place outside it. A tree moved by a rename left none.
  defp sealable(%__MODULE__{home: {old_home, _}}, entries) do
    copied = for copy <- copies(entries), not inside?(copy["old"], [old_home]), do: copy["old"]
    Enum.uniq([old_home | copied])
  end

  @doc "The name the seal gives an old place (F-911)."
  @spec sealed(String.t()) :: String.t()
  def sealed(old), do: old <> ".caf-moved"

  # Where `path` is now: under its renamed place once the seal renamed it.
  defp at_sealed(path, places) do
    case Enum.find(places, &(inside?(path, [&1]) and Files.exists?(sealed(&1)))) do
      nil -> path
      place -> sealed(place) <> String.replace_prefix(path, place, "")
    end
  end

  defp not_remade(places) do
    case Enum.find(places, &(Files.exists?(&1) and Files.exists?(sealed(&1)))) do
      nil -> :ok
      old -> {:refused, {:remade_at_old, old}}
    end
  end

  # A repack writes every object anew in one pack and removes this checkout's names of the old
  # ones; another name, outside the trees, keeps its own. Answers how many files were linked.
  defp repack(move, repo) do
    case Files.linked_objects(repo) do
      0 ->
        {:ok, 0}

      linked ->
        with {_, 0} <- git(move, repo, ["repack", "-a", "-d", "-q", "--keep-unreachable"]) do
          case Files.linked_objects(repo) do
            0 -> {:ok, linked}
            left -> {:refused, {:still_linked, repo, left}}
          end
        end
    end
  end

  # A move of one entry, with a copy recorded in the journal as soon as it is made. Before a
  # copy across filesystems, the old place is listed and its filesystem synced, and only then
  # cloned (F-910): the removal compares that list. A copy an earlier run made has no list taken
  # before its clone, so its removal compares digests.
  defp moved(move, step, {old, new}) do
    with {:ok, list} <- list_first(move, old, new) do
      case Files.move(old, new, move.programs.cp, move.programs.sync, progress: move.meter) do
        {:ok, how, print} ->
          # A copy an earlier run made has its way in that run's record.
          way = if match?({:copied, _}, how), do: elem(how, 1)
          entry = %{step: step, kind: "copied", old: old, new: new, print: print, way: way}
          entry = if list && way, do: Map.put(entry, :list, list), else: entry
          Journal.record(journal(move), entry)
          {:ok, how}

        other ->
          other
      end
    end
  end

  # Each held tree's kept files and links, `held`, are passed over (`Hold.kept/1`).
  defp rewrite(%__MODULE__{home: {_, home}} = move, held) do
    kept = Stream.logs(home)
    {:ok, %{entries: entries}} = Journal.read(journal(move))
    begun = Enum.any?(entries, &match?(%{"step" => "rewrite", "kind" => "begun"}, &1))

    for path <- kept,
        do: Journal.record(journal(move), %{step: "rewrite", kind: "kept", path: path})

    unless begun, do: Journal.record(journal(move), %{step: "rewrite", kind: "begun"})

    # One walk rewrites and reads the binaries (F-896): the kept logs are read for binaries only.
    syncs = Files.syncs()

    opts = [
      kept: kept ++ held,
      binaries: true,
      sweep: begun,
      syncs: syncs,
      sync: move.programs.sync,
      progress: move.meter
    ]

    opts = opts ++ words(move)

    with {:ok, all} <- Files.rewrite(news(move), mapping(move), skips(move), place(move), opts),
         {binaries, done} = Enum.split_with(all, &match?({:binary, _, _}, &1)),
         :ok <- folders_synced(move, syncs, done) do
      for {:binary, path, n} <- binaries,
          do: Journal.record(journal(move), %{step: "rewrite", kind: "binary", path: path, n: n})

      foreign = for {:foreign, _, _, _, _} = f <- done, do: f

      for {:foreign, path, table, column, n} <- foreign do
        entry = %{
          step: "rewrite",
          kind: "foreign",
          path: path,
          table: table,
          column: column,
          n: n
        }

        Journal.record(journal(move), entry)
      end

      others = for {:other_host, _, _, _, _, _} = o <- done, do: o

      for {:other_host, path, table, column, host, n} <- others do
        entry = %{path: path, table: table, column: column, host: host, n: n}
        Journal.record(journal(move), Map.merge(entry, %{step: "rewrite", kind: "other_host"}))
      end

      {:ok,
       summary(done)
       |> Map.put(:binary_left, binaries)
       |> Map.merge(%{kept: kept, foreign: foreign, other_host: others})}
    end
  end

  # Each prepared tree whose placing has not begun is held again in every run, checked all
  # before the first hold, so a refusal changes nothing; each hold journaled as it ends
  # (`HomePrepare.tla`'s `HoldStart`). The names are those the run read once (`worded/2`).
  defp holds(move, words) do
    with {:ok, ways} <- ways(move) do
      todo =
        for {old, new, :copy} <- ways,
            not placing?(move, new),
            Hold.prepared?(new),
            do: {old, new}

      if todo == [] do
        :ok
      else
        with {:ok, checked} <- all(todo, &Hold.check(move, &1, words)) do
          Enum.reduce_while(checked, :ok, fn held, :ok ->
            case Hold.run(held, move.meter) do
              {:ok, counts} ->
                entry = %{step: "move 0", kind: "held", new: held.new, counts: counts}
                Journal.record(journal(move), entry)
                {:cont, :ok}

              other ->
                {:halt, other}
            end
          end)
        end
      end
    end
  end

  defp all(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, done} -> {:cont, {:ok, acc ++ [done]}}
        other -> {:halt, other}
      end
    end)
  end

  defp held?(move, new), do: journaled?(move, %{"kind" => "held", "new" => new})
  defp placing?(move, new), do: journaled?(move, %{"kind" => "placing", "new" => new})

  defp journaled?(move, fields) do
    {:ok, %{entries: entries}} = Journal.read(journal(move))
    Enum.any?(entries, &(Map.take(&1, Map.keys(fields)) == fields))
  end

  defp held_kept(move) do
    all(for({_, new} <- pairs(move), held?(move, new), do: new), &Hold.kept/1)
  end

  # A held tree's old place, whole, against its hold's record (`Hold.as_held/4`), once in each
  # run before it puts in or passes over its first name: after a cut, agents may have written,
  # made or removed any name of it, one already in among them (`HomePrepare.tla`'s `Place`).
  defp as_held(move, {old, new}) do
    Hold.as_held(Prepare.early(new), old, move.programs.find, Drain.lock_files(old))
  end

  # An entry of a held tree goes in from the early tree by rename, journaled as a copy with
  # the list taken first, as `moved/3` journals one. The tree's `placing` is journaled before its
  # first rename: from then on no run holds it again. One an earlier run put in whose entry a cut
  # lost is journaled now. The run compared the whole old place first (`as_held/2`).
  defp placed(move, step, {old, new}, early, tree) do
    case {Files.exists?(early), Files.exists?(new)} do
      {true, false} ->
        with {:ok, list} <- list_first(move, old, new) do
          unless placing?(move, tree),
            do: Journal.record(journal(move), %{step: step, kind: "placing", new: tree})

          File.rename!(early, new)
          copied(move, step, {old, new}, list)
          {:ok, {:copied, :prepared}}
        end

      {false, true} ->
        unless journaled?(move, %{"kind" => "copied", "new" => new}),
          do: copied(move, step, {old, new}, nil)

        {:ok, :moved_before}

      {true, true} ->
        {:refused, {:target_exists, new}}

      {false, false} ->
        {:refused, {:missing, early}}
    end
  end

  defp copied(move, step, {old, new}, list) do
    entry = %{step: step, kind: "copied", old: old, new: new, print: nil, way: "prepared"}
    Journal.record(journal(move), if(list, do: Map.put(entry, :list, list), else: entry))
  end

  # Every name of the early home went in by an old name: one left is refused by name.
  defp left(new) do
    tree = Path.join(Prepare.early(new), "tree")

    case File.ls(tree) do
      {:ok, []} ->
        with {:error, reason} <- File.rmdir(tree), do: {:unknown, {:rmdir, tree, reason}}

      {:ok, names} ->
        {:refused, {:early_left, Enum.map(Enum.sort(names), &Path.join(tree, &1))}}

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:unknown, {:ls, tree, reason}}
    end
  end

  defp list_first(move, old, new) do
    if Files.exists?(old) and not Files.exists?(new) and across?(old, new),
      do: Listing.before_clone(old, move.programs, move.ctime_filesystems),
      else: {:ok, nil}
  end

  # A parent that cannot be read is taken as across: a list there is only read again.
  defp across?(old, new) do
    with {:ok, a} <- File.lstat(old), {:ok, b} <- File.lstat(Path.dirname(new)) do
      {a.major_device, a.minor_device} != {b.major_device, b.minor_device}
    else
      _ -> true
    end
  end

  # The last record of each copy: a run that died after a copy and started again records it
  # again.
  defp copies(entries) do
    entries
    |> Enum.filter(&(&1["kind"] == "copied"))
    |> Enum.reverse()
    |> Enum.uniq_by(& &1["old"])
    |> Enum.reverse()
  end

  # Each copy's old place is as it was copied, and its new place is there. A copy whose old
  # place is gone was removed by a run that died during the remove. An old place with an entry
  # on another device is refused by name first: the copy skipped it, so it was never copied. A
  # copy with a list taken before its clone is compared by that list, which reads no file's
  # bytes; any other by its digest.
  defp unchanged(move, copies) do
    Enum.reduce_while(copies, :ok, fn %{"old" => old, "new" => new} = copy, :ok ->
      cond do
        not Files.exists?(old) ->
          {:cont, :ok}

        not Files.exists?(new) ->
          {:halt, {:refused, {:copy_missing, new}}}

        true ->
          case as_copied(move, copy) do
            true -> {:cont, :ok}
            false -> {:halt, {:refused, {:changed_since_copy, old}}}
            refused_or_unknown -> {:halt, refused_or_unknown}
          end
      end
    end)
  end

  # One `find` pass lists the old place and names its entries on another device, on the
  # digest's way too. A list that differs never gets its ctimes back: the digest decides, so a
  # tree the operator has dealt with is removed at the next run, and a write the list saw is
  # refused by its bytes.
  defp as_copied(move, %{"old" => old, "print" => print} = copy) do
    listed = copy["list"]

    case Listing.take(old, move.programs.find) do
      {:ok, _list, [_ | _] = apart} -> {:refused, {:not_copied, apart}}
      {:ok, ^listed, []} -> true
      {:ok, _list, []} -> Files.fingerprint(old, progress: move.meter) == print
      unknown -> unknown
    end
  end

  # Each copied old place, by `find -xdev`, which never enters another device: an entry mounted
  # there after the look above is left and named, never deleted.
  defp remove_copies(move, copies) do
    Enum.reduce_while(copies, {:ok, []}, fn %{"old" => old}, {:ok, done} ->
      if Files.exists?(old) do
        case Files.remove(old, move.programs.find) do
          :ok -> {:cont, {:ok, done ++ [old]}}
          unknown -> {:halt, left_apart(move, old, unknown)}
        end
      else
        {:cont, {:ok, done}}
      end
    end)
  end

  defp left_apart(move, old, unknown) do
    case Listing.take(old, move.programs.find) do
      {:ok, _list, [_ | _] = apart} -> {:refused, {:not_copied, apart}}
      _other -> unknown
    end
  end

  defp rm(path) do
    File.rm!(path)
    path
  end

  defp listing(path) do
    case File.ls(path) do
      {:ok, names} -> Enum.sort(names)
      {:error, _} -> [Path.basename(path)]
    end
  end

  defp written_dirs({:text, path, _}), do: [Path.dirname(path)]
  defp written_dirs({:link, path, _, _}), do: [Path.dirname(path)]
  defp written_dirs({:folder, from, _}), do: [Path.dirname(from)]
  defp written_dirs(_), do: []

  defp synced(move, dirs), do: Files.sync_dirs(move.programs.sync, dirs)

  # Under `:filesystem` the rewrite's own syncs covered its folders.
  defp folders_synced(_move, :filesystem, _done), do: :ok
  defp folders_synced(move, :file, done), do: synced(move, Enum.flat_map(done, &written_dirs/1))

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

  # The second call's verify reads the trees while agents run: old prefixes, values it cannot
  # read and owners, each finding with its file. No row or worktree: the prove read them.
  defp scanned(move) do
    with {:ok, kept} <- kept(move),
         {:ok, ids} <- owner_ids(move),
         {:ok, all} <-
           Files.scan(
             news(move),
             mapping(move),
             skips(move),
             place(move),
             [kept: kept, progress: move.meter, live: true] ++ ids
           ) do
      {:ok, Enum.reject(all, &left?/1)}
    end
  end

  # What the move leaves as it is and lists, so no check of an old prefix counts it: a file not the
  # framework's, and a row of another host (F-979).
  defp left?(found), do: elem(found, 0) in [:foreign, :other_host]

  # Old prefixes and opaque values together, then the owners, as the task prints them.
  defp grouped(found) do
    {owners, found} = Enum.split_with(found, &match?({:not_owned, _, _, _}, &1))
    {opaque, found} = Enum.split_with(found, &match?({:opaque, _}, &1))
    prefix = if found == [], do: [], else: [{:old_prefix, found}]
    opaque = if opaque == [], do: [], else: [{:opaque, Enum.map(opaque, &elem(&1, 1))}]
    prefix ++ opaque ++ owners
  end

  defp stamp(path) do
    case File.rm(path) do
      ok when ok in [:ok, {:error, :enoent}] -> File.write(path, "")
      error -> error
    end
  end

  defp seal_time(move) do
    stamp = seal_stamp(move)

    case ctimes(move, [stamp]) do
      {:ok, %{^stamp => time}} -> {:ok, time}
      {:ok, _} -> {:unknown, {:no_seal_stamp, stamp}}
      unknown -> unknown
    end
  end

  # An opaque value always blocks: the move cannot tell what it holds. A finding whose file is
  # gone since the walk is no finding.
  defp after_seal(move, found, since) do
    {opaque, dated} = Enum.split_with(found, &match?({:opaque, _}, &1))

    with {:ok, times} <- ctimes(move, Enum.uniq(Enum.map(dated, &elem(&1, 1)))) do
      dated = Enum.filter(dated, &Map.has_key?(times, elem(&1, 1)))
      {later, move_s} = Enum.split_with(dated, &(times[elem(&1, 1)] > since))
      {:ok, later, opaque ++ move_s}
    end
  end

  # Each path's ctime to the nanosecond, as `{seconds, fraction}`, by GNU `find`: `File.stat/1`
  # gives whole seconds, too coarse beside a seal a moment before. A path not there is left out.
  defp ctimes(_move, []), do: {:ok, %{}}

  defp ctimes(move, paths) do
    paths
    |> Enum.chunk_every(500)
    |> Enum.reduce_while({:ok, %{}}, fn batch, {:ok, acc} ->
      args = batch ++ ["-maxdepth", "0", "-printf", "%C@ %p\\0"]
      {out, status} = System.cmd(move.programs.find, args)
      entries = Enum.map(String.split(out, <<0>>, trim: true), &ctime/1)

      # `find` names an error on stderr and goes on: a path it did not print must be gone.
      cond do
        bad = Enum.find(entries, &match?({:unknown, _}, &1)) ->
          {:halt, bad}

        status == 0 or
            Enum.all?(batch, &(List.keymember?(entries, &1, 0) or not Files.exists?(&1))) ->
          {:cont, {:ok, Map.merge(acc, Map.new(entries))}}

        true ->
          {:halt, {:unknown, {:find, status}}}
      end
    end)
  end

  defp ctime(entry) do
    with [time, path] <- String.split(entry, " ", parts: 2),
         [seconds | fraction] <- String.split(time, "."),
         {seconds, ""} <- Integer.parse(seconds),
         [fraction] <- if(fraction == [], do: ["0"], else: fraction),
         {fraction, ""} <- Integer.parse(String.pad_trailing(fraction, 10, "0")) do
      {path, {seconds, fraction}}
    else
      _ -> {:unknown, {:find_output, entry}}
    end
  end

  @doc """
  The findings the last passed verify listed as written after the start (F-911), from the
  journal: `{:ok, [{:written_after_start, finding}]}`, `[]` before a verify passed. The task
  prints them on every second call, a refused one too, as the verify itself is not run again.
  An unreadable journal is `{:unknown, reason}`.
  """
  @spec written_after_start(t) :: {:ok, list} | {:unknown, term}
  def written_after_start(%__MODULE__{} = move) do
    case Journal.read(journal(move)) do
      {:ok, nil} ->
        {:ok, []}

      {:ok, %{entries: entries}} ->
        lists = for %{"kind" => "written_after_start", "items" => i} <- entries, do: i
        {:ok, if(lists == [], do: [], else: decoded(List.last(lists)))}

      {:refused, reason} ->
        {:unknown, reason}
    end
  end

  # Not `:safe`: the journal is the move's own, and a finding's name may be one that no module
  # loaded yet has.
  defp decoded(items), do: :erlang.binary_to_term(Base.decode64!(items))

  @doc """
  What the app reads the moment it starts (F-911, the step `prove`): every value of the
  framework's own databases in the new home and each file `first` names, with no old prefix
  and each value read (`{:old_prefix, found}`, an `{:opaque, …}` among them); no prunable
  worktree in any checkout; and the `cwd` of every agent row that may run or resume there.

  **Which rows hold to their `cwd`** (F-601): a row that may run or resume, and whose `cwd`
  lies inside the trees. That is every status but those `CodingAgentFramework.Sessions.Table.free/0`
  names (no process may hold the row), and `stopped` with a session id, which `resume` takes.
  An `ended` or `refused` row, or a `declared` one, or one `stopped` with no session, is never
  resumed: a home in use for weeks has many whose worktree was removed on purpose. A `cwd`
  outside the trees is not the move's, and neither is a row of another host, whatever its `cwd`
  (F-979): that folder is on the other host. A row whose folder was gone
  before the move is in the dry run already, so the operator ends that agent first.

  Answers `{:ok, problems}`, `[]` when all hold, or `{:unknown, reason}` when it cannot tell:
  `caf.db` cannot be read (`{:sqlite, path, reason}`, `{:no_db, path}`), or git fails
  (`{:git, checkout, status, output}`).
  """
  @spec first_problems(t) :: {:ok, list} | {:unknown, term}
  def first_problems(%__MODULE__{home: {_, home}} = move) do
    roots = news(move)
    place = place(move)
    full = Files.full_mapping(roots, mapping(move))

    values =
      for path <- Encoded.files(home, &Files.kind/1),
          item <- Files.database(path, full, place.(path)),
          not left?(item),
          do: item

    with nil <- Enum.find(values, &match?({:unknown, _}, &1)),
         {there, gone} = Enum.split_with(move.first, &Files.exists?/1),
         {:ok, first} <- Files.scan(there, mapping(move), skips(move), place),
         {:ok, prunable} <- prunable(move, roots),
         {:ok, missing} <- missing_cwds(Path.join(home, Places.caf_db()), roots, move) do
      found = values ++ first
      missing_first = for path <- gone, do: {:first_missing, path}

      {:ok,
       missing_first ++
         if(found == [], do: [], else: [{:old_prefix, found}]) ++ prunable ++ missing}
    end
  end

  # The logs the journal records as kept: the only files the verify allows an old prefix in
  # (`HomeMove.tla`'s `KeptJournaled`). A log the journal does not name is read like any file.
  defp kept(move) do
    case Journal.read(journal(move)) do
      {:ok, %{entries: entries}} ->
        {:ok, Enum.uniq(for %{"kind" => "kept", "path" => p} <- entries, do: p)}

      {:ok, nil} ->
        {:ok, []}

      {:refused, reason} ->
        {:unknown, reason}
    end
  end

  defp place(%__MODULE__{home: {old, new}, host: host}), do: Encoded.place([old, new], host)

  # Each tree where it is now: at its old place until it moved.
  defp sources(move),
    do: for({old, new} <- pairs(move), do: if(Files.exists?(old), do: old, else: new))

  # The names and `projects` folders this run's check read under its hold (`worded/2`), at
  # their new places: the rewrite reads no names again (`HomePrepare.tla`'s `Finish` takes
  # `hnames`). It lists each `projects` folder after its renames, so a project folder made since
  # the check is renamed and paired too. A run that read none reads them in the rewrite.
  defp words(%__MODULE__{words: nil}), do: []

  defp words(%__MODULE__{words: words} = move) do
    forth = mapping(move)
    back = Enum.sort_by(for({old, new} <- forth, do: {new, old}), &(-byte_size(elem(&1, 0))))
    at = for path <- words.projects, do: path |> Files.replace(back) |> Files.replace(forth)
    [names: words.names, projects: at]
  end

  # The framework's own databases, in either home, read for a value the move cannot read
  # (`HomeMove.tla`'s Check and `opaque`), before any step: `{:refused, {:opaque, list}}`.
  # It reads with the rewrite's own mapping, the project folders' pairs included, so a clash or
  # an old path left that only a pair makes is refused here too.
  defp readable(%__MODULE__{home: {old, new}} = move) do
    place = place(move)

    full =
      case move.words do
        %{pairs: pairs} -> Files.full_mapping_of(mapping(move), pairs)
        nil -> Files.full_mapping(sources(move), mapping(move))
      end

    found =
      for home <- [old, new],
          path <- Encoded.files(home, &Files.kind/1),
          item <- Files.database(path, full, place.(path)),
          do: item

    case {Enum.find(found, &match?({:unknown, _}, &1)), for({:opaque, o} <- found, do: o)} do
      {nil, []} -> :ok
      {nil, opaque} -> {:refused, {:opaque, opaque}}
      {unknown, _} -> unknown
    end
  end

  # The owners the verify reads in its scan (F-896): none with `chown: false`.
  defp owner_ids(%__MODULE__{chown: false}), do: {:ok, []}

  defp owner_ids(move) do
    with {:ok, %{uid: uid, gid: gid}} <- ids(move), do: {:ok, [owners: {uid, gid}]}
  end

  # The rows that hold to their `cwd` (see `first_problems/1`) whose folder is not there, at its own
  # path or at the one the move maps it to.
  defp missing_cwds(db, roots, move) do
    with {:ok, rows} <- agent_cwds(db, move.host) do
      missing =
        for [name, cwd, status, session] <- rows,
            status not in Sessions.Table.free() or (status == "stopped" and is_binary(session)),
            inside?(cwd, roots),
            not File.dir?(cwd),
            not File.dir?(Files.replace(cwd, mapping(move))),
            do: {:cwd_missing, name, cwd}

      {:ok, missing}
    end
  end

  defp prunable(move, roots) do
    Files.checkouts(roots)
    |> Enum.reduce_while({:ok, []}, fn {repo, _}, {:ok, acc} ->
      case git(move, repo, ["worktree", "list", "--porcelain"]) do
        {out, 0} ->
          lines = Enum.filter(String.split(out, "\n"), &String.starts_with?(&1, "prunable"))
          {:cont, {:ok, if(lines == [], do: acc, else: acc ++ [{:prunable, repo, lines}])}}

        {out, status} ->
          {:halt, {:unknown, {:git, repo, status, out}}}
      end
    end)
  end

  # The agents of this host: another's folders are not on this machine.
  defp agent_cwds(path, host) do
    sql = "SELECT name, cwd, status, session_id FROM agents WHERE cwd IS NOT NULL"

    with true <- File.exists?(path) || {:unknown, {:no_db, path}},
         {:ok, db} <- Exqlite.Sqlite3.open(path, mode: :readonly) do
      try do
        with {:ok, columns} <- rows(db, "SELECT name FROM pragma_table_info('agents')", []),
             {own, args} = Encoded.own(List.flatten(columns), host, 1),
             {:ok, rows} <- rows(db, sql <> own, args),
             do: {:ok, rows},
             else: ({:error, reason} -> {:unknown, {:sqlite, path, reason}})
      after
        Exqlite.Sqlite3.close(db)
      end
    else
      {:error, reason} -> {:unknown, {:sqlite, path, reason}}
      unknown -> unknown
    end
  end

  defp rows(db, sql, args) do
    with {:ok, stmt} <- Exqlite.Sqlite3.prepare(db, sql),
         :ok <- Exqlite.Sqlite3.bind(stmt, args),
         do: Exqlite.Sqlite3.fetch_all(db, stmt)
  end

  @doc """
  The dry run's check (see the moduledoc), with the journal as `Journal.read/1` gave it: each
  home's lock taken and given back at once. Answers `:ok` or the first refusal:
  `{:not_root, uid}`, `{:no_user, user}`, `{:not_primary_group, facts}`, `{:journal_differs,
  path}`, `{:missing, old}`, `{:target_exists, new}`, `{:no_parent, new}`, `{:not_drained,
  running}`, `{:opaque, list}`, `{:on_another_device, paths}`, `{:first_missing, path}`,
  `{:sealed_exists, path}`, `{:mount_point, old}`, `{:not_a_host, host, hosts}`, and
  `{:ambiguous_folders, [{name, paths}]}`, two folders that encode as one project folder of a
  moved account and map apart: a person removes or renames one of them
  (`Files.ambiguous_folders/3`).
  """
  @spec check(t, nil | map) :: :ok | {:refused, term} | {:unknown, term}
  def check(%__MODULE__{} = move, journal) do
    with :ok <- root(move),
         {:ok, _ids} <- ids(move),
         :ok <- places(move, journal),
         :ok <- firsts(move, journal),
         :ok <- not_mounted(move),
         :ok <- drained(move),
         :ok <- readable(move),
         :ok <- unambiguous(move, journal),
         do: apart(move, journal)
  end

  # Before a first run, as `repositories/2`, each tree to copy across filesystems is walked once
  # (`Listing.take/3`) for entries on another device: the copy skips them (F-939, `HomeMove.tla`'s
  # MoveApart). A tree moved by a rename keeps them. A run that goes on from the journal may
  # have copied its trees, and the remove refuses such an entry by name.
  defp apart(move, journal) do
    if journal != nil and MapSet.size(journal.done) > 0, do: :ok, else: unnamed_apart(move)
  end

  # Before a first run, the project folders' names are read as the prepare reads them
  # (`Prepare.words/2`), which refuses two folders that encode as one project folder and map
  # apart, `{:ambiguous_folders, list}`. A held tree's hold reads them again, for a folder made
  # after its prepare.
  defp unambiguous(move, journal), do: with({:ok, _move} <- worded(move, journal), do: :ok)

  # The names, read once in a run that needs them, before anything changes: a first run, and a
  # run with a prepared tree before the rewrite. The holds take them. A held tree this run will
  # not hold again, as its placing began or `move 0` is done, compares them with its hold's
  # (`Hold.names/2`): a home that went by rename, or a tree not prepared, may have a project
  # folder made after the hold.
  defp worded(move, journal) do
    done = if journal, do: journal.done, else: MapSet.new()
    prepared = Enum.any?(pairs(move), fn {_, new} -> Hold.prepared?(new) end)

    if MapSet.size(done) == 0 or (prepared and not MapSet.member?(done, "rewrite")) do
      with {:ok, ways} <- ways(move),
           {:ok, words} <- Prepare.words(move, ways),
           :ok <- names_held(move, journal, words),
           do: {:ok, %{move | words: words}}
    else
      {:ok, move}
    end
  end

  defp names_held(_move, nil, _words), do: :ok

  defp names_held(move, journal, words) do
    holds_done = MapSet.member?(journal.done, "move 0")

    Enum.find_value(pairs(move), :ok, fn {_, new} ->
      if Hold.prepared?(new) and held?(move, new) and (holds_done or placing?(move, new)) do
        with :ok <- Hold.names(new, words), do: nil
      end
    end)
  end

  defp unnamed_apart(move) do
    found =
      Enum.reduce_while(pairs(move), {:ok, []}, fn {old, new}, {:ok, acc} ->
        with :copy <- how(move, old, new),
             {:ok, _list, apart} <- Listing.take(old, move.programs.find) do
          {:cont, {:ok, acc ++ apart}}
        else
          {:unknown, _} = unknown -> {:halt, unknown}
          _rename_or_done -> {:cont, {:ok, acc}}
        end
      end)

    with {:ok, apart} <- found do
      case apart -- move.left_out do
        [] -> :ok
        unnamed -> {:refused, {:on_another_device, unnamed}}
      end
    end
  end

  # Before the move, each file `first` names is at its old path. A run that goes on from its
  # journal may find it at neither name, between `move 0` and a folder's rename: the `prove`
  # refuses a missing one then.
  defp firsts(_move, %{}), do: :ok

  defp firsts(move, nil) do
    back = for {old, new} <- mapping(move), do: {new, old}
    back = Enum.sort_by(back, &(-byte_size(elem(&1, 0))))

    case Enum.find(move.first, &(not Files.exists?(Files.replace(&1, back)))) do
      nil -> :ok
      path -> {:refused, {:first_missing, path}}
    end
  end

  @doc """
  Where the check reads the mount table when `new/1` is given no `mountinfo`: the kernel's
  `/proc/self/mountinfo` on Linux, and `nil` on any other system, which has no such file. With
  `nil`, an old place is a mount point when its device differs from its parent folder's.

      iex> CodingAgentFramework.HomeMove.mount_table() in ["/proc/self/mountinfo", nil]
      true
  """
  @spec mount_table() :: String.t() | nil
  def mount_table do
    if :os.type() == {:unix, :linux}, do: "/proc/self/mountinfo", else: nil
  end

  # An old place that is a mount point cannot be renamed, by the move or by the seal (F-911).
  # Linux's mount table names it whatever the device: a bind mount of the same filesystem among
  # them. A btrfs subvolume has a device of its own and is no mount point, and a rename moves it,
  # so the device is compared only where there is no mount table.
  defp not_mounted(move) do
    with {:ok, mounted?} <- mount_points(move.mountinfo) do
      case Enum.find(pairs(move), fn {old, _} -> mounted?.(old) end) do
        nil -> :ok
        {old, _} -> {:refused, {:mount_point, old}}
      end
    end
  end

  defp mount_points(nil), do: {:ok, &other_device?/1}

  defp mount_points(path) do
    case File.read(path) do
      {:ok, text} ->
        points =
          for line <- String.split(text, "\n", trim: true),
              into: MapSet.new(),
              do: unescape(Enum.at(String.split(line, " "), 4))

        {:ok, &MapSet.member?(points, &1)}

      {:error, reason} ->
        {:unknown, {:mountinfo, path, reason}}
    end
  end

  # An old place already moved is not there, and no mount point.
  defp other_device?(old) do
    with {:ok, %{major_device: here}} <- File.stat(old),
         {:ok, %{major_device: parent}} <- File.stat(Path.dirname(old)) do
      here != parent
    else
      {:error, _} -> false
    end
  end

  # The mount table writes a space, a tab, a newline and a backslash in octal, a space as `\040`.
  defp unescape(path) do
    Regex.replace(~r/\\([0-7]{3})/, path, fn _, octal -> <<String.to_integer(octal, 8)>> end)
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
      case Drain.check(home, move.programs.ps, move.host) do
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

      # The seal would take it for a place made again after its rename (F-911).
      old = Enum.find(pairs(move), fn {old, _} -> Files.exists?(sealed(old)) end) ->
        {:refused, {:sealed_exists, sealed(elem(old, 0))}}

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
    # A journal written before F-979 names no host, and its move can still go on.
    if plan in [plan_line(move), plan_line(%{move | host: nil})],
      do: :ok,
      else: {:refused, {:journal_differs, journal(move)}}
  end

  # The new home, made with the old one's mode (no setuid, setgid or sticky bit), its journal,
  # both synced, and its lock taken, unless a run before this one made them. Answers the locks
  # it took, for the run to keep.
  defp begin(%__MODULE__{home: {old, new}} = move, nil) do
    if not File.exists?(new) do
      File.mkdir!(new)
      File.chmod!(new, Bitwise.band(File.stat!(old).mode, 0o777))
    end

    Journal.start(journal(move), plan_line(move))

    with :ok <- synced(move, [new, Path.dirname(new)]),
         {:ok, held} <- Drain.hold(new),
         do: {:ok, List.wrap(held)}
  end

  defp begin(_move, _journal), do: {:ok, []}
end
