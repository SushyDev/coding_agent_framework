defmodule CodingAgentFramework.Copies.Held do
  @moduledoc """
  The steps a program held on a host takes in a copy, shared by `Jobs` and `Services` (see
  "Hosts" in `docs/design.md` and `model/tla/Copy.tla`): the copy's turn and sync
  (`CodingAgentFramework.Copies`), the host's directory, the hold under dtach of a small
  wrapper with its record (`CodingAgentFramework.Holder.Process`), and the start's settle, after which the turn goes
  back. Pure functions over a context; each call works in its caller's process.

  What the program is, how its host is read and what its row says stay with the caller: the
  settle takes a `read` and a `write` function.

    * `read.(:reply)` is what dtach's held reply means (a job is live; a service reads its pid);
    * `read.(:cut)` is a read of the host once the start's deadline has passed, since a start
      whose reply was cut may still land until then;
    * `write.(seen)` writes the row for `{:ok, seen}` or `{:refused, {:start, reason}}`, and
      answers the call.

  A read that answers `{:unknown, _}` leaves the turn held and the row as it is, for a later
  settle (`settle_cut/4`). So does a write that answers `{:unknown, _}`: the row still says the
  start is under way.

      {:ok, ctx} = Held.context(%{hosts: hosts, copies: copies},
        %{host: "box", project: "web", copy: "fix-login", kind: "jobs", name: "j7", run: "j7"}, 5_000)
      {:ok, %{record: _}} = Held.ready(ctx, worktree, [sync_timeout: 60_000], &mark_refused/1)
      reply = Held.hold(ctx, wrapper, ["caf-job", ctx.path], argv, [])
      Held.settle(ctx, reply, until, read, write)
  """

  alias CodingAgentFramework.{Copies, Holder, Hosts, Shell}
  alias CodingAgentFramework.Copies.{Keep, Setup}

  require Logger

  @call 5_000
  # $1 mkdir, $2 rm, $3 the directory; then files an earlier start of the name left.
  @prepare ~S"""
  m=$1 r=$2 d=$3; shift 3
  "$m" -p "$d" || exit 1
  [ "$#" -eq 0 ] || "$r" -f -- "$@"
  """

  @type ctx :: map
  @type where :: %{
          host: String.t(),
          project: String.t(),
          copy: String.t(),
          kind: String.t(),
          name: String.t(),
          run: String.t()
        }

  @doc """
  The context of the program `where` names: its host's programs, its copy (the group `where.copy`
  with the project's own tree, `Copies.own_tree/2`) and `path`, the own tree's folder (F-615),
  a `Holder` of `<dir>/<kind>` on the host whose shell runs wait `timeout` ms and its records
  (`procs`, a `Holder.Process`; the host's programs then name ps, kill and sleep), `dir` and `base`
  (`<dir>/<kind>/<name>`, for the caller's own files). `config` holds `:hosts`, each host's
  name to `%{programs: programs, dir: dir}` and optionally `env`, the environment every
  program held on that host runs in before its own (`{name, value}` pairs: the home's tool
  state, `CodingAgentFramework.ToolHome.env/2`, and the host's `PATH`, F-155), and `:copies`,
  the `Copies` server. `run` names the copy's turn; `name` the socket. On a host reached over
  ssh, that environment ends with `Copies.git_env/1` (F-358), in place of any of its names the
  entry gives, so a program held there reads this machine's git config.
  An entry may name `copies`, its host's `%{max: count, floor: bytes}` (F-667): `ready/4` then
  evicts copies of the host before it syncs a new copy.

  A host whose entry is `%{hosts: server}` is read from that `CodingAgentFramework.Hosts` in
  `mode`: `:place` for new work, which finds the host's programs within `timeout` and answers
  why the work cannot go there, and `:reach` (the default) for work already placed (`host/4`).

      iex> {:refused, {:no_host, "box"}} =
      ...>   CodingAgentFramework.Copies.Held.context(%{hosts: %{}, copies: nil},
      ...>     %{host: "box", project: "p", copy: "w", kind: "jobs", name: "j", run: "j"}, 1_000)
  """
  @spec context(map, where, pos_integer, Hosts.mode()) ::
          {:ok, ctx} | {:refused, term} | {:unknown, term}
  def context(%{hosts: hosts, copies: copies}, where, timeout, mode \\ :reach) do
    with {:ok, %{programs: programs, dir: dir} = on} <- host(hosts, where.host, mode, timeout),
         group = %{programs: programs, dir: dir, project: where.project, name: where.copy},
         {:ok, _group} <- Copies.place(group),
         kind_dir = Path.join(dir, where.kind),
         {:ok, holder} <- Holder.new(programs, kind_dir, timeout: timeout),
         {:ok, procs} <- Holder.Process.new(programs, holder),
         {:ok, tree} <- Copies.own_tree(copies, where.project),
         copy = Map.put(group, :tree, tree),
         {:ok, {path, _lock}} <- Copies.tree(copy) do
      {:ok,
       %{
         copies: copies,
         copy: copy,
         programs: programs,
         env: host_env(Map.get(on, :env, []), Copies.git_env(copy)),
         holder: holder,
         procs: procs,
         path: path,
         dir: kind_dir,
         base: Path.join(kind_dir, where.name),
         name: where.name,
         run: where.run,
         evict: Map.get(on, :copies)
       }}
    end
  end

  # The framework's git config of another host (F-358) comes after the entry's env and takes
  # its place, so no `env` of the host's own config applies; a job's own `env` still comes last.
  defp host_env(env, []), do: env

  defp host_env(env, git) do
    names = for {name, _} <- git, do: name
    Enum.reject(env, fn {name, _} -> name in names end) ++ git
  end

  @doc """
  The host `name` of `hosts` as `context/4` reads it: an entry of the map as it is, or, for an
  entry `%{hosts: server}`, what `CodingAgentFramework.Hosts.reach/4` answers in `mode`.
  """
  @spec host(map, String.t(), Hosts.mode(), pos_integer) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def host(hosts, name, mode, timeout) do
    case Map.fetch(hosts, name) do
      {:ok, %{hosts: server}} -> Hosts.reach(server, name, mode, timeout)
      {:ok, host} -> {:ok, host}
      :error -> {:refused, {:no_host, name}}
    end
  end

  @doc """
  The copies of agent `name`'s worktree of `project` that `Copies` knows, on every host, for a
  sweep that removed the tree (F-323, `Start.tla`'s CopyRemoved): the tree's own copy, `name`,
  and the copy of each git worktree nested in it, `name+<folder>+…` (F-460), since they go
  with it. Each is `%{host: host, name: copy, path: path, remove: remove}`: `copy` the copy's
  name, `path` its folder on the host, from the entry's `dir` with no ssh (nil when `config`
  names no `dir` for the host), and `remove` a function of no arguments that reaches the host
  (`host/4`, `:reach`) and removes the copy (`CodingAgentFramework.Copies.remove/3`), each
  within `timeout` ms. Nothing is reached or removed until `remove` is called. Answers
  `{:unknown, reason}` when `Copies` does not answer.

      {:ok, [%{host: "mac", name: "app-fix", path: "/srv/caf/copies/app/app-fix", remove: remove}]} =
        Held.of_worktree(%{hosts: hosts, copies: copies}, "app", "app-fix", 30_000)
      {:ok, :removed} = remove.()
  """
  @spec of_worktree(map, String.t(), String.t(), pos_integer) ::
          {:ok,
           [%{host: String.t(), name: String.t(), path: String.t() | nil, remove: (-> term)}]}
          | {:unknown, term}
  def of_worktree(config, project, name, timeout),
    do: listed(config, project, timeout, &(&1 == name or String.starts_with?(&1, name <> "+")))

  @doc """
  The copies of the git worktrees nested in `project`'s checkout, `+checkout+<folder>+…`
  (F-460), whose folder under `checkout` is no longer a folder on the workstation, in the
  shape `of_worktree/4` answers. A sweep that removes copies of `project` removes these too:
  nothing else ends such a tree for the framework, as Claude Code removes its own worktrees.
  A copy taken again later is made again by its next sync, so a removal never loses work: it
  takes the copy's turn, as every removal does, and is refused while a run holds it.

      {:ok, [%{name: "+checkout+.claude+worktrees+w1"}]} =
        Held.gone_nested(%{hosts: hosts, copies: copies}, "app", "/srv/app", 30_000)
  """
  @spec gone_nested(map, String.t(), String.t(), pos_integer) ::
          {:ok,
           [%{host: String.t(), name: String.t(), path: String.t() | nil, remove: (-> term)}]}
          | {:unknown, term}
  def gone_nested(config, project, checkout, timeout) do
    listed(config, project, timeout, fn
      "+checkout+" <> folders -> not File.dir?(Path.join([checkout | String.split(folders, "+")]))
      _name -> false
    end)
  end

  @doc """
  What a sweep does with the copies of the worktree it removed, `%{project:, name:, path:}`. It takes
  the worktree off the rows of the numbered copies at once (`CodingAgentFramework.Copies.forget/2`,
  F-923), since they stay. It answers the copies to remove: `of_worktree/4`'s, and with the project's
  `checkout`, `gone_nested/4`'s.

      {:ok, [%{host: "mac", name: "app-fix"}]} =
        Held.swept(config, %{project: "app", name: "app-fix", path: "/w/app-fix"}, nil, 30_000)
  """
  @spec swept(map, map, String.t() | nil, pos_integer) :: {:ok, [map]} | {:unknown, term}
  def swept(config, %{project: project, name: name, path: path}, checkout, timeout) do
    with {:ok, _} <- Copies.forget(config.copies, path),
         {:ok, own} <- of_worktree(config, project, name, timeout),
         {:ok, gone} <-
           if(checkout, do: gone_nested(config, project, checkout, timeout), else: {:ok, []}),
         do: {:ok, own ++ gone}
  end

  defp listed(%{hosts: hosts, copies: copies}, project, timeout, take?) do
    case Copies.turns(copies) do
      rows when is_list(rows) ->
        {:ok,
         for %{project: ^project, name: name, host: host} <- rows, take?.(name) do
           %{
             host: host,
             name: name,
             path: copy_path(hosts, host, project, name),
             remove: fn -> remove(hosts, copies, host, project, name, timeout) end
           }
         end}

      unknown ->
        unknown
    end
  end

  defp copy_path(hosts, host, project, name) do
    with %{dir: dir} when is_binary(dir) <- Map.get(hosts, host),
         {:ok, {path, _lock}} <- Copies.place(%{dir: dir, project: project, name: name}) do
      path
    else
      _ -> nil
    end
  end

  defp remove(hosts, copies, host, project, name, timeout) do
    with {:ok, %{programs: programs, dir: dir}} <- host(hosts, host, :reach, timeout) do
      copy = %{programs: programs, dir: dir, project: project, name: name}
      Copies.remove(copies, copy, timeout: timeout)
    end
  end

  @doc """
  Takes the copy's turn, syncs it from `worktree`, makes the program's directory on the host
  and removes the files named in `:clear`. Answers the sync's `{:ok, %{record: record, files:
  n}}`, the turn `synced`: the caller marks the start with `starting/2` once its own row says
  so (F-746). Each refusal of the take, the sync or the
  directory is handed to `refused` first, which marks the caller's row; a refused directory
  gives the turn back. Options: `:sync_timeout` (60 s), `:lock_wait` (30 s), `:reaper` and
  `:fetch` for the sync; `:clear`, paths on the host.

  `:first_sync_timeout` (F-711): the bound of each tree's sync in a group with no completed
  sync on its host yet (`Copies.first?/2`, read once the turn is taken), where the push sends
  every object and the rsync every file. Without it, every sync has `:sync_timeout`. A first
  sync that was cut leaves the group first, so the next one has the longer bound too.

  `:beside` (F-611, F-615, `model/tla/Beside.tla`), as `Copies.beside/2` answers it: sibling
  checkouts, each synced first, in order, into its own tree of the run's group on the host,
  `%{ctx.copy | tree: name}`, beside the run's own tree, under the group's one turn and lock,
  with the same timeout and lock wait. A sibling whose sync is refused refuses the run
  `{:refused, {:beside, name, reason}}`, handed to `refused` first, before the run's own tree
  is synced. A sync of any tree refused before it began gives the group's turn back at once
  (`Beside.tla`'s `Unready`); a cut one keeps it as `Copies` does.

  Setup steps (F-617, `model/tla/CopySetup.tla`): once every tree is synced, each step the
  project declares (`Copies.setup_of/2`) runs in turn by `Copies.setup/5`, each sibling's first,
  in the order of `:beside`, then the own tree's. Each runs in the host's environment
  (`ctx.env`), under the group's turn and lock, and is skipped when its marker holds the
  digest. The first step refused refuses the run `{:refused, {:setup, tree, reason}}`, handed
  to `refused` first, and nothing starts.

  Eviction (F-667, `model/tla/Evict.tla`): with the host's `copies` limits in the context, a
  new copy's run evicts copies of its host once it holds the turn and before any tree is
  synced (`Copies.evict/4`, each host step within `:sync_timeout`), so its own push never
  seeds from a copy being removed. The pass's outcome is the answer's `evict` (`:none` without
  limits); a pass that removed nothing never refuses the run. A cut removal of a copy of the
  run's project refuses it `{:turn_held, "copies:remove", until}`, handed to `refused` first,
  and the turn goes back.

  A numbered copy (F-923) first loses each sibling tree that `:beside` does not name
  (`Copies.only_trees/5`), and a changed link cleans it (`Copies.sync/5`'s `:clean_on_link`).
  """
  @spec ready(ctx, String.t(), keyword, (term -> term)) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def ready(ctx, worktree, opts, refused) do
    beside = Keyword.get(opts, :beside, [])

    with {:ok, :taken} <- refuse(refused, Copies.take(ctx.copies, ctx.copy, ctx.run)),
         {:ok, bound} <- bound(ctx, opts),
         {:ok, evicted} <- evict(ctx, Keyword.get(opts, :sync_timeout, 60_000), refused),
         tree_opts = copy_opts(Keyword.put(opts, :sync_timeout, bound)),
         tree_opts = [clean_on_link: Keep.numbered?(ctx.copy.name)] ++ tree_opts,
         :ok <- only_trees(ctx, beside, tree_opts, refused),
         :ok <- siblings(ctx, beside, tree_opts, refused),
         sync_opts = tree_opts ++ [fetch: Keyword.get(opts, :fetch, [])],
         {:ok, synced} <- refuse(refused, sync(ctx, ctx.copy, worktree, sync_opts)),
         :ok <- setups(ctx, Enum.map(beside, & &1.name), opts, refused),
         :ok <- prepare(ctx, Keyword.get(opts, :clear, []), refused),
         do: {:ok, Map.put(synced, :evict, evicted)}
  end

  # The trees this run does not name. A refusal of the removal itself has settled the turn, and
  # any other came before it began.
  defp only_trees(ctx, beside, opts, refused) do
    names = [ctx.copy.tree | Enum.map(beside, & &1.name)]

    case Copies.only_trees(ctx.copies, ctx.copy, ctx.run, names, opts) do
      {:ok, _gone} ->
        :ok

      {:refused, {:sync, _}} = cut ->
        refuse(refused, cut)

      other ->
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        refuse(refused, other)
    end
  end

  @doc """
  At a part's start, once its rows are settled (F-760, `Copy.tla`'s `GiveBackKept`): gives back
  each turn `Copies` keeps as `starting` whose holder is one of the part's rows that is settled
  and owes nothing. A store from before F-746 may hold such a turn, marked before its row left
  `asked`, which nothing else gives back.

  `row_of.(holder)` answers `:settled`, `{:owed, state}` for a row starting, running or owed,
  `:no_row`, or `:other` for a holder that is not the part's. Only a settled row's turn goes
  back. Each turn given back is logged with its holder, and so is each `starting` turn left,
  with why. A cut sync's turn is never `starting`, so it keeps its `until`.

      :ok = Held.give_back_kept(copies, "Jobs", fn _holder -> :no_row end)
  """
  @spec give_back_kept(GenServer.server(), String.t(), (String.t() -> term)) ::
          :ok | {:unknown, term}
  def give_back_kept(copies, part, row_of) do
    case Copies.turns(copies) do
      {:unknown, why} = unknown ->
        Logger.warning("#{part}: kept turns not read: #{inspect(why)}")
        unknown

      turns ->
        for %{state: "starting", holder: holder} = turn <- turns,
            (why = row_of.(holder)) != :other,
            do: kept(copies, part, turn, why)

        :ok
    end
  end

  defp kept(copies, part, turn, :settled) do
    where = "#{turn.host}:#{turn.project}/#{turn.name}"

    case Copies.give_back(copies, turn, turn.holder) do
      {:ok, :given} ->
        Logger.info("#{part}: gave back the turn of #{where} kept for #{turn.holder}, settled")

      other ->
        Logger.warning("#{part}: left the turn of #{where} for #{turn.holder}: #{inspect(other)}")
    end
  end

  defp kept(_copies, part, turn, why) do
    where = "#{turn.host}:#{turn.project}/#{turn.name}"

    Logger.warning(
      "#{part}: left the starting turn of #{where} for #{turn.holder}: #{inspect(why)}"
    )
  end

  @doc """
  Marks the copy's turn as a start being sent (F-746, `Copy.tla`'s `StartingBeforeRow`), once
  the caller's row says `starting`, just before `hold/6`. `Copies` keeps such a turn at its
  holder's end, for the row's settle from the host, so a row that ends before it says
  `starting` must never leave its turn marked: it owes no settle, and nothing would give the
  turn back. Answers `:ok`. A mark refused or unknown sends nothing: the start is settled as
  refused `{:start, {:turn, why}}` through `write`, the turn goes back, and it answers what
  `write` answers.
  """
  @spec starting(ctx, (term -> term)) :: :ok | term
  def starting(ctx, write) do
    case Copies.starting(ctx.copies, ctx.copy, ctx.run) do
      :ok -> :ok
      {_kind, why} -> write_and_give_back(ctx, {:refused, {:start, {:turn, why}}}, write)
    end
  end

  # The bound of each tree's sync in this run. The turn is taken, so no other sync of the group
  # completes before this run's own; an unknown read gives the turn back, as nothing began.
  defp bound(ctx, opts) do
    usual = Keyword.get(opts, :sync_timeout, 60_000)

    with {:ok, first} <- Keyword.fetch(opts, :first_sync_timeout),
         {:ok, true} <- Copies.first?(ctx.copies, ctx.copy) do
      {:ok, first}
    else
      :error ->
        {:ok, usual}

      {:ok, false} ->
        {:ok, usual}

      unknown ->
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        unknown
    end
  end

  defp evict(%{evict: nil}, _timeout, _refused), do: {:ok, :none}

  defp evict(ctx, timeout, refused) do
    case Copies.evict(ctx.copies, ctx.copy, ctx.evict, timeout: timeout) do
      {:ok, outcome} ->
        {:ok, outcome}

      other ->
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        refuse(refused, other)
    end
  end

  @doc """
  The options of an rsync of the copy, from a caller's: `:sync_timeout` as `:timeout`,
  `:lock_wait` and `:reaper`.

      iex> CodingAgentFramework.Copies.Held.copy_opts(sync_timeout: 1_000)
      [timeout: 1_000, lock_wait: 30_000]
  """
  @spec copy_opts(keyword) :: keyword
  def copy_opts(opts) do
    [
      timeout: Keyword.get(opts, :sync_timeout, 60_000),
      lock_wait: Keyword.get(opts, :lock_wait, 30_000),
      reaper: Keyword.get(opts, :reaper)
    ]
    |> Enum.reject(&is_nil(elem(&1, 1)))
  end

  # Each sibling in turn, in the group whose turn the run holds; the first refused or unknown
  # ends the run, named.
  defp siblings(ctx, beside, opts, refused) do
    Enum.reduce_while(beside, :ok, fn %{name: name, path: path}, :ok ->
      case sync(ctx, %{ctx.copy | tree: name}, path, opts ++ [fetch: []]) do
        {:ok, _} -> {:cont, :ok}
        {:refused, why} -> {:halt, refuse(refused, {:refused, {:beside, name, why}})}
        {:unknown, why} -> {:halt, {:unknown, {:beside, name, why}}}
      end
    end)
  end

  # A sync's own refusal (`{:sync, _}`) has settled the turn: freed, or kept while its host side
  # may still take the lock. Any other came before the sync began, so the turn is still the
  # run's and goes back here (Beside.tla's Unready), as nothing started.
  defp sync(ctx, copy, worktree, opts) do
    case Copies.sync(ctx.copies, copy, ctx.run, worktree, opts) do
      {:ok, _} = synced ->
        synced

      {:refused, {:sync, _}} = refused ->
        refused

      other ->
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        other
    end
  end

  # The project's setup steps (F-617, CopySetup.tla), each in turn once every tree is synced;
  # the first refused or unknown ends the run, named by its tree.
  defp setups(ctx, siblings, opts, refused) do
    case Copies.setup_of(ctx.copies, ctx.copy.project) do
      {:ok, nil} ->
        :ok

      {:ok, setup} ->
        step_opts =
          [timeout: setup.timeout, lock_wait: Keyword.get(opts, :lock_wait, 30_000), env: ctx.env] ++
            Keyword.take(opts, [:reaper])

        setup
        |> Setup.plan(ctx.copy.tree, siblings)
        |> Enum.reduce_while(:ok, fn step, :ok ->
          case setup_step(ctx, step, step_opts) do
            :ok -> {:cont, :ok}
            other -> {:halt, refuse(refused, other)}
          end
        end)

      unknown ->
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        unknown
    end
  end

  # A step's own refusal has settled the turn, as a sync's does; one before it began has not,
  # so the turn goes back here.
  defp setup_step(ctx, step, opts) do
    case Copies.setup(ctx.copies, %{ctx.copy | tree: step.tree}, ctx.run, step, opts) do
      {:ok, _} ->
        :ok

      {:refused, {:setup, _, _}} = refused ->
        refused

      {kind, why} ->
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        {kind, {:setup, step.tree, why}}
    end
  end

  defp refuse(refused, {:refused, _} = refusal) do
    refused.(refusal)
    refusal
  end

  defp refuse(_refused, other), do: other

  defp prepare(ctx, clear, refused) do
    %{mkdir: mkdir, rm: rm, sh: sh} = ctx.programs.paths
    args = ["-c", @prepare, "caf-prepare", mkdir, rm, ctx.dir | clear]

    case Shell.run(ctx.programs.host, sh, args, timeout: @call) do
      {:ok, %{status: 0}} ->
        :ok

      other ->
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        refuse(refused, {:refused, {:host, other}})
    end
  end

  @doc """
  The niceness a hold on `ctx`'s host takes for the declared `nice` (F-312): `{:ok, nice}`, or
  `{:unlowered, nice}` when the host's programs name no `nice`. Such a host still runs the
  work, at its launcher's own niceness, and the caller records that it did: a host that lacks
  the program never refuses every job.

      iex> CodingAgentFramework.Copies.Held.nice(%{procs: %{nice: nil}}, 10)
      {:unlowered, 10}
      iex> CodingAgentFramework.Copies.Held.nice(%{procs: %{nice: "/bin/nice"}}, 10)
      {:ok, 10}
  """
  @spec nice(ctx, 0..19 | nil) :: {:ok, 0..19 | nil} | {:unlowered, 0..19}
  def nice(_ctx, nil), do: {:ok, nil}
  def nice(%{procs: %{nice: nil}}, n), do: {:unlowered, n}
  def nice(_ctx, n), do: {:ok, n}

  @doc """
  Holds `sh -c script args… argv…` on the context's socket under `Holder.Process.hold/4`, which
  writes the record of its pid and start time first, in the host's environment and then `env`
  (a name in both takes `env`'s value), and
  answers dtach's reply as `CodingAgentFramework.Holder.hold/4` does. `args` begins with the
  script's `$0`. `nice` is the CPU niceness it starts at, or nil (`Holder.Process.hold/4`'s
  `nice:`, F-312).
  """
  @spec hold(ctx, String.t(), [String.t()], [String.t()], [{String.t(), String.t()}], 0..19 | nil) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def hold(ctx, script, args, argv, env, nice \\ nil) do
    wrapper = [ctx.programs.paths.sh, "-c", script | args]
    names = MapSet.new(env, &elem(&1, 0))
    host = Enum.reject(Map.get(ctx, :env, []), &MapSet.member?(names, elem(&1, 0)))
    Holder.Process.hold(ctx.procs, ctx.name, wrapper ++ argv, env: host ++ env, nice: nice)
  end

  @doc """
  Settles a start from dtach's `reply`: held, it is what `read.(:reply)` says; refused, nothing
  ran; cut, the host is read with `read.(:cut)` once `until` (ms, OS time) has passed. Then the
  row is written and the turn goes back. Answers what `write` answers, or the read's
  `{:unknown, _}`.
  """
  @spec settle(ctx, term, integer, (atom -> term), (term -> term)) :: term
  def settle(ctx, reply, until, read, write) do
    seen =
      case reply do
        {:ok, _} ->
          read.(:reply)

        {:refused, reason} ->
          {:refused, {:start, reason}}

        {:unknown, _} ->
          pause(until - now())
          read.(:cut)
      end

    write_and_give_back(ctx, seen, write)
  end

  @doc """
  Settles a start whose call ended before its settle, as after a restart: before `until` it
  answers `{:unknown, {:starting_until, until}}`; after it, the host is read with
  `read.(:cut)`, then as `settle/5`.
  """
  @spec settle_cut(ctx, integer, (atom -> term), (term -> term)) :: term
  def settle_cut(ctx, until, read, write) do
    if now() < until,
      do: {:unknown, {:starting_until, until}},
      else: write_and_give_back(ctx, read.(:cut), write)
  end

  defp write_and_give_back(_ctx, {:unknown, _} = unread, _write), do: unread

  defp write_and_give_back(ctx, seen, write) do
    case write.(seen) do
      {:unknown, _} = unwritten ->
        unwritten

      answer ->
        Copies.give_back(ctx.copies, ctx.copy, ctx.run)
        answer
    end
  end

  defp pause(ms) when ms > 0 do
    receive do
    after
      ms -> :ok
    end
  end

  defp pause(_), do: :ok

  defp now, do: System.os_time(:millisecond)
end
