defmodule CodingAgentFramework.Hosts do
  @moduledoc """
  Keeps what the framework knows of each remote host, and finds a host's programs when work is
  placed there (`docs/design.md`, "Hosts"; `model/tla/Host.tla`; F-280).

  The app declares each host by how it is reached and its framework directory. Nothing is
  found at the tree's start, so a host that is asleep or off the network then delays nothing.
  Each placement of new work on a host (`reach/4` with `:place`) finds its programs over ssh
  with `CodingAgentFramework.Programs.find/3`, bounded by the placement's timeout, and keeps
  the answer:

    * every program `needs/1` names, and an rsync new enough for a copy: the host is `ready`,
      and the answer is the host as `CodingAgentFramework.Copies.Held` reads it;
    * a program missing: `{:refused, {:no_program, host, names}}`, naming every one;
    * an rsync too old: `{:refused, {:old_rsync, host, version}}`, `version` the first line of
      its `--version`;
    * the host lacks its `locale` (`CodingAgentFramework.Host`): `{:refused, {:no_locale, host,
      locale, charmap}}`, `charmap` what its `locale charmap` printed in that locale (F-332),
      never a run in the `C` locale;
    * no answer within the bound: `{:refused, {:host_away, host}}`.

  **A pool host reached as `caf`** (`declare/1`) runs the host module, which publishes its
  programs and locale under `/etc/caf-host` (F-375): each placement there reads the two files in
  one ssh instead of finding the programs. `programs` holds `find/3`'s lines (its kernel and
  each program's path in caf's profile, `CodingAgentFramework.Programs.read/3`), and `locale`
  one line, the UTF-8 locale caf's programs run in. The module refuses an rsync older than the
  copy needs, so no version is asked. Besides the answers above, such a host answers:

    * a file missing: `{:refused, {:no_facts, host, files}}`, `files` naming each of
      `:programs` and `:locale` it lacks; it is never found as a fallback;
    * a published locale that is not its entry's: `{:refused, {:other_locale, host, locale,
      published}}`.

  **A host for a node** (F-891): a pool host reached as `caf` whose entry names a `node`. A
  node needs a git of 2.43 or later and the netcat of the module's profile (LibreSSL's), so such
  a host also answers:

    * a git too old: `{:refused, {:old_git, host, version}}`, `version` what `git --version`
      printed;
    * another netcat at the published path: `{:refused, {:other_netcat, host, path}}`;
    * no profile there: `{:refused, {:no_facts, host, [:profile]}}`;
    * no whole answer to this check: `{:unknown, {:node_check, host}}`. Nothing is kept from it.

  Both programs change only with the published profile. So the check runs once for each profile,
  known by its path in the store, which the read of the files prints too: one more ssh on the
  first placement, and none until the profile changes. Its answer is kept, a refusal too.

  **An awake host** (F-663): an entry with `awake: true` keeps its macOS host from sleeping
  while caf's work runs there. Its host is `awake` (`CodingAgentFramework.Host.awake_argv/3`),
  so each held program and each host side of a copy's sync or setup step runs beside
  `caffeinate -i -s -w <pid>`, and its programs include `caffeinate`. A host that lacks it is
  refused `{:refused, {:no_program, host, [:caffeinate]}}` at the placement, like any missing
  program; nothing runs there without it. An entry without `awake` runs as before.

  A host that was away or lacking is found again on its next placement, so it joins once it
  answers with every program, with no restart. A placement on a ready host finds it again too,
  since only a find tells that the host still answers: that is one ssh per placement, and one
  more for the rsync's version when the host has not been found ready with that rsync.

  A read of work already placed (`:reach`) takes the programs kept while the host is ready,
  so it costs no ssh. A host not ready is found again at most once each `:retry` ms (30 s by
  default) for such reads, which run in a part's own process on its interval; between, the
  read answers `{:unknown, {:host_away, host}}` or the kept refusal.

  Each find runs in the caller's process, so one host's find never waits on another's.

  **A pool host's beat** (F-368, `model/tla/Pool.tla`). An entry with `pool: true` is a pool
  host: its `CodingAgentFramework.Hosts.Beat`, a process the tree starts beside this part,
  reads it on the pool's interval and hands what it read to `beat/3`, which judges it
  (`Hosts.Measure.judge/2`, a host behind the expected revision vetoed `:revision`) and writes
  its row of `host_beats` (`Hosts.Beats`) in `<dir>/beats.db`. `states/2` answers each pool
  host's latest beat, whether it is late or expired at that time, and whether its revision is
  the expected one. The `Scheduler` grants its pool requests from these rows, read on a
  connection of its own (F-370). An entry without `pool: true` has no beat and no row, and a part with no pool host
  opens no file.

      {:ok, hosts} = Hosts.start_link(hosts: %{"mac" => %{host: mac, dir: "/Users/me/caf"}})
      Hosts.reach(hosts, "mac", :place, 5_000)
      #=> {:ok, %{programs: programs, dir: "/Users/me/caf", env: [], ssh_env: [],
      #=>   copies: %{max: 100, floor: 21_474_836_480}}}
  """

  use GenServer

  alias CodingAgentFramework.Store.Skip
  alias CodingAgentFramework.{Host, Hosts.Beats, Hosts.Measure, Programs, Shell}

  @call 5_000
  @retry 30_000
  # What a job, a service and a copy run on a host: the copy's sync (`rsync` and `git` under
  # `flock`, `mkdir`, `sh`), the hold (`dtach`, `env`, `rm`), the records (`ps`, `kill`, `sleep`),
  # the logs (`tail`, `head`, `wc`), a service's port wait (`nc`), the check of the host's
  # locale (`locale`), and the write of its git config (`head`, `mv`; F-358).
  @needs [:sh, :mkdir, :rm, :flock, :rsync, :git, :dtach, :env, :ps, :kill, :sleep, :tail, :head] ++
           [:wc, :nc, :locale, :mv]
  # The pool's beat (F-368): placeholders until they are measured on a pool host, but the revision,
  # which the app gives. The cpu and memory bounds are `some avg60` percentages; the level is
  # macOS's memory pressure level at which a host is vetoed (4, critical). `lost` is how long a
  # host stays expired before the `Scheduler` releases its leases (F-370).
  @pool %{
    interval: 15_000,
    timeout: 10_000,
    expiry: 60_000,
    cpu: 50.0,
    memory: 10.0,
    level: 4,
    lost: 3_600_000,
    whole_after: 1_800_000
  }

  # The directory the host module publishes its files in (F-367, F-375).
  @facts "/etc/caf-host"
  # Reads each named file there with the shell's builtins alone, so no program is needed before
  # the programs are known: a line `<tag>\t<line>` for each of its lines, or `missing\t<tag>`. An
  # argument past the pairs is a directory, whose path with no link in it is the line `profile`.
  @read_facts ~S"""
  while [ $# -gt 1 ]; do
    tag=$1 file=$2; shift 2
    if [ -r "$file" ]; then
      while IFS= read -r line || [ -n "$line" ]; do printf '%s\t%s\n' "$tag" "$line"; done < "$file"
    else
      printf 'missing\t%s\n' "$tag"
    fi
  done
  if [ $# -gt 0 ] && cd -P -- "$1" 2>/dev/null; then printf 'profile\t%s\n' "$(pwd -P)"; fi
  """

  # What a node's git and netcat say they are: git's one line, then nc's usage, whose exit status
  # differs between netcats. A git that fails ends it, which is no answer.
  @node_programs ~S"""
  git=$("$1" --version) || exit 1
  printf '%s\n' "$git"
  nc=$("$2" -h 2>&1)
  printf '%s\n' "$nc"
  """
  # `show-ref --exists`, which a node's git commands use, came in git 2.43.
  @git {2, 43}
  # Only LibreSSL's netcat takes a certificate with `-C`: OpenBSD's own reads `-C` as CRLF.
  @netcat "-C certfile"

  # The file the host module writes for a pool host's PostgreSQL server (F-372): its socket's
  # directory, its port and its psql.
  @postgres "/etc/caf-host/postgres"

  # `--modify-window=-1`, the copy's comparison of times to the nanosecond, came in rsync
  # 3.1.3; its protocol is 31.
  @rsync {3, 1, 3}

  # A host's copies (F-667): eviction keeps at most `copies_max` of them, and at least
  # `copies_floor` bytes free in its directory, unless its entry names its own.
  @copies_max 100
  @copies_floor 20 * 1024 * 1024 * 1024

  @type mode :: :place | :reach
  @type entry :: %{
          optional(:postgres) => String.t(),
          programs: Programs.t(),
          dir: String.t(),
          env: [{String.t(), String.t()}],
          ssh_env: [{String.t(), String.t()}],
          copies: %{max: pos_integer, floor: non_neg_integer}
        }

  @doc """
  The programs work needs on `host`: one list for every kind of work, with `systemd_run` and
  `systemctl` on a host whose `scope` is `:systemd_user`, and `caffeinate` on an `awake` host
  (F-663).

      iex> host = CodingAgentFramework.Host.ssh("mac", "/bin/ssh", "mac", "/bin/kill")
      iex> :dtach in CodingAgentFramework.Hosts.needs(host)
      true
      iex> {:caffeinate in CodingAgentFramework.Hosts.needs(host),
      ...>  :caffeinate in CodingAgentFramework.Hosts.needs(%{host | awake: true})}
      {false, true}
  """
  @spec needs(Host.t()) :: [Programs.name()]
  def needs(%Host{} = host), do: @needs ++ scoped(host) ++ Host.awake_needs(host)

  defp scoped(%Host{scope: :systemd_user}), do: [:systemd_run, :systemctl]
  defp scoped(%Host{}), do: []

  @doc """
  Starts the part. Options: `:hosts`, each host's name to `%{host: host, dir: dir}`, `host`
  reached over ssh (`CodingAgentFramework.Host.ssh/5`) and `dir` its framework directory, and
  optionally `env`, the environment every program held there runs in before its own, and
  `ssh_env`, the environment a forward's ssh runs in, `postgres`, the file that names its
  PostgreSQL server (a pool host's is `/etc/caf-host/postgres` unless it names one; F-387), and
  `pool: true` for a pool host, which is reached as `caf` unless it names a user (`declare/1`),
  `node: %{home: dir, cap: n}` for a pool host a node is to run on, with at most `n` agents, or none
  without `cap` (F-891; see the module doc),
  `awake: true` for a host kept awake while work runs there (F-663; a boolean, `false` when
  left out, and any other value stops the start with `{:refused, {:awake, name}}`), and
  `copies_max` and `copies_floor`, the bounds eviction keeps its copies within (`copies/1`);
  `:retry` (ms); `:facts`, the absolute directory on a pool host reached as `caf` its programs and
  locale are read from (`/etc/caf-host` unless given; a test names a stand-in). With a pool
  host: `:dir`, a directory of this machine of the part's own, and
  `:pool`, the beat's bounds (`pool/1`). A pool host without a valid `:pool` or `:dir` stops
  the start with the refusal, and so do copy bounds out of shape (`{:copies, name, key}`).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The host `name` as work reads it, or why new work cannot go there. `:place` always finds the
  host's programs, bounded by `timeout`; `:reach` takes the ones kept (see the module doc).
  """
  @spec reach(GenServer.server(), String.t(), mode, pos_integer) ::
          {:ok, entry} | {:refused, term} | {:unknown, term}
  def reach(hosts, name, mode, timeout) when mode in [:place, :reach] do
    with {:ok, %{kept: kept} = got} <- call(hosts, {:get, name}) do
      case {mode, kept} do
        {:reach, %{state: :ready, entry: entry}} -> {:ok, entry}
        {:reach, %{due: false} = kept} -> from_kept(name, kept)
        _ -> find(hosts, name, got, timeout)
      end
    end
  end

  @doc """
  Whether new work may be sent to host `name`, from what is kept alone, with no ssh (F-304):
  `{:ok, state}` (`:unknown` or `:ready`) when a placement there is worth a find, or the kept
  refusal (`{:refused, {:host_away, name}}`, `{:refused, {:no_program, name, names}}`, …) while
  the host is held away or lacking. A held host whose `:retry` is due reads `{:ok, :unknown}`,
  so the next placement finds it again and it joins. `{:refused, {:no_host, name}}` for a host
  not declared; `{:unknown, reason}` when the part does not answer.
  """
  @spec held(GenServer.server(), String.t()) ::
          {:ok, :unknown | :ready} | {:refused, term} | {:unknown, term}
  def held(hosts, name) do
    with {:ok, %{kept: kept}} <- call(hosts, {:get, name}) do
      case kept do
        %{state: :ready} -> {:ok, :ready}
        %{due: false, answer: {:refused, _} = refused} -> refused
        _ -> {:ok, :unknown}
      end
    end
  end

  @doc """
  The pool's beat with `opts` over the defaults, checked whole: `{:ok, pool}` or `{:refused,
  {:pool, key}}` for the first key out of shape. `revision` is required: the flake revision every
  pool host should run, a string, or a list of at least one, of which each host runs any (F-956),
  so hosts can be rebuilt one after the other; `interval` (ms between beats), `timeout` (the bound of
  one beat's shell run) and `expiry` (ms from a beat to its host's expiry, longer than the
  interval and the timeout together) and `lost` (ms a host stays expired before the
  `Scheduler` releases its leases `host_lost`, one hour by default, longer than any job's
  timeout should be; F-370) and `whole_after` (ms a whole run waits before a host is kept for
  it, 30 minutes by default; F-969) are positive integers; `cpu` and `memory` (Linux's `some
  avg60` bounds, percent) are numbers; `level` (macOS's memory pressure level that vetoes) is
  2 or 4.

      iex> {:ok, pool} = CodingAgentFramework.Hosts.pool(%{revision: "abc"})
      iex> {pool.interval, pool.expiry, pool.level}
      {15000, 60000, 4}
      iex> CodingAgentFramework.Hosts.pool(%{revision: "abc", interval: 50_000})
      {:refused, {:pool, :expiry}}
      iex> {pool.whole_after, CodingAgentFramework.Hosts.pool(%{revision: "abc", whole_after: 0})}
      {1800000, {:refused, {:pool, :whole_after}}}
      iex> CodingAgentFramework.Hosts.pool(%{})
      {:refused, {:pool, :revision}}
      iex> {:ok, pool} = CodingAgentFramework.Hosts.pool(%{revision: ["abc", "def"]})
      iex> pool.revision
      ["abc", "def"]
  """
  @spec pool(map | keyword | nil) :: {:ok, map} | {:refused, {:pool, atom}}
  def pool(opts) when is_map(opts) or is_list(opts) do
    p = Map.merge(@pool, Map.new(opts))
    ms? = &(is_integer(&1) and &1 > 0)

    cond do
      (bad = Enum.find(Map.keys(p), &(&1 not in [:revision | Map.keys(@pool)]))) != nil ->
        {:refused, {:pool, bad}}

      not revision?(p[:revision]) ->
        {:refused, {:pool, :revision}}

      (bad = Enum.find([:interval, :timeout, :expiry, :lost, :whole_after], &(not ms?.(p[&1])))) !=
          nil ->
        {:refused, {:pool, bad}}

      p.expiry <= p.interval + p.timeout ->
        {:refused, {:pool, :expiry}}

      (bad = Enum.find([:cpu, :memory], &(not (is_number(p[&1]) and p[&1] >= 0)))) != nil ->
        {:refused, {:pool, bad}}

      p.level not in [2, 4] ->
        {:refused, {:pool, :level}}

      true ->
        {:ok, p}
    end
  end

  def pool(_opts), do: {:refused, {:pool, :revision}}

  defp revision?([_ | _] = all), do: Enum.all?(all, &(is_binary(&1) and &1 != ""))
  defp revision?(one), do: is_binary(one) and one != ""

  @doc """
  The entry `decl` as the part reaches its host (F-380). A pool host (`pool: true`) runs the
  host module, so an entry whose ssh destination names no user reaches it as `caf`
  (`CodingAgentFramework.Host.as_caf/1`). An entry reached as `caf` runs with `PATH` set to
  caf's profile, before the rest of its `env`, unless its `env` names a `PATH`. Any other
  entry stays as it is: one that names its own user, and a host without `pool: true`. An entry
  with `awake: true` makes its host `awake` (F-663).

      iex> alias CodingAgentFramework.{Host, Hosts}
      iex> host = Host.ssh("box", "/run/bin/ssh", "box", "/run/bin/kill")
      iex> decl = Hosts.declare(%{host: host, dir: "/var/lib/caf/caf", pool: true})
      iex> {decl.host.reach, decl.env}
      {{:ssh, "/run/bin/ssh", "caf@box"}, [{"PATH", "/etc/profiles/per-user/caf/bin"}]}
      iex> Hosts.declare(%{host: host, dir: "/srv/caf"}).host.reach
      {:ssh, "/run/bin/ssh", "box"}
      iex> {Hosts.declare(%{host: host, dir: "/srv/caf"}).host.awake,
      ...>  Hosts.declare(%{host: host, dir: "/srv/caf", awake: true}).host.awake}
      {false, true}
  """
  @spec declare(map) :: map
  def declare(%{awake: true, host: %Host{awake: false} = host} = decl),
    do: declare(%{decl | host: %{host | awake: true}})

  def declare(%{pool: true, host: host} = decl) do
    decl = %{decl | host: Host.as_caf(host)}
    env = Map.get(decl, :env, [])

    if Host.caf?(decl.host) and not List.keymember?(env, "PATH", 0),
      do: Map.put(decl, :env, [{"PATH", Host.caf_path()} | env]),
      else: decl
  end

  def declare(decl), do: decl

  @doc """
  The bounds eviction keeps the entry `decl`'s copies within (F-667, `Copies.evict/4`): `max`,
  its `copies_max`, the most copies the host keeps (100 unless given), and `floor`, its
  `copies_floor`, the fewest bytes free in its directory (20 GiB unless given). A new copy's
  run evicts the oldest copies while either is passed. `{:refused, key}` for a key out of
  shape: `copies_max` a positive integer, `copies_floor` a non-negative one.

      iex> CodingAgentFramework.Hosts.copies(%{})
      {:ok, %{max: 100, floor: 21_474_836_480}}
      iex> CodingAgentFramework.Hosts.copies(%{copies_max: 30, copies_floor: 0})
      {:ok, %{max: 30, floor: 0}}
      iex> CodingAgentFramework.Hosts.copies(%{copies_max: 0})
      {:refused, :copies_max}
  """
  @spec copies(map) :: {:ok, %{max: pos_integer, floor: non_neg_integer}} | {:refused, atom}
  def copies(decl) do
    max = Map.get(decl, :copies_max, @copies_max)
    floor = Map.get(decl, :copies_floor, @copies_floor)

    cond do
      not (is_integer(max) and max > 0) -> {:refused, :copies_max}
      not (is_integer(floor) and floor >= 0) -> {:refused, :copies_floor}
      true -> {:ok, %{max: max, floor: floor}}
    end
  end

  @doc """
  The pool hosts among `decls`(the entries `start_link/1` takes): each one with `pool: true`,
  by name. The tree starts one `Hosts.Beat` for each.

      iex> CodingAgentFramework.Hosts.pool_hosts(%{"a" => %{pool: true}, "b" => %{}})
      ["a"]
  """
  @spec pool_hosts(map) :: [String.t()]
  def pool_hosts(decls), do: for({name, %{pool: true}} <- decls, do: name) |> Enum.sort()

  @doc """
  The labels each pool host among `decls` declares in its `has:` (F-613), by name: what a run's
  `needs: %{has: [...]}` is matched against at the pool's grant. A pool host with no `has:`
  declares none.

      iex> CodingAgentFramework.Hosts.pool_has(%{"a" => %{pool: true, has: ["browser"]},
      ...>   "b" => %{pool: true}, "c" => %{}})
      %{"a" => ["browser"], "b" => []}
  """
  @spec pool_has(map) :: %{String.t() => [String.t()]}
  def pool_has(decls),
    do: for({name, %{pool: true} = decl} <- decls, into: %{}, do: {name, Map.get(decl, :has, [])})

  @doc """
  The most runs each pool host among `decls` holds at once, its `runs:` (F-820), by name: the
  pool's grant takes no run there while that many of its leases are unreleased. A pool host
  with no `runs:` is left out, and has no limit.

      iex> CodingAgentFramework.Hosts.pool_runs(%{"a" => %{pool: true, runs: 4},
      ...>   "b" => %{pool: true}, "c" => %{runs: 2}})
      %{"a" => 4}
  """
  @spec pool_runs(map) :: %{String.t() => pos_integer}
  def pool_runs(decls),
    do: for({name, %{pool: true, runs: runs}} <- decls, into: %{}, do: {name, runs})

  @doc """
  The quiet windows each pool host among `decls` declares in its `quiet:` (F-621), by name: the
  spans of local time in which the pool's grant passes it over (`Pool.Quiet`'s shape). A pool
  host with no `quiet:` is left out.

      iex> night = %{from: "00:00", to: "08:30", tz: "Etc/UTC"}
      iex> CodingAgentFramework.Hosts.pool_quiet(%{"a" => %{pool: true, quiet: [night]},
      ...>   "b" => %{pool: true}, "c" => %{quiet: [night]}})
      %{"a" => [%{from: "00:00", to: "08:30", tz: "Etc/UTC"}]}
  """
  @spec pool_quiet(map) :: %{String.t() => [map]}
  def pool_quiet(decls),
    do: for({name, %{pool: true, quiet: quiet}} <- decls, into: %{}, do: {name, quiet})

  @doc """
  What pool host `name`'s beat runs with: `{:ok, %{host: host, path: path, interval: ms,
  timeout: ms}}`, `path` the `PATH` its entry's `env` names or nil; `{:refused, {:not_pool,
  name}}` for a host without `pool: true`, `{:refused, {:no_host, name}}` for one not declared.
  """
  @spec beat_of(GenServer.server(), String.t()) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def beat_of(hosts, name), do: call(hosts, {:beat_of, name})

  @doc """
  Writes pool host `name`'s beat: `measured` (`Hosts.Measure.parse/1`'s), judged against the
  pool's bounds, with `beat_at` now and its `late_at` and `expires_at`. Answers `{:ok, row}`,
  the row as `Hosts.Beats` reads it.
  """
  @spec beat(GenServer.server(), String.t(), Measure.measured()) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def beat(hosts, name, measured), do: call(hosts, {:beat, name, measured})

  @doc """
  What is kept of each host: its state (`:unknown`, `:ready`, `:away` or `:lacking`), the
  answer a placement gave, and when, for a view or a test. A pool host's also has `pool`, its
  beat at `now` (wall-clock ms):

      %{beat: row | nil, state: :none | :fresh | :late | :expired, late: boolean,
        expired: boolean, revision: :expected | :behind | nil}

  `row` is its `host_beats` row (nil before its first beat, `state` `:none`); `late` once a
  beat period and its bound passed without a beat, `expired` once the expiry passed (`late`
  stays true), as `Pool.tla`'s `age` and `hs` say; `revision` whether its last beat read a
  revision the pool expects.
  """
  @spec states(GenServer.server(), integer) :: %{String.t() => map} | {:unknown, term}
  def states(hosts, now \\ System.os_time(:millisecond)), do: call(hosts, {:states, now})

  # The programs are looked up on the PATH the entry's `env` gives them, when it names one, since
  # that is the PATH they run with there (F-291); ssh's own PATH can lack it (a Mac's Homebrew).
  defp find_opts(decl, timeout) do
    case List.keyfind(Map.get(decl, :env, []), "PATH", 0) do
      {"PATH", path} -> [timeout: timeout, path: path]
      nil -> [timeout: timeout]
    end
  end

  defp from_kept(name, %{state: :away}), do: {:unknown, {:host_away, name}}
  defp from_kept(_name, %{answer: answer}), do: answer

  defp find(hosts, name, %{decl: decl} = got, timeout) do
    begun = mono()

    answer =
      if Map.get(decl, :pool) == true and Host.caf?(decl.host),
        do: read_facts(hosts, name, got, timeout),
        else: probe(name, decl, got.kept, timeout)

    # A check with no answer says nothing of the host, so what was kept stays.
    if not match?({:unknown, _}, answer),
      do: GenServer.cast(hosts, {:found, name, begun, answer})

    answer
  end

  defp probe(name, decl, kept, timeout) do
    case Programs.find(decl.host, needs(decl.host), find_opts(decl, timeout)) do
      {:ok, %{charmap: "UTF-8"} = programs} -> rsync(name, programs, decl, kept, timeout)
      {:ok, %{charmap: charmap}} -> {:refused, {:no_locale, name, decl.host.locale, charmap}}
      {:refused, {:not_found, missing}} -> {:refused, {:no_program, name, missing}}
      _no_answer -> {:refused, {:host_away, name}}
    end
  end

  # F-375: a caf pool host's programs and locale, from the files its module publishes, in one
  # ssh. The module's own check refuses an old rsync, so its version is not asked.
  defp read_facts(hosts, name, %{decl: decl, facts: facts} = got, timeout) do
    node? = is_map_key(decl, :node)
    files = ["programs", Path.join(facts, "programs"), "locale", Path.join(facts, "locale")]
    files = if node?, do: files ++ [Host.caf_path()], else: files

    with {:ok, %{status: 0, output: out}} <-
           Shell.run(decl.host, "/bin/sh", ["-c", @read_facts, "sh" | files], timeout: timeout),
         lines = facts_lines(out),
         locales = for({"locale", l} <- lines, l != "", do: l),
         [] <- missing_facts(lines, locales),
         [locale | _] = locales,
         true <- locale == decl.host.locale || {:other_locale, locale},
         text = Enum.map_join(for({"programs", l} <- lines, do: l), &(&1 <> "\n")),
         {:ok, programs} <- Programs.read(decl.host, text, needs(decl.host)),
         profile = for({"profile", l} <- lines, do: l),
         :ok <-
           if(node?, do: node(hosts, name, got.checked, profile, programs, timeout), else: :ok) do
      {:ok, entry(decl, %{programs | charmap: "UTF-8"})}
    else
      {:node, answer} -> answer
      [_ | _] = missing -> {:refused, {:no_facts, name, missing}}
      {:other_locale, locale} -> {:refused, {:other_locale, name, decl.host.locale, locale}}
      {:refused, {:not_found, missing}} -> {:refused, {:no_program, name, missing}}
      _no_answer -> {:refused, {:host_away, name}}
    end
  end

  # F-891: whether a node can run on the host, asked once for each profile it publishes.
  defp node(_hosts, name, _checked, [], _programs, _timeout),
    do: {:node, {:refused, {:no_facts, name, [:profile]}}}

  defp node(_hosts, _name, {profile, answer}, [profile], _programs, _timeout), do: answer

  defp node(hosts, name, _checked, [profile], %{paths: paths} = programs, timeout) do
    argv = ["-c", @node_programs, "sh", paths.git, paths.nc]

    with {:ok, %{status: 0, output: out}} <-
           Shell.run(programs.host, "/bin/sh", argv, timeout: timeout),
         ["git version " <> _ = git, usage] <- String.split(out, "\n", parts: 2),
         true <- String.trim(usage) != "" do
      answer =
        cond do
          git_version(git) < @git -> {:node, {:refused, {:old_git, name, git}}}
          not String.contains?(usage, @netcat) -> other_netcat(name, paths.nc)
          true -> :ok
        end

      GenServer.cast(hosts, {:checked, name, profile, answer})
      answer
    else
      _no_answer -> {:node, {:unknown, {:node_check, name}}}
    end
  end

  defp other_netcat(name, path), do: {:node, {:refused, {:other_netcat, name, path}}}

  # `git version 2.43.0`, or `git version 2.39.5 (Apple Git-154)`.
  defp git_version(line) do
    case Regex.run(~r/\Agit version (\d+)\.(\d+)/, line) do
      [_, major, minor] -> {String.to_integer(major), String.to_integer(minor)}
      nil -> {0, 0}
    end
  end

  # Each line the read printed as its tag and its text, the text without the blanks or the `\r`
  # an edit on another system may leave around it.
  defp facts_lines(out) do
    for line <- String.split(out, "\n", trim: true),
        [tag, text] <- [String.split(line, "\t", parts: 2)],
        do: {tag, String.trim(text)}
  end

  # The files missing, and a locale file with no line counts as missing too.
  defp missing_facts(lines, locales) do
    missing = for {"missing", t} <- lines, t in ["programs", "locale"], do: String.to_atom(t)

    if locales == [] and :locale not in missing, do: missing ++ [:locale], else: missing
  end

  # The rsync a ready host was found with was checked then: only a new one is asked its version.
  defp rsync(_name, %{paths: %{rsync: path}} = programs, decl, kept, _timeout)
       when is_map_key(kept, :entry) and kept.entry.programs.paths.rsync == path,
       do: {:ok, entry(decl, programs)}

  defp rsync(name, programs, decl, _kept, timeout) do
    case Shell.run(programs.host, programs.paths.rsync, ["--version"], timeout: timeout) do
      {:ok, %{status: 0, output: out}} ->
        line = out |> String.split("\n") |> hd()

        if version(line) >= @rsync,
          do: {:ok, entry(decl, programs)},
          else: {:refused, {:old_rsync, name, line}}

      _no_answer ->
        {:refused, {:host_away, name}}
    end
  end

  defp entry(decl, programs) do
    %{
      programs: programs,
      dir: decl.dir,
      env: Map.get(decl, :env, []),
      ssh_env: Map.get(decl, :ssh_env, []),
      # `init/1` refused bounds out of shape, so each entry has its own or the defaults.
      copies: decl |> copies() |> elem(1)
    }
    |> Map.merge(postgres(decl))
  end

  # F-372's new-5: a pool host's server is the one its host module publishes, so its entry need
  # not name it. An entry that names one keeps its own.
  defp postgres(%{postgres: file}) when is_binary(file), do: %{postgres: file}
  defp postgres(%{pool: true}), do: %{postgres: @postgres}
  defp postgres(_decl), do: %{}

  # `rsync  version 3.2.7  protocol version 31`; any other line reads as no version.
  defp version(line) do
    case Regex.run(~r/\Arsync\s+version\s+v?(\d+)\.(\d+)\.(\d+)/, line) do
      [_ | parts] -> parts |> Enum.map(&String.to_integer/1) |> List.to_tuple()
      nil -> {0, 0, 0}
    end
  end

  defp call(hosts, request) do
    GenServer.call(hosts, request, @call)
  catch
    :exit, reason -> {:unknown, {:hosts, reason}}
  end

  defp mono, do: System.monotonic_time(:millisecond)

  @impl true
  def init(opts) do
    decls = Map.new(Keyword.fetch!(opts, :hosts), fn {name, decl} -> {name, declare(decl)} end)
    s = %{decls: decls, retry: Keyword.get(opts, :retry, @retry), kept: %{}, pool: nil, db: nil}
    s = Map.put(s, :facts, Keyword.get(opts, :facts, @facts))
    # Each node host's last check: the profile it was asked of, and its answer.
    s = Map.put(s, :checked, %{})

    # An `awake` that is not a boolean would otherwise read as false, and the host would sleep.
    # F-667: an entry's copy bounds out of shape stop the start, so each entry has its own.
    bad_copies =
      decls
      |> Enum.sort()
      |> Enum.find_value(fn {name, decl} ->
        with {:refused, key} <- copies(decl), do: {name, key}, else: (_ -> nil)
      end)

    case {bad_awake(decls), bad_copies, pool_hosts(decls)} do
      {name, _, _} when is_binary(name) -> {:stop, {:refused, {:awake, name}}}
      {nil, {name, key}, _} -> {:stop, {:refused, {:copies, name, key}}}
      {nil, nil, []} -> {:ok, s}
      {nil, nil, _pool} -> open_pool(s, opts)
    end
  end

  defp bad_awake(decls) do
    decls
    |> Enum.sort()
    |> Enum.find_value(fn {name, decl} ->
      if Map.get(decl, :awake, false) not in [true, false], do: name
    end)
  end

  # Only a part with a pool host opens its file, so nothing changes for a config without one.
  defp open_pool(s, opts) do
    with {:ok, pool} <- pool(opts[:pool]),
         {:ok, dir} <- Keyword.fetch(opts, :dir) |> dir(),
         {:ok, db} <- Beats.open(Path.join(dir, "beats.db")) do
      {:ok, %{s | pool: pool, db: db}}
    else
      refused -> {:stop, refused}
    end
  end

  defp dir({:ok, "/" <> _ = dir}) do
    case File.mkdir_p(dir) do
      :ok -> {:ok, dir}
      {:error, reason} -> {:refused, {:dir, reason}}
    end
  end

  defp dir(_), do: {:refused, {:pool, :dir}}

  @impl true
  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  defp handle_request({:get, name}, _from, s) do
    case Map.fetch(s.decls, name) do
      {:ok, decl} ->
        kept =
          with %{at: at} = kept <- Map.get(s.kept, name, :none),
               do: Map.put(kept, :due, mono() >= at + s.retry)

        {:reply, {:ok, %{decl: decl, kept: kept, facts: s.facts, checked: s.checked[name]}}, s}

      :error ->
        {:reply, {:refused, {:no_host, name}}, s}
    end
  end

  defp handle_request({:beat_of, name}, _from, s) do
    case Map.fetch(s.decls, name) do
      {:ok, %{pool: true} = decl} ->
        path = with {"PATH", path} <- List.keyfind(Map.get(decl, :env, []), "PATH", 0), do: path
        beat = %{host: decl.host, path: path, interval: s.pool.interval, timeout: s.pool.timeout}
        {:reply, {:ok, beat}, s}

      {:ok, _} ->
        {:reply, {:refused, {:not_pool, name}}, s}

      :error ->
        {:reply, {:refused, {:no_host, name}}, s}
    end
  end

  defp handle_request({:beat, name, measured}, _from, s) do
    case Map.fetch(s.decls, name) do
      {:ok, %{pool: true}} ->
        p = s.pool
        at = System.os_time(:millisecond)
        times = %{beat_at: at, late_at: at + p.interval + p.timeout, expires_at: at + p.expiry}
        :ok = Beats.put(s.db, name, measured, Measure.judge(measured, p), times)
        {:reply, {:ok, Enum.find(Beats.all(s.db), &(&1.host == name))}, s}

      {:ok, _} ->
        {:reply, {:refused, {:not_pool, name}}, s}

      :error ->
        {:reply, {:refused, {:no_host, name}}, s}
    end
  end

  defp handle_request({:states, _now}, _from, %{db: nil} = s), do: {:reply, s.kept, s}

  defp handle_request({:states, now}, _from, s) do
    rows = Map.new(Beats.all(s.db), &{&1.host, &1})

    states =
      for name <- pool_hosts(s.decls), reduce: s.kept do
        acc ->
          pool = pool_state(Map.get(rows, name), now, s.pool.revision)
          Map.update(acc, name, %{state: :unknown, pool: pool}, &Map.put(&1, :pool, pool))
      end

    {:reply, states, s}
  end

  @impl true
  # A find that began before the one kept answers what the host was, not what it is.
  def handle_cast({:found, name, begun, answer}, s) do
    case Map.get(s.kept, name) do
      %{at: at} when at > begun -> {:noreply, s}
      _ -> {:noreply, put_in(s.kept[name], kept(answer, begun))}
    end
  end

  # A read compares the profile, so one kept late from an older find only costs a new check.
  def handle_cast({:checked, name, profile, answer}, s),
    do: {:noreply, put_in(s.checked[name], {profile, answer})}

  defp pool_state(nil, _now, _expected),
    do: %{beat: nil, state: :none, late: false, expired: false, revision: nil}

  defp pool_state(row, now, expected) do
    state = Beats.state(row, now)

    %{
      beat: row,
      state: state,
      late: state in [:late, :expired],
      expired: state == :expired,
      revision: if(Measure.expected?(row.revision, expected), do: :expected, else: :behind)
    }
  end

  defp kept({:ok, entry}, at), do: %{state: :ready, entry: entry, answer: :ok, at: at}
  defp kept({:refused, {:host_away, _}} = a, at), do: %{state: :away, answer: a, at: at}
  defp kept(refused, at), do: %{state: :lacking, answer: refused, at: at}
end
