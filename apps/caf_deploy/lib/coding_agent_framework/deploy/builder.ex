defmodule CodingAgentFramework.Deploy.Builder do
  @moduledoc """
  Builds a release of the node on a host that will run it (F-891, unit 6a;
  `CodingAgentFramework.Deploy.Build` says what a build is). One process with no name, started by
  the instance. It keeps no table: the host's folder says what is built, and a build under way is a row
  of `Jobs`.

      Builder.build(builder, "box", "5f0c3a9e12b4d7c65f0c3a9e12b4d7c65f0c3a9e")
      #=> {:ok, :built}

  A build runs in a **clean worktree** of the commit, made here from the project's checkout and synced
  to the host. An agent's worktree would bring its uncommitted files, and the commit would no longer name
  what was built. The worktree goes once the job has ended. One that a restart left goes at the next build.

  **Calls at the same time.** The same host and commit is one job, and each caller gets its end. Another
  commit is a job of its own that waits in the pool, as both use the host's one copy.

  **A restart of the instance** ends no build that has begun on its host. The next call for it waits for
  that job, or finds the release. Nothing is built again by itself.

  `start_link/1` takes `:dir`, a directory of its own for the worktrees; `:config`, checked by
  `Build.config/1`; `:repo`, the project's checkout; `:programs`, this machine's `Programs` with `git`
  and `env`; `:jobs`; `:hosts`, as `Jobs` takes it; `:homes`, each node's host to the node's
  home there; and optionally `:quiet`, each host's quiet windows,
  with `:time_zone_database`; `:clock`, the wall-clock ms; `:again`, 5 s in ms, after which
  a job's end that `Jobs` did not answer is read again; and `:reaper`. It must get the cues of
  `reads/0`.
  """

  use GenServer

  alias CodingAgentFramework.Copies.Held
  alias CodingAgentFramework.Deploy.Build
  alias CodingAgentFramework.{Jobs, Shell}

  # A read of the host, and one git command here. A checkout of a large project is the longest.
  @read 15_000
  @git 120_000
  # Until a job's end is read again when `Jobs` did not answer.
  @again 5_000

  @doc "Starts the part. A description of a build that is out of shape stops the start."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Builds `commit` for the node of `host`, and answers at the build's end: `{:ok, :built}`, also when it
  was there already. Else:

    * `{:refused, {:quiet_hours, until}}`: it could still run in the host's quiet hours, which end at
      `until`, a wall-clock ms;
    * `{:refused, {:not_a_node, host}}`: no node is to run there;
    * `{:refused, {:no_commit, commit}}`: the project's checkout here has no such commit. Nothing is
      fetched for it;
    * `{:refused, {:build_failed, log}}` and `{:refused, {:build_timeout, log}}`, `log` a file on the
      host;
    * `{:refused, {:not_run, why}}`: the job was refused before its command ran, as when its wait for the
      pool ended. `why` is the row's own text;
    * `{:refused, :canceled}`, or what `Jobs.start/6` or the reach of the host refuses;
    * `{:unknown, {:host_lost, log}}`, `{:unknown, {:timeout, ms}}` or another reason: the build may still
      go on. The same call again waits for it.
  """
  @spec build(GenServer.server(), String.t(), String.t()) ::
          {:ok, :built} | {:refused, term} | {:unknown, term}
  def build(builder, host, commit) do
    with :ok <- Build.commit(commit),
         {:ok, s} <- call(builder, :setup, @read),
         {:ok, home} <- home(s.homes, host),
         {:ok, %{programs: programs}} <- Held.host(s.hosts, host, :reach, @read),
         {:ok, :absent} <- there(programs, home, commit) do
      on = %{sh: programs.paths.sh, home: home}
      call(builder, {:build, host, on, commit}, Build.longest(s.config))
    end
  end

  @doc "The cues it reads, as `CodingAgentFramework.Cues` takes it: the ends of its jobs."
  @spec reads() :: map
  def reads, do: %{topics: ["jobs"], cue: &cue/2}

  @doc "Tells it that rows of `Jobs` changed."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(builder, %{topic: "jobs"} = cue), do: GenServer.cast(builder, {:cue, cue})
  def cue(_builder, %{topic: _}), do: :ok

  defp home(homes, host) do
    with :error <- Map.fetch(homes, host), do: {:refused, {:not_a_node, host}}
  end

  # In the caller's process, so a slow host holds up no other host's build.
  defp there(programs, home, commit) do
    script = ~S([ -d "$1" ] && echo built || echo absent)
    args = ["-c", script, "caf-node-built", Path.join([home, "node/releases", commit])]

    case Shell.run(programs.host, programs.paths.sh, args, timeout: @read) do
      {:ok, %{status: 0, output: "built\n"}} -> {:ok, :built}
      {:ok, %{status: 0, output: "absent\n"}} -> {:ok, :absent}
      {:ok, %{status: 255}} -> {:unknown, :no_answer}
      {:ok, %{status: status, output: text}} -> {:unknown, {:status, status, text}}
      other -> other
    end
  end

  defp call(builder, request, ms) do
    GenServer.call(builder, request, ms)
  catch
    :exit, {:noproc, _} -> {:refused, :no_builder}
    :exit, {:timeout, _} -> {:unknown, {:timeout, ms}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    case Build.config(Keyword.fetch!(opts, :config)) do
      {:ok, config} ->
        s = Map.new(Keyword.take(opts, [:dir, :repo, :programs, :jobs, :hosts, :homes]))
        clock = Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end)

        {:ok,
         Map.merge(s, %{
           config: config,
           quiet: Keyword.get(opts, :quiet, %{}),
           zones: opts[:time_zone_database],
           reaper: opts[:reaper],
           clock: clock,
           again: Keyword.get(opts, :again, @again),
           # Each job waited for: its id to `%{worktree: path, callers: [from], until: ms}`, `until` the
           # monotonic time when the last caller has given up.
           waits: %{},
           # Those whose last read `Jobs` did not answer, and the timer that reads them again.
           unread: MapSet.new(),
           timer: nil
         })}

      {:refused, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:setup, _from, s),
    do: {:reply, {:ok, Map.take(s, [:hosts, :homes, :config])}, s}

  def handle_call({:build, host, on, commit}, from, s) do
    case start(s, host, on, commit) do
      {:ok, id, worktree} ->
        wait = Map.get(s.waits, id, %{worktree: worktree, callers: []})
        # Read at once too: a job found under way may have ended before this call was read.
        until = now() + Build.longest(s.config)
        s = put_in(s.waits[id], Map.put(%{wait | callers: [from | wait.callers]}, :until, until))
        {:noreply, settle(s, [id])}

      other ->
        {:reply, other, s}
    end
  end

  @impl true
  def handle_cast({:cue, %{ids: ids}}, s), do: {:noreply, settle(s, ids)}
  def handle_cast({:cue, _every}, s), do: {:noreply, settle(s, Map.keys(s.waits))}

  @impl true
  def handle_info(:again, s), do: {:noreply, settle(%{s | timer: nil}, [])}

  # A job's end is one cue. So a read of it that got no answer is asked again at each later cue, and by a
  # timer, since a quiet instance may send none.
  defp settle(s, ids) do
    ids = Enum.uniq(ids ++ MapSet.to_list(s.unread))
    s = Enum.reduce(ids, %{s | unread: MapSet.new()}, &read/2)

    if MapSet.size(s.unread) > 0 and s.timer == nil,
      do: %{s | timer: Process.send_after(self(), :again, s.again)},
      else: s
  end

  defp read(id, s) when not is_map_key(s.waits, id), do: s

  defp read(id, s) do
    case Jobs.row(s.jobs, id) do
      {:ok, row} -> if answer = Build.answer(row), do: answer(s, id, answer), else: s
      # Its row is gone, so no cue of it comes any more.
      {:refused, why} -> answer(s, id, {:unknown, why})
      {:unknown, _} -> unread(s, id)
    end
  end

  defp answer(s, id, answer) do
    {wait, waits} = Map.pop!(s.waits, id)
    # Removed before the answer, so a caller never finds what its own build left.
    drop(s, wait.worktree)
    Enum.each(wait.callers, &GenServer.reply(&1, answer))
    %{s | waits: waits}
  end

  # Once no caller waits any more it is let go, and the next build here removes its worktree.
  defp unread(s, id) do
    if now() > s.waits[id].until,
      do: %{s | waits: Map.delete(s.waits, id)},
      else: %{s | unread: MapSet.put(s.unread, id)}
  end

  defp now, do: System.monotonic_time(:millisecond)

  # A job under way is found first. A new worktree at its path would change what it syncs.
  defp start(s, host, on, commit) do
    key = Build.key(host, commit)
    path = Path.join(s.dir, "#{host}-#{commit}")

    with {:ok, live} <- live(s) do
      case live do
        %{^key => %{id: id, worktree: worktree}} -> {:ok, id, worktree}
        _ -> begin(s, {host, on, commit}, {key, path}, live)
      end
    end
  end

  defp begin(s, {host, on, commit}, {key, path}, live) do
    windows = Map.get(s.quiet, host, [])

    with :ok <- Build.quiet(windows, s.clock.(), Build.longest(s.config), s.zones),
         :ok <- known(s, commit),
         :ok <- sweep(s, live),
         :ok <- add(s, path, commit) do
      argv = Build.argv(s.config, on.sh, on.home, commit)
      opts = Build.job(s.config, host, commit)

      case Jobs.start(s.jobs, key, Build.copy(s.config), path, argv, opts) do
        {:ok, id} ->
          {:ok, id, path}

        {:refused, _} = refused ->
          drop(s, path)
          refused

        # It may have started, so its worktree stays for the next call to settle.
        unknown ->
          unknown
      end
    end
  end

  # The builds under way, by key, also those of before a restart.
  defp live(s) do
    with rows when is_list(rows) <- Jobs.rows(s.jobs) do
      {:ok,
       for(
         %{key: "node-build:" <> _ = key} = row <- rows,
         Build.answer(row) == nil,
         into: %{},
         do: {key, row}
       )}
    end
  end

  defp known(s, commit) do
    case git(s, ["cat-file", "-e", commit <> "^{commit}"]) do
      {:ok, %{status: 0}} -> :ok
      {:ok, _} -> {:refused, {:no_commit, commit}}
      other -> other
    end
  end

  # What a cut build left: every worktree here that no build under way names.
  defp sweep(s, live) do
    used = for {_, row} <- live, do: row.worktree

    with :ok <- File.mkdir_p(s.dir), {:ok, names} <- File.ls(s.dir) do
      for name <- names, path = Path.join(s.dir, name), path not in used, do: drop(s, path)
      :ok
    else
      {:error, reason} -> {:refused, {:dir, reason}}
    end
  end

  # The project's own hooks are for its people, so none runs.
  defp add(s, path, commit) do
    args = ["-c", "core.hooksPath=/dev/null", "worktree", "add", "-q", "--detach", path, commit]

    case git(s, args) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{output: text}} -> {:refused, {:worktree, String.slice(text, -400, 400)}}
      other -> other
    end
  end

  # By its path and never by a prune, which would drop the record of every worktree whose folder is
  # away. Twice `--force`, since an add that was cut left its record locked.
  defp drop(s, path) do
    git(s, ["worktree", "remove", "--force", "--force", path])
    File.rm_rf(path)
  end

  defp git(s, args) do
    %{host: host, paths: paths} = s.programs
    args = Shell.git_env() ++ [paths.git, "-C", s.repo | args]
    Shell.run(host, paths.env, args, timeout: @git, reaper: s.reaper)
  end
end
