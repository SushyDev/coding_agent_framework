defmodule CodingAgentFramework.Runs.Plug do
  @moduledoc """
  The endpoint the wrapper (`CodingAgentFramework.Runs`) asks for its lease at: `POST /runs`
  from 127.0.0.1 with the instance's secret in `x-caf-secret`, its form fields as
  `Runs.ask/1` reads them. Anything else is refused with a status: 404 for another path, 405
  for another method, 403 from another address, 401 for a wrong secret, 413 for a body past
  8 KiB. The embedding app serves it on the intake's port, beside `Intake.Plug`.

  The request's own process is the `Scheduler`'s requester, so a wrapper that goes away while
  queued leaves the queue, refused `caller_gone`. The request is `%{id: "run:" <> tool_use_id,
  class: class, module: agent, account: nil, units: units, holder: {"run", "<pid> <start>"},
  wait: wait, where: %{host: host}}`, the units from the app's `units:` function of the class,
  the agent and the run's place: the `where:` answer for the wrapper's directory, read once
  for the request, or nil when the wrapper sent none (F-315), so a run no agent asks for takes
  its project from its folder. A request for class `landing` is the class only when its
  command matches an entry of class `:landing` in the app's list (`policy:`, the first match
  deciding, as the rewrite reads it), and is refused `landing_unlisted` otherwise, before
  anything is asked: any wrapper can name a class, and the landing class is served ahead of
  delegates and passes `high` pressure (F-315). `host` is the plug's `host:`, the host it runs on: it answers 127.0.0.1 alone,
  so every wrapper it serves runs there, and the lease is that host's slot (F-292); without
  `host:` the request names none, the `Scheduler`'s own. `wait` is the wrapper's own
  (`caf-run --wait`, F-292), or else the plug's `wait:`; it is the request's caller deadline
  (F-276), and the plug holds the ask 2 s past it, so the `Scheduler`'s `caller_gone` at the
  wait is what the wrapper reads, never a race with the plug's own end. A wait over the plug's
  `max_wait:` (ms, `Runs.max_wait/0`, 3 600 000 by default) is refused `long_wait` at once.
  A run timeout (`caf-run --timeout`, F-734) over the plug's `max_timeout:` (ms,
  `Runs.max_timeout/0`, 86 400 000 by default) is refused `bad_timeout` at once. Given, it is
  the job's timeout of a run on another host or the pool, in place of `remote_timeout:` or
  `pool_timeout:`; a run on this host has none.
  The answer is one line of text, the last of a chunked response:

    * `granted <lease id>`: the lease is this wrapper's (its holder, not released);
    * `refused <reason> <retry time>`: the `Scheduler`'s refusal, the time in UTC (ISO 8601);
      a pressure refusal goes on with its level and the reading that set it (F-276), `refused
      pressure <time> severe: memory full 2.00% over 1.00%`;
      a `caller_gone` at the wait of a run with a place key (`--place`, F-451), or a
      `deadline` at its class's (F-452), goes on with the place kept for it, `refused
      caller_gone <time> place <key> until <time>`; a `held` one ends with why, `refused held <time>
      by the operator: <why>` (F-1052); `place_unknown` when the place a run asked
      again with is not the one its id took (F-452);
      `used` when the id's lease is another process's or was released, `bad_<field>` for a
      request out of shape, a refusal of `units` by its first word, each with `-` for a time;
    * `retry <why> <first> <left> <deadline>` (F-412, below): not an end. `why` is `stopping`
      when a stop's drain refused the request, queued or new (F-340, `Scheduler.drain/2`), or
      `scheduler_gone` when the `Scheduler` ended as it was asked, or while it held the queued
      request and no new one came within `rejoin:` (F-350); `first` is the wall-clock ms of the
      first ask, `left` the whole seconds left of the wait, `deadline` its end in UTC; for a
      request queued in a kept place (F-452) it goes on `place <at> <kept>`, the time the
      `Scheduler` orders it by and its count, which the wrapper sends back as `at` and `kept`;
    * `unknown <reason>`: no answer from the `Scheduler` (gone, or past its deadline).

  **Through a stop** (F-412, `Schedule.tla`'s shape `Restart`). The app restarts its node, so
  the stop's drain must not end a wrapper that waits: the plug answers it `retry`, and the
  wrapper asks again under the same id with `first=<first>`, while its wait lasts, through the
  gap and after it. The wait runs from `first` (a time ahead of the plug's clock is taken as
  now), so a request asked again keeps its deadline, and one whose wait has passed is refused
  `caller_gone` at once, the line its deadline gives. The `Scheduler` orders a module's
  requests by their first ask's time, so the re-asked one keeps its place before those that
  first asked after it; it looks the id's lease up first, so a grant written before the stop
  is handed back, `granted <lease id>`, or `refused used -` once it is released. A run on
  another host or the pool whose job was never sent is answered `retry stopping …` too, and
  asked again as a new job of its run (F-414, `Runs.Remote`); one whose `Scheduler` alone ended
  as it waited for its lease, or before its request was queued, is answered `retry
  scheduler_gone …` (F-418, F-419).

  Queued, the response is chunked: `queued (position n)` first, `queued (position n; pressure
  high: cpu some 31.00% over 25.00%)` when pressure bars the class (unless the wrapper asks
  again after a cut, `again=1`), then a newline every `beat:` ms (5 000 by default), whose failed
  write is how a wrapper gone is found, then the answer. A hold that passes its wait and 2 s
  with no answer (the `Scheduler` gone quiet) ends `unknown no_answer`. `wait:` is ms,
  `Runs.wait/0` (600 000) by default. The wrapper's own bound for one ask is its wait and 5 s
  (`Runs.prepare/5`'s `:wait` without `--wait`).

  **Through a restart** (F-350, `Schedule.tla`'s Reask and GiveUp). The queue is the
  `Scheduler`'s memory, so while a request waits the plug monitors the `Scheduler` that holds
  it. At its end the plug looks for the new one through `scheduler:` (a pid other than the one
  that ended, alive), every 50 ms for at most `rejoin:` ms (2 000 by default) and never past
  the wrapper's own time, and asks it again under the same id with the wait it has left,
  writing no second `queued` line. The new `Scheduler` reads the ledger first: a grant written
  before the end is handed back as `granted <lease id>`, never a second lease, and a request
  with none is decided as any other. A refusal is told before its row is written, so it
  reaches the plug before the end does. With no `Scheduler` in that time the answer is
  `retry scheduler_gone …` (F-412; before it `refused scheduler_gone -`, an exit 75). The bound
  sits under the listener's 5 s stop, so a stop while the plug looks answers the wrapper before
  the listener would cut it.

      iex> CodingAgentFramework.Runs.Plug.init(scheduler: fn -> nil end, secret: "s",
      ...>   units: fn _, _, _ -> {:ok, %{}} end).rejoin
      2000

  A wrapper with a host (`--host`, F-296) is served by `CodingAgentFramework.Runs.Remote`, with
  the options `policy:` (the app's `Runs`, whose list must place the command on that host, or
  it is refused `bad_host`), `jobs:` (a function answering the `Jobs` server, or nil),
  `where:` (a function of the wrapper's agent and its directory answering `{:ok, %{project,
  name, worktree}}`, as `Sessions.Agents.place/2` does for an agent and `Runs.folder/2` for a
  run no agent asks for, F-304), `held:` (a function of a host answering what `Hosts` keeps of
  it, `Hosts.held/2`), `remote_timeout:` (ms, the job's), `away:` and `poll:` (ms), and
  `drain:` (a function answering the stop's `Runs.Drain`, F-354, or nil for none), and
  `sync_timeout:` and `first_sync_timeout:` (ms, 60 000 and 600 000 by default), the bounds of
  the job's sync and of one to a copy with no sync completed on its host (F-711), and
  `start_timeout:` (ms, 5 000 by default), `Jobs.run/6`'s, which also bounds the find of the host
  after a grant: past it the host counts as away, and a pool run asks again. The job's
  forwards are the command's entry's in `policy:` (`Runs.forwards/2`, F-334), never a field.

  A wrapper with `--pool` (F-388) is served by `Runs.Remote` as a pool run when the command's
  entry in `policy:` is a pool entry, and refused `bad_pool` otherwise; its job's timeout is
  `pool_timeout:` (ms, `Runs.remote_timeout/0` by default; the tree passes one that fits the
  pool's `lost`), and `lease_read:` (ms, or nil for `Jobs`' own) bounds each wait on its host.
  Its units come from the app's `pool_units:` function, of the same arguments as `units:`:
  only the shared units beside a host's room, such as a landing's lock, since the grant takes
  the room itself (F-623, `Pool.tla`'s `WsUnitsOwn`). A plug with no `pool_units:` refuses a
  pool run `bad_pool`.

  **At a stop** (F-354, `RemoteRun.tla`'s `Drain`). With a `drain:`, each run on another host
  is followed by that drain while it streams, and a stop ends its stream `ended unknown
  stopping` before the listener goes: the wrapper exits 69 and the job runs on, as a restart
  leaves it; a run whose job was never sent (still queued for its lease) is answered `retry
  stopping …` instead (F-414; before it `refused stopping -`, F-359), and its wrapper asks
  again. A function that answers no live drain (the tree stopping, or not yet started) answers
  the run `retry stopping …` too, and nothing runs. A local run is not followed: its wrapper
  `exec`s its command once granted.

  **Hosts in order** (F-304, `model/tla/RemotePlace.tla`). The wrapper's host must be one the
  command's entry names; the run goes to the first host from it on that the operator does not
  hold (`Scheduler.held_hosts/2`, F-624, `RemotePlace.tla`'s `NoPlaceOnHeld`) and `held:` does
  not refuse (the workstation is never away, but it may be held). A pool member in its quiet
  window (F-621) is in that read too, so it is passed over as a held host is. When every host
  not held is
  away or lacking, the run goes to the first of them, as F-304 places the first. A held host is
  never placed: with every host held the run is refused `refused held - mac: <why>; ws: quiet until
  <time>`. A placement there
  refused `host_away`, with no job row, goes to the next host not held once. Each move is one
  line before the run's own, `note mac away; running on ws` or `note mac held; running on ws`;
  on the workstation the run is then a local one, `granted <lease id>` or queued under the
  workstation's slot.

  **A run followed** (F-456, `model/tla/RunFollow.tla`). With `follow:` (a function answering
  the app's `Runs.Follow`, or nil) a run on another host is a durable row from its first ask
  (`Runs.Remote`). An ask whose `follow` field is `run-<id>` reads that row, waiting at most
  `follow_wait:` ms (20 s by default) for it to end: its end line once it ended (`ended exit 0
  fetch done`, `ended unknown lost`, `refused deadline -`, `ended killed no_answer`),
  else `follow` (ask again), `ended unknown no_run` for no such row, `unknown <why>` when the follow did not answer, and
  `refused bad_follow -` for a malformed id.

  **A followed run's cancel** (F-562, F-879, `KeptCancel.tla`). A cut stream keeps its job, so
  the wrapper traps a person's Ctrl-C, marks the cancel, and asks `cancel=run-<id>` with its
  `pid` and `start`, which must be the row's caller. `Runs.Follow.cancel/3` writes the cancel on
  the row, and the answer comes then, before the job is ended. The answer: `cancel asked <job>`
  (the run's id when it has no job yet), `cancel marked run-<id>` when the mark waits for the
  run's row, the row's end line once the row ended, `refused not_yours -`, `refused no_run -`,
  `refused bad_cancel -` for a malformed id or caller, or `unknown <why>`. An ask with an
  `agent` and no `pid` and `start` is a wrapper's from before F-879, and is matched by the agent.

  **The run's owner** (F-879, `model/tla/RunOwner.tla`). `owner:` is a function of a wrapper's
  `"<pid> <start time>"` that answers `{:ok, agent}`, the agent proven to own the runs it asks
  for, `{:refused, reason}` for none, or `{:unknown, reason}` (`Own.owner/2`). Without it no
  run has an owner. The agent a wrapper's line names proves nothing.

      iex> plug = CodingAgentFramework.Runs.Plug
      iex> opts = plug.init(scheduler: fn -> nil end, units: fn _, _, _ -> {:ok, %{}} end,
      ...>   secret: "s")
      iex> conn = Plug.Test.conn(:get, "/runs") |> plug.call(opts)
      iex> conn.status
      405
  """

  @behaviour Plug

  import Plug.Conn

  alias CodingAgentFramework.{Runs, Scheduler}

  @header "x-caf-secret"
  # A run on another host sends its command, which one argument of the wrapper bounds at 128 KiB
  # (the kernel's), and its encoding at three bytes a byte.
  @max_body 524_288
  @beat 5_000
  # How long past the request's wait the plug holds the ask, for the `Scheduler`'s refusal at
  # that wait to reach the wrapper first.
  @slack 2_000
  # How long the plug looks for a new `Scheduler` after the one holding its request ended
  # (F-350): a restart takes ms, and the bound sits under the listener's 5 s stop, so at a stop
  # the wrapper reads `scheduler_gone` before the listener would cut it. Looked for each 50 ms.
  @rejoin 2_000
  @find_every 50
  # How long one follow ask waits for its run's end before it answers `follow` again (F-456).
  @follow_wait 20_000
  @run_id ~r/\Arun-[A-Za-z0-9_-]{1,128}\z/

  @impl true
  def init(opts) do
    %{
      scheduler: Keyword.fetch!(opts, :scheduler),
      units: Keyword.fetch!(opts, :units),
      # A pool run's units, without a host's room (F-623); nil refuses a pool run.
      pool_units: Keyword.get(opts, :pool_units),
      # Kept behind a function, so a crash report or `inspect` of the options never shows it.
      secret: checker(Keyword.fetch!(opts, :secret)),
      beat: Keyword.get(opts, :beat, @beat),
      rejoin: Keyword.get(opts, :rejoin, @rejoin),
      wait: Keyword.get(opts, :wait, Runs.wait()),
      max_wait: Keyword.get(opts, :max_wait, Runs.max_wait()),
      # The longest run timeout a wrapper may name (F-734).
      max_timeout: Keyword.get(opts, :max_timeout, Runs.max_timeout()),
      host: Keyword.get(opts, :host),
      # A run on another host (F-296, `Runs.Remote`).
      policy: Keyword.get(opts, :policy),
      jobs: Keyword.get(opts, :jobs, fn -> nil end),
      where: Keyword.get(opts, :where, fn _agent, _cwd -> {:refused, :no_worktree} end),
      # What `Hosts` keeps of a host, with no ssh (F-304, `Hosts.held/2`).
      held: Keyword.get(opts, :held, fn _host -> {:ok, :unknown} end),
      remote_timeout: Keyword.get(opts, :remote_timeout, Runs.remote_timeout()),
      # The job's sync bounds, its copy's first and the usual (F-711, `Copies.Held.ready/4`).
      sync: [
        sync_timeout: Keyword.get(opts, :sync_timeout, Runs.sync_timeout()),
        first_sync_timeout: Keyword.get(opts, :first_sync_timeout, Runs.first_sync_timeout())
      ],
      # Each bound of the job's start, its find of the host among them.
      start_timeout: Keyword.get(opts, :start_timeout, Runs.start_timeout()),
      # A pool run's job timeout, and its waits on its host (F-388; nil: `Jobs`' own).
      pool_timeout: Keyword.get(opts, :pool_timeout, Runs.remote_timeout()),
      lease_read: Keyword.get(opts, :lease_read),
      away: Keyword.get(opts, :away, Runs.Remote.away()),
      poll: Keyword.get(opts, :poll, Runs.Remote.poll()),
      # How often a run whose job has not started says why it waits (F-874).
      say: Keyword.get(opts, :say, Runs.Remote.say()),
      # The stop's drain of the runs on another host (F-354, `Runs.Drain`), looked up at each
      # run; nil when the app runs none, and then nothing follows them.
      drain: Keyword.get(opts, :drain),
      # F-456: the app's `Runs.Follow`, looked up at each run and each follow ask; nil when
      # it runs none. A follow ask is held up to `follow_wait:` ms for the row's end.
      follow: Keyword.get(opts, :follow),
      follow_wait: Keyword.get(opts, :follow_wait, @follow_wait),
      # Whose a wrapper's runs are, by its own process (F-879, `Own.owner/2`).
      owner: Keyword.get(opts, :owner, fn _caller -> {:refused, :no_owner} end)
    }
  end

  # `secret:` is the one secret, or the app's own function of a given one (F-878), which the
  # tree makes from the current secret and the one it replaced.
  @doc false
  def checker(check) when is_function(check, 1), do: check

  def checker(secret) when is_binary(secret) do
    fn given ->
      if Plug.Crypto.secure_compare(given, secret), do: {:ok, :current}, else: :refused
    end
  end

  @doc false
  def beat, do: @beat

  @impl true
  def call(conn, opts) do
    with {:ok, fields, conn} <- fields(conn, opts.secret) do
      case {fields["cancel"], fields["follow"], Runs.ask(fields)} do
        {run, _, _ask} when run not in [nil, ""] -> cancel(conn, opts, fields)
        {_, run, _ask} when run not in [nil, ""] -> followed(conn, opts, run)
        {_, _, {:ok, %{class: :light} = ask}} -> light(conn, opts, ask)
        {_, _, {:ok, ask}} -> lease(conn, opts, ask)
        {_, _, {:refused, {:bad, field}}} -> answer(conn, "refused bad_#{field} -")
      end
    end
  end

  # What a wrapper posted, once its request is one of this machine with the secret. Else the answered
  # conn. A node's plug takes its asks through it too (`Runs.NodePlug`, F-891).
  @doc false
  def fields(conn, secret) do
    given = get_req_header(conn, @header)
    conn = delete_req_header(conn, @header)

    with {:path, ["runs"]} <- {:path, conn.path_info},
         {:method, "POST"} <- {:method, conn.method},
         {:from, {127, 0, 0, 1}} <- {:from, conn.remote_ip},
         {:secret, {:ok, _which}} <- {:secret, check(given, secret)},
         {:ok, body, conn} <- read_body(conn, length: @max_body) do
      {:ok, URI.decode_query(body), conn}
    else
      {:path, _} -> send_resp(conn, 404, "")
      {:method, _} -> send_resp(conn, 405, "")
      {:from, _} -> send_resp(conn, 403, "")
      {:secret, _} -> send_resp(conn, 401, "")
      {:more, _, conn} -> send_resp(conn, 413, "")
      {:error, _} -> send_resp(conn, 400, "")
    end
  end

  defp check([given], check), do: check.(given)
  defp check(_, _), do: :refused

  # F-456, `RunFollow.tla`'s `Tell`: a wrapper whose stream ended before its run did reads its
  # run's row by run id. An ended row answers its end line; an open one `follow`, after up to
  # `follow_wait` ms, and the wrapper asks again; no follow (the node starting) `unknown`, and the
  # wrapper asks again while its own wait lasts.
  defp followed(conn, opts, run) do
    with true <- run =~ @run_id or :bad,
         follow when is_pid(follow) <- follow_of(opts) do
      case Runs.Follow.wait(follow, run, opts.follow_wait) do
        {:ok, %{state: state, line: line}} when state in ~w(ended lost refused unknown) ->
          answer(conn, line)

        {:ok, _open} ->
          answer(conn, "follow")

        {:refused, {:no_run, _}} ->
          answer(conn, "ended unknown no_run")

        {:unknown, why} ->
          answer(conn, "unknown #{word(why)}")
      end
    else
      :bad -> answer(conn, "refused bad_follow -")
      nil -> answer(conn, "unknown no_follow")
    end
  end

  # F-879, `KeptCancel.tla`'s `ReadCancel`: answered once the row holds the cancel, which
  # `Runs.Follow` then works off, so a busy `Jobs` or host never makes the wrapper wait.
  defp cancel(conn, opts, %{"cancel" => run} = fields) do
    with true <- run =~ @run_id or :bad,
         {:ok, by} <- asker(fields),
         follow when is_pid(follow) <- follow_of(opts) do
      case Runs.Follow.cancel(follow, run, by) do
        {:ok, :kept, row} -> answer(conn, "cancel asked #{row.job || run}")
        {:ok, :ended, row} -> answer(conn, row.line)
        {:ok, :marked} -> answer(conn, "cancel marked #{run}")
        {:refused, why} -> answer(conn, "refused #{word(why)} -")
        {:unknown, why} -> answer(conn, "unknown #{word(why)}")
      end
    else
      :bad -> answer(conn, "refused bad_cancel -")
      nil -> answer(conn, "unknown no_follow")
    end
  end

  # Who asks a cancel: the wrapper, by its pid and start time.
  #
  # F-879's new-3: a wrapper started before that unit was deployed sends its agent alone, and is
  # taken by that name as before. Remove this clause, and `Runs.Follow.cancel/3`'s `{:agent, _}`,
  # in the release after the one that ships F-879: no such wrapper is left once the longest wait
  # and run timeout (`Runs.max_wait/0`, `Runs.max_timeout/0`) passed since the deploy.
  defp asker(%{"agent" => agent} = fields)
       when not is_map_key(fields, "pid") and not is_map_key(fields, "start"),
       do: {:ok, {:agent, agent}}

  defp asker(fields) do
    with {:ok, caller} <- Runs.caller(fields["pid"], fields["start"]),
         do: {:ok, {:caller, caller}}
  end

  defp follow_of(%{follow: nil}), do: nil
  defp follow_of(%{follow: find}), do: find.()

  # F-894: a light run is the app's word: the entry its caller names, whose `match` takes the whole
  # command. Without `--pool` its wrapper runs it here, with no lease (`here`).
  defp light(conn, opts, ask) do
    with %Runs{} = policy <- opts.policy,
         {:ok, entry} <- Runs.named(policy, ask.as, ask.command) do
      cond do
        ask.timeout != nil and ask.timeout > entry.timeout ->
          answer(conn, "refused bad_timeout -")

        not ask.pool ->
          answer(conn, "here")

        not entry.pool ->
          answer(conn, "refused bad_pool -")

        true ->
          lease(conn, opts, %{ask | timeout: ask.timeout || entry.timeout})
      end
    else
      _ -> answer(conn, "refused unlisted -")
    end
  end

  defp lease(conn, opts, ask) do
    total = ask.wait || opts.wait
    now = wall()
    # F-412: a wrapper asking again after a `retry` names its first ask's time; its wait runs
    # from then. A time ahead of this clock is taken as now.
    first = min(ask.first || now, now)
    wait = first + total - now

    cond do
      total > opts.max_wait ->
        answer(conn, "refused long_wait -")

      # F-734: a run timeout past the stated bound is out of shape, and nothing runs.
      ask.timeout != nil and ask.timeout > opts.max_timeout ->
        answer(conn, "refused bad_timeout -")

      not listed?(opts.policy, ask) ->
        answer(conn, "refused landing_unlisted -")

      # Its wait passed while it asked again: the line its deadline gives.
      wait <= 0 ->
        answer(conn, refused(:caller_gone, now))

      true ->
        # The run's place, read once for the request: its units and a run on another host's
        # copy both take it (F-315).
        place = if ask.cwd, do: opts.where.(ask.agent, ask.cwd)
        ask = Map.merge(ask, %{wait: wait, first: first, total: total, place: place})

        case units(opts, ask, place) do
          {:ok, units} when ask.pool -> pool(conn, opts, ask, units)
          {:ok, units} when ask.host != nil -> remote(conn, opts, ask, units)
          {:ok, units} -> request(conn, opts, ask, units)
          {:refused, why} -> answer(conn, "refused #{word(why)} -")
        end
    end
  end

  # A pool run asks for no unit of a host's room: its grant takes the room of the host it
  # chooses, so a run granted a remote member holds no workstation slot (F-623).
  defp units(%{pool_units: nil}, %{pool: true}, _place), do: {:refused, :bad_pool}

  defp units(opts, %{pool: true} = ask, place),
    do: opts.pool_units.(queue_class(ask.class), ask.agent, place)

  defp units(opts, ask, place), do: opts.units.(ask.class, ask.agent, place)

  # F-894: the queue has no class for a light run yet, so it asks as the lowest one.
  @doc false
  def queue_class(:light), do: :heavy
  def queue_class(class), do: class

  # The landing class is the app's word, never the asker's alone (F-315): its command must
  # match an entry of class `:landing` in the app's list, the first match deciding, as the
  # rewrite reads it. Any wrapper can name the class; only the app's list grants it.
  defp listed?(_policy, %{class: class}) when class != :landing, do: true

  defp listed?(%Runs{} = policy, %{command: command}) when is_binary(command),
    do: Runs.class(policy, command) == {:ok, :landing}

  defp listed?(_policy, _ask), do: false

  # The host is the app's, never the wrapper's word: the command must match an entry of the
  # app's list that names that host, as a wrapper on this host cannot name another (F-292). The
  # run goes on from it through the entry's later hosts (F-304, `RemotePlace.tla`).
  defp remote(conn, opts, ask, units) do
    with %Runs{} = policy <- opts.policy,
         {:ok, _class, [_ | _] = hosts} <- Runs.hosts(policy, ask.command),
         [_ | _] = order <- Enum.drop_while(hosts, &(&1 != ask.host)) do
      # The workstation by its config name, the plug's own host, as the entry names it.
      own = opts.host || policy.host.name

      # The job's forwards are the entry's, the app's word alone (F-334).
      ask = Map.put(ask, :forwards, Runs.forwards(policy, ask.command))
      # Its time is kept under the entry's key once `Jobs` reads its end (F-369).
      {:ok, %{key: key}} = Runs.entry(policy, ask.command)
      ask = Map.put(ask, :history, key)

      case choose(opts, own, order) do
        {:ok, host, skipped, rest} ->
          conn |> chunked() |> note(skipped, host) |> go(opts, own, ask, units, host, rest)

        not_chosen ->
          answer(conn, line(not_chosen, ask))
      end
    else
      _ -> answer(conn, "refused bad_host -")
    end
  end

  # A pool run (F-388, `RemotePlace.tla`'s `PoolSpec`): the command's entry must be a pool
  # entry of the app's list, as for a host the wrapper's word alone never decides. `Jobs` asks
  # the pool and places the job where the grant says.
  defp pool(conn, opts, ask, units) do
    with %Runs{} = policy <- opts.policy,
         {:ok, %{pool: true} = entry} <- pool_entry(policy, ask) do
      pool = Map.take(entry, [:needs, :key, :db])
      ask = Map.merge(ask, %{forwards: entry.forwards, history: entry.key, pool: pool})
      Runs.Remote.run(chunked(conn), opts, ask, units)
    else
      _ -> answer(conn, "refused bad_pool -")
    end
  end

  defp pool_entry(policy, %{class: :light} = ask), do: Runs.named(policy, ask.as, ask.command)
  defp pool_entry(policy, ask), do: Runs.entry(policy, ask.command)

  # The first host of `order` that the operator does not hold (`Scheduler.held_hosts/2`, F-624)
  # and `Hosts` does not hold away or lacking, read from what it keeps: no ssh here, so a host
  # held away costs the run nothing. The workstation is never away, but it may be held.
  # Answers the host, the first skipped one and why, and the hosts after it. When every host
  # not held is away or lacking, the first of them is placed as before F-304: its placement
  # finds it again, so a host that came back joins at once. A held host is never placed, so
  # with every host held the run is refused `{:held, [{host, why}]}`; holds that cannot be read are
  # the `Scheduler`'s answer, and nothing is placed.
  defp choose(opts, own, order) do
    with {:ok, held} <- holds(opts) do
      case Enum.reject(order, &is_map_key(held, &1)) do
        [] -> {:refused, {:held, Enum.map(order, &{&1, held[&1]})}}
        [first | _] -> choose(opts, own, held, order, nil) || first_open(order, first)
      end
    end
  end

  defp choose(_opts, _own, _held, [], _skipped), do: nil

  defp choose(opts, own, held, [host | rest], skipped) do
    why =
      cond do
        is_map_key(held, host) -> :held
        host == own -> nil
        true -> with {:refused, why} <- opts.held.(host), do: why, else: (_ -> nil)
      end

    if why == nil,
      do: {:ok, host, skipped, rest},
      else: choose(opts, own, held, rest, skipped || {host, why})
  end

  # Every host not held is away or lacking: the first of them, after the held hosts before it.
  defp first_open(order, first) do
    {before, [^first | rest]} = Enum.split_while(order, &(&1 != first))
    {:ok, first, with([held | _] <- before, do: {held, :held}, else: (_ -> nil)), rest}
  end

  # A tree with no `Scheduler` keeps no hold, as it keeps no lease: its remote jobs run
  # unleased. A `Scheduler` that does not answer is its answer, and nothing is placed.
  defp holds(opts) do
    case opts.scheduler.() do
      nil -> {:ok, %{}}
      scheduler -> with {:ok, rows} <- Scheduler.held_hosts(scheduler), do: {:ok, hosts(rows)}
    end
  end

  # F-1003: a host whose quiet window is lifted is in the list, and takes new work.
  defp hosts(rows) do
    for %{why: why, host: host} = row <- rows,
        why != :lifted,
        into: %{},
        do: {host, if(why == :quiet, do: {:quiet, row.until}, else: why)}
  end

  defp go(conn, opts, own, ask, units, own, _rest),
    do: request(conn, opts, %{ask | host: nil}, units)

  defp go(conn, opts, own, ask, units, host, rest) do
    # A placement refused `host_away` with nothing sent: the next host not held, once, the
    # holds read again.
    fallback = fn conn ->
      case choose(opts, own, rest) do
        {:ok, next, _skipped, _rest} ->
          conn |> note({host, {:host_away, host}}, next) |> go(opts, own, ask, units, next, [])

        not_chosen ->
          answer(conn, line(not_chosen, ask))
      end
    end

    fallback = if rest == [], do: nil, else: fallback
    Runs.Remote.run(conn, opts, %{ask | host: host}, units, fallback)
  end

  defp note(conn, nil, _host), do: conn

  defp note(conn, {skipped, why}, host) do
    state =
      case why do
        :held -> "held"
        {:host_away, _} -> "away"
        _lacking -> "lacking"
      end

    case chunk(conn, "note #{skipped} #{state}; running on #{host}\n") do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  @doc false
  def chunked(%Plug.Conn{state: :chunked} = conn), do: conn
  def chunked(conn), do: conn |> put_resp_content_type("text/plain") |> send_chunked(200)

  defp history_key(%Runs{} = policy, command) when is_binary(command) do
    case Runs.entry(policy, command) do
      {:ok, %{key: key}} -> key
      _ -> nil
    end
  end

  defp history_key(_policy, _command), do: nil

  defp request(conn, opts, ask, units) do
    holder = {"run", ask.holder}

    # The wait is the request's deadline: past it nobody reads a grant (F-276). The first ask's
    # time orders it among its module's requests (F-412).
    req = %{
      id: "run:" <> ask.id,
      class: ask.class,
      module: ask.agent,
      account: nil,
      units: units,
      holder: holder,
      wait: ask.wait,
      first: ask.first,
      # The run's place key (F-451): a wait that ends keeps its place under it for the grace.
      place: ask[:place_key],
      # The kept place it took, asked again after a stop (F-452).
      taken: ask[:taken],
      # Its entry's history key: the `Scheduler` estimates it by the key's times (F-438).
      key: history_key(opts.policy, ask.command)
    }

    req = if opts.host, do: Map.put(req, :where, %{host: opts.host}), else: req
    w = %{req: req, holder: holder, first: ask.first, total: ask.total, taken: req.taken}

    scheduler = opts.scheduler.()

    case ask(scheduler, req) do
      {:queued, %{position: n} = queued} ->
        conn = chunked(conn)
        line = "queued (position #{n}#{why_queued(queued[:barred])})\n"
        w = watch(Map.put(w, :until, mono() + ask.wait + @slack), scheduler)
        # F-452: the kept place's time and count, for every ask again: the plug's own after a
        # restart, and the wrapper's after a `retry` line.
        w = %{w | req: %{req | taken: queued[:taken]}, taken: queued[:taken]}

        case if(ask.again, do: {:ok, conn}, else: chunk(conn, line)) do
          {:ok, conn} ->
            wait(conn, opts, w)

          {:error, _} ->
            Process.demonitor(w.ref, [:flush])
            conn
        end

      answer ->
        answer(conn, line(answer, w))
    end
  end

  defp ask(nil, _req), do: {:unknown, :no_scheduler}
  defp ask(scheduler, req), do: Scheduler.request(scheduler, req)

  # Every answer but `queued` as its one line. A stop's drain, or a `Scheduler` that ended as
  # it was asked, is not the wrapper's end (F-412): it is told to ask again.
  defp line({:ok, lease}, w), do: granted(lease, w.holder)
  defp line({:refused, {:stopping, _}}, w), do: retry(:stopping, w)
  defp line({:refused, :no_scheduler}, w), do: retry(:scheduler_gone, w)

  # F-451, F-452: a wait that ended under a place key keeps its place until `until`.
  defp line({:refused, {reason, at, %{place: _, until: _} = kept}}, _w),
    do: kept(reason, at, kept)

  defp line({:refused, {reason, retry_at}}, _w) when is_integer(retry_at),
    do: refused(reason, retry_at)

  defp line({:refused, why}, _w), do: refused(why, nil)
  defp line({:unknown, why}, _w), do: "unknown #{word(why)}"

  # F-412, `Schedule.tla`'s `retry`: `retry <why> <first ask ms> <seconds left> <deadline>`. The
  # wrapper asks again under its id with that first ask's time while the seconds left last, and
  # at its deadline prints the line the `Scheduler`'s `caller_gone` would give. A wait already
  # passed is that refusal now. `Runs.Remote` answers a run on another host or the pool so at a
  # stop (F-414).
  @doc false
  def retry(why, %{first: first, total: total} = w) do
    now = wall()
    left = first + total - now

    if left > 0,
      do:
        "retry #{word(why)} #{first} #{div(left + 999, 1000)} #{time(first + total)}" <>
          taken(w[:taken]),
      else: refused(:caller_gone, now)
  end

  # F-452: the kept place a queued request took, which the wrapper sends when it asks again.
  defp taken(%{at: at, kept: kept}), do: " place #{at} #{kept}"
  defp taken(_none), do: ""

  # A lease the id already has is this wrapper's only while it holds it and it is not released:
  # a second process under one id never shares a slot.
  defp granted(%{holder: holder, released_at: nil, id: id}, holder), do: "granted #{id}"
  defp granted(_lease, _holder), do: "refused used -"

  # The queue is the `Scheduler`'s memory, so the plug watches the one that holds its request
  # (F-350, `Schedule.tla`'s Reask): at its end the request is held nowhere until asked again.
  defp watch(w, scheduler),
    do: Map.merge(w, %{scheduler: scheduler, ref: Process.monitor(scheduler)})

  # The one more answer the `Scheduler` owes, with a heartbeat between: a write that fails ends
  # this process, and the `Scheduler` drops the request. An answer sent before the `Scheduler`
  # ended comes before its `:DOWN`, as both are from one process.
  defp wait(conn, opts, %{req: %{id: id}, ref: ref} = w) do
    left = w.until - mono()

    receive do
      {:lease, ^id, answer} ->
        Process.demonitor(ref, [:flush])
        last(conn, line(answer, w))

      {:DOWN, ^ref, :process, _, _} ->
        rejoin(conn, opts, w)
    after
      max(min(opts.beat, left), 0) ->
        cond do
          left <= 0 ->
            Process.demonitor(ref, [:flush])
            last(conn, "unknown no_answer")

          match?({:ok, _}, chunk(conn, "\n")) ->
            wait(conn, opts, w)

          true ->
            Process.demonitor(ref, [:flush])
            conn
        end
    end
  end

  # The `Scheduler` ended while the request waited (F-350). The new one is found the way the
  # first was, within `rejoin:` and the wrapper's own time, and asked again under the same id
  # with the time left: it looks the id's lease up first, so a grant written before the end is
  # handed back, never a second. None found is `retry scheduler_gone …` (F-412): the wrapper
  # asks again itself, under the same id. At a stop the `Scheduler` stays gone through the
  # listener's stop, so this bound, under the listener's, answers the wrapper before the
  # listener cuts it.
  defp rejoin(conn, opts, w) do
    case find(opts, w.scheduler, min(mono() + opts.rejoin, w.until)) do
      nil -> last(conn, retry(:scheduler_gone, w))
      scheduler -> reask(conn, opts, w, scheduler)
    end
  end

  defp find(opts, old, deadline) do
    case opts.scheduler.() do
      pid when is_pid(pid) and pid != old ->
        if Process.alive?(pid), do: pid, else: find_later(opts, old, deadline)

      _none_yet ->
        find_later(opts, old, deadline)
    end
  end

  defp find_later(opts, old, deadline) do
    left = deadline - mono()

    if left <= 0 do
      nil
    else
      receive do
      after
        min(@find_every, left) -> find(opts, old, deadline)
      end
    end
  end

  defp reask(conn, opts, w, scheduler) do
    left = w.until - @slack - mono()

    case if(left > 0, do: Scheduler.request(scheduler, %{w.req | wait: left})) do
      nil ->
        last(conn, "unknown no_answer")

      {:queued, _} ->
        wait(conn, opts, watch(w, scheduler))

      # It ended too, between the find and the ask.
      {:refused, :no_scheduler} ->
        rejoin(conn, opts, %{w | scheduler: scheduler})

      answer ->
        last(conn, line(answer, w))
    end
  end

  defp mono, do: System.monotonic_time(:millisecond)

  # The first ask's time outlives this VM (a restart of the node), so it is the wall clock's.
  defp wall, do: System.os_time(:millisecond)

  defp last(conn, line) do
    case chunk(conn, line <> "\n") do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  # A local run after a note (F-304) answers on the chunked response the note began.
  @doc false
  def answer(%Plug.Conn{state: :chunked} = conn, line), do: last(conn, line)

  def answer(conn, line),
    do: conn |> put_resp_content_type("text/plain") |> send_resp(200, line <> "\n")

  # An OS time in ms as the wrapper prints it, to the second.
  @doc false
  def time(ms) do
    ms |> DateTime.from_unix!(:millisecond) |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end

  # The whole reason (F-276): the word and the retry time, then, for pressure, the level and the
  # reading that set it, as the wrapper prints them.
  # A refusal with no retry time, a stop's drain's (F-340), takes `-` as the other timeless
  # refusals do, so the wrapper says `not run (stopping)`.
  @doc false
  def refused(reason, nil), do: "refused #{word(reason)} -" <> held_by(reason)

  def refused(reason, retry_at) do
    case reason do
      {:pressure, level, reading} ->
        "refused pressure #{time(retry_at)} #{pressure(level, reading)}"

      reason ->
        "refused #{word(reason)} #{time(retry_at)}" <> held_by(reason)
    end
  end

  # What a person said of a hold, after the word `held` (F-1010). It never begins with `place`,
  # which the wrapper reads as a kept place.
  defp held_by({:held, why}) when is_binary(why), do: " by the operator: " <> folded(why)

  defp held_by({:held, [_ | _] = hosts}),
    do: " " <> Enum.map_join(hosts, "; ", fn {host, why} -> "#{host}: #{closed(why)}" end)

  defp held_by(_reason), do: ""

  defp closed({:quiet, nil}), do: "quiet"
  defp closed({:quiet, until}), do: "quiet until #{time(until)}"
  defp closed(why), do: folded(why)

  # A person's text as part of one line: its white space folded, and at most `@said` characters.
  @said 200
  @doc false
  def folded(why), do: why |> String.replace(~r/\s+/, " ") |> String.slice(0, @said)

  # F-451, F-452: a wait that ended under a place key keeps its place until `until`. A pool
  # run's job answers the same refusal, so `Runs.Remote` gives the same line (F-653). The place
  # stands right after the time, where the wrapper reads it, and the reason's own text after it.
  @doc false
  def kept(reason, at, %{place: key, until: until}) do
    [refused, word, at | text] = reason |> refused(at) |> String.split(" ", parts: 4)
    Enum.join([refused, word, at, "place #{key} until #{time(until)}" | text], " ")
  end

  @doc false
  def why_queued({:pressure, level, reading}), do: "; pressure #{pressure(level, reading)}"
  def why_queued({:held, why}), do: "; held" <> held_by({:held, why})
  def why_queued(_not_barred), do: ""

  # `severe: memory full 2.00% over 1.00%`, or for a level source `high: level 2 at 2`.
  defp pressure(level, %{file: :level, share: n, threshold: t}),
    do: "#{level}: level #{n} at #{t}"

  defp pressure(level, %{file: file, line: line, share: share, threshold: t}),
    do: "#{level}: #{file} #{line} #{percent(share)} over #{percent(t)}"

  defp pressure(level, _reading), do: "#{level}"

  defp percent(x) when is_number(x), do: :erlang.float_to_binary(x * 100.0, decimals: 2) <> "%"

  # One word for a line the wrapper splits on spaces.
  @doc false
  def word(why) when is_atom(why), do: Atom.to_string(why)
  def word(why) when is_tuple(why), do: why |> elem(0) |> word()
  def word(_why), do: "other"
end
