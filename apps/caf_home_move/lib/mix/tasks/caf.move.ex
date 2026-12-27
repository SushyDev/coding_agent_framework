defmodule Mix.Tasks.Caf.Move do
  @shortdoc "Moves a workstation's framework data to the caf user (dry run by default)"

  @moduledoc """
  Moves the framework home, the Claude account homes and the other trees it names to their new
  places under the `caf` user, and rewrites every stored path (`CodingAgentFramework.HomeMove`).
  The operator runs it as root, once, with the tree and every agent stopped. Without `--apply`
  it is a dry run: it runs the check and prints every move, rename, rewrite, repair, chown and
  removal with counts, and changes nothing.

      mix caf.move --old-home /home/me/agents --new-home /var/lib/caf/agents \\
        --tree /home/me/.claude-a=/var/lib/caf/accounts/a --rename checkouts=projects \\
        --user caf --group caf --host laptop
      nice -n 19 mix caf.move --config move.json --prepare
      mix caf.move --config move.json --apply
      mix caf.move --config move.json --apply --after --remove-old

  Options:

    * `--old-home`, `--new-home`: the framework home's old and new place;
    * `--tree OLD=NEW`: another tree, such as an account home (repeat it);
    * `--private-tree OLD=NEW`: another tree the group may not read, such as the agents'
      database's data directory, which keeps the owner's bits alone (`0700`) (repeat it);
    * `--rename FROM=TO`: a folder inside the home renamed on the way (repeat it);
    * `--leave-out PATH`: an entry on another device (a mount, a btrfs subvolume) inside a tree
      the move leaves at its old place; the check refuses such an entry it does not name
      (repeat it);
    * `--first PATH`: a file in a new tree that an agent reads the moment it starts, such as an
      account's settings with its hooks; the step `prove` refuses an old path in it, and the
      check refuses it missing (repeat it);
    * `--user`, `--group`: who the trees go to;
    * `--host NAME`: this machine's name in the store's rows, the app's `workstation`. The move
      waits for this host's agents and rewrites this host's rows, and lists what it leaves in
      another host's. It has no default, and a name none of the store's own rows has is refused
      (F-979);
    * `--config FILE`: the same as JSON, `{"home": {"old": …, "new": …}, "trees": [{"old": …,
      "new": …, "group_read": false}], "renames": [{"from": "checkouts", "to": "projects"}], "user": "caf",
      "group": "caf", "host": "laptop", "left_out": ["/data/a/mnt"], "first": ["/var/lib/caf/accounts/a/settings.json"]}`;
      a flag given too is refused;
    * `--prepare`: while agents run, before `--apply`, as root or as a user who may write
      beside both places: clone each tree to copy into an early tree beside its new place, and
      record each file (`CodingAgentFramework.HomeMove.Prepare`). Start it under `nice -n 19`:
      it refuses to run at any other priority, `{:not_nice, n}`. It prints a progress line
      every 10 s, and can be stopped at any moment: it writes nothing in the old trees. Run
      again, it starts anew;
    * `--apply`: run the steps through `seal` under the hold; refused unless run as root. Then
      the app may start at the new home;
    * `--after`: with `--apply`, the second call, while agents run: the `verify`, refused unless
      the journal holds the `seal` (F-911). An old path in a file written after the seal is
      listed, and passes;
    * `--remove-old`: with `--after`, remove what is left at the old places once a verify has
      passed;
    * `--until STEP`: with `--apply`, stop after that step (`move 0`, `rewrite`, `verify`, …);
      a name that is no step is refused, `{:unknown_step, name}`.

  With `--apply`, each step prints a line at its begin and end, and one every 10 s while its
  walks go on: the step, its counts and the seconds since it began.

  `git`, `id`, `ps`, `chown`, `sync`, `cp`, `find`, `stat` and `mkdir` are found on
  `PATH`, and `sh` with `--prepare`. The task compiles nothing: compile the project as
  its own user first, so the build stays that user's.
  """

  use Mix.Task

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.Prepare

  @switches [
    old_home: :string,
    new_home: :string,
    tree: :keep,
    private_tree: :keep,
    rename: :keep,
    leave_out: :keep,
    first: :keep,
    user: :string,
    group: :string,
    host: :string,
    config: :string,
    apply: :boolean,
    prepare: :boolean,
    remove_old: :boolean,
    after: :boolean,
    until: :string
  ]

  @impl Mix.Task
  def run(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: @switches)

    if rest != [] or invalid != [],
      do: Mix.raise("caf.move: unknown arguments #{inspect(rest ++ invalid)}")

    if opts[:after] && !opts[:apply], do: Mix.raise("caf.move: --after needs --apply")
    if opts[:remove_old] && !opts[:after], do: Mix.raise("caf.move: --remove-old needs --after")
    if opts[:prepare] && opts[:apply], do: Mix.raise("caf.move: --prepare goes before --apply")

    with {:ok, fields} <- fields(opts),
         {:ok, programs} <- programs(),
         {:ok, move} <- HomeMove.new(fields ++ [programs: programs]) do
      cond do
        opts[:prepare] -> prepare(move)
        opts[:apply] -> apply_move(move, opts)
        true -> dry_run(move)
      end
    else
      {:refused, {:bad_host, _}} = refused ->
        Mix.raise(
          "caf.move: #{inspect(refused)}: name this machine as the app's workstation does, with " <>
            "--host or as \"host\" in the config file"
        )

      other ->
        Mix.raise("caf.move: #{inspect(other)}")
    end
  end

  defp fields(opts) do
    flags = Keyword.drop(opts, [:config, :apply, :prepare, :after, :remove_old, :until])

    case opts[:config] do
      nil -> {:ok, from_flags(opts)}
      _ when flags != [] -> {:refused, {:config_and_flags, Keyword.keys(flags)}}
      file -> from_file(file)
    end
  end

  defp from_flags(opts) do
    [
      home: {opts[:old_home], opts[:new_home]},
      trees:
        for(t <- Keyword.get_values(opts, :tree), do: pair(t)) ++
          for(t <- Keyword.get_values(opts, :private_tree), do: private(pair(t))),
      renames: for(r <- Keyword.get_values(opts, :rename), do: pair(r)),
      user: opts[:user],
      group: opts[:group],
      host: opts[:host],
      left_out: Keyword.get_values(opts, :leave_out),
      first: Keyword.get_values(opts, :first)
    ]
  end

  defp private({old, new}), do: {old, new, group_read: false}

  defp pair(text) do
    case String.split(text, "=", parts: 2) do
      [a, b] -> {a, b}
      _ -> Mix.raise("caf.move: #{inspect(text)} is not OLD=NEW")
    end
  end

  defp from_file(file) do
    with {:ok, text} <- File.read(file),
         {:ok, %{"home" => %{"old" => old, "new" => new}} = json} <- JSON.decode(text) do
      {:ok,
       [
         home: {old, new},
         trees: for(%{"old" => o, "new" => n} = t <- json["trees"] || [], do: tree(o, n, t)),
         renames: for(%{"from" => f, "to" => t} <- json["renames"] || [], do: {f, t}),
         user: json["user"],
         group: json["group"],
         host: json["host"],
         left_out: json["left_out"] || [],
         first: json["first"] || []
       ]}
    else
      other -> {:refused, {:config, file, other}}
    end
  end

  defp tree(old, new, %{"group_read" => false}), do: {old, new, group_read: false}
  defp tree(old, new, _json), do: {old, new}

  defp programs do
    found =
      for name <- [:git, :id, :ps, :chown, :sync, :cp, :find, :stat, :mkdir],
          into: %{},
          do: {name, System.find_executable(to_string(name))}

    case Enum.find(found, &is_nil(elem(&1, 1))) do
      nil -> {:ok, found}
      {name, nil} -> {:refused, {:no_program, name}}
    end
  end

  defp dry_run(move) do
    case HomeMove.plan(move) do
      {:ok, %{check: check, actions: actions}} ->
        Enum.each(actions, &Mix.shell().info(line(&1)))
        Mix.shell().info("")
        Mix.shell().info("counts: " <> counts(actions))
        Mix.shell().info("check: " <> inspect(check))
        Enum.each(not_drained(check), &Mix.shell().info(&1))
        Mix.shell().info("dry run: nothing changed; --apply runs it")

      other ->
        Mix.raise("caf.move: #{inspect(other)}")
    end
  end

  # The prepare runs beside the agents, at the lowest priority. A `renice` of the VM's pid
  # would change one thread, not the programs it starts, so the operator starts it under
  # `nice -n 19`, and the task reads the priority of a program it starts.
  defp prepare(move) do
    with sh when is_binary(sh) <- System.find_executable("sh") || {:refused, {:no_program, :sh}},
         {:ok, 19} <- Prepare.niceness(sh, move.programs.ps),
         {:ok, trees} <- Prepare.run(move, progress: &progress/1) do
      Enum.each(trees, fn {old, answer} ->
        Mix.shell().info("prepare #{old}: #{inspect(answer)}")
      end)
    else
      {:ok, nice} when is_integer(nice) ->
        Mix.raise(
          "caf.move: {:refused, {:not_nice, #{nice}}}: start the prepare as " <>
            "`nice -n 19 mix caf.move --prepare …`, so it and every program it starts run " <>
            "at the lowest priority"
        )

      other ->
        Mix.raise("caf.move: #{inspect(other)}")
    end
  end

  defp apply_move(move, opts) do
    run_opts = [
      remove_old: opts[:remove_old] || false,
      after: opts[:after] || false,
      until: opts[:until],
      progress: &progress/1
    ]

    result = HomeMove.run(move, run_opts)

    # The list stays in the journal: a later call, a refused one too, prints it again.
    if opts[:after] do
      case HomeMove.written_after_start(move) do
        {:ok, later} -> Enum.each(later, &Mix.shell().info(line(&1)))
        other -> Mix.shell().info("written after the start: #{inspect(other)}")
      end
    end

    case result do
      {:ok, steps} ->
        Enum.each(steps, fn {step, what} -> Mix.shell().info("#{step}: #{inspect(what)}") end)

        for {"rewrite", %{binary_left: binaries}} <- steps,
            binary <- binaries,
            do: Mix.shell().info(line(binary))

        for {"rewrite", %{kept: kept, foreign: foreign, other_host: others}} <- steps,
            item <- Enum.map(kept, &{:kept, &1}) ++ foreign ++ others,
            do: Mix.shell().info(line(item))

      other ->
        Enum.each(not_drained(other), &Mix.shell().info(&1))
        Mix.raise("caf.move: #{inspect(other, limit: 1_000)}")
    end
  end

  # One line per report: the step, its counts and the seconds since it began. No path.
  @doc false
  def progress(%{step: step, phase: phase, seconds: seconds} = p) do
    counts = for key <- [:entries, :files, :bytes], Map.has_key?(p, key), do: "#{key} #{p[key]}"
    Mix.shell().info(Enum.join(["#{step} #{phase}" | counts], ", ") <> " (#{seconds} s)")
  end

  @doc false
  def line({:move, old, new, how}), do: "move #{old} -> #{new} (#{how})"
  def line({:rename, from, to}), do: "rename #{from} -> #{to}"
  def line({:text, path, n}), do: "rewrite text #{path} (#{n} paths)"
  def line({:text, path, n, :tracked}), do: "rewrite text #{path} (#{n} paths, tracked by git)"
  def line({:link, path, from, to}), do: "rewrite link #{path}: #{from} -> #{to}"

  def line({:sqlite, path, table, column, n}),
    do: "rewrite sqlite #{path} #{table}.#{column} (#{n} rows)"

  def line({:folder, from, to}), do: "rename folder #{from} -> #{to}"
  def line({:repair, repo, worktrees}), do: "repair #{repo} (#{length(worktrees)} worktrees)"

  def line({:chown, tree, user, group, n, true}),
    do: "chown #{tree} to #{user}:#{group}, g+rX,g-w,o-rwx (#{n} entries)"

  def line({:chown, tree, user, group, n, false}),
    do: "chown #{tree} to #{user}:#{group}, g-rwx,o-rwx (#{n} entries)"

  def line({:hardlinked, path}), do: "leave #{path} alone: another name links to it"
  def line({:mount_skipped, path}), do: "skip #{path}: a mount point, not walked"

  def line({:binary, folder, n}),
    do:
      "leave #{folder}: #{n} binary files hold an old path, not rewritten; " <>
        "rebuild it as the user (mix deps.get, mix compile --force)"

  def line({:repack, repo, n}),
    do: "repack #{repo}: #{n} git objects have another name, by hard links"

  def line({:cwd_missing, name, cwd}),
    do: "agent #{name}: its folder #{cwd} is gone, and the verify refuses it; end the agent first"

  def line({:chown_skipped, tree}), do: "chown #{tree} skipped"
  def line({:remove, old}), do: "remove #{old} (only with --remove-old, after a verify passed)"

  def line({:kept, path}),
    do: "keep #{path} as it is: a log read by byte offset; its old paths stay, journaled"

  def line({:foreign, path, table, column, n}),
    do:
      "list #{path} #{table}.#{column} (#{n} rows): not the framework's file, its values hold " <>
        "an old path in a form the move cannot read; left as they are"

  def line({:other_host, path, table, column, host, n}),
    do:
      "leave #{path} #{table}.#{column} (#{n} rows of host #{host}): " <>
        "a path there is on that host, which does not move"

  def line({:owner, path, table, column, n}),
    do: "reset #{path} #{table}.#{column} (#{n} rows): the owner's function, offsets read again"

  def line({:opaque, what}), do: "refuse: #{opaque(what)}"

  # The text claims no cause: an agent may have written the old path, or appended to a file the
  # rewrite missed (F-911).
  def line({:written_after_start, {:not_owned, path, uid, gid}}),
    do: "#{path} is owned by #{uid}:#{gid}, not the user, and was written after the start"

  def line({:written_after_start, item}),
    do: "#{elem(item, 1)} holds an old path, and was written after the start"

  @doc """
  What to do before the move goes on, one line each: from a `{:not_drained, running}` or an
  `{:opaque, list}` refusal of a run's or the dry run's check, and from the seal's or the
  remove's `{:remade_at_old, old}` (`remade_at_old/1`); nothing for any other answer.
  """
  def not_drained({:refused, {:not_drained, running}}), do: Enum.map(running, &ending/1)

  def not_drained({:refused, {:opaque, opaque}}),
    do: Enum.map(opaque, &"#{opaque(&1)}: declare it in HomeMove.Encoded, or end what holds it")

  def not_drained({:refused, {:not_a_host, host, hosts}}),
    do: [
      "no row of the store is of host #{host}, so nothing was read: name this machine as the " <>
        "app's workstation does (--host); the store has rows of #{Enum.join(hosts, ", ")}"
    ]

  def not_drained({:refused, {step, {:remade_at_old, old}}}) when step in ["seal", "remove"],
    do: [remade_at_old(old)]

  def not_drained(_other), do: []

  @doc """
  What the operator reads when the seal or the remove finds an old place made again (F-911):
  what it means, and what to do.
  """
  @spec remade_at_old(String.t()) :: String.t()
  def remade_at_old(old),
    do:
      "#{old} was made again after the move renamed it to #{HomeMove.sealed(old)}: " <>
        "something still uses the old path, such as an app started with the old home. " <>
        "Stop it, make its configuration name the new home, move #{old} away, and run the " <>
        "move again"

  defp ending({:job, id, state, %{ends: :app_start} = job}),
    do:
      "end job #{id} (#{state}#{on(job)}): start the app once and stop it; " <>
        "its start marks the job interrupted, as nothing of it reached a host"

  defp ending({:job, id, state, %{ends: :cancel} = job}),
    do:
      "end job #{id} (#{state}#{on(job)}): with the app started, cancel it " <>
        "(Jobs.cancel/2, or its run's cancel) or let it reach its deadline; " <>
        "stop the app once its row reads ended"

  defp ending({:move, name, phase}),
    do:
      "end agent #{name}'s move (#{phase}): with the app started, let it end or cancel it " <>
        "(Mover.cancel/3); stop the app once the agent's row names no move"

  defp ending({:start, kind, id, name, status}),
    do:
      "settle #{kind} start #{id} of #{name} (#{status}): with the app started, let it start " <>
        "or answer its wait with leave (answer_wait/4 of #{owner(kind)}); stop the app once " <>
        "it is settled"

  defp ending({:home_held, lock}), do: "stop the app that holds #{lock}"
  defp ending({kind, name, pid}), do: "stop #{kind} #{name} (pid #{pid})"

  defp ending({kind, name, pid, :unknown}),
    do: "stop #{kind} #{name} (pid #{pid}), or show that it does not run: ps could not judge it"

  defp owner(:main), do: "Mains"
  defp owner(:delegate), do: "Delegates"

  defp opaque({:undecodable, path, table, column, rowid}),
    do: "#{path} #{table}.#{column} row #{rowid} does not decode"

  defp opaque({:key_clash, path, table, column, rowid, key}),
    do: "#{path} #{table}.#{column} row #{rowid}: two keys would become #{inspect(key)}"

  defp opaque({:left, path, table, column, rowid}),
    do: "#{path} #{table}.#{column} row #{rowid} keeps an old path the rewrite cannot reach"

  defp opaque({:undeclared, path, table, column, n}),
    do: "#{path} #{table}.#{column} (#{n} rows) holds an old path encoded, and is not declared"

  defp opaque({:compressed, path, table, column, n}),
    do: "#{path} #{table}.#{column} (#{n} rows) holds compressed terms, and is not declared"

  defp on(job) do
    [host: job.host, run: job.run, deadline: job.deadline]
    |> Enum.reject(&(elem(&1, 1) in [nil, ""]))
    |> Enum.map_join(fn {key, value} -> ", #{key} #{value}" end)
  end

  @doc false
  def counts(actions) do
    actions
    |> Enum.frequencies_by(&elem(&1, 0))
    |> Enum.sort()
    |> Enum.map_join(", ", fn {kind, n} -> "#{n} #{kind}" end)
  end
end
