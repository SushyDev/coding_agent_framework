defmodule CodingAgentFramework.DelegatesInteractiveSetup.NoWaiter do
  @moduledoc false
  # Plays `Intake` with no waiter held: the brief goes by launch, and the report waits.
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_call({:waiter?, _account, _session}, _from, s), do: {:reply, {:ok, false}, s}
end

defmodule CodingAgentFramework.DelegatesInteractiveSetup.HeldCut do
  @moduledoc false
  # Plays `Mailbox` for a settle's walk (F-622): every call goes to the real `Mailbox` but
  # `launch_lost`, the call a cut start's step makes, which it refuses itself, so that row stays
  # as it is. Armed with a name, it holds that name's call and tells the test, which releases it.
  use GenServer

  def start_link({mailbox, test}), do: GenServer.start_link(__MODULE__, {mailbox, test})

  def arm(standin, name), do: GenServer.call(standin, {:arm, name})
  def release(standin), do: GenServer.call(standin, :release)

  @impl true
  def init({mailbox, test}), do: {:ok, %{mailbox: mailbox, test: test, hold: nil, held: nil}}

  @impl true
  def handle_call({:arm, name}, _from, s), do: {:reply, :ok, %{s | hold: name}}

  def handle_call(:release, _from, s) do
    GenServer.reply(s.held, {:refused, :stand_in})
    {:reply, :ok, %{s | held: nil}}
  end

  def handle_call({:launch_lost, name, _deadline}, from, %{hold: name} = s) do
    send(s.test, {:holding, name})
    {:noreply, %{s | hold: nil, held: from}}
  end

  def handle_call({:launch_lost, _name, _deadline}, _from, s),
    do: {:reply, {:refused, :stand_in}, s}

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.mailbox, request, 30_000), s}
end

defmodule CodingAgentFramework.DelegatesInteractiveSetup.HeldNotice do
  @moduledoc false
  # Plays `Mailbox` for a row's step (F-842): every call and cast goes to the real `Mailbox` but
  # the first notice of a turn of its own, which it holds unanswered, never passes on, and names
  # to the test. So that turn is stored only by a later call.
  use GenServer

  def start_link({mailbox, test}), do: GenServer.start_link(__MODULE__, {mailbox, test})

  @impl true
  def init({mailbox, test}), do: {:ok, %{mailbox: mailbox, test: test, held: nil}}

  @impl true
  def handle_call({:notify, _, _, "turn:" <> _ = key, _, _, _, _, _}, from, %{held: nil} = s) do
    send(s.test, {:holding, key})
    {:noreply, %{s | held: from}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.mailbox, request, 30_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.mailbox, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesInteractiveSetup.LateMarkMailbox do
  @moduledoc false
  # Plays a `Mailbox` that has not marked the row of an end yet, though its turn may be over
  # (F-975): until `mark/1` it answers each notice's row with the status it was started with, and
  # it counts those asks. Every other request goes to the real `Mailbox`.
  use GenServer

  def start_link({mailbox, status}), do: GenServer.start_link(__MODULE__, {mailbox, status})
  def mark(standin), do: GenServer.call(standin, :mark)
  def asks(standin), do: GenServer.call(standin, :asks)

  @impl true
  def init({mailbox, status}),
    do: {:ok, %{mailbox: mailbox, status: status, marked: false, asks: 0}}

  @impl true
  def handle_call(:mark, _from, s), do: {:reply, :ok, %{s | marked: true}}
  def handle_call(:asks, _from, s), do: {:reply, s.asks, s}

  def handle_call(request, _from, s) do
    answer = GenServer.call(s.mailbox, request, 30_000)
    ask? = is_tuple(request) and elem(request, 0) == :notices
    s = if ask?, do: update_in(s.asks, &(&1 + 1)), else: s
    {:reply, if(ask? and not s.marked, do: unmarked(answer, s.status), else: answer), s}
  end

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.mailbox, request)
    {:noreply, s}
  end

  defp unmarked({:ok, rows}, status), do: {:ok, Enum.map(rows, &%{&1 | status: status})}
  defp unmarked(unread, _status), do: unread
end

defmodule CodingAgentFramework.DelegatesInteractiveSetup.NotTakenStall do
  @moduledoc false
  # Plays `Mailbox` for a stall notice (F-860b): every call and cast goes to the real `Mailbox`
  # but the first stall notice, which it answers with `answer`, stores nothing for, and names
  # to the test. A later one passes on.
  use GenServer

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init({mailbox, test, answer}),
    do: {:ok, %{mailbox: mailbox, test: test, answer: answer, refused: false}}

  @impl true
  def handle_call(
        {:notify, _, _, "stall:" <> _ = key, _, _, _, _, _},
        _from,
        %{refused: false} = s
      ) do
    send(s.test, {:not_taken, key})
    {:reply, s.answer, %{s | refused: true}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.mailbox, request, 30_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.mailbox, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesInteractiveSetup.Hold do
  @moduledoc false
  # Plays a server (`Mailbox`, `Sessions`) for the idle pass (F-627): every call goes to the real
  # one in a task of its own, so a slow call holds no other, and every cast goes as it is. Armed
  # with a test of a request, it holds the first call that passes it and tells the test, which
  # releases it to the real server. Told to lose a request's answer, it answers `{:unknown, :lost}`
  # to each that passes the test, `:sent` to the real server first or `:unsent`. Given
  # `{:answer, answer}`, it answers that in the real server's place, which it does not ask.
  use GenServer

  def start_link({server, test}), do: GenServer.start_link(__MODULE__, {server, test})

  def lose(standin, wanted, how), do: GenServer.call(standin, {:hold_lose, {wanted, how}})
  def arm(standin, wanted), do: GenServer.call(standin, {:hold_arm, wanted})
  def release(standin), do: GenServer.call(standin, :hold_release)

  @impl true
  def init({server, test}),
    do:
      {:ok, %{server: server, test: test, wanted: nil, held: nil, lost: {fn _ -> false end, nil}}}

  @impl true
  def handle_call({:hold_arm, wanted}, _from, s), do: {:reply, :ok, %{s | wanted: wanted}}

  def handle_call({:hold_lose, lost}, _from, s), do: {:reply, :ok, %{s | lost: lost}}

  def handle_call(:hold_release, _from, %{held: {request, from}} = s) do
    pass(s.server, request, from)
    {:reply, :ok, %{s | held: nil}}
  end

  def handle_call(request, from, s) do
    {lost, how} = s.lost

    cond do
      s.wanted && s.wanted.(request) ->
        send(s.test, {:holding, request})
        {:noreply, %{s | wanted: nil, held: {request, from}}}

      lost.(request) and how == :unsent ->
        {:reply, {:unknown, :lost}, s}

      lost.(request) and is_tuple(how) ->
        {:reply, elem(how, 1), s}

      lost.(request) ->
        lose_answer(s.server, request, from)
        {:noreply, s}

      true ->
        pass(s.server, request, from)
        {:noreply, s}
    end
  end

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.server, request)
    {:noreply, s}
  end

  defp pass(server, request, from),
    do: Task.start(fn -> GenServer.reply(from, GenServer.call(server, request, 120_000)) end)

  defp lose_answer(server, request, from) do
    Task.start(fn ->
      GenServer.call(server, request, 120_000)
      GenServer.reply(from, {:unknown, :lost})
    end)
  end
end

defmodule CodingAgentFramework.DelegatesInteractiveSetup.Waits do
  @moduledoc false
  # Plays `Runs.Open.agent/3` for a delegate's runs (F-877, F-918): it answers `waits` as set, and
  # tells the test of each ask.
  use GenServer

  def start_link({test, waits}), do: GenServer.start_link(__MODULE__, {test, waits})
  def set(standin, waits), do: GenServer.call(standin, {:set, waits})
  def agent(standin, name, ms), do: GenServer.call(standin, {:agent, name}, ms)

  @impl true
  def init({test, waits}), do: {:ok, %{test: test, waits: waits}}

  @impl true
  def handle_call({:set, waits}, _from, s), do: {:reply, :ok, %{s | waits: waits}}

  def handle_call({:agent, name}, _from, s) do
    send(s.test, {:asked, name})
    {:reply, s.waits, s}
  end
end

defmodule CodingAgentFramework.DelegatesInteractiveSetup.Held do
  @moduledoc false
  # Plays `Intake` with a waiter held: each text handed to it goes to the test, which writes the
  # lines Claude Code 2.1.322 writes for it (`WaiterStandIn.take/4`).
  use GenServer

  def start_link(test), do: GenServer.start_link(__MODULE__, test)

  @impl true
  def init(test), do: {:ok, test}

  @impl true
  def handle_call({:waiter?, _account, _session}, _from, test), do: {:reply, {:ok, true}, test}

  def handle_call({:deliver, _account, _session, text}, _from, test) do
    send(test, {:waiter, text})
    {:reply, {:ok, :sent}, test}
  end
end

defmodule CodingAgentFramework.DelegatesInteractiveSetup.PlaceLost do
  @moduledoc false
  # Plays a `Transcripts` that has no place of any session, and whose places are gone once it
  # answered a session's row: the last read a step makes before its second look at the place.
  use GenServer

  def start_link(reader), do: GenServer.start_link(__MODULE__, reader)

  @impl true
  def init(reader) do
    table = :ets.new(CodingAgentFramework.Transcripts.Offsets, [:set, :protected])
    # What `Transcripts.interval/1` answers, which a `Delegates` reads at its start.
    true = :ets.insert(table, {:interval, 3_600_000})
    {:ok, %{reader: reader, table: table}}
  end

  @impl true
  def handle_call({:by, _deadline, request} = call, _from, s) do
    answer = GenServer.call(s.reader, call)
    lost? = s.table != nil and is_tuple(request) and elem(request, 0) == :session
    if lost?, do: :ets.delete(s.table)
    {:reply, answer, if(lost?, do: %{s | table: nil}, else: s)}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.reader, request), s}
end

defmodule CodingAgentFramework.DelegatesInteractiveSetup do
  @moduledoc """
  An interactive delegate (`interactive: true`, F-137) over a real `Sessions`, `Inlet`,
  `Registry`, `Transcripts` and `Mailbox`, real dtach and tmux, a real git repository in this
  test's own directory, and the screen stand-in for Claude Code, which draws 2.1.322's trust
  dialog first, which the operator's rule presses in the delegate's worktree (F-286). The test
  writes the transcript lines Claude Code would. Each test names the
  `Delegate.tla` and `Delivery.tla` steps it checks.
  """
  import CodingAgentFramework.TestHost
  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias CodingAgentFramework.{Accounts, Delegates, Grants, Inlet, Intake, Mailbox}
  alias CodingAgentFramework.ScreenStandIn
  alias CodingAgentFramework.{Registry, Sessions, SessionsSetup, Transcripts, Usage}
  alias CodingAgentFramework.Transcripts.Fold
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions.Agents

  @doc "The setup of each test, after `SessionsSetup.sessions/1`."
  def interactive(ctx) do
    repo = Path.join(ctx.dir, "repo")
    git!(ctx, ["init", "-q", "-b", "main", repo])
    commit = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"]
    git!(ctx, commit ++ ["--allow-empty"])

    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    {:ok, file} = Accounts.usage_file(accounts, "work")
    File.mkdir_p!(Path.dirname(file))
    week = %{"seven_day" => %{"used_percentage" => 25, "resets_at" => 4_000_000_000}}
    File.write!(file, JSON.encode!(%{"rate_limits" => week}))
    db = Path.join(ctx.dir, "caf.db")
    usage = start_supervised!({Usage, accounts: accounts, host: "test", db: db})
    {:ok, _} = Usage.read(usage)

    transcripts =
      start_supervised!(
        {Transcripts, programs: programs(), accounts: ["work"], db: db, interval: 3_600_000}
      )

    # A Sessions whose app answers no dialog: the trust dialog of the delegate's worktree is the
    # operator's rule's, which the framework presses (F-286).
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    trusting = ctx.opts ++ [inlet: inlet]
    sessions = start_supervised!(Supervisor.child_spec({Sessions, trusting}, id: :trusting))

    project = %{
      name: "app",
      repo: repo,
      trunk: "main",
      remote: nil,
      setup: [],
      setup_timeout: scaled(10_000),
      env: %{"HOME" => ctx.dir},
      branches: ~r/\Aunit\//,
      cap: 1
    }

    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), trust: true)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.take([:env, :tool_timeout])

    {:ok, agents} = Agents.open(db, "test")
    tree = fn -> [%{name: "main", project: "app", parent: nil} | Agents.read_tree(agents)] end

    mopts = [
      db: db,
      grants: Grants.new(tree),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      intake: start_supervised!(CodingAgentFramework.DelegatesInteractiveSetup.NoWaiter),
      transcripts: transcripts,
      accounts: accounts
    ]

    # The new tables are made while Stream is quiet; `Delegates`' own open then finds them.
    {mailbox, intake, dtable} =
      quiet_stream(ctx, fn ->
        mailbox = start_supervised!(mailbox_spec(mopts))
        intake = start_supervised!({Intake, db: db, host: "test"})
        {:ok, dtable} = Table.open(db)
        {mailbox, intake, dtable}
      end)

    opts = [
      host: "test",
      db: db,
      sessions_db: db,
      sessions: sessions,
      stream: ctx.stream,
      usage: usage,
      accounts: accounts,
      transcripts: transcripts,
      registry: ctx.registry,
      mailbox: mailbox,
      launch: [claude: claude] ++ launch,
      clock: fn -> Agent.get(ctx.clock, & &1) end,
      projects: %{"app" => project},
      inlet: inlet,
      press: ctx.press,
      intake: intake,
      intake_db: db
    ]

    delegates = start_supervised!(Supervisor.child_spec({Delegates, opts}, restart: :temporary))

    {:ok,
     delegates: delegates,
     dopts: opts,
     dtable: dtable,
     agents: agents,
     mailbox: mailbox,
     accounts: accounts,
     intake: opts[:intake],
     mopts: mopts}
  end

  @doc """
  The framework's notice, handed to the delegate's waiter.
  """
  def told(ctx, w, key, text, kind \\ :notice) do
    {:ok, {:queued, id}} =
      Mailbox.notify(ctx.mailbox, w.name, text, key: key, kind: kind, mode: :next_turn)

    Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
    assert_receive {:waiter, handed}, scaled(10_000)
    %{id: id, text: handed}
  end

  @doc """
  The start's first turn has ended (F-401): a stop before that is refused `not_idle`.
  """
  def settled!(ctx, name) do
    pid = Agents.get(ctx.agents, name).pid
    assert {:ok, _} = await(fn -> ScreenStandIn.settled(ctx.dir, pid) end, scaled(30_000))
  end

  @doc """
  The brief's turn of an interactive delegate: a `Bash` call in the background, its result
  naming its task, and a reply that waits on it, then the turn-end line. With `:subagent`, the
  work is a subagent in the background.
  """
  def open_turn(ctx, kind \\ :command) do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.",
               interactive: true
             )

    text = "Go.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    input = %{"command" => "mix test", "description" => "mix test", "run_in_background" => true}

    {tool, started} =
      case kind do
        :command -> {"Bash", %{"backgroundTaskId" => "b-1"}}
        :subagent -> {"Agent", %{"status" => "async_launched", "agentId" => "b-1"}}
      end

    call = %{"type" => "tool_use", "id" => "tu-1", "name" => tool, "input" => input}
    result = %{"type" => "tool_result", "tool_use_id" => "tu-1", "content" => "Started."}

    lines(path, [
      user(text),
      %{"type" => "assistant", "message" => %{"id" => "m0", "content" => [call]}},
      %{
        "type" => "user",
        "toolUseResult" => started,
        "message" => %{"content" => [result]}
      },
      Map.put(
        reply("m1", "The suite is still running; I'll continue when it ends."),
        "uuid",
        "r-wait"
      ),
      turn_end()
    ])

    {id, name, u, path}
  end

  @doc """
  `Delegates` has read the brief's turn as one that ended with work open.
  """
  def open_seen(ctx, id) do
    {:ok, _} =
      await(fn ->
        cue_read(ctx)
        if Map.has_key?(state_of(ctx.delegates).open_work, id), do: {:ok, true}
      end)
  end

  @doc """
  The line Claude Code writes when a turn has ended.
  """
  def turn_end, do: %{"type" => "system", "subtype" => "turn_duration", "durationMs" => 900}

  @doc """
  The text that tells a session its background command `task`, begun by `call`, is over.
  """
  def task_done(task, call) do
    "<task-notification>\n<task-id>#{task}</task-id>\n<tool-use-id>#{call}</tool-use-id>\n" <>
      "<status>completed</status>\n</task-notification>"
  end

  @doc """
  A finished interactive delegate whose report was taken, its transcript read to its end and
  its place stored there.
  """
  def finished_taken(ctx) do
    {path, id} = running(ctx, "unit/one", 1)
    lines(path, [reply("m9", "Done.")])
    done? = &(&1.status == "finished" and &1.report == "taken")
    assert {:ok, %{report: "taken"}} = cue_until(ctx, id, done?)
    assert {:ok, []} = told_after_read(ctx, path, 0)
    size = File.stat!(path).size

    assert {:ok, _} =
             await(fn ->
               settle(ctx)

               with {:ok, %{read: %{offset: ^size}}} <- stored_place(ctx, id),
                    do: {:ok, size}
             end)

    {path, id}
  end

  @doc """
  The place stored on row `id`, which must have one.
  """
  def place_of(ctx, id) do
    {:ok, place} = stored_place(ctx, id)
    place
  end

  @doc """
  The place stored on row `id`, as `{:ok, place}`, or `:none`.
  """
  def stored_place(ctx, id) do
    case Table.get(ctx.dtable, id) do
      %{place: bytes} when is_binary(bytes) -> Fold.place_from_binary(bytes)
      _row -> :none
    end
  end

  @doc """
  The capture holds every process's lines, and the other files' tests run a `Delegates` of
  their own at the same time, so a test that counts lines or refuses one reads only its own's.
  """
  def own_log(fun),
    do:
      CodingAgentFramework.TestLog.with_log(
        [format: "$metadata$message\n", metadata: [:pid]],
        fun
      )

  @doc """
  The lines of `log` that the process `delegates` wrote.
  """
  def own(log, delegates) do
    from = "pid=#{:erlang.pid_to_list(delegates)} "
    log |> String.split("\n") |> Enum.filter(&(&1 =~ from)) |> Enum.join("\n")
  end

  @doc """
  The calls of this `Delegates` that wait in the suspended reader's mailbox.
  """
  def asked(ctx, reader) do
    {:messages, messages} = Process.info(reader, :messages)
    Enum.count(messages, &match?({:"$gen_call", {pid, _}, _} when pid == ctx.delegates, &1))
  end

  @doc """
  A running interactive delegate on `branch`: its brief's line and `tools` tool calls in its
  transcript, no reply, its process alive.
  """
  def running(ctx, branch, tools) do
    before = length(ScreenStandIn.prompts(ctx.dir))

    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", branch, "opus", "Look.",
               interactive: true
             )

    await(fn -> if length(ScreenStandIn.prompts(ctx.dir)) > before, do: {:ok, 1} end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user("Look.\n\n[delivery #{u}]") | Enum.map(1..tools, &tool_line/1)])
    {path, id}
  end

  @doc """
  The transcript's line of a tool call, the `n`th.
  """
  def tool_line(n) do
    input = %{"command" => "mix test #{String.duplicate("x", 400)}"}
    tool = %{"type" => "tool_use", "id" => "t#{n}", "name" => "Bash", "input" => input}
    %{"type" => "assistant", "message" => %{"id" => "m#{n}", "content" => [tool]}}
  end

  @doc """
  The settles go on until one walks no row; its state.
  """
  def still!(ctx) do
    {:ok, s} =
      await(
        fn ->
          case steps(ctx, "transcripts:test:work") do
            {[], s} -> {:ok, s}
            {ids, _} -> {:not_yet, ids}
          end
        end,
        scaled(60_000)
      )

    s
  end

  @doc """
  The rows one cue of `topic` had walked, once the readers have read, and the state after it.
  """
  def steps(ctx, topic) do
    pid = ctx.delegates
    Transcripts.read(ctx.dopts[:transcripts])
    Registry.read(ctx.registry)
    state_of(pid)
    session = trace_calls(pid, [{Delegates, :settle_row, 3}])
    Delegates.cue(pid, %{topic: topic})
    s = state_of(pid)
    trace_over(session, pid)
    {Enum.sort(for {_, :settle_row, [_, row, _]} <- traced([]), do: row.id), s}
  end

  @doc """
  The path of session `sid`'s transcript, which must exist.
  """
  def transcript_path(ctx, sid) do
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    [path] = Path.wildcard(Path.join([dir, "projects", "*", sid <> ".jsonl"]))
    path
  end

  @doc """
  A delegate on `branch` whose brief is delivered and whose turn gave no reply: `{id, session}`.
  """
  def idle_delegate(ctx, branch) do
    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(ctx.delegates, "main", "app", branch, "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    {:ok, _} = await(fn -> if text in ScreenStandIn.prompts(ctx.dir), do: {:ok, text} end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text)])
    {:ok, _} = await(fn -> delivered_among(ctx, u) end)
    {id, sid}
  end

  @doc """
  The notices of an idle delegate that `Mailbox` has stored.
  """
  def idle_notices(ctx) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    Enum.filter(rows, &String.starts_with?(&1.reply_to || "", "key:idle:"))
  end

  @doc """
  The calls whose trace messages have come, before `calls`, the newest first.
  """
  def traced(calls) do
    receive do
      {:trace, _, :call, mfa} -> traced([mfa | calls])
    after
      0 -> calls
    end
  end

  @doc """
  F-461: a stop of a delegate already stopped answers ok and writes nothing. Until its agent
  row has ended, the first stop's own cue may still end it, so only an ended one is compared
  whole; before, the delegate row keeps its status and report.
  """
  def assert_already_stopped(ctx, id, name) do
    {row, agent} = {Table.get(ctx.dtable, id), Agents.get(ctx.agents, name)}
    {:ok, state} = Delegates.fix_state(ctx.delegates, "main", name)
    assert {:ok, :already_stopped} = Delegates.fix_check(:end, state)
    assert {:ok, :already_stopped} = Delegates.fix(ctx.delegates, "main", name, :end, state)
    after_stop = {Table.get(ctx.dtable, id), Agents.get(ctx.agents, name)}

    if Agents.ended?(agent),
      do: assert(after_stop == {row, agent}),
      else: assert(%{status: "finished", report: "unreported"} = elem(after_stop, 0))

    assert Agents.free?(elem(after_stop, 1))
  end

  @doc """
  The child spec of a `Mailbox` of `mopts`, under an id of its own.
  """
  def mailbox_spec(mopts), do: Supervisor.child_spec({Mailbox, mopts}, id: make_ref())

  @doc """
  Runs `fun` while `Stream` takes no step (F-320). Stream reads every 100 ms here and writes
  each read's time in one write; at a load of 59 on 12 cores that write held the file's write
  lock 200 ms to 1 s many times a run, so a Mailbox's open, whose schema and conversion each
  take that lock, could meet it held past its 2 s bound and refuse its start
  `{:sqlite, :busy}`. The suspend answers once
  Stream's step under way has ended, its write committed; it reads again at the resume.
  """
  def quiet_stream(ctx, fun) do
    :ok = :sys.suspend(ctx.stream)

    try do
      fun.()
    after
      :sys.resume(ctx.stream)
    end
  end

  @doc """
  A delegate whose Mailbox has a waiter held for it, its report taken.
  """
  def with_waiter(ctx) do
    Process.exit(ctx.delegates, :kill)
    held = start_supervised!({CodingAgentFramework.DelegatesInteractiveSetup.Held, self()})
    mopts = Keyword.put(ctx.mopts, :intake, held)
    mailbox = quiet_stream(ctx, fn -> start_supervised!(mailbox_spec(mopts)) end)
    opts = Keyword.put(ctx.dopts, :mailbox, mailbox)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    delegates = start_supervised!(child)

    assert {:ok, %{id: id, name: name, brief_uuid: u, session_id: sid}} =
             Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Look.",
               interactive: true
             )

    text = "Look.\n\n[delivery #{u}]"
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    {:ok, path} = Transcripts.path(dir, Agents.get(ctx.agents, name).cwd, sid)
    lines(path, [user(text), reply("m1", "Done.")])
    w = %{id: id, name: name, sid: sid, path: path, mailbox: mailbox, delegates: delegates}
    w = Map.merge(w, %{transcripts: ctx.dopts[:transcripts], dopts: opts, brief: u})

    assert {:ok, %{report: "taken"}} =
             cue_until(
               %{ctx | delegates: delegates, mailbox: mailbox},
               id,
               &(&1.report == "taken")
             )

    w
  end

  @doc """
  Two settles, each after `Mailbox`'s cue: the first may store what the second acts on.
  """
  def walk(ctx, w) do
    for _ <- 1..2 do
      cue_read(ctx, w.delegates)
      Delegates.cue(w.delegates, %{topic: "mailbox:test"})
      state(w)
    end
  end

  @doc """
  The state of the `Delegates` that `w` names.
  """
  def state(w), do: :sys.get_state(w.delegates, scaled(30_000))

  def told(ctx, w) do
    await(
      fn ->
        Transcripts.read(w.transcripts)
        Delegates.cue(w.delegates, %{topic: "transcripts:test:work"})
        state_of(w.delegates)
        nonempty(turn_notices(ctx))
      end,
      scaled(5_000)
    )
  end

  @doc """
  The row of brief `u` as `{:ok, row}`, in any state, once there is one.
  """
  def brief(ctx, u) do
    await(fn ->
      Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})

      case Enum.find(
             Enum.map(1..20, &Mailbox.status(ctx.mailbox, &1)),
             &match?({:ok, %{kind: "brief"}}, &1)
           ) do
        {:ok, %{}} = found -> if uuid_of(ctx, found) == u, do: found, else: :other
        nil -> :none
      end
    end)
  end

  @doc """
  Brief `u` once delivered. `brief/2` answers `{:ok, row}` for the row in any state, so every
  other state is a not-yet answer, never passed through (F-568).
  """
  def delivered(ctx, u) do
    case brief(ctx, u) do
      {:ok, %{status: "delivered"}} = ok -> ok
      other -> {:not_yet, other}
    end
  end

  @doc """
  The parent's `run_delegate` takes the report to brief `u` (the call transport): delivered.
  """
  def parent_takes(ctx, u) do
    assert {:ok, %{id: id, kind: "reply"}} = Mailbox.await(ctx.mailbox, "main", u, 5_000)
    assert {:ok, :delivered} = Mailbox.told(ctx.mailbox, id, :written)
  end

  @doc """
  The row stored under `u`, once it is no longer `sending`.
  """
  def settled(ctx, u) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))

    await(fn ->
      Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
      state_of(ctx.mailbox)

      case Mailbox.Table.by_uuid(mtable, u) do
        %{status: "sending"} -> :sending
        %{} = row -> {:ok, row}
        nil -> :none
      end
    end)
  end

  @doc """
  Brief `u` among several, once delivered.
  """
  def delivered_among(ctx, u) do
    Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})

    Enum.find_value(1..20, fn id ->
      case Mailbox.status(ctx.mailbox, id) do
        {:ok, %{kind: "brief", status: "delivered"}} = found ->
          if uuid_of(ctx, found) == u, do: found

        _other ->
          nil
      end
    end)
  end

  defp uuid_of(ctx, {:ok, %{id: id}}) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    Mailbox.Table.get(mtable, id).uuid
  end

  @doc """
  Session `sid`'s file, once its first turn reads idle, says `shell` from now on, as 2.1.322's
  does while a background command of an ended turn runs. Renamed into place, as Claude Code
  writes it. `status` says another state in its place, `more` other fields with it, and `from`
  the state it reads first.
  """
  def shell!(ctx, sid, status \\ "shell", more \\ %{}, from \\ "idle") do
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    sessions = Path.join(dir, "sessions")

    {:ok, {file, json}} =
      await(fn ->
        with {:ok, names} <- File.ls(sessions) do
          Enum.find_value(names, fn name ->
            file = Path.join(sessions, name)

            with true <- String.ends_with?(name, ".json"),
                 {:ok, bytes} <- File.read(file),
                 {:ok, %{"sessionId" => ^sid, "status" => ^from} = json} <- JSON.decode(bytes),
                 do: {:ok, {file, json}},
                 else: (_ -> nil)
          end)
        end
      end)

    tmp = file <> ".shell.tmp"
    File.write!(tmp, JSON.encode!(Map.merge(%{json | "status" => status}, more)))
    File.rename!(tmp, file)
  end

  @doc """
  The transcript's line of a user's text.
  """
  def user(text), do: %{"type" => "user", "message" => %{"content" => text}}

  @doc """
  What Claude Code writes when it compacts (F-449): the boundary, and the summary as a user line.
  """
  def compacted(quoted) do
    boundary = %{"trigger" => "auto", "preTokens" => 9}
    summary = user("Summary:\n1. Primary Request:\n   #{quoted}")

    [
      %{"type" => "system", "subtype" => "compact_boundary", "compactMetadata" => boundary},
      Map.put(summary, "isCompactSummary", true)
    ]
  end

  @doc """
  The transcript's line of an answer that ends its turn.
  """
  def reply(id, text) do
    content = [%{"type" => "text", "text" => text}]

    %{
      "type" => "assistant",
      "message" => %{"id" => id, "stop_reason" => "end_turn", "content" => content}
    }
  end

  @doc """
  Appends `entries` to the transcript at `path`.
  """
  def lines(path, entries) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map(entries, &[JSON.encode!(&1), "\n"]), [:append])
  end

  @doc """
  A `Delegates` of `opts` in place of the test's, the old one gone first.
  """
  def restart_with(ctx, opts) do
    ref = Process.monitor(ctx.delegates)
    Process.exit(ctx.delegates, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, scaled(5_000)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    %{ctx | delegates: start_supervised!(child)}
  end

  @doc """
  An event of the session that `Intake` stores, so the delegate's offset moves.
  """
  def hook!(ctx, sid) do
    # `Intake` takes a body it has stored once as seen, so each is its own.
    message = "Working #{System.unique_integer([:positive])}."
    body = %{"hook_event_name" => "Notification", "session_id" => sid, "message" => message}
    assert {:ok, :stored} = Intake.post(ctx.intake, "work", JSON.encode!(body))
  end

  @doc """
  F-877: a settle walks the rows whose readers read something new, and the tests' readers read
  only when asked. So what a test wrote is read, and the reads answered, before the cue.
  """
  def cue_read(ctx, delegates \\ nil) do
    Transcripts.read(ctx.dopts[:transcripts])
    Registry.read(ctx.registry)
    Delegates.cue(delegates || ctx.delegates, %{topic: "transcripts:test:work"})
  end

  @doc """
  One settle, after the readers have read; the state after it.
  """
  def settle(ctx) do
    cue_read(ctx)
    state_of(ctx.delegates)
  end

  @doc """
  As `settle/1`, with no reader asked: one a test holds would not answer.
  """
  def settle_only(ctx) do
    Delegates.cue(ctx.delegates, %{topic: "transcripts:test:work"})
    state_of(ctx.delegates)
  end

  @doc """
  A trace session of the calls `pid` makes of `mfas`, its messages to the test. It is the
  test's own: other modules trace at the same time, and a VM-wide pattern would be cut by theirs.
  """
  def trace_calls(pid, mfas) do
    session = :trace.session_create(:delegates_calls, self(), [])
    1 = :trace.process(session, pid, true, [:call])
    for mfa <- mfas, do: 1 = :trace.function(session, mfa, true, [:local])
    session
  end

  @doc """
  Ends trace `session` of `pid`, once every message it made has come.
  """
  def trace_over(session, pid) do
    ref = :trace.delivered(session, pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, scaled(5_000)
    :trace.session_destroy(session)
  end

  @doc """
  The notices of a delegate's own turns that `Mailbox` has stored.
  """
  def turn_notices(ctx) do
    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.dir, "caf.db"))
    rows = Enum.reject(Enum.map(1..20, &Mailbox.Table.get(mtable, &1)), &is_nil/1)
    Enum.filter(rows, &(&1.kind == "notice" and String.starts_with?(&1.reply_to, "key:turn:")))
  end

  @doc """
  Cues until the transcript reader has read `path` to its end and `n` turn notices are told.
  """
  def told_after_read(ctx, path, n) do
    await(fn ->
      size = File.stat!(path).size
      cue_read(ctx)

      # An offset short of the end is also `{:ok, offset}`: a not-yet answer (F-568).
      with {:ok, ^size} <- offset_of(ctx, path),
           notices when length(notices) == n <- turn_notices(ctx) do
        {:ok, notices}
      else
        other -> {:not_yet, other}
      end
    end)
  end

  defp offset_of(ctx, path) do
    sid = Path.basename(path, ".jsonl")
    Transcripts.offset(ctx.dopts[:transcripts], "work", sid)
  end

  def traced(pid, acc) do
    receive do
      {:trace, ^pid, :call, {_, :settle, _}} ->
        traced(pid, [:settle | acc])

      {:trace, ^pid, :call, {_, :text, _}} ->
        traced(pid, [:text | acc])

      {:trace, ^pid, :return_from, {_, :text, _}, {:ok, %{bytes: b}}} ->
        traced(pid, [{:bytes, byte_size(b)} | acc])

      {:trace, ^pid, :return_from, {_, :text, _}, _} ->
        traced(pid, acc)
    after
      0 -> acc
    end
  end

  @doc """
  A list as an answer for `await`: `{:ok, list}`, or `:empty`, a not-yet answer.
  """
  def nonempty([]), do: :empty
  def nonempty(list), do: {:ok, list}

  @doc """
  Cues until row `id` passes `ready?`; the row, as `{:ok, row}`.
  """
  def cue_until(ctx, id, ready?) do
    await(
      fn ->
        cue_read(ctx)
        Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
        row = Table.get(ctx.dtable, id)
        if row && ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end

  defp git!(ctx, args) do
    {out, status} =
      System.cmd(program!(:env), ["-i", "HOME=#{ctx.dir}", program!(:git) | args],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("git #{inspect(args)}: #{out}")
    out
  end
end
