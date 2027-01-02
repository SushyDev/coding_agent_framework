defmodule CodingAgentFramework.Scheduler.Table do
  @moduledoc """
  `leases`: one row per lease the `Scheduler` granted and per request it refused, which the
  `Scheduler` alone writes (`model/tla/Schedule.tla`'s `leases`, durable). The SQL of the grant
  and of the release is here; the order of the queue is `Scheduler.Queue`'s.

  The columns: `request_id` (the requester's, unique among granted rows, so a request asked
  again finds its lease), `outcome` (`granted` or `refused`), `class`, `module`, `account`,
  `units` (each resource's units, as JSON), `holder` (the row of the work the lease admits, as
  `[kind, key]`, whose owner says when its work ended), `asked_at` and `decided_at` (ms), and
  `waited` (ms in the queue). A refused row has `reason` and `retry_at` (ms; nil for a stop's
  `stopping`, F-340) and holds nothing.
  A granted row has `released_at` and `released_by` (`monitor`, `reclaim`, `host_lost` for a
  pool lease whose host passed the bound, F-370, or `holder_gone` for a lease whose owner
  answered unknown past the `Scheduler`'s `unknown_bound`, F-442) once released. A pool lease (F-370) also has
  `host`, the host it was granted on, `needs` (its run's, as JSON) and `lost_at` (ms, once its
  host expired; it holds its room on until it is released), `run`, the name of the run it is a
  grant of, or nil (F-399), and `copy`, the key of the copy its job holds, alone or not, or
  nil (F-400, F-402). Its id is its fence. A lease asked with a history `key` (F-438) keeps
  it, with `estimate` (ms, nil for none) and `short` (true when the estimate was under the
  `short:` option's bound, nil when the request took no kept resource) read at its receipt,
  and `overrun`, set at its release when its time passed its estimate. `unknown_since` (ms, or
  nil; F-442) is the time of the first of an unbroken line of unknown answers its holder's
  owner gave the `Scheduler`, kept in the row so a restart does not start the line again.
  `kept` (F-452) is how many times its request's time was a kept place's, for a request under a
  place key, and `taken_by` the id of the request that took the place this row's ended wait
  kept, written once (`take/3`). `place` (F-607) is the place key of a refused row whose ended
  wait kept its place, nil on every other row: the kept place is this row, so a restart keeps
  it (`place/4`). `end_asked` (F-465) is `"held"` once an operator's hold that
  asked `end` marked the lease: its job is to end, and `Jobs` reads the mark on its lease.
  `in_reserve` (F-676) is true for a landing granted in the units kept for landings
  (`Scheduler.Reserve.kept?/3`), nil on every other row: that grant passed no heavy run, so a
  count of the landing grants in a row skips it. `lent` (F-1101) is true for a heavy run's lease of
  a unit kept for landings (`Scheduler.Reserve.loan/2`), false for another that was estimated for
  one, nil on every other row. It is in the row, so a restart keeps it.

  `host_holds` (F-465, `Pool.tla`'s `held`; F-624): one row per host an operator holds, with its
  `why`, `since` (ms), `end_work` (1 when the hold asked its work to end), `own` (1 when the host's
  own new leases wait too, F-1052; NULL in an older row, read as false) and `held_by`, who asked
  for it, or nil when the caller gave no name or the row is older (F-1022). A row, so a
  restart keeps the hold; the grant reads it in its own transaction (`held_hosts/1`).

  `quiet_lifts` (F-1003, `HostQuiet.tla`'s `lift`): one row per host whose quiet window the operator
  lifted, with `until`, the ms at which that window ends, and `at`, when it was lifted. A row past
  its `until` counts for nothing, and the next hold or release of any host removes it.

  The `id` is the lease's fencing token: `AUTOINCREMENT` never hands an id out twice, so a
  later lease always has a greater id.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db")
      iex> alias CodingAgentFramework.Scheduler.Table
      iex> {:ok, db} = Table.open(path)
      iex> req = %{id: "r1", class: :delegate, module: "app", account: "work",
      ...>   units: %{"seat" => 1}, holder: {"delegate", "ws:1"}, asked_at: 0}
      iex> {:ok, lease} = Table.grant(db, req, %{"seat" => 1}, %{}, 5)
      iex> {lease.id, lease.units}
      {1, %{"seat" => 1}}
      iex> Table.grant(db, %{req | id: "r2"}, %{"seat" => 1}, %{}, 6)
      {:full, "seat"}
      iex> Table.release(db, 1, "monitor", 7)
      :released
      iex> Table.release(db, 1, "reclaim", 8)
      :already
  """

  alias CodingAgentFramework.Store

  @columns ~w(id request_id outcome class module account units holder asked_at decided_at
              waited reason retry_at released_at released_by host needs lost_at run copy key
              estimate short overrun unknown_since kept taken_by end_asked place in_reserve lent)a
  @holds ~w(host why since end_work own held_by)a

  @schema """
  CREATE TABLE IF NOT EXISTS leases (
    id INTEGER PRIMARY KEY AUTOINCREMENT, request_id TEXT NOT NULL, outcome TEXT NOT NULL,
    class TEXT NOT NULL, module TEXT NOT NULL, account TEXT, units TEXT NOT NULL,
    holder TEXT, asked_at INTEGER NOT NULL, decided_at INTEGER NOT NULL, waited INTEGER,
    reason TEXT, retry_at INTEGER, released_at INTEGER, released_by TEXT);
  CREATE UNIQUE INDEX IF NOT EXISTS leases_request ON leases (request_id)
    WHERE outcome = 'granted';
  CREATE INDEX IF NOT EXISTS leases_held ON leases (outcome, released_at);
  CREATE TABLE IF NOT EXISTS host_holds (
    host TEXT PRIMARY KEY, why TEXT NOT NULL, since INTEGER NOT NULL, end_work INTEGER NOT NULL);
  CREATE TABLE IF NOT EXISTS quiet_lifts (
    host TEXT PRIMARY KEY, until INTEGER NOT NULL, at INTEGER NOT NULL);
  """
  # F-668: the lander rows, in the same file (`Scheduler.Landers`).
  @schema @schema <> CodingAgentFramework.Scheduler.Landers.schema()

  # A pool lease's (F-370; its run's name, F-399; its copy's key, F-400), added to a file made
  # before.
  @added [
    "host TEXT",
    "needs TEXT",
    "lost_at INTEGER",
    "run TEXT",
    "copy TEXT",
    "key TEXT",
    "estimate INTEGER",
    "short INTEGER",
    "overrun INTEGER",
    # F-442: the first of an unbroken line of unknown answers about its holder.
    "unknown_since INTEGER",
    # F-452: a place key's count, and the request that took this ended wait's place.
    "kept INTEGER",
    "taken_by TEXT",
    # F-465: why a hold asked this lease's work to end.
    "end_asked TEXT",
    # F-607: the place key an ended wait kept its place under.
    "place TEXT",
    # F-676: a landing granted in the units kept for landings.
    "in_reserve INTEGER",
    # F-1101: a heavy run's lease of a unit kept for landings.
    "lent INTEGER"
  ]

  # F-1022: who asked for a hold.
  @added_to [leases: @added, host_holds: ["held_by TEXT", "own INTEGER"]]

  # A request asked again is looked up by the place it took (F-452), and a new request under a
  # place key by the place its unit kept (F-607). A key's times are read at each serve (F-904).
  @then """
  CREATE INDEX IF NOT EXISTS leases_taken ON leases (taken_by) WHERE taken_by IS NOT NULL;
  CREATE INDEX IF NOT EXISTS leases_place ON leases (module, class, place) WHERE place IS NOT NULL;
  CREATE INDEX IF NOT EXISTS leases_module ON leases (module, decided_at);
  CREATE INDEX IF NOT EXISTS leases_key ON leases (key, id) WHERE key IS NOT NULL;
  CREATE INDEX IF NOT EXISTS leases_ended ON leases (host, released_at) WHERE host IS NOT NULL;
  CREATE INDEX IF NOT EXISTS leases_host ON leases (host, id) WHERE host IS NOT NULL;
  """
  @needs [:os, :host, :whole, :cores, :mem_per_core, :has, :share]

  @type db :: Store.db()

  # How many ended leases the `Tracker`'s whole read keeps (F-917b): `holds/2`'s largest
  # `ended:` and `Scheduler.view/2`'s largest `limit`, until the app says what its panel shows.
  @ended 200

  @doc """
  The table's metadata for `CodingAgentFramework.Reader`'s `Tracker` source: a writer's table,
  read now; topic `scheduler:<host>`, scope `{host, "leases"}`, rows of kind `:leases`. A read
  of every row answers `shown/2`'s rows (F-917b); a read by id answers any row.
  """
  @spec meta() :: map
  def meta do
    %{
      schema: @schema,
      table: "leases",
      reads: nil,
      columns: @columns,
      scope: [],
      topic: "scheduler",
      group: "leases",
      kind: :leases,
      name: nil,
      open: [added: @added_to, then: @then],
      load: &load/1,
      all: fn db, _filter -> shown(db, @ended) end,
      bounded: true
    }
  end

  @doc """
  The leases the `Tracker`'s views take, oldest first (F-917b): every granted lease not yet
  released, whatever its age, and the `ended` newest of the others, released or refused. A
  lease nothing holds any more is named by no open row: a job's lease is released only once
  the job has ended (`Jobs.Work.state/2`). The table keeps every lease, so a read of every row
  grew without end.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "shown.db")
      iex> {:ok, db} = CodingAgentFramework.Scheduler.Table.open(path)
      iex> CodingAgentFramework.Scheduler.Table.shown(db, 200)
      []
  """
  @spec shown(db, pos_integer) :: [map]
  def shown(db, ended) do
    held = Store.select(db, "leases", @columns, "outcome = 'granted' AND released_at IS NULL", [])

    # By the primary key, newest first: the read stops at the `ended`-th row that matches.
    where = "NOT (outcome = 'granted' AND released_at IS NULL) ORDER BY id DESC LIMIT ?1"
    newest = Store.select(db, "leases", @columns, where, [ended])
    Enum.sort_by(held ++ newest, & &1.id)
  end

  @doc "Opens (and creates) the file at `path`, with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema, added: @added_to, then: @then)

  @doc "The granted lease of `request_id`, released or not, or nil."
  @spec lease(db, String.t()) :: map | nil
  def lease(db, request_id),
    do: List.first(select(db, "request_id = ?1 AND outcome = 'granted'", [request_id]))

  @doc "Every granted lease not yet released, oldest first."
  @spec unreleased(db) :: [map]
  def unreleased(db), do: select(db, "outcome = 'granted' AND released_at IS NULL", [])

  @doc """
  The last of `host`'s leases, released or not, for `Pool.Turn` (F-969): `%{id: id, ended: at}`,
  the newest one's id but a landing's, 0 for none, and when the last was released (ms), or nil.
  """
  @spec last_on(db, String.t()) :: %{id: non_neg_integer, ended: integer | nil}
  def last_on(db, host) do
    newest =
      "SELECT id FROM leases WHERE host = ?1 AND class <> 'landing' ORDER BY id DESC LIMIT 1"

    sql = "SELECT COALESCE((#{newest}), 0), MAX(released_at) FROM leases WHERE host = ?1"
    [[id, at]] = Store.query(db, sql, [host])
    %{id: id, ended: at}
  end

  @doc "The last `n` granted leases released, newest first: a view's bounded history."
  @spec released(db, pos_integer) :: [map]
  def released(db, n) do
    where = "outcome = 'granted' AND released_at IS NOT NULL ORDER BY id DESC LIMIT ?1"
    db |> Store.select("leases", @columns, where, [n]) |> Enum.map(&load/1)
  end

  @doc """
  The leases of the file at `path` for a reader outside the tree: `unreleased/1`, then
  `released/2`'s last `ended`, none for 0. Both are read in one snapshot (F-981), so a lease that
  ends between the two is in the answer once, still held. Read one after the other with no
  snapshot, it is in neither or in both. `{:ok, []}` for a file with no leases yet; a file it
  cannot read answers as `Store.snapshot/2`. `between` is called between the two reads, for a
  test that ends a lease there.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "both.db")
      iex> {:ok, _db} = CodingAgentFramework.Scheduler.Table.open(path)
      iex> CodingAgentFramework.Scheduler.Table.held_and_released(path, 20)
      {:ok, []}
  """
  @spec held_and_released(String.t(), non_neg_integer, (-> term)) ::
          {:ok, [map]} | {:refused, {:sqlite, term}}
  def held_and_released(path, ended, between \\ fn -> :ok end) do
    Store.snapshot(path, fn db, tables ->
      if MapSet.member?(tables, "leases") do
        held = unreleased(db)
        between.()
        held ++ if(ended > 0, do: released(db, ended), else: [])
      else
        []
      end
    end)
  end

  @doc """
  The units each resource's unreleased leases hold, as the rows say. For each `{:long, r}` key
  of `capacity` (F-438, `Scheduler.Short`), also the units of `r` the leases not taken as short
  hold under that key: a lease with no estimate's `short` is long. For each `{:not_landing, r}`
  key (F-672, `Scheduler.Reserve`), the units of `r` the leases of every class not in `served`
  hold (F-970, `Reserve.served/1`; landings alone by default), pool grants on this host among
  them. For each `{:long_not_landing, r}` key (F-680), the units of `r` the leases that are
  both hold. A lent lease (F-1101) counts in neither of the two, but under `{:lent, r}`; with no such
  key, as when the option is gone, it counts as any other.
  """
  @spec held(db, map, [atom]) :: %{
          (String.t() | {:long | :not_landing | :long_not_landing | :lent, String.t()}) =>
            non_neg_integer
        }
  def held(db, capacity \\ %{}, served \\ [:landing]),
    do: db |> unreleased() |> units(capacity, served)

  @doc "The same units as `held/3`, of lease rows already read (F-941)."
  @spec units([map], map, [atom]) :: %{term => non_neg_integer}
  def units(leases, capacity, served) do
    shares = for {{share, r}, _} <- capacity, do: {share, r}
    served = Enum.map(served, &to_string/1)

    for lease <- leases,
        {resource, n} <- lease.units,
        key <- [resource | shares(lease, resource, shares, served)],
        reduce: %{} do
      held -> Map.update(held, key, n, &(&1 + n))
    end
  end

  # The shares a lease's units of `resource` count in besides the resource itself.
  defp shares(lease, resource, shares, served) do
    long = lease.short != true
    lent = lease.lent == true and {:lent, resource} in shares
    other = to_string(lease.class) not in served and not lent

    for {share, ^resource} = key <- shares,
        (share == :long and long) or (share == :not_landing and other) or
          (share == :long_not_landing and long and other) or (share == :lent and lent),
        do: key
  end

  @doc """
  The granted leases of history `key`, newest first, at most `n`, whose request was estimated
  (`short` or `lent` set, F-438, F-1101): what `Scheduler.Short.estimate/3` reads. Only real run times: a lease
  still held, or one released by its holder's end as the monitor read it. The reclaimer reads
  an end only after a restart, and `host_lost` reads none, so their times say nothing.
  """
  @spec times(db, String.t() | nil, pos_integer) :: [map]
  def times(_db, nil, _n), do: []

  def times(db, key, n) do
    where =
      "key = ?1 AND outcome = 'granted' AND (short IS NOT NULL OR lent IS NOT NULL) AND " <>
        "(released_at IS NULL OR released_by = 'monitor') ORDER BY id DESC LIMIT ?2"

    db |> Store.select("leases", @columns, where, [key, n]) |> Enum.map(&load/1)
  end

  @doc """
  How long the runs of history `key` took on `host`, the `Scheduler`'s own, in ms, newest
  first, at most `n` (F-904): its local leases and the pool's there, estimated or not, that were
  released by their holder's end as the monitor read it. A row does not say how its run ended,
  so a canceled run's time is among them.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "own.db")
      iex> alias CodingAgentFramework.Scheduler.Table
      iex> {:ok, db} = Table.open(path)
      iex> req = %{id: "r1", class: :heavy, module: "m", units: %{}, asked_at: 0, key: "suite"}
      iex> {:ok, lease} = Table.grant(db, req, %{}, %{}, 5)
      iex> Table.own_times(db, "suite", "ws", 20)
      []
      iex> Table.release(db, lease.id, "monitor", 605)
      iex> Table.own_times(db, "suite", "ws", 20)
      [600]
  """
  @spec own_times(db, String.t(), String.t(), pos_integer) :: [non_neg_integer]
  def own_times(db, key, host, n) do
    sql =
      "SELECT released_at - decided_at FROM leases WHERE key = ?1 AND outcome = 'granted' AND " <>
        "released_by = 'monitor' AND (host IS NULL OR host = ?2) ORDER BY id DESC LIMIT ?3"

    for [ms] <- Store.query(db, sql, [key, host, n]), do: max(ms, 0)
  end

  @doc """
  The landing leases granted on `host` since the last heavy lease, newest first, at most `n`,
  as `{id, decided_at}` (F-675, `Schedule.tla`'s `seen`): the heavy runs' streak, read at the
  `Scheduler`'s start. A lease the pool placed on another host is not `host`'s; a heavy lease
  on any host ends the streak, as the `Scheduler`'s grant does. A landing granted in the units
  kept for landings (`in_reserve`, F-672) passed no heavy run, so it is skipped. A lent lease
  (F-1101) ends no streak.
  """
  @spec landings(db, String.t(), pos_integer) :: [{pos_integer, integer}]
  def landings(db, host, n) do
    sql =
      "SELECT id, decided_at FROM leases WHERE outcome = 'granted' AND class = 'landing' AND " <>
        "in_reserve IS NOT 1 AND " <>
        "(host IS NULL OR host = ?1) AND id > (SELECT COALESCE(MAX(id), 0) FROM leases " <>
        "WHERE outcome = 'granted' AND class = 'heavy' AND lent IS NOT 1) ORDER BY id DESC LIMIT ?2"

    for [id, at] <- Store.query(db, sql, [host, n]), do: {id, at}
  end

  @doc """
  The grant: one immediate transaction that sums the units the unreleased rows hold, and
  inserts the lease only when each resource it needs fits beside them and beside `reserved`
  (the units waiting requests of a higher class need, which they hold). Answers `{:ok, lease}`
  or `{:full, resource}`, the first resource that does not fit. A resource with no capacity
  never fits. The units checked are the request's `check` when it has one (a long run's,
  with `{:long, r}`, F-438, and any but a class in `served`, with `{:not_landing, r}`, F-672,
  F-970), else its `units`; the row keeps its `units`. `served` must be the classes `check` was
  made with (`Reserve.served/1`). `also` gets the new
  lease inside the same transaction: a lander row is marked granted with it (F-671), so a crash
  never leaves a lease its row does not name.
  """
  @spec grant(db, map, map, map, integer, [atom], (map -> term)) ::
          {:ok, map}
          | {:full, String.t() | {:long | :not_landing | :long_not_landing | :lent, String.t()}}
  def grant(
        db,
        request,
        capacity,
        reserved,
        now,
        served \\ [:landing],
        also \\ fn _lease -> :ok end
      ) do
    Store.transaction(db, fn ->
      held = held(db, capacity, served)

      full =
        checked(request)
        |> Enum.sort()
        |> Enum.find(fn {r, n} ->
          Map.get(held, r, 0) + Map.get(reserved, r, 0) + n > Map.get(capacity, r, 0)
        end)

      case full do
        nil ->
          lease = insert(db, request, "granted", now, waited: now - request.asked_at)
          also.(lease)
          {:ok, lease}

        {resource, _} ->
          {:full, resource}
      end
    end)
  end

  @doc """
  A pool request's grant (F-370, `Pool.tla`'s `Grant`): in one immediate transaction, its shared
  units fit as in `grant/5`, then `choose` gets every unreleased lease and the units they hold,
  and answers where to grant, `%{host: name, units: units, holder: holder, needs: needs}`, or nil.
  The lease is written with that host, units and holder (the workstation's own, F-619), the
  `estimate`, `short` and `lent` it was checked by when `choose` gives them (the workstation's, F-747),
  the `needs` as granted, a whole host or the run's share (F-1030), and the request's `run` and
  `copy`. Answers `{:ok, lease}`, or `{:full, resource}` with
  `:pool` when no host was chosen.
  """
  @spec grant_pool(db, map, map, map, integer, [atom], ([map], map -> map | nil)) ::
          {:ok, map} | {:full, String.t() | :pool}
  def grant_pool(db, request, capacity, reserved, now, served, choose) do
    Store.transaction(db, fn ->
      held = held(db, capacity, served)

      full =
        Enum.find(Enum.sort(checked(request)), fn {r, n} ->
          Map.get(held, r, 0) + Map.get(reserved, r, 0) + n > Map.get(capacity, r, 0)
        end)

      place = if full == nil, do: choose.(unreleased(db), held)

      cond do
        full != nil ->
          {:full, elem(full, 0)}

        place == nil ->
          {:full, :pool}

        true ->
          # F-747: a grant on the workstation keeps the estimate it was checked by.
          request =
            Map.merge(
              request,
              Map.take(place, [:units, :holder, :estimate, :short, :lent, :needs])
            )

          own = [run: request[:run], copy: request[:copy]]
          extra = [waited: now - request.asked_at, host: place.host, needs: request.needs]
          {:ok, insert(db, request, "granted", now, extra ++ own)}
      end
    end)
  end

  @doc """
  Marks pool lease `id` lost at `now` (its host expired), once: `:lost` or `:already` (marked
  before, released, or no such lease). It keeps its room until it is released.
  """
  @spec lose(db, integer, integer) :: :lost | :already
  def lose(db, id, now) do
    sql =
      "UPDATE leases SET lost_at = ?2 WHERE id = ?1 AND outcome = 'granted' " <>
        "AND released_at IS NULL AND lost_at IS NULL RETURNING id"

    case Store.query(db, sql, [id, now]) do
      [[^id]] -> :lost
      [] -> :already
    end
  end

  @doc """
  Clears the lost mark of pool lease `id` (F-913: its host has a good beat again): `:cleared`, or
  `:already` for one not marked, released, or not there.
  """
  @spec clear_lost(db, integer) :: :cleared | :already
  def clear_lost(db, id) do
    sql =
      "UPDATE leases SET lost_at = NULL WHERE id = ?1 AND released_at IS NULL " <>
        "AND lost_at IS NOT NULL RETURNING id"

    case Store.query(db, sql, [id]) do
      [[^id]] -> :cleared
      [] -> :already
    end
  end

  @doc """
  Sets unreleased lease `id`'s `unknown_since` to `since` (ms, or nil to end the line of
  unknown answers, F-442): `:ok`, or `:already` when it is released or there is no such lease.
  """
  @spec unknown(db, integer, integer | nil) :: :ok | :already
  def unknown(db, id, since) do
    sql =
      "UPDATE leases SET unknown_since = ?2 WHERE id = ?1 AND outcome = 'granted' " <>
        "AND released_at IS NULL RETURNING id"

    case Store.query(db, sql, [id, since]) do
      [[^id]] -> :ok
      [] -> :already
    end
  end

  @doc """
  Writes that request `request_id` took the place refused row `id`'s ended wait kept (F-452),
  once: `:taken`, or `:already` when that place was taken before or there is no such row.
  """
  @spec take(db, integer, String.t()) :: :taken | :already
  def take(db, id, request_id) do
    sql =
      "UPDATE leases SET taken_by = ?2 WHERE id = ?1 AND outcome = 'refused' " <>
        "AND taken_by IS NULL RETURNING id"

    case Store.query(db, sql, [id, request_id]) do
      [[^id]] -> :taken
      [] -> :already
    end
  end

  @doc """
  The refused row whose kept place request `request_id` took (F-452), or nil: the latest, by
  id, should it ever have taken two.
  """
  @spec taken(db, String.t()) :: map | nil
  def taken(db, request_id), do: List.last(select(db, "taken_by = ?1", [request_id]))

  @doc """
  Whether request `request_id`'s asks ended (F-765): it has a refused row that a stop's drain
  did not write. A requester told `stopping` asks again under the same id; any other refusal
  is the id's last answer, so a place it took passes no later ask's bound.
  """
  @spec ended?(db, String.t()) :: boolean
  def ended?(db, request_id) do
    where = "request_id = ?1 AND outcome = 'refused' AND reason <> 'stopping'"
    select(db, where, [request_id]) != []
  end

  @doc """
  When the latest run of `module` (holder kind `"run"`, `"job"` or `"host_run"`) was over (F-722, F-918): the
  greatest time a lease of one was released or a request of one refused, or nil. A delegate's
  stall and open bounds count only the time after it, so a run is never a stall.
  """
  @spec run_ended(db, String.t()) :: integer | nil
  def run_ended(db, module) do
    sql =
      "SELECT MAX(COALESCE(released_at, decided_at)) FROM leases WHERE module = ?1 " <>
        "AND (outcome = 'refused' OR released_at IS NOT NULL) " <>
        "AND (holder LIKE '[\"run\",%' OR holder LIKE '[\"job\",%' " <>
        "OR holder LIKE '[\"host_run\",%')"

    case Store.query(db, sql, [module]) do
      [[at]] -> at
      [] -> nil
    end
  end

  @doc """
  The latest refused row whose ended wait kept its place under `key` for `module`'s requests of
  `class` (F-607), taken or not, or nil. One key holds one place: a later ended wait's row
  stands for the key, so an earlier one is never taken after it.
  """
  @spec place(db, String.t(), atom, String.t()) :: map | nil
  def place(db, module, class, key) do
    where = "module = ?1 AND class = ?2 AND place = ?3 ORDER BY id DESC LIMIT 1"

    db
    |> Store.select("leases", @columns, where, [module, Atom.to_string(class), key])
    |> Enum.map(&load/1)
    |> List.first()
  end

  @doc """
  Holds `host` (F-465, `Pool.tla`'s `Hold`; F-624): one immediate transaction writes its row
  and, when `end_work`, marks each unreleased lease on it `end_asked = "held"`. Answers
  `{:held, ids}`, the ids marked, or `:already_held` when a row is there, which it leaves as it
  is. The same transaction takes the host's lift away (F-1003). `by` is who asked, or nil.
  `own` is whether the host's own leases wait too (F-1052), nil when the hold does not say. One that
  says another than the row there takes the row's place, `{:changed, row}` with the row before.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "holds.db")
      iex> alias CodingAgentFramework.Scheduler.Table
      iex> {:ok, db} = Table.open(path)
      iex> Table.hold(db, "a", "too hot", 5, {false, nil}, "op")
      {:held, []}
      iex> Table.hold(db, "a", "again", 6, {true, nil}, nil)
      :already_held
      iex> Table.held_hosts(db)
      [%{host: "a", why: "too hot", since: 5, end_work: false, own: false, held_by: "op"}]
      iex> Table.release_hold(db, "a", nil, 7)
      {:released, %{why: "too hot", since: 5, held_by: "op"}}
      iex> Table.release_hold(db, "a", nil, 8)
      :not_held
  """
  @spec hold(db, String.t(), String.t(), integer, {boolean, boolean | nil}, String.t() | nil) ::
          {:held, [integer]} | {:changed, map} | :already_held
  def hold(db, host, why, now, {end_work, own}, by) do
    Store.transaction(db, fn ->
      sql =
        "INSERT INTO host_holds (host, why, since, end_work, held_by, own) " <>
          "VALUES (?1, ?2, ?3, ?4, ?5, ?6) ON CONFLICT (host) DO NOTHING RETURNING host"

      case Store.query(db, sql, [host, why, now, bit(end_work), by, bit(own)]) do
        [] ->
          row = Enum.find(held_hosts(db), &(&1.host == host))

          if own in [nil, row.own] do
            :already_held
          else
            sql =
              "UPDATE host_holds SET why = ?2, since = ?3, held_by = ?4, own = ?5 WHERE host = ?1"

            Store.query(db, sql, [host, why, now, by, bit(own)])
            {:changed, row}
          end

        [[^host]] ->
          unlift(db, host, now)
          {:held, if(end_work, do: end_asked(db, host), else: [])}
      end
    end)
  end

  defp bit(true), do: 1
  defp bit(_not_true), do: 0

  defp end_asked(db, host) do
    sql =
      "UPDATE leases SET end_asked = 'held' WHERE host = ?1 AND outcome = 'granted' " <>
        "AND released_at IS NULL RETURNING id"

    db |> Store.query(sql, [host]) |> Enum.map(fn [id] -> id end) |> Enum.sort()
  end

  @doc """
  How many granted leases on pool host `host` are not yet released (F-716): a held host with
  none is drained.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "open.db")
      iex> {:ok, db} = CodingAgentFramework.Scheduler.Table.open(path)
      iex> CodingAgentFramework.Scheduler.Table.open_on(db, "a")
      0
  """
  @spec open_on(db, String.t()) :: non_neg_integer
  def open_on(db, host) do
    sql =
      "SELECT count(*) FROM leases WHERE host = ?1 AND outcome = 'granted' " <>
        "AND released_at IS NULL"

    [[n]] = Store.query(db, sql, [host])
    n
  end

  @doc """
  Takes `host`'s hold row away: `{:released, hold}` with the row's `why`, `since` and `held_by`, or
  `:not_held` when there was none. With `until`, the ms at which the quiet window it is in
  ends, the same transaction lifts that window (F-1003,
  `HostQuiet.tla`'s `Release`); nil lifts nothing.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "lifts.db")
      iex> alias CodingAgentFramework.Scheduler.Table
      iex> {:ok, db} = Table.open(path)
      iex> Table.release_hold(db, "a", 100, 5)
      :not_held
      iex> Table.lifts(db, 99)
      [%{host: "a", until: 100, at: 5}]
      iex> Table.lifts(db, 100)
      []
      iex> Table.release_hold(db, "b", 200, 100)
      iex> Table.lifts(db, 0)
      [%{host: "b", until: 200, at: 100}]
  """
  @spec release_hold(db, String.t(), integer | nil, integer) ::
          {:released, %{why: String.t(), since: integer, held_by: String.t() | nil}} | :not_held
  def release_hold(db, host, until, now) do
    Store.transaction(db, fn ->
      unlift(db, host, now)

      if until,
        do: Store.query(db, "INSERT INTO quiet_lifts VALUES (?1, ?2, ?3)", [host, until, now])

      sql = "DELETE FROM host_holds WHERE host = ?1 RETURNING why, since, held_by"

      case Store.query(db, sql, [host]) do
        [[why, since, by]] -> {:released, %{why: why, since: since, held_by: by}}
        [] -> :not_held
      end
    end)
  end

  @doc "Takes the lift of `host`'s quiet window away (F-1003), and every lift that has ended."
  @spec unlift(db, String.t(), integer) :: :ok
  def unlift(db, host, now) do
    Store.query(db, "DELETE FROM quiet_lifts WHERE host = ?1 OR until <= ?2", [host, now])
    :ok
  end

  @doc "Every lift of a quiet window that counts at `now` (F-1003), by host: `%{host, until, at}`."
  @spec lifts(db, integer) :: [%{host: String.t(), until: integer, at: integer}]
  def lifts(db, now),
    do: Store.select(db, "quiet_lifts", ~w(host until at)a, "until > ?1 ORDER BY host", [now])

  @doc "Every hold row, by host: `%{host, why, since, end_work, own, held_by}`."
  @spec held_hosts(db) :: [
          %{
            host: String.t(),
            why: String.t(),
            since: integer,
            end_work: boolean,
            own: boolean,
            held_by: String.t() | nil
          }
        ]
  def held_hosts(db) do
    db
    |> Store.select("host_holds", @holds, "1 = 1 ORDER BY host", [])
    |> Enum.map(&%{&1 | end_work: &1.end_work == 1, own: &1.own == 1})
  end

  @doc """
  Records `request`'s refusal: it holds nothing. Answers the row. `place`, a place key, says
  its ended wait kept its place under that key (F-607).
  """
  @spec refuse(db, map, term, integer | nil, integer, String.t() | nil) :: map
  def refuse(db, request, reason, retry_at, now, place \\ nil),
    do: insert(db, request, "refused", now, reason: reason, retry_at: retry_at, place: place)

  @doc """
  The release, a compare-and-set on the lease id: `:released` when this call released it,
  `:already` when it was released before (or there is no such lease). The monitor and the
  reclaimer both release this way, so exactly one succeeds. A lease with an estimate (F-438)
  whose time passed it records by how much, `overrun` (ms); it was never ended for it.
  """
  @spec release(db, integer, String.t(), integer) :: :released | :already
  def release(db, id, by, now) do
    sql =
      "UPDATE leases SET released_at = ?2, released_by = ?3, overrun = CASE WHEN " <>
        "estimate IS NOT NULL AND ?2 - decided_at > estimate THEN ?2 - decided_at - estimate END " <>
        "WHERE id = ?1 AND outcome = 'granted' AND released_at IS NULL RETURNING id"

    case Store.query(db, sql, [id, now, by]) do
      [[^id]] -> :released
      [] -> :already
    end
  end

  @doc """
  How many rows this connection has written since it opened, any table's (F-941). A check that
  finds another number than at its start wrote something itself, and reads again.
  """
  @spec writes(db) :: non_neg_integer
  def writes(db) do
    [[n]] = Store.query(db, "SELECT total_changes()", [])
    n
  end

  @doc "Every row, granted and refused, oldest first."
  @spec all(db) :: [map]
  def all(db), do: select(db, "1 = 1", [])

  @doc "Row `id`, or nil."
  @spec get(db, integer) :: map | nil
  def get(db, id), do: List.first(select(db, "id = ?1", [id]))

  defp insert(db, request, outcome, now, extra) do
    fields =
      [
        request_id: request.id,
        outcome: outcome,
        class: Atom.to_string(request.class),
        module: request.module,
        account: request[:account],
        units: Store.text(request.units),
        holder: holder(request[:holder]),
        asked_at: request.asked_at,
        decided_at: now,
        # F-438: the history key, the estimate read at the receipt, and whether it was short.
        key: request[:key],
        estimate: request[:estimate],
        short: flag(request[:short]),
        # F-452: a place key's count.
        kept: request[:kept],
        # F-676: granted in the units kept for landings, so it passed no heavy run.
        in_reserve: flag(request[:in_reserve]),
        # F-1101: a unit kept for landings, lent.
        lent: flag(request[:lent])
      ] ++ Enum.map(extra, fn {k, v} -> {k, Store.text(v)} end)

    [[id]] = Store.insert(db, "leases", fields, "RETURNING id")
    get(db, id)
  end

  defp checked(request), do: Map.get(request, :check, request.units)

  defp flag(nil), do: nil
  defp flag(short), do: if(short, do: 1, else: 0)

  defp holder(nil), do: nil
  defp holder({kind, key}), do: Store.text([kind, key])

  defp select(db, where, args),
    do: db |> Store.select("leases", @columns, where <> " ORDER BY id", args) |> Enum.map(&load/1)

  # The stored JSON back to terms: units as a map, the holder as `{kind, key}`, a pool lease's
  # needs with `Pool.Place`'s keys.
  defp load(row) do
    units = with u when is_binary(u) <- row.units, {:ok, m} <- JSON.decode(u), do: m

    holder =
      with h when is_binary(h) <- row.holder,
           {:ok, [kind, key]} <- JSON.decode(h),
           do: {kind, key},
           else: (_ -> nil)

    needs =
      with n when is_binary(n) <- row.needs,
           {:ok, %{} = m} <- JSON.decode(n),
           do: @needs |> Map.new(&{&1, m[Atom.to_string(&1)]}) |> Map.update!(:share, &share/1),
           else: (_ -> nil)

    short = if is_integer(row.short), do: row.short == 1
    in_reserve = if is_integer(row.in_reserve), do: row.in_reserve == 1
    lent = if is_integer(row.lent), do: row.lent == 1
    row = %{row | units: units, holder: holder, needs: needs}
    %{row | short: short, in_reserve: in_reserve, lent: lent}
  end

  # A row written before F-1030 names no share.
  defp share(%{"cores" => cores, "mem_per_core" => mem}), do: %{cores: cores, mem_per_core: mem}
  defp share(_none), do: nil
end
