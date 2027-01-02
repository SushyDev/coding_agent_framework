defmodule CodingAgentFramework.SettleMeasureTest.Slow do
  @moduledoc false
  # Plays a part that answers late: every call goes to the real server in a task of its own, and
  # its answer is held `ms` more, by a timer, once `slow/2` set it.
  use GenServer

  def start_link(server), do: GenServer.start_link(__MODULE__, server)
  def slow(standin, ms), do: GenServer.call(standin, {:slow, ms})

  @impl true
  def init(server), do: {:ok, %{server: server, ms: 0}}

  @impl true
  def handle_call({:slow, ms}, _from, s), do: {:reply, :ok, %{s | ms: ms}}

  def handle_call(request, from, s) do
    me = self()

    Task.start_link(fn ->
      send(me, {:answer, from, GenServer.call(s.server, request, 60_000)})
    end)

    {:noreply, s}
  end

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.server, request)
    {:noreply, s}
  end

  @impl true
  def handle_info({:answer, from, answer}, %{ms: 0} = s), do: {:noreply, reply(from, answer, s)}

  def handle_info({:answer, from, answer}, s) do
    Process.send_after(self(), {:late, from, answer}, s.ms)
    {:noreply, s}
  end

  def handle_info({:late, from, answer}, s), do: {:noreply, reply(from, answer, s)}

  defp reply(from, answer, s) do
    GenServer.reply(from, answer)
    s
  end
end

defmodule CodingAgentFramework.SettleMeasureTest do
  # What one settle of `Delegates` costs (F-877) at a live host's counts: 40 running interactive
  # delegates and 1,250 ended ones. One cue brings each settle. A trace of the `Delegates`
  # process gives its calls of other parts by name, and the time of its own work: the store and
  # the folds of a transcript. A call inside another counts for itself alone.
  # The rows are made. Each running row has a live process, its session file, and a transcript
  # of about 1 MB after its brief.
  # Not a gate: `mix test --only measure test/settle_measure_test.exs`.
  use ExUnit.Case, async: false

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Delegates, Grants, Intake, Mailbox, Scheduler}
  alias CodingAgentFramework.{Sessions, SessionsSetup, Store, Transcripts, Usage}
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Mailbox.Transport.Waiter
  alias CodingAgentFramework.SettleMeasureTest.Slow
  alias CodingAgentFramework.Transcripts.Fold

  @moduletag :measure
  @moduletag timeout: 3_600_000

  @live 40
  @ended 1_250
  @tools 2_000
  @rounds 3
  @day 86_400_000

  setup {SessionsSetup, :sessions}

  test "one settle at 1,280 delegates", ctx do
    bodies = fn _n -> Enum.map(1..@tools, &line(tool(&1))) end
    %{transcripts: transcripts, table: table, paths: paths} = parts = parts(ctx, @live, bodies)
    %{registry: registry, scheduler: waits, child: delegates, names: names} = parts

    # The start's own settle, which reads every transcript for the first time, and one more, so
    # every turn is kept.
    {delegates, first} = started(delegates, names)
    cued = fn topic, change -> settle(delegates, names, topic, change) end
    run = &cued.("transcripts:test:work", &1)
    run.(fn -> :ok end)
    running = for r <- Table.latest(table, "test"), r.status == "running", do: r.id
    assert length(running) == @live

    %{load: load, cores: cores} = read_load!()
    IO.puts("\nF-877: #{@live} running and #{@ended} ended, load #{load} on #{cores} cores")

    report("the first settle, no transcript read before", [first])
    report("nothing moved", for(_ <- 1..@rounds, do: run.(fn -> :ok end)))

    report(
      "one row moved",
      for n <- 1..@rounds do
        run.(fn ->
          File.write!(paths[n], line(tool(@tools + 1)), [:append])
          {:ok, _} = Transcripts.read(transcripts)
        end)
      end
    )

    report(
      "all #{@live} rows moved",
      for n <- 1..@rounds do
        run.(fn ->
          more = line(tool(@tools + 1 + n))
          for {_, path} <- paths, do: File.write!(path, more, [:append])
          {:ok, _} = Transcripts.read(transcripts)
        end)
      end
    )

    # Its rows whose last step asked `Mailbox` are walked: the cue does not say whose row moved.
    report("a mailbox cue", for(_ <- 1..@rounds, do: cued.("mailbox", fn -> :ok end)))

    for {name, server} <- [{"Scheduler", waits}, {"Registry", registry}] do
      :ok = Slow.slow(server, 1_000)
      report("nothing moved, #{name} answers in 1 s", [run.(fn -> :ok end)])
      :ok = Slow.slow(server, 0)
    end

    # Nothing in these settles may have moved a row: the walk alone is measured.
    assert running == for(r <- Table.latest(table, "test"), r.status == "running", do: r.id)
  end

  # F-1096: what a settle costs when long transcripts grow. 35 running rows of about 5 MB each:
  # calls with results of 2.5 KB, one result of 100 KB in 50, a reply that ends a turn with its
  # work still open in 200, and in every fifth row one line of 2 MB. Bytes and reductions count
  # the work whatever the host's load.
  @growing 35
  test "the settles of 35 delegates with long transcripts", ctx do
    %{transcripts: transcripts, table: table, paths: paths} =
      parts = parts(ctx, @growing, &long_body/1)

    size = paths |> Map.values() |> Enum.map(&File.stat!(&1).size) |> Enum.sum()
    %{load: load, cores: cores} = read_load!()
    IO.puts("\nF-1096: #{@growing} running rows, #{mb(size)} MB, load #{load} on #{cores} cores")

    {delegates, first} = started(parts.child, parts.names)
    report("the first settle", [first])

    grown = fn rows, line ->
      settle(delegates, parts.names, "transcripts:test:work", fn ->
        for n <- rows, do: File.write!(paths[n], line, [:append])
        {:ok, _} = Transcripts.read(transcripts)
      end)
    end

    calls = fn n -> [line(tool(1_000_000 + n)), line(result(1_000_000 + n))] end
    report("one row grew by 5 KB", for(n <- 1..@rounds, do: grown.([n], calls.(n))))
    report("all rows grew by 5 KB", [grown.(1..@growing, calls.(9))])
    report("one row grew by a line of 2 MB", [grown.([1], line(result(2_000_000, 2_000_000)))])

    {:memory, memory} = Process.info(delegates, :memory)
    {:binary, refs} = Process.info(delegates, :binary)
    held = refs |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    IO.puts("  kept after them: #{mb(memory)} MB of heap, #{mb(held)} MB of binaries")

    assert length(for r <- Table.latest(table, "test"), r.status == "running", do: r.id) ==
             @growing
  end

  defp long_body(n) do
    for i <- 1..1_000 do
      size = if rem(i, 50) == 0, do: 100_000, else: 2_500
      size = if i == 500 and rem(n, 5) == 0, do: 2_000_000, else: size
      turn = if rem(i, 200) == 0, do: [line(open_call(i)), line(said(i)), line(wake())], else: []
      [line(tool(i)), line(result(i, size)) | turn]
    end
  end

  # Every name's latest row, ended ones too (`Table.latest/2`), as each settle once read it
  # twice. Beside it, the one read a settle makes now: the rows that can still move, not
  # settled, or of an agent that has not ended (`Table.moving/3`).
  test "every name's latest row beside the rows that can still move", ctx do
    {:ok, table} = Table.open(Path.join(ctx.dir, "caf.db"))
    text = String.duplicate("A line of the report. ", 200)
    place = Fold.place_binary(Fold.place("[delivery u]"))
    live = for n <- 1..40, do: "l-#{n}"

    for {name, status} <-
          Enum.map(1..@ended, &{"e-#{&1}", "ended"}) ++ Enum.map(live, &{&1, "live"}) do
      delegate(table, name, status)
      %{id: id} = Table.latest_of(table, "test", name)
      Table.update(table, id, text: text, place: place)
    end

    %{load: load, cores: cores} = read_load!()

    IO.puts(
      "\nF-877: #{@ended} ended and #{length(live)} live rows, load #{load} on #{cores} cores"
    )

    open = fn -> Table.moving(table, "test", live) end
    assert length(open.()) == length(live)
    assert length(Table.latest(table, "test")) == @ended + length(live)

    for {what, read} <- [{"latest/2", fn -> Table.latest(table, "test") end}, {"moving/3", open}] do
      times = for _ <- 1..20, do: read |> :timer.tc() |> elem(0)

      IO.puts(
        "  #{what}: median #{Enum.at(Enum.sort(times), 10)} us, worst #{Enum.max(times)} us"
      )
    end
  end

  # `Delegates` folds a running row's transcript from its brief to its end, in its own process,
  # each time the transcript moved: once for the report's turn and once for its later turns.
  test "the folds of one moved row, by the size of its transcript after its brief" do
    uuid = CodingAgentFramework.Stream.uuid()
    mark = Waiter.mark(uuid)
    brief = line(%{type: "user", message: %{content: "Look.\n\n[delivery #{uuid}]"}})
    %{load: load, cores: cores} = read_load!()
    IO.puts("\nF-877: the folds of one moved row, load #{load} on #{cores} cores")

    for mb <- [1, 4, 16, 48] do
      tools = Enum.map(1..div(mb * 1_048_576, 5_000), &[line(tool(&1)), line(result(&1))])
      bytes = IO.iodata_to_binary([brief | tools])
      time = fn f -> f |> :timer.tc() |> elem(0) |> div(1_000) end
      found = time.(fn -> 0 = Fold.marked_at(bytes, mark) end)
      reply = time.(fn -> Fold.reply_to(bytes, mark) end)
      turns = time.(fn -> Fold.turns(bytes, &Waiter.marks/1) end)
      size = Float.round(byte_size(bytes) / 1_048_576, 1)
      IO.puts("  #{size} MB: marked_at #{found} ms, reply_to #{reply} ms, turns #{turns} ms")
    end
  end

  # The parts one `Delegates` asks, `live` running rows each with its transcript's `bodies` after
  # its brief, @ended ended ones, and the child spec of a `Delegates` not yet started.
  defp parts(ctx, live, bodies) do
    # The agent rows are made, so no `Sessions` may settle them.
    :ok = stop_supervised(Sessions)
    db = Path.join(ctx.dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    {:ok, dir} = Accounts.config_dir(accounts, "work")

    transcripts =
      start_supervised!(
        {Transcripts, programs: programs(), accounts: ["work"], db: db, interval: 3_600_000}
      )

    intake = start_supervised!({Intake, db: db, host: "test", prune_every: @day})
    {:ok, agents} = Agents.open(db, "test")
    tree = fn -> [%{name: "main", project: "app", parent: nil} | Agents.read_tree(agents)] end

    mailbox =
      start_supervised!(
        {Mailbox,
         db: db,
         grants: Grants.new(tree),
         stream: ctx.stream,
         sessions_db: db,
         host: "test",
         intake: intake,
         transcripts: transcripts,
         accounts: accounts}
      )

    scheduler =
      start_supervised!(
        {Scheduler,
         db: Path.join(ctx.dir, "leases.db"),
         host: "test",
         resources: %{"seat" => live},
         holders: %{"delegate" => each_key(fn _ -> :unknown end)}}
      )

    {:ok, table} = Table.open(db)
    paths = Map.new(1..live, &{&1, live(ctx, table, dir, &1, bodies.(&1))})

    # The agents first: a transaction on one connection holds the other table's off.
    ended = for n <- 1..@ended, do: "e-#{n}"
    Store.transaction(ctx.table, fn -> for n <- ended, do: agent(ctx, n, "ended", []) end)
    for n <- ended, do: delegate(table, n, "ended")

    slow = fn id, server -> start_supervised!(Supervisor.child_spec({Slow, server}, id: id)) end
    registry = slow.(:slow_registry, ctx.registry)
    waits = slow.(:slow_scheduler, scheduler)

    child =
      {Delegates,
       host: "test",
       db: db,
       sessions_db: db,
       sessions: ctx.sessions,
       stream: ctx.stream,
       usage: start_supervised!({Usage, accounts: accounts, host: "test", db: db}),
       accounts: accounts,
       transcripts: transcripts,
       registry: registry,
       scheduler: waits,
       mailbox: mailbox,
       launch: [],
       projects: %{},
       intake: intake,
       intake_db: db,
       idle_bound: @day,
       stall_bound: @day}

    names = %{registry => "Registry", waits => "Scheduler", transcripts => "Transcripts"}
    names = Map.merge(names, %{mailbox => "Mailbox", ctx.stream => "Stream"})

    %{child: child, names: names, table: table, paths: paths}
    |> Map.merge(%{transcripts: transcripts, registry: registry, scheduler: waits})
  end

  # One cue of `topic` after `change`, and what `Delegates` did until its settle was over.
  defp settle(delegates, names, topic, change) do
    patterns()
    change.()
    {:reductions, before} = Process.info(delegates, :reductions)
    1 = :erlang.trace(delegates, true, [:call, :monotonic_timestamp])
    Delegates.cue(delegates, %{topic: topic, ids: [1]})
    counted(delegates, names, before)
  end

  # `child` started, and what its first settle did.
  defp started(child, names) do
    patterns()
    :erlang.trace(:new_processes, true, [:call, :monotonic_timestamp])
    delegates = start_supervised!(child)
    :erlang.trace(:new_processes, false, [:call])
    {delegates, counted(delegates, names, 0)}
  end

  defp patterns do
    returns = [{:_, [], [{:return_trace}]}]
    folds = for {f, a} <- Fold.__info__(:functions), do: {Fold, f, a}
    store = for {f, a} <- Store.__info__(:functions), do: {Store, f, a}
    :erlang.trace_pattern({GenServer, :call, 3}, returns, [:local])
    # A module not loaded has no function to trace, and the first settle is its first use.
    {:module, _} = Code.ensure_loaded(Delegates)
    1 = :erlang.trace_pattern({Delegates, :settle, 1}, returns, [:local])
    for mfa <- folds ++ store, do: :erlang.trace_pattern(mfa, returns, [])
  end

  defp counted(delegates, names, before) do
    _ = :sys.get_state(delegates, scaled(1_800_000))
    {:reductions, now} = Process.info(delegates, :reductions)
    :erlang.trace(delegates, false, [:call])
    ref = :erlang.trace_delivered(delegates)
    assert_receive {:trace_delivered, ^delegates, ^ref}, scaled(5_000)
    :erlang.trace_pattern({:_, :_, :_}, false, [:local])
    :erlang.trace_pattern({:_, :_, :_}, false, [])
    folded(delegates, [], %{reductions: now - before, read: 0, folded: 0}, names)
  end

  # The trace as `%{name => {calls, own native time}}`: a stack of the calls under way, each
  # with the time of the calls inside it.
  defp folded(pid, stack, sums, names) do
    receive do
      {:trace_ts, ^pid, :call, {m, f, args}, at} ->
        # The text a fold is given, counted each time it is given.
        bytes = for a <- args, m == Fold and is_binary(a), do: byte_size(a)
        sums = Map.update!(sums, :folded, &(&1 + Enum.sum(bytes)))
        folded(pid, [{name(m, f, args, names), at, 0} | stack], sums, names)

      {:trace_ts, ^pid, :return_from, _mfa, value, at} ->
        [{name, from, inside} | stack] = stack
        read = with {:ok, %{bytes: bytes}} <- value, do: byte_size(bytes), else: (_ -> 0)
        sums = Map.update!(sums, :read, &(&1 + read))
        whole = at - from
        add = fn {calls, time} -> {calls + 1, time + whole - inside} end
        sums = Map.update(sums, name, add.({0, 0}), add)
        sums = if name == "settle", do: Map.update(sums, :whole, whole, &(&1 + whole)), else: sums

        stack =
          case stack do
            [{outer, from, inside} | rest] -> [{outer, from, inside + whole} | rest]
            [] -> []
          end

        folded(pid, stack, sums, names)
    after
      0 -> sums
    end
  end

  defp name(GenServer, :call, [server, request, _timeout], names),
    do: "#{Map.get(names, server, "other")}.#{request(request)}"

  defp name(Delegates, :settle, _args, _names), do: "settle"
  defp name(module, f, _args, _names), do: "#{module |> Module.split() |> List.last()}.#{f} (own)"

  defp request({:by, _deadline, request}), do: request(request)
  defp request(request) when is_tuple(request), do: elem(request, 0)
  defp request(request), do: request

  defp report(what, runs) do
    walls = Enum.map_join(runs, ", ", &"#{ms(&1.whole)}")

    IO.puts(
      "  #{what}: #{walls} ms for #{inspect(for r <- runs, do: elem(r["settle"], 0))} settles"
    )

    # The middle run by its time, its calls the longest first.
    run = runs |> Enum.sort_by(& &1.whole) |> Enum.at(div(length(runs), 2))
    {counts, run} = Map.split(run, [:whole, :reductions, :read, :folded])
    %{read: read, folded: folded, reductions: reductions} = counts

    IO.puts(
      "    #{mb(read)} MB read, #{mb(folded)} MB given to folds, " <>
        "#{div(reductions, 1_000)}k reductions"
    )

    {own, calls} =
      run |> Map.delete("settle") |> Enum.split_with(&String.ends_with?(elem(&1, 0), "(own)"))

    count = fn list -> Enum.sum(for {_, {n, _}} <- list, do: n) end
    store = Enum.filter(own, &String.starts_with?(elem(&1, 0), "Store."))
    IO.puts("    in all: #{count.(calls)} calls of other parts, #{count.(store)} of the store")

    for {name, {calls, time}} <- Enum.sort_by(run, fn {_, {_, time}} -> -time end),
        calls >= @live or ms(time) >= 1,
        do: IO.puts("    #{name}: #{calls} calls, #{ms(time)} ms")
  end

  defp mb(bytes), do: Float.round(bytes / 1_048_576, 3)

  defp ms(native),
    do: Float.round(System.convert_time_unit(native, :native, :microsecond) / 1000, 1)

  # A running interactive delegate: its live process, its session file, its transcript and rows.
  defp live(ctx, table, dir, n, body) do
    port = Port.open({:spawn_executable, program!(:sh)}, args: ["-c", "read -r _"])
    {:os_pid, pid} = Port.info(port, :os_pid)
    args = ["-o", "lstart=", "-p", "#{pid}"]
    {start, 0} = System.cmd(program!(:ps), args, env: [{"LC_ALL", "C"}, {"TZ", "UTC"}])
    start = start |> String.split() |> Enum.join(" ")
    name = "d-#{n}"
    sid = "00000000-0000-4000-8000-#{String.pad_leading("#{n}", 12, "0")}"

    file = %{
      pid: pid,
      sessionId: sid,
      name: name,
      cwd: Path.join(ctx.dir, name),
      procStart: start,
      status: "busy",
      statusUpdatedAt: 1
    }

    File.write!(Path.join([dir, "sessions", "#{pid}.json"]), JSON.encode!(file))
    agent(ctx, name, "running", pid: pid, proc_start: start, session_id: sid)
    uuid = delegate(table, name, "running")
    {:ok, path} = Transcripts.path(dir, Path.join(ctx.dir, name), sid)
    File.mkdir_p!(Path.dirname(path))
    brief = %{type: "user", message: %{content: "Look.\n\n[delivery #{uuid}]"}}
    File.write!(path, [line(brief) | body])
    path
  end

  defp agent(ctx, name, status, fields) do
    now = System.os_time(:millisecond)

    base = [
      host: "test",
      name: name,
      kind: "delegate",
      parent: "main",
      project: "app",
      socket: Path.join(ctx.dir, name),
      account: "work",
      role: "parent",
      cwd: Path.join(ctx.dir, name),
      status: status,
      session_id: "s-#{name}",
      started_at: now,
      updated_at: now,
      ended_at: if(status == "ended", do: now)
    ]

    Store.insert(ctx.table, "agents", Keyword.merge(base, fields))
  end

  # The delegate's row, and the uuid of its brief.
  defp delegate(table, name, status) do
    uuid = CodingAgentFramework.Stream.uuid()
    start = %{host: "test", name: name, branch: "unit/#{name}", model: "opus"}
    id = Table.starting(table, Map.merge(start, %{brief_uuid: uuid, deadline: 0}))
    done = [status: "finished", report: "taken"]
    Table.update(table, id, if(status == "ended", do: done, else: [status: "running"]))
    uuid
  end

  defp line(map), do: [JSON.encode!(map), "\n"]

  defp result(n, size \\ 4_300) do
    text = String.duplicate("y", size)
    content = [%{type: "tool_result", tool_use_id: "t#{n}", content: text}]

    %{type: "user", message: %{content: content}}
  end

  # A command in the background that never ends: each turn it is open at is progress.
  defp open_call(n) do
    input = %{command: "sleep 1", run_in_background: true}
    use = %{type: "tool_use", id: "b#{n}", name: "Bash", input: input}
    %{type: "assistant", message: %{id: "b#{n}", content: [use]}}
  end

  defp said(n) do
    text = [%{type: "text", text: String.duplicate("A reply. ", 200)}]
    message = %{id: "r#{n}", stop_reason: "end_turn", content: text}
    %{type: "assistant", uuid: "r-#{n}", message: message}
  end

  defp wake, do: %{type: "user", message: %{content: "<task-notification>done"}}

  defp tool(n) do
    input = %{command: "mix test #{String.duplicate("x", 400)}"}
    use = %{type: "tool_use", id: "t#{n}", name: "Bash", input: input}
    %{type: "assistant", message: %{id: "m#{n}", content: [use]}}
  end
end
