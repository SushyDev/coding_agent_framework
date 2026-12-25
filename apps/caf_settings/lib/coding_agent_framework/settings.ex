defmodule CodingAgentFramework.Settings do
  @moduledoc """
  Brings the declared settings to a host's running sessions, and says what each one does with
  them (F-895, `model/tla/LiveSettings.tla`). One per host, over that host's accounts.

  `declare/3` stores a declaration and answers its `rev` at once. A pass then writes each account's
  files (`Accounts.apply_declared/3`), judges the running sessions (`Settings.Judge`) and stores
  their answers (`Settings.Table`). A pass runs in a process of its own, one at a time, so a slow
  disk or a held lock delays only the passes: no other part waits, and no call but `declare/3`,
  which waits for its one write.

  **When a pass runs.** At the part's start; after `declare/3`; at a `ConfigChange` or a `Stop` post
  of an account; when an agent began to run; and once the deadline of a session still judged is
  over. There is no poll. A pass reads small files and writes nothing when they hold what they
  should. What comes during a pass is the next one's.

  **A newer declaration** may come during a pass. The older one's answers are then not stored,
  and the next pass writes the newer one. `Accounts.Declared.get/2` says what became of the older.

  **A pass that fails** (a busy store), or that runs past its bound and is killed, is logged. Its
  accounts are due again at the next event, or after the deadline. A write cut short is finished
  then, since each row is stored before its file.

      {:ok, settings} = Settings.start_link(db: db, host: "laptop", accounts: accounts,
        names: ["work"], write: &Accounts.apply_declared(accounts, &1, data(&2)),
        check: &Config.shared_settings/1)
      {:ok, 7} = Settings.declare(settings, %{"idleCompaction" => false}, "operator")
      Settings.Table.answers(%{db: db, host: "laptop"})
      #=> {:ok, %{"app-main" => %{rev: 7, answers: [{:applied, ["idleCompaction"], {:post, 9, 1}}]}}}
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Accounts
  alias CodingAgentFramework.Accounts.{Declared, LiveKeys}
  alias CodingAgentFramework.Intake
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Settings.{Judge, Table}
  alias CodingAgentFramework.Store

  # A post comes about a second after the file is still, and a session reads its files at once.
  @deadline 60_000
  @bound 60_000
  # Past the busy bound of the one write a call waits for.
  @call 10_000
  @events ["ConfigChange", "Stop"]

  @doc """
  Starts it. Options: `db:` (the file of the declarations, the agents and the intake's rows),
  `host:`, `accounts:` (`Accounts`), `names:` (the accounts it writes), `write:` (a function of
  an account and a declaration that answers as `Accounts.apply_declared/3`), `check:` (a function
  of an act's settings that answers `{:ok, whole}` or a refusal), `notify:`, `deadline:` (ms a
  session is judged, #{@deadline} by default), `bound:` (ms a pass may run, #{@bound} by default)
  and `name:`.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, Map.new(opts), Keyword.take(opts, [:name]))

  @doc """
  Declares `settings` for the host's sessions, whole, as `by`. Answers `{:ok, rev}` once it is
  stored; each session's answer comes later (`Settings.Table.answers/1`). Refused with nothing
  stored: `{:refused, {:config_only, keys}}`, what `check:` refuses, or
  `Accounts.Declared.act/4`'s refusals. `{:unknown, {:no_answer, reason}}` when the part did not
  answer: the declaration may be stored.
  """
  @spec declare(GenServer.server(), map, String.t()) ::
          {:ok, pos_integer} | {:refused, term} | {:unknown, term}
  def declare(settings, declared, by) when is_binary(by) and by != "" do
    GenServer.call(settings, {:declare, declared, by}, @call)
  catch
    :exit, reason -> {:unknown, {:no_answer, reason}}
  end

  @doc "Hands it a cue. Answers `:ok` at once."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(settings, %{topic: topic} = cue),
    do: GenServer.cast(settings, {:cue, String.split(topic, ":"), cue[:ids] || []})

  @doc "What it reads, for `Cues`: the intake's rows and the agents'."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(intake sessions), cue: &cue/2}

  @doc "What it writes, for `Cues`: `settings:<host>`, with the names of the agents whose answers changed."
  @spec writes() :: [String.t()]
  def writes, do: ["settings:*"]

  @impl true
  def init(%{db: db, host: host, accounts: _, names: names, write: _, check: _} = opts) do
    # A pass's end comes as its exit, and a crashed one must not end the part.
    Process.flag(:trap_exit, true)

    s =
      Map.merge(%{notify: fn _ -> :ok end, deadline: @deadline, bound: @bound}, opts)
      |> Map.merge(%{
        at: %{db: db, host: host},
        due: due(names),
        # The start of each agent a pass has judged, so a cue of the agents finds the new ones.
        seen: %{},
        pass: nil,
        timers: %{}
      })

    {:ok, s, {:continue, :pass}}
  end

  @impl true
  def handle_continue(:pass, s), do: {:noreply, pass(s)}

  @impl true
  def handle_call({:declare, declared, by}, _from, s) do
    with :ok <- Declared.may_act(declared),
         {:ok, whole} <- s.check.(declared),
         {:ok, rev} <- Declared.act(s.at, whole, by, now()) do
      {:reply, {:ok, rev}, pass(%{s | due: due(s.names)})}
    else
      failed -> {:reply, failed, s}
    end
  end

  @impl true
  def handle_cast({:cue, ["intake", host, _account], ids}, %{host: host} = s),
    do: {:noreply, pass(update_in(s.due.ids, &(ids ++ &1)))}

  def handle_cast({:cue, ["sessions", host | _], _ids}, %{host: host} = s),
    do: {:noreply, pass(put_in(s.due.agents, true))}

  def handle_cast({:cue, _another, _ids}, s), do: {:noreply, s}

  @impl true
  def handle_info({:due, account}, s) do
    s = %{s | timers: Map.delete(s.timers, account)}
    {:noreply, pass(update_in(s.due.accounts, &Enum.uniq([account | &1])))}
  end

  def handle_info({:bound, pid}, %{pass: %{pid: pid}} = s) do
    Process.exit(pid, :kill)
    {:noreply, s}
  end

  def handle_info({:EXIT, pid, reason}, %{pass: %{pid: pid} = pass} = s) do
    Process.cancel_timer(pass.timer)
    {:noreply, pass(done(%{s | pass: nil}, reason, pass.due))}
  end

  # Whoever started it ended: so does it, as a process that does not trap exits.
  def handle_info({:EXIT, _pid, reason}, %{pass: pass} = s) when reason != :normal do
    if pass, do: Process.exit(pass.pid, :kill)
    {:stop, reason, s}
  end

  def handle_info(_message, s), do: {:noreply, s}

  defp due(accounts), do: %{accounts: accounts, ids: [], agents: false}

  # One pass at a time. What came meanwhile is the next one's.
  defp pass(%{pass: nil, due: due} = s) do
    if due == due([]) do
      s
    else
      job = Map.take(s, [:at, :accounts, :names, :write, :deadline, :seen])
      pid = spawn_link(fn -> exit({:pass, caught(fn -> run(job, due) end)}) end)
      timer = Process.send_after(self(), {:bound, pid}, s.bound)
      %{s | pass: %{pid: pid, timer: timer, due: due}, due: due([])}
    end
  end

  defp pass(s), do: s

  defp done(s, {:pass, {:ok, done}}, _due) do
    if done.changed != [], do: s.notify.(%{topic: "settings:#{s.host}", ids: done.changed})

    Enum.reduce(done.ends, %{s | seen: done.seen}, fn {account, at}, s ->
      arm(s, account, at)
    end)
  end

  # The accounts of the rows it was to read are not known, so every account is due.
  defp done(s, why, due) do
    Logger.warning("caf settings: a pass ended: #{inspect(why)}, tried again at the next event")
    accounts = if due.ids == [] and not due.agents, do: due.accounts, else: s.names
    Enum.reduce(accounts, s, &arm(&2, &1, now() + s.deadline))
  end

  defp arm(s, account, at) do
    if old = s.timers[account], do: Process.cancel_timer(old)
    wait = if at, do: max(at - now(), 0) + 1
    timer = wait && Process.send_after(self(), {:due, account}, wait)
    put_in(s.timers[account], timer)
  end

  # The pass, in its own process ---------------------------------------------

  # `write:` holds the hooks' secret, and an error's stacktrace may hold a call's arguments, as
  # an exit's reason does. So a crash ends here, with its place and no value, before any log.
  defp caught(run) do
    run.()
  catch
    kind, reason ->
      name = if kind == :error, do: Exception.normalize(:error, reason, __STACKTRACE__).__struct__
      {:crashed, kind, name, Enum.map(__STACKTRACE__, &place/1)}
  end

  defp place({m, f, args, at}) when is_list(args), do: place({m, f, length(args), at})
  defp place({fun, args, at}) when is_list(args), do: place({fun, length(args), at})
  defp place(entry), do: Exception.format_stacktrace_entry(entry)

  defp run(job, due) do
    case posted(job.at, due.ids) do
      # Most cues are of rows that change no file: they cost one read.
      {:ok, []} when due.accounts == [] and not due.agents -> {:ok, nothing(job.seen)}
      {:ok, posted} -> run(job, due, posted)
      failed -> failed
    end
  end

  defp nothing(seen), do: %{changed: [], ends: [], seen: seen}

  defp run(job, due, posted) do
    with {:ok, agents} <- Agents.read_only(job.at.db, job.at.host),
         running = for(%{status: "running"} = a <- agents, a.account in job.names, do: a),
         seen = Map.new(running, &{&1.name, {&1.account, &1.started_at}}),
         began = for(a <- running, job.seen[a.name] != seen[a.name], do: a.account),
         accounts = Enum.filter(job.names, &(&1 in (due.accounts ++ posted ++ began))),
         false <- accounts == [] and seen == job.seen,
         {:ok, %{} = declared} <- Declared.newest(job.at),
         {:ok, judged} <- judge_all(job, accounts, running, declared),
         rows =
           for(
             {_, all} <- judged,
             {name, row} <- all,
             into: %{},
             do: {name, Map.delete(row, :until)}
           ),
         {:ok, changed} <- Table.put(job.at, declared.rev, Map.keys(seen), rows) do
      ends = for {account, all} <- judged, do: {account, until(all)}
      # A newer declaration came: its own pass is due already.
      if changed == :replaced,
        do: {:ok, nothing(seen)},
        else: {:ok, %{changed: changed, ends: ends, seen: seen}}
    else
      true -> {:ok, nothing(job.seen)}
      {:ok, nil} -> {:refused, :not_declared}
      failed -> failed
    end
  end

  # The accounts of the cued rows that say a file may have changed.
  defp posted(at, ids) do
    Store.read_only(at.db, "intake_events", [], fn db ->
      for row <- Intake.Table.rows_by_id(db, Enum.uniq(ids)),
          row.event in @events,
          do: row.account
    end)
  end

  defp until(rows), do: rows |> Enum.map(fn {_, row} -> row.until end) |> Enum.min(fn -> nil end)

  defp judge_all(job, accounts, running, declared) do
    Enum.reduce_while(accounts, {:ok, []}, fn name, {:ok, done} ->
      agents = Enum.filter(running, &(&1.account == name))

      case judge_account(job, name, agents, declared) do
        {:ok, rows} -> {:cont, {:ok, [{name, rows} | done]}}
        failed -> {:halt, failed}
      end
    end)
  end

  defp judge_account(job, name, agents, declared) do
    skipped =
      case job.write.(name, declared) do
        {:ok, %{skipped: why}} -> why
        {_refused_or_unknown, why} -> why
      end

    with {:ok, dir} <- Accounts.config_dir(job.accounts, name),
         at = Map.put(job.at, :account, name),
         {:ok, rows} <- LiveKeys.read(at),
         {:ok, removed} <- LiveKeys.removed(at) do
      path = Path.join(dir, "settings.json")
      account = %{rev: declared.rev, declared_at: declared.declared_at, rows: rows}
      account = Map.merge(account, %{removed: removed, skipped: skipped, path: path})

      # Each key's own write time: one read bounded from the oldest could miss the newest posts.
      written = for {_, %{written_at: at}} when is_integer(at) <- rows, do: at
      since = Enum.uniq(written ++ Map.values(removed))

      Enum.reduce_while(agents, {:ok, []}, fn agent, {:ok, done} ->
        case judge(job, agent, dir, since, account, declared) do
          {:ok, row} -> {:cont, {:ok, [{agent.name, row} | done]}}
          failed -> {:halt, failed}
        end
      end)
    end
  end

  defp judge(job, agent, dir, since, account, declared) do
    folder =
      for name <- ~w(settings.local.json settings.json),
          do: Path.join([agent.cwd || "", ".claude", name])

    files = for path <- folder, do: {path, settings(path)}

    with {:ok, posts} <- posts(job.at, agent, since) do
      session = %{
        launched: Agents.launch_settings(agent),
        launch_file: Path.join([dir, "framework", "agents", agent.name <> ".settings.json"]),
        started_at: agent.started_at,
        release: agent.release,
        # The local file wins over the shared one.
        project:
          for({path, own} <- Enum.reverse(files), {key, _} <- own, into: %{}, do: {key, path}),
        other_hook:
          Enum.any?([settings(account.path) | Enum.map(files, &elem(&1, 1))], &other_hook?/1),
        posts: posts
      }

      account = Map.merge(account, declared(declared, agent.kind))
      {:ok, row(Judge.session(session, account, now(), job.deadline), agent, account)}
    end
  end

  defp row(judged, agent, account) do
    {answers, until} =
      case judged do
        {:ok, answers} -> {answers, nil}
        {:judging, until} -> {:judging, until}
      end

    live =
      for {:applied, keys, how} <- if(answers == :judging, do: [], else: answers),
          key <- keys,
          key in LiveKeys.keys(),
          into: %{} do
        {by, at} = if match?({:post, _, _}, how), do: {elem(how, 1), elem(how, 2)}, else: how
        {key, %{"value" => account.declared[key], "since" => at, "by" => by}}
      end

    %{account: agent.account, started_at: agent.started_at, rev: account.rev, answers: answers}
    |> Map.merge(%{live: live, judged_at: now(), until: until})
  end

  # The settings of the agent's kind, as `Accounts` puts them into its launch file.
  defp declared(declared, kind) do
    kinds =
      for name <- [:main, :delegate], do: {name, declared.by_kind[Atom.to_string(name)] || %{}}

    own = declared.by_kind[kind] || %{}

    whole =
      declared.settings
      |> Map.merge(own, fn
        "skillOverrides", %{} = shared, %{} = own -> Map.merge(shared, own)
        _key, _shared, own -> own
      end)
      |> Map.reject(fn {_key, value} -> value == nil end)

    %{declared: whole, live: LiveKeys.declared(declared.settings, Map.new(kinds))}
  end

  # The posts of the account's own file after each time of `since`, oldest first.
  defp posts(at, agent, since) do
    read = fn db ->
      for from <- since,
          {:ok, posts} <- [
            Intake.Table.config_changes(db, at.host, agent.account, agent.session_id, from, 200)
          ],
          %{source: "user_settings"} = post <- posts,
          do: post
    end

    with {:ok, posts} <- Store.read_only(at.db, "intake_events", [], read),
         do: {:ok, posts |> Enum.uniq() |> Enum.sort_by(& &1.id)}
  end

  # A file Claude Code cannot read either sets nothing.
  defp settings(path) do
    with {:ok, text} <- File.read(path), {:ok, %{} = settings} <- JSON.decode(text) do
      settings
    else
      _ -> %{}
    end
  end

  defp other_hook?(%{"hooks" => %{"ConfigChange" => [_ | _]}}), do: true
  defp other_hook?(_settings), do: false

  defp now, do: System.os_time(:millisecond)
end
