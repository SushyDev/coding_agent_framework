defmodule CodingAgentFramework.Sessions.Node do
  @moduledoc """
  Carries out the instance's orders for the agents of a node, and tells the instance what became of
  them (F-891; `model/tla/StartLink.tla` and `StreamLink.tla`). It runs on a node only.

  `Sessions.Orders` says the next step for an agent and `Sessions.Facts` what is due to be told; this
  process reads the rows, stores the step and makes the act. It reads at its start, at each cue of
  `Sessions` and `Stream`, at `look/1` (an order came), and every `again_after:` ms while an order is
  open, since a deadline that passes cues nobody.

  **A mark is stored before its act.** An act runs only when the node's store says it was begun
  (`node_acts`), so a node that starts again finds each act it may have made, and makes it again
  under the same key. `Stream` is told to pass over an undelivered message only once its outcome is
  stored (`model/tla/PassedOver.tla`). An outcome, the facts it makes due and what was told (`agents_told`) are one
  commit, the one `write:` runs its function in (`CodingAgentFramework.Link.Node.write/2`). The plan
  is made again inside that commit, so a write whose answer was lost tells nothing twice.

  An act runs in a process of its own: one at a time for an agent, side by side for two. So this
  process never waits for one. An `end` behind a start waits at most until the start's deadline, and
  one `now` also for each message it takes back, `Stream.take_back/4`'s bound each.

  **A busy store ends a look, and forgets nothing** (`model/tla/NodeLook.tla`). The look keeps each act
  that it began and the answer of the agent it was at. The next look, `again_after:` later, goes on.

  **Every act dies with its node.** The next life makes an act again that has no outcome yet. A call
  that the old act made before is read ahead of that. The kill takes a moment, so an `end` also names
  the run that it is for (`Sessions.stop/3`'s `run:`). That run is stored with the end's mark.

  **The branch is read after the end** (`Sessions.Heads`, `model/tla/HostGit.tla`): once a run is over
  and nothing waits to be done, one act looks whether a process of its group is left, and then reads
  the branch. The groups come first, so no commit of theirs comes after the read. No start of the agent
  begins while that act runs.

  **A project's setup runs before the first agent of a worktree** (`Sessions.Setup`, rules 10 to 12 of
  `model/tla/HostSeat.tla`), in the start's own act, so only that agent's orders wait for it. A resume runs
  none. An end `now` that comes meanwhile stops it, and the start is refused, `given_up`. After a restart of
  the node a setup that still runs is ended first. One that can't be ended leaves the start `unknown`. Then
  no order of the agent is carried out until it is gone (`Sessions.Setups`). An end is still answered:
  `unknown`, after one more try.

  An end that is `unknown` says that the agent's process may still run on this host. Its run and the
  order's number are stored with that outcome, so a restart of `Sessions` loses neither, and
  `ends_owed/2` names the run until its process is gone.

  **A `now` order goes in at a tool call** (`model/tla/HostNow.tla`). `Intake` holds the call's hook and
  asks `tool_context/2`, in the hook's own process. The order is marked `hooked` first, then `Stream`
  puts the message into the fold, and then the text goes to the hook. `settle_tool_context/3` tells how
  the hook ended: the order is `done`, open again, or `unknown`. With no word by the mark's deadline it
  is `unknown`, and no text leaves after that. With no tool call the order goes in at the turn's end.

  **A start that nobody wants any more is refused**, `given_up` (`model/tla/HostSeat.tla`, rule 5):
  an end `now` of the same agent is stored behind it. The look is in the transaction that begins the
  start. An end that is stored later ends a running agent. An end `after_messages` refuses no start,
  since it waits for that start's first turn.

  **An own end** (`model/tla/HostIdle.tla`) is for an agent that finished and was idle for long. It names the
  connection that it was written in. The node refuses it, `stale`, in any other, while there is none, and with a
  message or a start stored behind it. The look is in the transaction that begins the end. It refuses it too while
  a command of the agent runs, or after a turn that found the login lost, and says which.

      {:ok, node} = Sessions.Node.start_link(db: path, host: "linux-1", store: id, commit: commit,
        orders: fn -> Link.Node.orders(link, 0) end, behind: &Link.Node.behind/2,
        write: &Link.Node.write(link, &1),
        sessions: sessions, stream: stream, launch: launch, press: press)
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.{Programs, Sessions, Shell, Store, Stream}
  alias CodingAgentFramework.Sessions.{Due, Facts, Heads, Orders, Setup, Setups, Table}

  @again 5_000
  @interrupt 5_000
  @timeout 30_000
  # `sysctl` runs in `init`, so past this the node's start ends. A Mac at a load above 100 ran a
  # program over 10 s (F-1002), so it waits as long as `Home.Owner`'s `id` and the store's open.
  # A test passes a shorter one to `boot/3`.
  @boot_bound 30_000
  # Beside a setup's own time: to end its last group, and git's two steps.
  @around_setup 40_000
  # How long after its mark a `hooked` order with no word is `unknown`. By then the text can leave no
  # more: `Intake` holds a call under 8.5 s and hands nothing on past that, its plug answers at most
  # 1.5 s later, and Claude Code ends the hook 10 s after the post, which came before the mark. The rest
  # is one wait for a busy store (`Store.busy_bound/0`, 2 s), which `Intake`'s own write may take
  # between its look at the time and the plug.
  @hooked_for 12_000
  # As long as `Delegates` waits for a turn's work, by default.
  @open_bound 14_400_000
  @boot "/proc/sys/kernel/random/boot_id"
  @schema """
  CREATE TABLE IF NOT EXISTS node_acts (n INTEGER PRIMARY KEY, state TEXT NOT NULL,
    boot TEXT NOT NULL, deadline INTEGER);
  CREATE TABLE IF NOT EXISTS agents_told (agent TEXT PRIMARY KEY, body TEXT NOT NULL);
  """
  # The run that an `end` is for, by its row's `started_at` when the end was marked.
  @added [node_acts: ["run INTEGER"]]
  @states %{"begun" => :begun, "handed" => :handed, "hooked" => :hooked, "settled" => :settled}
  @words %{delivered: :delivered, put_back: :back, unknown: :unknown}
  @outcomes %{"done" => :done, "refused" => :refused, "unknown" => :unknown}

  @doc """
  Starts it. Options:

  - `db:`, the node's store file, and `host:`, the host its rows name;
  - `store:`, the id of that store, and `commit:`, the node's build;
  - optionally `runs_with:`, what the node's hello told as such. A start that names it is taken as well as one
    that names the commit;
  - `orders:`, a function that answers `{:ok, orders}`, every order not gone yet, oldest first. An
    `answer` to an agent's tool call and a `decide` of its request have other owners, and never wait in the
    agent's line;
  - `behind:`, a function of the store and an order that answers the orders of the same agent stored
    behind it. It is called within `write:`, so it reads the store it is given and calls nobody;
  - `write:`, a function of a function of the store that answers facts, which runs it in one
    transaction and answers `{:ok, numbers}` or why not. That function may take the connection too, as
    `Link.Node.write/2` gives it;
  - optionally `home:`, the framework home that `sessions:` has. A text longer than a line to an agent
    takes goes into a file there (`Due`). With none, or when the file can't be written, its order is
    refused, `too_long` or `{:due_file, why}`, and so is a start with such a first text;
  - `sessions:`, `stream:`, and `press:`, the bound that `Sessions.stop/3` takes;
  - `launch:`, a function of an agent's name and its start (`Orders.read/1`) that answers `{:ok, account, launch}`, what
    this host adds to it (`claude:`, `env:` with the start's variables), or `{:refused, reason}`.
    It is called within `write:` too, so it waits for nothing;
  - `mcp:`, a function of an agent's name and its start's key (`Orders.key/2`) that answers `{:ok, path}`, the
    MCP config with the agent's token, or why not. The same start gets the same token, since a start can be
    made twice. It is called in the act's own process;
  - `tree:`, a function of an agent's name and its start that answers `{:ok, path}`, the worktree
    made for that start, or why not. It may run git: it is called in the act's own process, and must
    answer well before `timeout:`. After `{:unknown, reason}` it is asked again until the start's
    deadline;
  - `left:`, a function of groups, `{pid, start}` of each leader, that answers `{:ok, processes}`, the
    ones that still run in them (`CodingAgentFramework.Holder.Process.left/3`), or why not;
  - `head:`, a function of an agent's name and its run (`Heads`) that answers what the start's branch
    holds, as `CodingAgentFramework.HostGit.head/3` does. Both are called in the act's own process;
  - `setup:`, nil only for a node that never ran a setup, or a map: `project`, a function of a project's
    name that answers `%{setup: commands, setup_timeout: ms, env: env}` or nil; `read`, `begin` and `mark`, functions
    of an agent's name and its start that answer as `HostGit.setup/3` and `HostGit.set_up/3` do; `programs`,
    the host's; `reaper`; and optionally `grace` (`Setup.run/4`) and `every`, the ms between two tries to
    end what an unknown start left (60 000 by default);
  - optionally `waiting:`, an `:atomics` of one number, which it sets to the `now` orders that a hook
    may take, of all agents: at its start and after each change. `Intake` reads it, so a tool call
    costs no more while there are none. Too low, such an order waits for the turn's end; too high, a
    hook is held for nothing;
  - optionally `timeout:`, a start's own (ms, 30 000 by default); `again_after:` (ms, 5 000 by
    default); `interrupt_within:` (ms, 5 000 by default), how long after its mark an interrupt's line may be written;
    `hooked_for:` (ms, 12 000 by default), how long a hook may have an order; `open_bound:` (ms, 4 hours by
    default), how long a turn waits for the commands that it left, counted anew by a node that starts again; `clock:`, a function answering wall-clock ms; and `boot:`, this boot's id, or
    `programs:`, the host's, for `boot/2` to read it. A host whose boot can't be told does not
    start.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "What it reads, for `Cues`: `sessions:<host>` and `stream:<host>`."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(sessions:* stream:*), cue: &cue/2}

  @doc """
  Hands it a cue: the rows are read again. A branch that waits to be read is asked for at once when the
  cue names its agent's row or session. Answers `:ok` at once.
  """
  @spec cue(GenServer.server(), map) :: :ok
  def cue(node, %{ids: ids}), do: GenServer.cast(node, {:cue, ids})

  @doc "Tells it that an order came. Answers `:ok` at once."
  @spec look(GenServer.server()) :: :ok
  def look(node), do: GenServer.cast(node, :look)

  @doc """
  The `now` orders that go in with a held tool call, as `Intake`'s `tool_context:` asks for them:
  `ask` has the `agent`, its `session_id`, the `room` in characters, `until` (wall-clock ms) and
  `timeout` (ms). It runs in the hook's own process. `{:ok, %{text: text, ids: numbers}}` once each is
  marked and in the fold, or `{:ok, :none}`. Any other answer says why a step failed: nothing of it
  leaves then, and the orders go in later.

      Sessions.Node.tool_context(node, %{agent: "app-fix", session_id: "6f1c…", room: 10_000,
        until: until, timeout: 4_500})
      #=> {:ok, %{text: "Stop.", ids: [17]}}
  """
  @spec tool_context(GenServer.server(), map) ::
          {:ok, %{text: String.t(), ids: [pos_integer]} | :none}
          | {:refused, term}
          | {:unknown, term}
  def tool_context(node, ask) do
    ref = make_ref()

    case call(node, {:hook, ref, ask}, ask.timeout) do
      {:ok, %{text: text, ids: ids} = took} ->
        with {:ok, :in} <- into_fold(took, ask),
             {:ok, :go} <- call(node, {:hands, ref, ask}, left(ask)) do
          {:ok, %{text: text, ids: ids}}
        else
          no -> dropped(node, ref, no)
        end

      {:ok, :none} ->
        {:ok, :none}

      # The mark may be written all the same.
      no ->
        dropped(node, ref, no)
    end
  end

  defp into_fold(%{stream: stream, session: session, uuids: uuids}, ask),
    do: Stream.hook(stream, session, uuids, timeout: left(ask))

  defp left(ask), do: max(ask.until - System.os_time(:millisecond), 1)

  defp dropped(node, ref, why) do
    GenServer.cast(node, {:dropped, ref})
    why
  end

  defp call(node, request, timeout) do
    GenServer.call(node, request, timeout)
  catch
    :exit, {:timeout, _} -> {:unknown, {:timeout, timeout}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc """
  Tells it how the hook ended that has the orders `ids`: `:delivered`, its answer was written;
  `:put_back`, it surely was not; `:unknown`, neither. An order that has its outcome keeps it. Answers
  `:ok` at once.
  """
  @spec settle_tool_context(GenServer.server(), [pos_integer], :delivered | :put_back | :unknown) ::
          :ok
  def settle_tool_context(node, ids, outcome),
    do: GenServer.cast(node, {:hook_ended, ids, Map.fetch!(@words, outcome)})

  @doc """
  The id of this boot of the host, from the kernel: a file on Linux, and
  `sysctl -n kern.bootsessionuuid` on macOS. Without it a row written before a loss of power reads
  as one written since, so a host that gives none is refused. A `sysctl` that does not end within
  its bound, `boot_bound/0` unless given, answers `{:unknown, {:boot, {:timeout, bound}}}`.
  """
  @spec boot(Programs.t(), String.t(), pos_integer) ::
          {:ok, String.t()} | {:refused, {:boot, term}} | {:unknown, {:boot, term}}
  def boot(programs, path \\ @boot, bound \\ @boot_bound) do
    text =
      with :darwin <- Programs.os(programs),
           {:ok, sysctl} <- Programs.fetch(programs, :sysctl) do
        Shell.run(programs.host, sysctl, ["-n", "kern.bootsessionuuid"], timeout: bound)
      else
        {:refused, _} = refused -> refused
        _linux -> File.read(path)
      end

    case text do
      {:ok, %{status: 0, output: out}} -> boot_id(out)
      {:ok, out} when is_binary(out) -> boot_id(out)
      {:unknown, reason} -> {:unknown, {:boot, reason}}
      {_, reason} -> {:refused, {:boot, reason}}
    end
  end

  @doc """
  How long `boot/3`'s `sysctl` may take: 30 s, as `Home.Owner`'s `id`.

      iex> CodingAgentFramework.Sessions.Node.boot_bound()
      30_000
  """
  @spec boot_bound() :: pos_integer
  def boot_bound, do: @boot_bound

  defp boot_id(text) do
    case String.trim(text) do
      "" -> {:refused, {:boot, :empty}}
      id -> {:ok, id}
    end
  end

  @doc """
  The runs on `host` that are owed an end which no order makes any more: one whose last end was told
  `unknown`, and an orphan, until the row says that no process of it runs. It is read from the
  node's store `db` alone. `end` is the number of that end, 0 for an orphan with none. `record` is
  nil when the row names no process.

      Sessions.Node.ends_owed(db, "linux-1")
      #=> [%{name: "app-fix", socket: "app-fix", run: "5f:17:2", end: 18,
      #=>    record: %{pid: 4243, start: "Tue Nov 17 09:00:00 2026"}}]
  """
  @spec ends_owed(Store.db(), String.t()) :: [map]
  def ends_owed(db, host) do
    # A start that is not decided yet has a deadline of its own.
    for {%{start_order: run} = row, told} <- runs(db, host),
        row.status not in ["starting" | Table.free()],
        ended = ended(told["end"], run),
        ended > 0 or row.status == "orphan" do
      named? = is_integer(row.pid) and is_binary(row.proc_start)
      record = if named?, do: %{pid: row.pid, start: row.proc_start}
      %{name: row.name, socket: row.socket, run: run, end: ended, record: record}
    end
  end

  defp ended([run, n], run), do: n
  defp ended(_none_or_earlier, _run), do: 0

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :db)

    with {:ok, boot} <- if(id = opts[:boot], do: {:ok, id}, else: boot(opts[:programs])),
         {:ok, _} <- Table.open(path),
         {:ok, _} <- Stream.Table.open(path),
         {:ok, db} <- Store.open(path, @schema <> Setups.schema(), added: @added) do
      given =
        for key <-
              ~w(host store commit orders write sessions stream launch mcp press)a ++
                ~w(behind tree left head setup)a,
            do: key

      s = Map.new(given, &{&1, Keyword.fetch!(opts, &1)})
      s = %{s | orders: fn -> with {:ok, all} <- s.orders.(), do: {:ok, mine(all)} end}

      own = %{
        db: db,
        boot: boot,
        timeout: Keyword.get(opts, :timeout, @timeout),
        again: Keyword.get(opts, :again_after, @again),
        hooked_for: Keyword.get(opts, :hooked_for, @hooked_for),
        interrupt: Keyword.get(opts, :interrupt_within, @interrupt),
        open_bound: Keyword.get(opts, :open_bound, @open_bound),
        home: Keyword.get(opts, :home),
        runs_with: Keyword.get(opts, :runs_with),
        waiting: Keyword.get(opts, :waiting),
        # By the number of an order that a hook took: that call, and how the hook ended.
        hooks: %{},
        clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
        # The act that runs, by its monitor; and by agent the answer of one that no look read yet.
        jobs: %{},
        answers: %{},
        # Whether a process of a refused start ran, by the start's key.
        ran: %{},
        # When a run's branch was last asked for, by agent.
        heads: %{},
        # Since when a turn waits for its commands, by agent and message, and the timer of the bound.
        held: %{},
        bound: nil,
        timer: nil,
        due: false
      }

      {:ok, s |> Map.merge(own) |> soon()}
    else
      {:refused, reason} -> {:stop, reason}
      {:unknown, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:hook, ref, ask}, _from, s) do
    with {:ok, orders} <- s.orders.(),
         [_ | _] = took <- hook(s, Enum.filter(orders, &(&1.agent == ask.agent)), ask) do
      hooks = Map.new(took, &{&1.n, %{ref: ref, word: nil}})
      s = again(%{s | hooks: Map.merge(s.hooks, hooks)})
      texts = Enum.map(took, & &1.body["text"])

      took = %{
        text: Enum.join(texts, "\n\n"),
        ids: Enum.map(took, & &1.n),
        uuids: Enum.map(took, &Orders.uuid/1),
        session: ask.session_id,
        stream: s.stream
      }

      {:reply, {:ok, took}, soon(s)}
    else
      [] -> {:reply, {:ok, :none}, s}
      no -> {:reply, no, s}
    end
  rescue
    Store.Busy -> {:reply, {:unknown, :store_busy}, s}
  end

  # The last look before the text leaves: the store still says that this call has the orders.
  def handle_call({:hands, ref, ask}, _from, s) do
    orders = for {n, %{ref: ^ref, word: nil}} <- s.hooks, do: %{n: n}
    now = s.clock.()
    mine? = fn {_n, act} -> act.state == :hooked and now < act.deadline end
    acts = acts(s.db, orders)

    if orders != [] and map_size(acts) == length(orders) and Enum.all?(acts, mine?) and
         now < ask.until,
       do: {:reply, {:ok, :go}, s},
       else: {:reply, {:refused, :late}, s}
  rescue
    Store.Busy -> {:reply, {:unknown, :store_busy}, s}
  end

  # The marks alone, so the store is written here and not by `write:`. It reads again within the
  # transaction: an end may have come.
  defp hook(s, orders, ask) do
    if hookable(s, orders, ask) == [] do
      []
    else
      Store.transaction(s.db, fn ->
        now = s.clock.()
        took = hookable(s, orders, ask)
        ended? = took != [] and Enum.any?(s.behind.(s.db, hd(took)), &(&1.kind == "end"))
        took = if ended? or now >= ask.until, do: [], else: took

        for order <- took do
          row = [n: order.n, state: "hooked", boot: s.boot, deadline: now + s.hooked_for]
          Store.upsert(s.db, "node_acts", row)
        end

        took
      end)
    end
  end

  defp hookable(s, orders, ask) do
    # Most calls find no `now` order of their agent, and read no more than the orders.
    if Enum.any?(orders, &(&1.kind == "now")) do
      {row, fold, _unreadable} = rows(s.db, s, ask.agent)
      ask = %{session: ask.session_id, room: ask.room}
      Orders.hookable(orders, acts(s.db, orders), {row, fold}, ask)
    else
      []
    end
  end

  # Set from the store and never counted up or down, so it can't drift.
  defp waiting(%{waiting: nil} = s, _orders), do: s

  defp waiting(s, orders) do
    now = Enum.filter(orders, &(&1.kind == "now"))
    acts = if now == [], do: %{}, else: acts(s.db, now)
    :atomics.put(s.waiting, 1, Enum.count(now, &(not is_map_key(acts, &1.n))))
    s
  rescue
    # The acts that this look began stay in the state. The next look sets the number.
    Store.Busy -> again(s)
  end

  @impl true
  def handle_cast(:look, s) do
    # An order came. A start whose setup runs looks whether it is its end.
    for {_ref, {_agent, _n, {:start, _}, pid}} <- s.jobs, do: send(pid, :look)
    {:noreply, soon(s)}
  end

  def handle_cast({:hook_ended, ids, word}, s) do
    hooks = Map.new(ids, &{&1, %{ref: nil, word: word}})
    {:noreply, soon(%{s | hooks: Map.merge(s.hooks, hooks)})}
  end

  def handle_cast({:dropped, ref}, s) do
    back = fn {n, hook} -> {n, if(hook.ref == ref, do: %{hook | word: :back}, else: hook)} end
    {:noreply, soon(%{s | hooks: Map.new(s.hooks, back)})}
  end

  def handle_cast({:cue, ids}, s) do
    heads = Map.reject(s.heads, fn {_agent, last} -> Enum.any?(last.ids, &(&1 in ids)) end)
    {:noreply, soon(%{s | heads: heads})}
  end

  @impl true
  def handle_info(:look, s), do: {:noreply, look_all(%{s | due: false})}
  def handle_info(:again, s), do: {:noreply, look_all(%{s | timer: nil})}
  def handle_info(:bound, s), do: {:noreply, look_all(%{s | bound: nil})}

  def handle_info({:DOWN, ref, :process, _pid, reason}, s) do
    {{agent, n, job, _pid}, jobs} = Map.pop!(s.jobs, ref)

    reply =
      case reason do
        {:answer, reply} -> reply
        reason -> {:unknown, {:exit, reason}}
      end

    {:noreply, %{s | jobs: jobs} |> replied(agent, n, job, reply) |> soon()}
  end

  # Many cues that wait in the mailbox make one look.
  defp soon(%{due: true} = s), do: s

  defp soon(s) do
    send(self(), :look)
    %{s | due: true}
  end

  defp replied(s, _agent, _n, {:ran, key}, {:ok, ran?}), do: put_in(s.ran[key], ran?)
  # A record that can't be read may be there: the reason then says that a process ran.
  defp replied(s, _agent, _n, {:ran, key}, {:unknown, {:record, _}}), do: put_in(s.ran[key], true)
  defp replied(s, agent, _n, {:ran, _key}, _reply), do: put_in(s.answers[agent], :later)
  defp replied(s, _agent, _n, {:word, _uuid}, {:ok, :passed}), do: s

  defp replied(s, agent, _n, {:word, uuid}, reply) do
    Logger.warning("sessions: #{agent} waits, #{uuid} is not passed over: #{inspect(reply)}")
    put_in(s.answers[agent], :later)
  end

  defp replied(s, agent, n, job, reply), do: put_in(s.answers[agent], {n, job, reply})

  # An answer to a call, to a permission request and to a run are for other parts of the node.
  defp mine(orders), do: Enum.reject(orders, &(&1.kind in ["answer", "decide", "run"]))

  defp look_all(s) do
    case s.orders.() do
      {:ok, orders} ->
        by_agent = Enum.group_by(orders, & &1.agent)
        keys = for %{kind: "start"} = order <- orders, do: Orders.key(s.store, order)
        s = %{s | ran: Map.take(s.ran, keys)}
        busy = for {_, {agent, _, _, _}} <- s.jobs, do: agent
        # All that is read for every agent comes before the first act.
        rows = Setups.all(s.db)
        telling = telling(s)
        s = %{s | heads: Map.take(s.heads, telling)}
        numbers = Enum.map(orders, & &1.n)
        s = %{s | hooks: Map.take(s.hooks, numbers)}

        with {:ok, {s, left}} <- setups(s, rows, by_agent, busy),
             agents = Enum.uniq(Map.keys(by_agent) ++ telling) -- (busy ++ left),
             {:ok, s} <- ones(s, agents, by_agent, numbers) do
          waiting(s, orders)
        else
          {:busy, s, e} -> not_yet(s, e)
        end

      no ->
        not_yet(s, no)
    end
  rescue
    e in Store.Busy -> not_yet(s, e)
  end

  defp ones(s, agents, by_agent, numbers) do
    each(agents, s, fn agent, s ->
      at = %{agent: agent, orders: by_agent[agent] || [], numbers: numbers}
      one(s, Map.merge(at, %{hold: false, asked: false}))
    end)
  end

  # One agent after the other, until the store is busy. What was done before that agent stays: an act
  # that began runs, and this process must know it (`NodeLook.tla`, `Known`). An act begins last in its
  # agent's step, so the step that is dropped here began none.
  defp each(items, acc, step) do
    Enum.reduce_while(items, {:ok, acc}, fn item, {:ok, acc} ->
      try do
        {:cont, {:ok, step.(item, acc)}}
      rescue
        e in Store.Busy -> {:halt, {:busy, acc, e}}
      end
    end)
  end

  # Ends what the setup of a settled start left. Answers the agents whose orders wait for that.
  defp setups(s, rows, by_agent, busy) do
    rows = Enum.reject(rows, &(&1.agent in busy))

    done =
      each(rows, {s, []}, fn row, {s, left} ->
        open = open(s.db, by_agent[row.agent] || [])
        s = again(s)

        # An open start ends its own.
        if Enum.any?(open, &(&1.kind == "start" and Orders.key(s.store, &1) == row.run)),
          do: {s, left},
          else: setup_left(s, left, row, Enum.filter(open, &(&1.kind == "end")))
      end)

    with {:busy, {s, _left}, e} <- done, do: {:busy, s, e}
  end

  defp open(db, orders) do
    acts = acts(db, orders)
    Enum.reject(orders, &(get_in(acts, [&1.n, :state]) == :settled))
  end

  defp setup_left(s, left, %{agent: agent} = row, ends) do
    case s.answers[agent] do
      {nil, {:setup, asked}, reply} ->
        s = %{s | answers: Map.delete(s.answers, agent)}
        setup_answered(s, left, row, reply, Enum.filter(ends, &(&1.n <= asked)))

      _ ->
        case Setups.next(row, Enum.map(ends, & &1.n), s.boot, s.clock.(), every(s)) do
          :over -> setup_answered(s, left, row, :ok, [])
          :wait -> {s, [agent | left]}
          :look -> {setup_job(s, row, &Setup.look/2), [agent | left]}
          {:end, row} -> {try_end(s, row), [agent | left]}
        end
    end
  end

  defp setup_answered(s, left, row, reply, ends) do
    write = fn db ->
      for %{n: n} <- ends,
          do: Store.upsert(db, "node_acts", n: n, state: "settled", boot: s.boot, deadline: nil)

      Setups.answered(db, row, reply, ends, s.clock.())
    end

    case s.write.(write) do
      {:ok, _} when reply == :ok -> {s, left}
      {:ok, _} -> {s, [row.agent | left]}
      no -> {not_yet(s, no), [row.agent | left]}
    end
  end

  defp try_end(s, row) do
    mark = fn db ->
      Setups.mark(db, row)
      []
    end

    case s.write.(mark) do
      {:ok, _} -> setup_job(s, row, &Setup.end_group(&1, &2, grace(s)))
      no -> not_yet(s, no)
    end
  end

  defp setup_job(s, row, act) do
    programs = s.setup.programs
    job(s, row.agent, nil, {:setup, row.asked}, fn -> act.(programs, {row.pid, row.start}) end)
  end

  defp job(s, agent, n, job, act) do
    node = self()

    {pid, ref} =
      spawn_monitor(fn ->
        dies_with(node)
        exit({:answer, act.()})
      end)

    put_in(s.jobs[ref], {agent, n, job, pid})
  end

  defp every(s), do: Map.get(s.setup || %{}, :every, 60_000)
  defp grace(s), do: s.setup |> Map.take([:grace]) |> Map.to_list()

  # The agents that may have more to tell, though no order of theirs is left.
  defp telling(s) do
    for {%{start_order: key} = row, told} <- runs(s.db, s.host),
        not (row.status in Table.free() and told["gone"] == key) or Heads.owed(told) != nil,
        do: row.name
  end

  # Each row that an order made, with what was told of its agent.
  defp runs(db, host) do
    told = Map.new(Store.query(db, "SELECT agent, body FROM agents_told", []), &List.to_tuple/1)

    for %{start_order: key} = row when key != nil <- Table.rows(db, host),
        do: {row, JSON.decode!(told[row.name] || "{}")}
  end

  # Steps that need no act are stored one commit at a time until none is left. Then the act that
  # is marked runs.
  defp one(s, at) do
    plan = plan(s.db, s, at)

    if plan.writes? do
      case s.write.(&store(&1, plan(&1, Map.put(s, :connection, &2), at), at)) do
        {:ok, _numbers} -> one(answered(s, at), %{at | hold: plan.hold, asked: plan.asked})
        no -> not_yet(s, no)
      end
    else
      s = answered(s, at)
      s = held(s, at.agent, plan.held)
      s = if plan.job, do: run(s, at.agent, plan), else: s
      if plan.open?, do: again(s), else: s
    end
  end

  defp answered(s, at), do: %{s | answers: Map.delete(s.answers, at.agent)}

  defp not_yet(s, why) do
    Logger.warning("sessions: the node's orders wait, again in #{s.again} ms: #{inspect(why)}")
    again(s)
  end

  defp again(%{timer: nil} = s), do: %{s | timer: Process.send_after(self(), :again, s.again)}
  defp again(s), do: s

  # What the rows of an agent, its orders and the last act's answer come to: the facts, the acts
  # that change, and the act to make next. It reads `db` alone, so it holds in a transaction too.
  defp plan(db, s, at) do
    {row, fold, unreadable} = rows(db, s, at.agent)
    acts = acts(db, at.orders)
    told = told(db, at.agent)
    key = row && row.start_order

    view = %{
      row: row,
      fold: fold,
      unreadable: unreadable,
      ran: Map.get(s.ran, key, false),
      boot: s.boot,
      now: s.clock.(),
      commit: s.commit,
      runs_with: s.runs_with,
      store: s.store,
      words: for({n, %{word: word}} when word != nil <- s.hooks, into: %{}, do: {n, word})
    }

    p = %{
      acts: acts,
      told: chains(told, at.orders, acts),
      facts: [],
      job: nil,
      mark: nil,
      owed?: false
    }

    p = p |> Map.merge(Map.take(at, [:hold, :asked])) |> read(s.answers[at.agent], at.agent, view)
    p = p |> answer(s.answers[at.agent], at.orders, view) |> next(db, s, at.orders, view, key)
    open? = Enum.any?(p.acts, fn {_, act} -> act.state != :settled end)
    hooked? = Enum.any?(p.acts, fn {_, act} -> act.state == :hooked end)
    now = %{row: row, fold: fold, start: started(p.told, key), open?: open?, hooked?: hooked?}
    now = Map.put(now, :late, late(s, at.agent))
    # A run is told gone before the next start's mark: that start makes the row its own.
    {facts, told_now} = Facts.due(p.told, now)
    told_now = Heads.ended(told_now, now)
    p = head(p, told_now, now, s, s.heads[at.agent])

    Map.merge(p, %{
      told: told_now,
      facts: p.facts ++ facts,
      held: Facts.held(told_now, now),
      acts: Map.merge(p.acts, p.mark || %{}),
      session: row && row.session_id,
      ids: if(row, do: [row.id, row.session_id], else: []),
      changed: Map.reject(Map.merge(p.acts, p.mark || %{}), fn {n, act} -> acts[n] == act end),
      opened: Map.keys(acts) -- Map.keys(p.acts),
      told?: told_now != told,
      writes?: p.mark != nil or p.acts != acts or told_now != told,
      open?: p.owed? or Enum.any?(at.orders, &(get_in(p.acts, [&1.n, :state]) != :settled))
    })
  end

  # The messages whose turn waits for its commands, from the first look at their order.
  defp chains(told, orders, acts) do
    known = told["chains"] || []

    new =
      for order <- orders,
          get_in(acts, [order.n, :state]) != :settled,
          uuid = Orders.chain(order),
          uuid not in known,
          do: uuid

    if new == [], do: told, else: Map.put(told, "chains", known ++ new)
  end

  # Those that waited for the whole bound.
  defp late(s, agent) do
    now = s.clock.()
    for {uuid, since} <- s.held[agent] || %{}, now - since >= s.open_bound, do: uuid
  end

  defp held(s, agent, []), do: %{s | held: Map.delete(s.held, agent)}

  defp held(s, agent, uuids) do
    before = s.held[agent] || %{}
    since = Map.new(uuids, &{&1, Map.get_lazy(before, &1, s.clock)})
    s = put_in(s.held[agent], since)
    if s.bound, do: s, else: %{s | bound: Process.send_after(self(), :bound, to_bound(s))}
  end

  # To the first bound that is over. The clock may be set back, so a look may come too early.
  defp to_bound(s) do
    since = for {_agent, held} <- s.held, {_uuid, since} <- held, do: since
    max(Enum.min(since) + s.open_bound - s.clock.(), min(s.open_bound, 1_000))
  end

  # The agent's row, its session's fold or nil, and whether that is for a stored fold that can't be
  # read (F-978).
  defp rows(db, s, agent) do
    row = Table.get(db, s.host, agent)

    case row && row.session_id && Stream.Table.get(db, s.host, row.session_id) do
      %{unreadable: true} -> {row, nil, true}
      fold -> {row, fold, false}
    end
  end

  # What the host answered about the branch.
  defp read(p, {nil, {:head, _run, _groups}, reply}, agent, view) do
    {facts, told} = Heads.answered(p.told, agent, reply, view.now)
    # Asked again at once, the host would answer the same. No other act waits for that.
    %{p | facts: facts, told: told, asked: true}
  end

  defp read(p, _answer, _agent, _view), do: p

  # The branch waits for every other act: a start may take the worktree up again before it is read. An
  # act that ends makes a new look, so one that is held would be made again at once. The end of another
  # agent's act makes one too, so the time of the last ask counts, and not only the look.
  defp head(p, told, now, s, last) do
    run = Heads.due(told, now)
    busy? = p.job != nil or p.mark != nil or p.hold or p.asked

    cond do
      run == nil ->
        p

      busy? or Heads.early?(told, last, s.clock.(), s.again) ->
        %{p | owed?: true}

      true ->
        %{p | owed?: true, job: {nil, {:head, run, Heads.groups(told, s.boot)}, nil}}
    end
  end

  defp answer(p, nil, _orders, _view), do: p
  defp answer(p, {nil, {:head, _run, _groups}, _reply}, _orders, _view), do: p
  defp answer(p, :later, _orders, _view), do: %{p | hold: true}

  defp answer(p, {n, job, reply}, orders, view) do
    order = Enum.find(orders, &(&1.n == n))
    # Settled already when the write that settled it lost its own answer.
    open? = order != nil and get_in(p.acts, [n, :state]) not in [nil, :settled]

    case open? && Orders.answered(job, reply, p.acts[n], view) do
      false -> p
      :look -> p
      # Asked again at once, it would answer the same.
      :wait -> %{p | hold: true}
      :handed -> put_in(p.acts[n].state, :handed)
      :open -> %{p | acts: Map.delete(p.acts, n)}
      {outcome, reason} -> settle(p, order, outcome, reason, view)
    end
  end

  defp next(p, db, s, orders, view, key) do
    if ask_ran?(s, orders, p.acts, view) do
      %{p | job: unless(p.hold, do: {nil, {:ran, key}, nil})}
    else
      case Orders.next(orders, p.acts, view) do
        :wait ->
          p

        {:settle, n, outcome, reason} ->
          order = Enum.find(orders, &(&1.n == n))
          p |> settle(order, outcome, reason, view) |> next(db, s, orders, view, key)

        # It needs no mark: the rows say that it is owed until `Stream` took it. A plan that writes
        # makes no act, so the outcome is stored by then.
        {:word, uuid} ->
          %{p | owed?: true, job: unless(p.hold, do: {nil, {:word, uuid}, nil})}

        {:act, _n, _job} when p.hold ->
          p

        {:act, n, job} when is_map_key(p.acts, n) ->
          %{p | job: {n, job, p.acts[n]}}

        {:act, n, job} ->
          order = Enum.find(orders, &(&1.n == n))

          # The orders read before may be older than this transaction, so it looks again.
          with :ok <- wanted(db, s, order, job),
               {:ok, deadline} <- deadline(s, order.agent, job, view.now) do
            act = %{state: :begun, boot: s.boot, deadline: deadline, run: run_of(job, view.row)}
            %{p | mark: %{n => act}, job: {n, job, act}}
          else
            {:refused, reason} ->
              p |> settle(order, :refused, reason, view) |> next(db, s, orders, view, key)
          end
      end
    end
  end

  defp run_of({:end, _how}, %{started_at: run}), do: run
  defp run_of(_job, _row), do: nil

  # `NoDoomedStart`: its first turn would be paid for nothing.
  defp wanted(db, s, order, {:start, _}),
    do: if(Enum.any?(s.behind.(db, order), &Orders.now?/1), do: {:refused, :given_up}, else: :ok)

  # The plan before the transaction has no connection. It writes either way, and is made again there.
  defp wanted(db, s, order, {:end, {:own, name}}),
    do: Orders.own(name, get_in(s, [:connection, :name]), s.behind.(db, order))

  defp wanted(_db, s, _order, {:interrupt, _id, _turn, name}),
    do: Orders.own(name, get_in(s, [:connection, :name]), [])

  defp wanted(_db, _s, _order, _job), do: :ok

  # Only a refused start's reason says whether a process ran.
  defp ask_ran?(s, orders, acts, %{row: %{status: "refused", start_order: key}}) do
    not is_map_key(s.ran, key) and
      Enum.any?(orders, fn order ->
        order.kind == "start" and Orders.key(s.store, order) == key and
          get_in(acts, [order.n, :state]) != :settled
      end)
  end

  defp ask_ran?(_s, _orders, _acts, _view), do: false

  # A start may be called again for `timeout:` ms after its mark, and the last call answers by the
  # deadline. So an end behind it waits no longer than this.
  defp deadline(s, agent, {:start, start}, now) do
    with {:ok, _account, _launch} <- s.launch.(agent, start),
         do: {:ok, now + setup_time(s, start) + s.timeout + Sessions.start_wait(s.timeout, nil)}
  end

  defp deadline(s, _agent, {:interrupt, _, _, _}, now), do: {:ok, now + s.interrupt}
  defp deadline(_s, _agent, _job, _now), do: {:ok, nil}

  defp setup_time(s, start) do
    if project = project(s, start), do: project.setup_timeout + @around_setup, else: 0
  end

  # The project of a start that may owe a setup. A resume is of a tree that an agent worked in.
  defp project(%{setup: %{project: read}}, %{resume: nil, project: name}) do
    with %{setup: []} <- read.(name), do: nil
  end

  defp project(_s, _start), do: nil

  defp settle(p, order, outcome, reason, view) do
    act = Map.merge(%{boot: view.boot, deadline: nil, run: nil}, p.acts[order.n] || %{})
    key = view.row && view.row.start_order

    # The run's `gone` asks what became of its start, and the order may be gone by then.
    told =
      if order.kind == "start" and Orders.key(view.store, order) == key,
        do: Map.put(p.told, "start", [key, Atom.to_string(outcome)]),
        else: p.told

    ran? = order.kind == "start" and (outcome != :refused or match?({:ran, _}, reason))
    begun = Orders.key(view.store, order)
    told = if ran?, do: Heads.began(told, order, begun, act.boot), else: told

    # `ends_owed/2` reads it.
    told =
      if order.kind == "end" and outcome == :unknown and key != nil,
        do: Map.put(told, "end", [key, order.n]),
        else: told

    told = unsure(told, Orders.uuid(order), outcome)
    told = if outcome == :refused, do: unchained(told, order), else: told

    %{
      p
      | acts: Map.put(p.acts, order.n, Map.put(act, :state, :settled)),
        facts: p.facts ++ [Facts.outcome(order, outcome, reason)],
        told: told
    }
  end

  # It went in nowhere, so no turn of it comes.
  defp unchained(%{"chains" => chains} = told, order),
    do: %{told | "chains" => List.delete(chains, Orders.chain(order))}

  defp unchained(told, _order), do: told

  # The messages that may still turn up, for the `late` fact.
  defp unsure(told, nil, _outcome), do: told

  defp unsure(told, uuid, outcome) do
    before = told["unsure"] || []
    now = List.delete(before, uuid) ++ if(outcome == :done, do: [], else: [uuid])
    if now == before, do: told, else: Map.put(told, "unsure", now)
  end

  defp started(told, key) do
    case told["start"] do
      [^key, outcome] -> @outcomes[outcome]
      _ -> nil
    end
  end

  defp acts(db, orders) do
    numbers = Store.text(Enum.map(orders, & &1.n))
    where = "n IN (SELECT value FROM json_each(?1))"

    for act <-
          Store.select(db, "node_acts", [:n, :state, :boot, :deadline, :run], where, [numbers]),
        into: %{},
        do: {act.n, act |> Map.delete(:n) |> Map.put(:state, @states[act.state])}
  end

  defp told(db, agent) do
    case Store.query(db, "SELECT body FROM agents_told WHERE agent = ?1", [agent]) do
      [[body]] -> JSON.decode!(body)
      [] -> %{}
    end
  end

  defp store(db, plan, at) do
    # The instance applied the outcome of each order that is gone, and its number comes no more.
    gone = "state = 'settled' AND n NOT IN (SELECT value FROM json_each(?1))"
    Store.query(db, "DELETE FROM node_acts WHERE #{gone}", [Store.text(at.numbers)])
    for n <- plan.opened, do: Store.query(db, "DELETE FROM node_acts WHERE n = ?1", [n])

    for {n, act} <- plan.changed do
      Store.upsert(db, "node_acts", [n: n] ++ Map.to_list(%{act | state: "#{act.state}"}))
    end

    if plan.told?,
      do: Store.upsert(db, "agents_told", agent: at.agent, body: Store.text(plan.told))

    plan.facts
  end

  defp run(s, agent, %{job: {n, job, act}, session: session} = plan) do
    setup = Setups.get(s.db, agent)
    act = if match?({:start, _}, job), do: Map.put(act, :setup, setup), else: act

    s
    |> asks(agent, job, plan.ids)
    |> job(agent, n, job, fn -> make(s, agent, session, job, act) end)
  end

  defp asks(s, agent, {:head, run, _groups}, ids),
    do: put_in(s.heads[agent], %{key: run["key"], at: s.clock.(), ids: ids})

  defp asks(s, _agent, _job, _ids), do: s

  defp make(s, agent, _session, {:start, start}, act) do
    # The last call that is taken still answers by the deadline.
    by = act.deadline - Sessions.start_wait(s.timeout, nil)

    # What a cut setup left comes first: nothing is refused while it lives.
    # Then the first text, since a start whose text can't go in is refused before any work for it.
    with :ok <- swept(s, agent, act.setup),
         {:ok, text} <- line_text(s, agent, start.first),
         start = put_in(start.first.text, text),
         {:ok, account, launch} <- s.launch.(agent, start),
         {said, cwd} when said in [:ok, :setting] <- s.tree.(agent, start),
         :ok <- set_up(s, agent, start, {said, cwd}, by - s.timeout),
         {:ok, mcp} <- s.mcp.(agent, start.order) do
      opts = [timeout: s.timeout, caller_deadline: by]
      launch = order(start) ++ [cwd: cwd, mcp: mcp] ++ launch

      if start.resume,
        do: Sessions.resume(s.sessions, agent, account, start.resume, launch, opts),
        else: Sessions.start(s.sessions, agent, account, launch, opts)
    end
  end

  defp make(s, agent, session, {:message, uuid, text}, _act) do
    with {:ok, text} <- line_text(s, agent, %{uuid: uuid, text: text}),
         do: Stream.write(s.stream, session, {:message, uuid, text})
  end

  # It ends by the deadline of its mark: a look after that may refuse the order.
  defp make(s, _agent, session, {:interrupt, id, turn, _name}, act) do
    case act.deadline - s.clock.() do
      left when left > 0 -> Stream.interrupt_turn(s.stream, session, id, turn, timeout: left)
      _ -> {:refused, :late}
    end
  end

  defp make(s, _agent, session, {:take_back, uuid}, _act),
    do: Stream.take_back(s.stream, session, uuid)

  defp make(s, _agent, session, {:unhook, uuid, _why, _deadline}, _act),
    do: Stream.unhook(s.stream, session, [uuid])

  defp make(s, _agent, session, {:word, uuid}, _act),
    do: Stream.pass_over(s.stream, session, uuid)

  # An end that an older release marked has no run, and is for the agent whatever it runs.
  defp make(s, agent, _session, {:end, how}, act) do
    how = if how == :now, do: :now, else: :end
    Sessions.stop(s.sessions, agent, press: s.press, for: how, run: act.run)
  end

  defp make(s, agent, _session, {:ran, _key}, _act), do: Sessions.ran(s.sessions, agent)

  defp make(s, agent, _session, {:head, run, groups}, _act),
    do: with({:ok, []} <- s.left.(groups), do: s.head.(agent, run))

  # The text of the line to the agent (F-1036): the order's own, or for one longer than a line takes,
  # a sentence that names the file it is in. The file has the message's name, so an act that is made
  # again writes the same one. It is whole before the line goes.
  defp line_text(s, agent, %{uuid: uuid, text: text}) do
    cond do
      Stream.Line.encode({:message, uuid, text}) != {:refused, :too_long} -> {:ok, text}
      s.home == nil -> {:refused, :too_long}
      true -> due_text(s, agent, uuid, text)
    end
  end

  defp due_text(s, agent, uuid, text) do
    case Due.write(s.home, agent, uuid, text) do
      {:ok, path} -> {:ok, Due.line(path, false)}
      # Each try would be a new order, so the sender hears it now.
      {:unknown, why} -> {:refused, why}
    end
  end

  # A node that starts again makes each open act again, so the one before must not go on beside it.
  defp dies_with(node) do
    act = self()

    spawn(fn ->
      over = Process.monitor(node)
      done = Process.monitor(act)

      receive do
        {:DOWN, ^over, _, _, _} -> Process.exit(act, :kill)
        {:DOWN, ^done, _, _, _} -> :ok
      end
    end)
  end

  defp swept(_s, _agent, nil), do: :ok

  defp swept(s, agent, row) do
    group = {row.pid, row.start}

    with :ok <-
           if(row.boot == s.boot,
             do: Setup.end_group(s.setup.programs, group, grace(s)),
             else: :ok
           ),
         do: keep(s, agent, row.run, nil)
  end

  defp keep(s, agent, run, group) do
    write = fn db ->
      Setups.keep(db, agent, run, s.boot, group)
      []
    end

    case s.write.(write) do
      {:ok, _} -> :ok
      no -> {:unknown, {:store, no}}
    end
  end

  # The setup of a tree that owes one. `by` is its last moment, on the clock of the deadline.
  defp set_up(s, agent, start, {said, cwd}, by) do
    stop? = fn -> given_up?(s, agent, Orders.number(start.order)) end

    with %{} = project <- project(s, start),
         {:ok, :owed} <- s.setup.read.(agent, start),
         :ok <- marked(s.setup.begin.(agent, start)),
         opts = [
           until:
             System.monotonic_time(:millisecond) + min(project.setup_timeout, by - s.clock.()),
           keep: &keep(s, agent, start.order, &1),
           stop?: stop?,
           reaper: s.setup.reaper
         ],
         :ok <- Setup.run(s.setup.programs, project, cwd, opts ++ grace(s)),
         # A row that stays would tell of the agent, later, that it never ran.
         :ok <- keep(s, agent, start.order, nil),
         :ok <- marked(s.setup.mark.(agent, start)) do
      # It took a while, so the end is looked for again (`LooksOnce`).
      if stop?.(), do: {:refused, :given_up}, else: :ok
    else
      # A resume, or a project that has no setup any more, where a setup began and is not done.
      nil when said == :setting -> {:refused, {:setup, :not_done}}
      nil -> :ok
      {:ok, :done} -> :ok
      no -> no
    end
  end

  # The setup changed files that git tracks, or the branch.
  defp marked({:refused, why}), do: {:refused, {:setup, why}}
  defp marked(answer), do: answer

  # A link that does not answer says nothing: the end is then found after the start.
  defp given_up?(s, agent, n) do
    case s.orders.() do
      {:ok, orders} -> Enum.any?(orders, &(&1.agent == agent and &1.n > n and Orders.now?(&1)))
      _ -> false
    end
  end

  # What the instance decided of the start. Everything else of a launch is this host's.
  defp order(start) do
    maybe =
      for {key, value} when value != nil <- [effort: start.effort, meta: start.meta],
          do: {key, value}

    [
      role: :delegate,
      kind: :delegate,
      parent: start.parent,
      project: start.project,
      branch: start.branch,
      model: start.model,
      permission_mode: start.permission_mode,
      size: start.viewer,
      order: start.order,
      first: start.first
    ] ++ maybe
  end
end
