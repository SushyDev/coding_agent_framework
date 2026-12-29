defmodule CodingAgentFramework.Services do
  @moduledoc """
  Programs agents start and keep on a host, in a copy of a worktree: held by dtach, owned,
  logged, handed, stopped and restarted (see "Hosts" and "Agents working together" in `docs/design.md`, `model/tla/Copy.tla`
  and `model/tla/Team.tla`). One process with no name, started by the embedding app, which owns
  the `services` table (`CodingAgentFramework.Services.Table`). A call works in the caller's
  process; `Grants` checks each caller against the tree.

  **A start** (`start/5`) takes the copy's turn, syncs (`CodingAgentFramework.Copies`), holds
  `argv` under a wrapper that records the program's pid and then execs it in the copy, with
  its output appended to `<dir>/services/<name>.log` on the host and its input from dtach's
  terminal. The row then holds the pid and the start time `ps` gives.

  **A socket** is named by the service's `socket_key/1`, never by the name: 16 hex digits, so
  the socket's path is the host's directory and 31 bytes, whatever the name. The name stays
  where a person reads it: the row, the log. `socket_key/1` says how long a directory may be.

  **An end** (`stop/4`, a restart, the owner's end) is written to the row (`ending` or
  `restarting`, with `end_until`) before it is sent. It sends TERM to the program's group only
  while its pid still has the recorded start time; at `end_until` (the call's timeout, its
  grace) with the socket still live, it sends KILL the same way, as its own step. It is done
  only once the socket reads dead and nothing of the group runs: a child that ignores TERM gets
  the KILL too, also when the program itself is gone (F-1048, `model/tla/GroupEnd.tla`). A host
  unread, or a socket still live a short wait after
  KILL, answers `{:unknown, _}` and the row stays as written; a second call, or `cue/2`, sends
  it again.

  **A restart** (`restart/4`) counts up, ends the service, then starts it with its own sync.

  **Input and waits** (`send/5`, `wait/4`): input goes to the terminal by `dtach -p` on the
  host while the pid still has its start time; a wait polls the log, a port, and the socket. A
  line is looked for from the log's size at the current start, which the row keeps.

  **A forward** (`start/5`'s `:forward`, for a host reached over ssh): once the service runs,
  an `ssh -N -L 127.0.0.1:<local>:127.0.0.1:<port>` with `ExitOnForwardFailure` is held by
  dtach in the workstation's services directory, on the service's socket key. It is open
  only when that ssh's own pid listens on the local port (`lsof`); the start answers then, and
  a forward that fails ends the service. An end ends the forward first. `reopen/4` opens a lost
  forward again, once per claimed state (see `model/tla/Copy.tla`'s `Fwds`).

  **The owner's end** (`owner_ended/3`), which the embedding app calls when an agent ends: each
  running service it owns ends, or, with `keep`, goes to the owner's parent. `keep` stays with
  the service when it is handed (`hand/4`). A start that settles after its owner's end reads
  that end (the `:ended` option) as it writes `running`, and is taken the same way.

  **A service that follows a branch** (`start/5`'s `:follow`, `model/tla/Follow.tla`) serves
  that branch's head, fetched from its worktree's `origin`, not the worktree's files. It has two
  slots, each a checkout of the branch on the workstation (in this part's directory) and a copy
  on the host. `follow/3` prepares the slot that does not serve and swaps only once prepare
  succeeds. On a failed prepare, the old commit's process keeps running and the owner is told
  by `:tell`; that is the whole promise. Prepare runs in the service's own world, so state it
  touches outside the copy, such as a database the old version uses, may not be intact.
  The program and prepare read the commit in `CAF_SERVICE_COMMIT`.

  **After a restart of the framework**, at its start, on its interval and at `cue/2`, in `Services`' own
  process: a row `asked` is `refused` (nothing was sent); one `starting` past its
  `start_until` is read once, made `running` or `refused`, and its copy's turn given back; one
  `ending` or `restarting` is sent its end again (KILL past its `end_until`) and is `ended` once
  its socket reads dead. A restart that a restart cut is not started again: the settle ends it
  once its call's own bound has passed, and a call that outlived that bound does not start the
  ended row. On each settle, a `running` row whose process and socket read dead is `gone`, and
  a running or gone row with no owner goes to its project's main session (F-752).

      {:ok, services} = Services.start_link(dir: dir, copies: copies, grants: grants,
        ended: &agent_ended?/1, hosts: %{"box" => %{programs: p, dir: "/srv/caf"}})
      Services.start(services, "web-fix", "db", ["/usr/bin/postgres", "-D", "data"],
        host: "box", project: "web", copy: "fix-login", worktree: wt, keep: true)
      #=> {:ok, %{name: "db", state: "running", pid: 4242, restarts: 0, ...}}
  """

  use GenServer

  alias CodingAgentFramework.Store.{Places, Skip}
  alias CodingAgentFramework.{Acts, Copies, Grants, Holder, Host, Programs, Reader, Shell}
  alias CodingAgentFramework.Copies.{Held, Keep}
  alias CodingAgentFramework.Services.Table

  @call 5_000
  @log_max 16_384
  # A pipe hides the tail's own status, so a log that cannot be read is refused before it; the
  # tail's broken-pipe complaint, once head has its bytes, goes to /dev/null, not into the text.
  @bounded ~S"""
  [ -r "$1" ] || exit 1
  "$2" -c "+$3" "$1" 2>/dev/null | "$4" -c "$5"
  """
  # The log's last bytes: its size and the bytes from where they start, read by one script, so
  # the offset printed first is the one the bytes after it start at.
  @last ~S"""
  [ -r "$1" ] || exit 1
  size=$("$6" -c < "$1")
  start=$(( size > $5 ? size - $5 : 0 ))
  echo "$start"
  "$2" -c "+$((start + 1))" "$1" 2>/dev/null | "$4" -c "$5"
  """
  # The grace before KILL when no call names one; and how long, after KILL, the end waits for
  # the socket to read dead.
  @grace 10_000
  @kill_wait 2_000
  # How long past its `end_until` a restart's own call may still be ending its process.
  @restart_call @kill_wait + @call
  # An ended row holds no process and has no owner (`EndedIsEnded`, Team.tla's `OneOwner`).
  @ended %{state: "ended", pid: nil, started: nil, owner: nil}
  # How long a read made in `Services`' own process (its start, a cue) waits on the host.
  @settle_read 2_000
  # $1 the log, $2 the copy, $3 wc, $4 the offset file; then argv. It runs after
  # `Holder.Process`'s wrapper wrote the record, in the same process: exec keeps the pid, and the
  # program leads the group dtach's child leads. The offset file holds the log's size before
  # the program writes, the start's log offset.
  @wrapper ~S"""
  l=$1 c=$2 w=$3 o=$4; shift 4
  : >>"$l" && f=$("$w" -c <"$l") || exit 1
  echo $f > "$o"
  cd "$c" && exec "$@" >>"$l" 2>&1
  """
  # $1 the offset file, $2 sleep: the wrapper writes it a moment after the record, so it is
  # read again, 0.1 s apart, for at most 2 s by the clock: a sleep of 2 s runs beside the reads,
  # as `Holder.Process`'s read waits (F-217), since 20 short sleeps wake late under load. The
  # timer is this shell's own child, ended only while `kill -0` finds it.
  @offset ~S"""
  "$2" 2 </dev/null >/dev/null 2>&1 & d=$!
  while [ ! -s "$1" ] && kill -0 "$d" 2>/dev/null; do "$2" 0.1; done
  ! kill -0 "$d" 2>/dev/null || kill "$d" 2>/dev/null
  [ -s "$1" ] && read -r f < "$1" && echo "$f"
  """
  # On the workstation: $1 mkdir, $2 the forwards' directory.
  @fwd_dir ~S("$1" -p "$2")
  # $1 lsof, $2 the forward's pid, $3 the local port: exits 0 when that pid itself listens on
  # the port (another program's listener reads the same as no listener).
  @fwd_listens ~S"""
  "$1" -n -P -a -p "$2" -iTCP@127.0.0.1:"$3" -sTCP:LISTEN -t >/dev/null 2>&1
  """
  # How long a forward has to open, when no call names it.
  @fwd_timeout 10_000
  # Each read a forward's hold makes in `Services`' own process (a reopen's socket read, the
  # pid file's clear, dtach), and the call that waits for all three.
  @hold_read 2_000
  @hold_call 3 * @hold_read + 1_000
  # An argument carries no NUL, and a remote command line has a bounded length.
  @max_input 65_536
  # The pause between a wait's rounds of reads.
  @round 100
  # The actor of an end that follows an owner's end: the embedding app's consequence of it.
  @app "app"
  # A prepare's bound when the start names none, and the longest allowed (a remote run's).
  @prepare_bound 600_000
  @prepare_max 3_600_000
  # A follow's fetch of its branch: one git fetch on the workstation.
  @fetch_timeout 120_000
  @commit_env "CAF_SERVICE_COMMIT"
  # A branch the follow fetches: these characters alone, and no `..`, so it names one ref.
  @branch ~r"\A[A-Za-z0-9._/-]{1,200}\z"
  # On the workstation, in a slot's checkout: $1 git, $2 the checkout, $3 the source, $4 the
  # branch, $5 the served commit, $6 the failed one. Prints the branch's head. Exits 0 once it
  # is checked out, or left when it is the served or the failed commit; 4 when it does not
  # descend from the served commit; 3 when git failed.
  @checkout ~S"""
  g=$1 d=$2 s=$3 b=$4 o=$5 x=$6
  [ -d "$d/.git" ] || "$g" init -q "$d" || exit 3
  cd "$d" || exit 3
  "$g" fetch -q --no-tags "$s" "+refs/heads/$b:refs/caf/follow" || exit 3
  n=$("$g" rev-parse --verify -q 'refs/caf/follow^{commit}') || exit 3
  echo "$n"
  { [ "$n" = "$o" ] || [ "$n" = "$x" ]; } && exit 0
  [ -z "$o" ] || "$g" merge-base --is-ancestor "$o" "$n" || exit 4
  "$g" -c advice.detachedHead=false checkout -q --force --detach "$n" || exit 3
  """
  # $1 git, $2 the worktree: the URL of its repository's origin.
  @origin ~S("$1" -C "$2" config --get remote.origin.url)

  @doc """
  Starts the part. Options: `:dir`, a directory of this machine of its own (the table);
  `:copies`, the `Copies` server; `:grants`, a `Grants`; `:ended`, a function of an agent's
  name that answers true once that agent has ended (the embedding app's durable row); `:hosts`, each host's name to
  `%{programs: programs, dir: dir}`, its `Programs` (with `dtach`, `sh`, `env`, `rm`, `kill`,
  `sleep`, `mkdir`, `ps`, `tail`, `wc`, `nc` for a port wait, and for the copy `flock`, `rsync` and `git`) and its framework
  directory, and for a host reached over ssh, `ssh_env`, the environment its forwards' ssh runs
  in (`{name, value}` pairs, none by default); `:workstation`, the name of the host forwards
  are held on (its programs also with `lsof`); and optionally `:acts`, the instance's `Acts`,
  where each `stop/4` of a running service and each `restart/4` is a row, act `service_stop`
  or `service_restart`, target `service:<name>`, and so is an end `owner_ended/3` makes;
  `:nice`, the CPU niceness, 0 to 19, every service starts at on its host (a service has no
  lease class, so the tree gives its `default`; F-312), none by default; a host whose programs
  name no `nice` runs the service at its launcher's niceness, and that start is an act,
  `unlowered`, `not_verified`, reason `{:no_program, :nice}`; `:interval` (ms between settles, as `cue/2`
  settles; without it, rows settle only at its start and at `cue/2`); and `:notify`, a function
  of one cue: after each write of a row it gets `%{topic: "services", ids: [name]}`.

  For services that follow a branch: `:tell`, a function of an owner and a text, which the app
  delivers as a message and answers `:ok`, or its refusal or unknown, which `:acts` keeps as an
  `untold` act (without it such a start is refused `{:follow, :no_tell}`);
  `:follow_env`, the variables the workstation's git fetch runs with (`{name, value}` pairs,
  none by default); and `:follow_poll` (ms), how often each settle wakes a following service
  whose follow is not under way (none by default: only `follow/3` wakes it). A polled follow
  that answers anything but a row, `:current` or `{:following, _}` is a `follow` act on the
  service in `:acts`, `failed` for a refusal and `unknown` otherwise. A follow needs
  `:workstation`.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `services`.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(services)

  @doc """
  The key a service's socket and record are named by: the first 16 hex digits of the SHA-256
  of its name. The socket is `<dir>/services/<key>.sock`, 31 bytes after the host's directory
  `dir` whatever the name, so the longest allowed name (64 bytes) fits as a short one does. A
  host's directory may be 72 bytes long, as `Holder` allows a socket path of 103 (macOS cuts
  one at 104, Linux at 108); in the tree the workstation's is `<home>/ws`, so a home may be 69,
  and `Config.new/1` refuses a longer one (F-207). A directory longer than that, one the config
  does not check, is refused at its first start, `{:refused, {:socket_path_too_long, path}}`.
  The log stays `<dir>/services/<name>.log`.

      iex> CodingAgentFramework.Services.socket_key("db")
      "7bdc25d1694ef984"
  """
  @spec socket_key(String.t()) :: String.t()
  def socket_key(name) when is_binary(name),
    do: :crypto.hash(:sha256, name) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  @doc """
  Starts service `name` (a socket name: letters, digits, `-`, `_`) for `owner`, holding `argv`
  in the copy the options name. Options: `:host`, `:project`, `:copy` (the worktree's name) and
  `:worktree` (its path), all required; `:keep` (false); `:env`, the program's whole
  environment as `{name, value}` pairs; `:start_timeout` (ms) for dtach's reply;
  `:sync_timeout`, `:lock_wait` and `:reaper` for the sync; `:forward`, a port the service
  listens on (its host's `127.0.0.1`) to forward to the workstation's same port, or `{port,
  local}`; `:forward_timeout` (ms, default 10 s) for the forward to open. `:timeout` (ms) is
  the deadline of the whole start: each step's own timeout, the forward's too, is cut to what
  is left of it; without it each step has its own. A name is free once its row is `ended` or
  `refused`. A name other than 1 to 64 letters, digits, `-` or `_` is `{:refused, {:name,
  name}}`; a local port another live service's forward holds is `{:refused, {:local_taken,
  holder}}`, both before anything starts. Answers the row, `running`, with its forward open; or, when
  the owner ended before the start settled, the row handed to the owner's parent (with `keep`)
  or `{:refused, {:start, :owner_ended}}` once it is ended; or `{:refused, {:forward, reason}}`
  once a forward that failed has ended the service.

  `:follow`, a branch, makes it serve that branch's head from its worktree's `origin` (refused
  `{:follow, :no_origin}` without one), in slot `a`; `:prepare`, an argv, runs in the copy
  before each start at a new commit, bounded by `:prepare_timeout` (ms, 10 minutes by default,
  at most an hour). A first prepare that fails refuses the start `{:prepare, commit, reason}`.
  See `follow/3`.

  A numbered copy (F-923) is the test runs' own: a start in one is `{:refused, {:numbered_copy,
  copy}}`.
  """
  @spec start(GenServer.server(), String.t(), String.t(), [String.t()], keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def start(services, owner, name, argv, opts) do
    deadline = if t = Keyword.get(opts, :timeout), do: now() + t
    # `:timeout` is also the grace of an end, which a failed start makes: keep it apart.
    opts = opts |> Keyword.delete(:timeout) |> Keyword.put(:deadline, deadline)

    with :ok <- check_name(name),
         :ok <- check_copy(Keyword.get(opts, :copy)),
         {:ok, row} <- new_row(services, owner, name, argv, opts),
         {:ok, row} <- follow_row(services, row),
         {:ok, grants} <- grants(services),
         :ok <- Grants.may_start_service?(grants, owner),
         :ok <- call(services, {:ask, row}) do
      if row.follow, do: first_follow(services, row, opts), else: launch(services, row, opts)
    end
  end

  # The name is a file and socket name on the host.
  defp check_name(name) do
    if is_binary(name) and name =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/,
      do: :ok,
      else: {:refused, {:name, name}}
  end

  # A numbered copy changes worktrees, and the change removes what git does not track, such as a
  # service's data (F-923, CopyPick.tla's `ServiceStarts`).
  defp check_copy(copy) do
    if is_binary(copy) and Keep.numbered?(copy),
      do: {:refused, {:numbered_copy, copy}},
      else: :ok
  end

  # A step's timeout, cut to what is left of the start's deadline (none: as it is).
  defp within(opts, key, default) do
    t = Keyword.get(opts, key, default)

    case Keyword.get(opts, :deadline) do
      nil -> t
      deadline -> max(0, min(t, deadline - now()))
    end
  end

  defp new_row(services, owner, name, argv, opts) do
    host = Keyword.fetch!(opts, :host)

    with {:ok, config} <- call(services, :config),
         {:ok, port, local} <- forward_of(config, host, Keyword.get(opts, :forward)) do
      {:ok,
       %{
         name: name,
         host: host,
         project: Keyword.fetch!(opts, :project),
         copy: Keyword.fetch!(opts, :copy),
         worktree: Keyword.fetch!(opts, :worktree),
         argv: argv,
         env: Keyword.get(opts, :env, []),
         owner: owner,
         keep: Keyword.get(opts, :keep, false),
         pid: nil,
         started: nil,
         restarts: 0,
         state: "asked",
         start_until: nil,
         end_until: nil,
         log_from: nil,
         port: port,
         local: local,
         fwd: nil,
         opens: 0,
         follow: Keyword.get(opts, :follow),
         source: nil,
         prepare: Keyword.get(opts, :prepare),
         bound: Keyword.get(opts, :prepare_timeout, @prepare_bound),
         served: nil,
         slot: nil,
         claim: nil,
         failed: nil
       }}
    end
  end

  # A host this machine reaches without ssh needs no forward: its port is the local one.
  defp forward_of(_config, _host, nil), do: {:ok, nil, nil}

  defp forward_of(config, host, port) when is_integer(port),
    do: forward_of(config, host, {port, port})

  defp forward_of(config, host, {port, local} = forward)
       when port in 1..65_535 and local in 1..65_535 do
    if port == local or forwarded?(config, %{host: host, port: port}),
      do: {:ok, port, local},
      else: {:refused, {:bad_forward, forward}}
  end

  defp forward_of(_config, _host, other), do: {:refused, {:bad_forward, other}}

  # A service whose port is forwarded: one asked for, on a host reached over ssh.
  defp forwarded?(config, %{host: host, port: port}) when is_integer(port) do
    case config.hosts[host] do
      # `Hosts` keeps only hosts reached over ssh.
      %{hosts: _} -> true
      entry -> match?(%{programs: %{host: %{reach: {:ssh, _, _}}}}, entry)
    end
  end

  defp forwarded?(_config, _row), do: false

  @doc """
  Ends service `name`, for `caller`, its owner or the owner's parent. Option: `:timeout` (ms,
  default 10 s), the grace TERM has before KILL. Answers the row, `ended`.
  """
  @spec stop(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def stop(services, caller, name, opts \\ []) do
    with {:ok, row} <- fixable(services, caller, name, ~w(running gone ending)) do
      run = fn -> end_service(services, row, %{state: "ending"}, opts) end
      # An end sent again (the row `ending`) goes on with the act its first call claimed.
      if row.state in ~w(running gone),
        do: as_act(services, caller, row, :service_stop, run),
        else: run.()
    end
  end

  @doc """
  Restarts service `name`, for its owner or the owner's parent: its restart count goes up, it
  ends as `stop/4` ends it, then starts again with its own sync, with `start/5`'s options.
  Answers the row, `running`; or `{:refused, {:cut, taken}}` when a settle or a stop took the
  row while the old program ended, so nothing started.
  """
  @spec restart(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def restart(services, caller, name, opts \\ []) do
    with {:ok, row} <- fixable(services, caller, name, ~w(running gone)) do
      as_act(services, caller, row, :service_restart, fn ->
        with {:ok, row} <-
               end_service(
                 services,
                 row,
                 %{state: "restarting", restarts: row.restarts + 1},
                 opts
               ),
             do: launch(services, row, opts)
      end)
    end
  end

  # A fix's row in `Acts` (F-126's new-4), when the app gave one: claimed by the caller on the
  # running process (its pid, start time and restart count) before `run` acts, and settled by
  # its answer (`Acts.answered/4`). A second fix of that process is refused `{:claimed, by}`
  # or `{:already_claimed, by}`, and acts on nothing.
  defp as_act(services, caller, row, act, run, also \\ %{}) do
    with {:ok, config} <- call(services, :config) do
      case config.acts do
        nil ->
          run.()

        acts ->
          state = Map.merge(%{pid: row.pid, started: row.started, restarts: row.restarts}, also)

          with {:ok, id} <- Acts.claim(acts, caller, "service:" <> row.name, state, act) do
            answer = run.()
            Acts.answered(acts, id, answer)
            answer
          end
      end
    end
  end

  @doc """
  Hands running service `name` from `caller`, its owner, to `to`, the owner's parent or one of
  its children. `keep` stays with the service. Answers the row.
  """
  @spec hand(GenServer.server(), String.t(), String.t(), String.t()) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def hand(services, caller, name, to) do
    with {:ok, row} <- row_of(services, name),
         :ok <- in_state(row, ~w(running)),
         {:ok, grants} <- grants(services),
         :ok <- Grants.may_hand?(grants, caller, row.owner, to),
         do: put(services, name, %{owner: to}, %{owner: row.owner, state: "running"})
  end

  @doc """
  Service `name`'s log from byte `offset`: `{:ok, %{text: text, from: offset, next: offset}}`,
  where `next` is the offset to read from next. `:last` as the offset reads the log's last
  `:max` bytes, and `from` says where they start (F-436). The host's `tail | head` takes at
  most `:max` bytes, so a long log does not move through `Shell` whole. Options: `:timeout`
  (ms, default 5 s), `:max` (bytes, default 16 KiB).

      Services.logs(services, "db", 3)
      #=> {:ok, %{text: "in one\n", from: 3, next: 10}}
      Services.logs(services, "db", :last, max: 4)
      #=> {:ok, %{text: "one\n", from: 6, next: 10}}
  """
  @spec logs(GenServer.server(), String.t(), non_neg_integer | :last, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def logs(services, name, offset, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @call)
    max = Keyword.get(opts, :max, @log_max)

    with {:ok, row} <- row_of(services, name),
         {:ok, ctx} <- context(services, row, timeout),
         {:ok, p} <- Programs.take(ctx.programs, [:sh, :tail, :head, :wc]) do
      args =
        if offset == :last,
          do: ["-c", @last, "sh", ctx.log, p.tail, "", p.head, "#{max}", p.wc],
          else: ["-c", @bounded, "sh", ctx.log, p.tail, "#{offset + 1}", p.head, "#{max}"]

      case Shell.run(ctx.programs.host, p.sh, args, timeout: timeout) do
        {:ok, %{status: 0, output: output}} -> logged(offset, output)
        other -> {:unknown, {:log, other}}
      end
    end
  end

  defp logged(:last, output) do
    with [start, text] <- :binary.split(output, "\n"),
         {from, ""} <- Integer.parse(String.trim(start)) do
      {:ok, %{text: text, from: from, next: from + byte_size(text)}}
    else
      _ -> {:unknown, {:log, :unreadable}}
    end
  end

  defp logged(offset, text),
    do: {:ok, %{text: text, from: offset, next: offset + byte_size(text)}}

  @doc """
  Sends `input` to running service `name`'s terminal, for `caller`, its owner or the owner's
  parent: `dtach -p` on its host, only while its pid still has the recorded start time. The
  input is bytes as typed: `"\\n"` is Enter, `"\\x03"` ctrl-C. Option: `:timeout` (ms, default 5
  s). Answers `{:ok, :sent}`; `{:refused, :not_held}` when the held program is not the row's
  and nothing went in; `{:unknown, _}` when some of it may have. Never resent.

      Services.send(services, "web-a", "repl", "1 + 1\\n")
      #=> {:ok, :sent}
  """
  @spec send(GenServer.server(), String.t(), String.t(), String.t(), keyword) ::
          {:ok, :sent} | {:refused, term} | {:unknown, term}
  def send(services, caller, name, input, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @call)

    with :ok <- input_ok(input),
         {:ok, row} <- fixable(services, caller, name, ~w(running)),
         {:ok, ctx} <- context(services, row, timeout) do
      case Holder.Process.push(ctx.procs, ctx.name, record(row), input, timeout: timeout) do
        {:ok, :sent} -> {:ok, :sent}
        {:ok, :gone} -> {:refused, :not_held}
        {:unknown, why} -> {:unknown, {:send, why}}
      end
    end
  end

  defp input_ok(input) do
    cond do
      not is_binary(input) or String.contains?(input, <<0>>) -> {:refused, :bad_input}
      byte_size(input) > @max_input -> {:refused, {:input_too_long, @max_input}}
      true -> :ok
    end
  end

  @doc """
  Waits up to `timeout` ms until service `name` meets `until`, for any caller:

    * `{:line, pattern}` or `{:line, pattern, from}`: a whole line of the log from byte `from`
      (default the current start's offset, so a line an earlier start wrote never answers)
      matches `pattern` (a `Regex` or its source); answers `{:ok, {:line, line, next}}`, `next`
      the offset just after that line;
    * `{:port, port}`: the port listens on the host's `127.0.0.1` (the host's `nc`); answers
      `{:ok, {:port, port}}`;
    * `:exit`.

  The service's exit, its socket read dead, ends every wait with `{:ok, :exited}`; the log is
  read once more after that read. At the timeout: `{:unknown, :timeout}`, or `{:unknown,
  :dropped}` when the last read failed. A failed read is no answer: the next round reads again.
  A pattern that reaches PCRE's match limit on a line ends the wait at once, `{:unknown,
  {:pattern, reason}}`: whether that line matches is not known.

      Services.wait(services, "db", {:line, ~r/ready to accept/}, 30_000)
      #=> {:ok, {:line, "LOG: ready to accept connections", 412}}
  """
  @spec wait(GenServer.server(), String.t(), term, pos_integer) ::
          {:ok, term} | {:refused, term} | {:unknown, term}
  def wait(services, name, until, timeout) do
    deadline = mono() + timeout

    with {:ok, until} <- until_ok(until),
         {:ok, row} <- row_of(services, name),
         {:ok, ctx} <- context(services, row, @call),
         {:ok, nc} <- nc(ctx, until) do
      wait_round(Map.put(ctx, :nc, nc), from_start(until, row), deadline, :timeout)
    end
  end

  @doc """
  One look at what `wait/4` waits for, with no wait, for a caller that comes back later: a held
  wait (F-888). `since` is nil at the first look, then what the last look's `{:open, since}`
  gave. `timeout` (ms) bounds each of its reads.

    * `{:ok, met}`: what `wait/4` answers once met.
    * `{:ok, :exited}`: the start that `since` names has ended, also when another one runs now. The
      log is read after that, so a line that is there comes first.
    * `{:open, since}`: not yet. `since` holds the start's `pid`, `started` and `log_from`, and
      `from`, the byte of the log that a line's next look begins at.
    * `{:unknown, {:state, state}}`: at the first look, the service is on its way to a start.
    * `{:unknown, {:pattern, reason}}`, as `wait/4`.

      Services.look(services, "db", {:line, "ready"}, nil, 2_000)
      #=> {:open, %{pid: 4242, started: "Sat Nov 14 09:00:00 2026", log_from: 0, from: 412}}
  """
  @spec look(GenServer.server(), String.t(), term, map | nil, pos_integer) ::
          {:ok, term} | {:open, map} | {:refused, term} | {:unknown, term}
  def look(services, name, until, since, timeout) do
    with {:ok, until} <- until_ok(until),
         {:ok, row} <- row_of(services, name),
         :ok <- if(since == nil, do: started(row), else: :ok),
         {:ok, ctx} <- context(services, row, timeout),
         {:ok, nc} <- nc(ctx, until) do
      now = Map.take(row, [:pid, :started, :log_from])
      since = since || now
      from = since[:from] || since.log_from || 0
      until = with {:line, regex, :start} <- until, do: {:line, regex, from}
      same? = {since.pid, since.started} == {now.pid, now.started}
      state = Holder.state(%{ctx.holder | timeout: timeout}, ctx.name)

      case {met(Map.put(ctx, :nc, nc), until, timeout), state} do
        {{:ok, _} = met, _} -> met
        {{:unknown, _} = unknown, _} -> unknown
        {{:no, _}, _} when not same? -> {:ok, :exited}
        {{:no, _}, {:ok, dead}} when dead in [:absent, :stale] -> {:ok, :exited}
        {{:no, {:line, _, next}}, {:ok, _}} -> {:open, Map.put(since, :from, next)}
        {{:no, _}, {:ok, _}} -> {:open, since}
        _ -> {:unknown, :dropped}
      end
    end
  end

  # Its pid is not known yet, so nothing says which start is meant.
  defp started(%{state: state}) when state in ~w(asked starting restarting),
    do: {:unknown, {:state, state}}

  defp started(_row), do: :ok

  defp from_start({:line, regex, :start}, row), do: {:line, regex, row.log_from || 0}
  defp from_start(until, _row), do: until

  defguardp from?(from) when from == :start or (is_integer(from) and from >= 0)

  defp until_ok({:line, pattern}), do: until_ok({:line, pattern, :start})
  defp until_ok({:line, %Regex{}, from} = until) when from?(from), do: {:ok, until}

  defp until_ok({:line, source, from}) when is_binary(source) and from?(from) do
    case Regex.compile(source) do
      {:ok, regex} -> {:ok, {:line, regex, from}}
      {:error, _} -> {:refused, {:bad_pattern, source}}
    end
  end

  defp until_ok({:port, port} = until) when port in 1..65_535, do: {:ok, until}
  defp until_ok(:exit), do: {:ok, :exit}
  defp until_ok(other), do: {:refused, {:bad_until, other}}

  defp nc(ctx, {:port, _}) do
    with {:ok, %{nc: nc}} <- Programs.take(ctx.programs, [:nc]), do: {:ok, nc}
  end

  defp nc(_ctx, _until), do: {:ok, nil}

  # One round: the socket, then the condition, so a line written before the exit is found.
  # `last` is how the wait ends at its deadline: dropped while the last round's reads failed.
  # A read the deadline itself cut keeps the round before's.
  defp wait_round(ctx, until, deadline, last) do
    timeout = max(min(deadline - mono(), @call), 1)
    state = Holder.state(%{ctx.holder | timeout: timeout}, ctx.name)

    case {met(ctx, until, timeout), state} do
      {{:ok, _} = answer, _} ->
        answer

      # The same line would stop every later round too.
      {{:unknown, _} = answer, _} ->
        answer

      {{:no, _}, {:ok, dead}} when dead in [:absent, :stale] ->
        {:ok, :exited}

      {{read, until}, state} ->
        cut = read == :cut or match?({:unknown, {:timeout, _}}, state)

        last =
          cond do
            read == :no and match?({:ok, _}, state) -> :timeout
            cut and mono() >= deadline -> last
            true -> :dropped
          end

        if mono() >= deadline do
          {:unknown, last}
        else
          pause(min(@round, deadline - mono()))
          wait_round(ctx, until, deadline, last)
        end
    end
  end

  # `{:ok, answer}`, `{:no, until}` with a line wait's offset moved past the lines read,
  # `{:cut, until}` for a read its timeout cut, `{:failed, until}`, or `{:unknown, {:pattern, why}}`.
  defp met(_ctx, :exit, _timeout), do: {:no, :exit}

  defp met(ctx, {:port, port} = until, timeout) do
    case Shell.run(ctx.programs.host, ctx.nc, ["-z", "127.0.0.1", "#{port}"], timeout: timeout) do
      {:ok, %{status: 0}} -> {:ok, {:port, port}}
      {:ok, %{status: 1}} -> {:no, until}
      other -> failed(other, until)
    end
  end

  # Reads to the end on purpose: a wait must see every new line, and a bound would hide a match
  # past it.
  defp met(ctx, {:line, regex, from} = until, timeout) do
    args = ["-c", "+#{from + 1}", ctx.log]

    case Shell.run(ctx.programs.host, ctx.programs.paths.tail, args, timeout: timeout) do
      {:ok, %{status: 0, output: text}} -> line(regex, from, String.split(text, "\n"))
      other -> failed(other, until)
    end
  end

  defp failed({:unknown, {:timeout, _}}, until), do: {:cut, until}
  defp failed(_other, until), do: {:failed, until}

  # The last piece has no newline yet: it is read again from its start at the next round.
  defp line(regex, from, [_last]), do: {:no, {:line, regex, from}}

  defp line(regex, from, [line | rest]) do
    next = from + byte_size(line) + 1

    # `Regex.match?/2` raises for a pattern that reaches PCRE's match limit on a line.
    case :re.run(line, regex.re_pattern, [:report_errors, capture: :none]) do
      :match -> {:ok, {:line, line, next}}
      :nomatch -> line(regex, next, rest)
      {:error, why} -> {:unknown, {:pattern, why}}
    end
  end

  @doc """
  The owner's end: the embedding app calls it when agent `owner` ends. Each running service a
  delegate owns with `keep` goes to its parent; each other one ends, as `stop/4` ends it, with
  its options, and so does every one a main session owns, kept or not, since it has no parent. Answers each service's outcome by name: `{:ok, {:handed, parent}}`, `{:ok,
  :ended}`, or what its end answered. A service whose start is under way is not taken.

  With `:acts`, the end of a running service is a row of its own (F-130's new-3): actor `app`,
  act `service_stop`, target `service:<name>`, and as its state the service's process with the
  owner's end (`owner_ended: owner`), so it never takes the claim of the owner's own stop.
  """
  @spec owner_ended(GenServer.server(), String.t(), keyword) :: {:ok, map} | {:unknown, term}
  def owner_ended(services, owner, opts \\ []) do
    with {:ok, grants} <- grants(services), rows when is_list(rows) <- list(services) do
      {:ok,
       for row <- rows, row.owner == owner, row.state in ~w(running gone ending), into: %{} do
         {row.name, owner_end(services, grants, row, opts)}
       end}
    end
  end

  # A kept service goes to a delegate's parent. A main session has none, and the operator owns
  # nothing (F-143, `Team.tla`'s `Kept`): what it kept ends with it.
  defp owner_end(services, grants, %{keep: true, state: state} = row, opts)
       when state in ~w(running gone) do
    case Grants.parent(grants, row.owner) do
      {:ok, parent} ->
        with {:ok, _} <- put(services, row.name, %{owner: parent}, %{owner: row.owner}),
             do: {:ok, {:handed, parent}}

      {:refused, :main_has_no_parent} ->
        owner_end(services, grants, %{row | keep: false}, opts)

      other ->
        other
    end
  end

  defp owner_end(services, _grants, row, opts) do
    run = fn -> end_service(services, row, %{state: "ending"}, opts) end

    # An end sent again (the row `ending`) goes on with the act its first call claimed.
    answer =
      if row.state in ~w(running gone),
        do: as_act(services, @app, row, :service_stop, run, %{owner_ended: row.owner}),
        else: run.()

    with {:ok, _} <- answer, do: {:ok, :ended}
  end

  @doc """
  Moves following service `name` to its branch's head (`model/tla/Follow.tla`), for any caller:
  a wake-up, as a merge's cue or the poll is, never a commit to go to. It claims the row (one
  follow at a time), fetches the branch into the checkout of the slot that does not serve, and
  follows only a head newer than the served commit that descends from it and is not the failed
  one. It syncs that slot's copy and prepares it, while the old program runs on. A prepare that
  succeeds ends the old program and starts the new one in that slot, as a restart does. Options:
  `start/5`'s for the sync and the start.

  Answers the row, `running` at the new commit; `{:ok, :current}` when the head is the served or
  the failed commit; `{:refused, {:following, claim}}` while another follow runs. A prepare
  that fails, by its exit or its bound, or a head that does not descend from the served commit,
  is `{:refused, {:prepare, commit, reason}}` or `{:refused, {:not_descendant, commit}}`: the
  old commit stays served, the row's `failed` names the commit, and the owner is told with the
  tail of prepare's output. A start that fails after a good prepare is told too, and so is a
  swap that succeeds, with the commit now served, and a swap with no answer (`{:unknown, _}`),
  whose row the settle then runs, refuses or ends. Only a row a stop or an owner's end took
  before the swap, `{:refused, {:changed, _}}`, tells no one. A tell that `:tell` does not
  answer `:ok` is an act on the service, `untold`, with that answer and the text.

      Services.follow(services, "demo")
      #=> {:ok, %{name: "demo", state: "running", commit: "9f2c…", slot: "b", ...}}
  """
  @spec follow(GenServer.server(), String.t(), keyword) ::
          {:ok, map | :current} | {:refused, term} | {:unknown, term}
  def follow(services, name, opts \\ []) do
    with {:ok, row} <- row_of(services, name),
         :ok <- if(row.follow, do: :ok, else: {:refused, :not_following}),
         {:ok, row} <- call(services, {:claim, name, self()}) do
      try do
        following(services, row, opts)
      after
        call(services, {:unclaim, name, self()})
      end
    end
  end

  defp following(services, row, opts) do
    slot = if row.slot == "a", do: "b", else: "a"

    with {:ok, config} <- call(services, :config) do
      case checkout(config, row, slot) do
        {:ok, head} when head in [row.served, row.failed] ->
          {:ok, :current}

        {:ok, head} ->
          next = in_slot(config, row, slot, head)

          case prepare(services, next, opts) do
            :ok -> swap(services, config, row, next, opts)
            {:failed, why} -> failed(services, config, row, head, {:prepare, head, why})
            other -> other
          end

        {:refused, {:not_descendant, head}} = refused ->
          failed(services, config, row, head, elem(refused, 1))

        other ->
          other
      end
    end
  end

  # The first start of a following service: slot a at the branch's head, prepared, then held.
  defp first_follow(services, row, opts) do
    answer =
      with {:ok, config} <- call(services, :config),
           {:ok, head} <- checkout(config, row, "a"),
           next = in_slot(config, row, "a", head),
           {:ok, row} <- put(services, row.name, Map.take(next, ~w(slot copy worktree served)a)) do
        case prepare(services, row, opts) do
          :ok -> {:ok, row}
          {:failed, why} -> {:refused, {:prepare, head, why}}
          other -> other
        end
      end

    case answer do
      {:ok, row} ->
        launch(services, row, opts)

      other ->
        put(services, row.name, %{state: "refused", owner: nil})
        other
    end
  end

  defp in_slot(config, row, slot, head) do
    key = socket_key(row.name)
    worktree = Path.join([config.dir, "follows", key, slot])
    %{row | slot: slot, copy: "follow-#{key}-#{slot}", worktree: worktree, served: head}
  end

  # The old program ends, written as a restart into the new slot only while the row runs and
  # holds this follow's claim; then the new one starts there. The owner hears the swap's answer,
  # whatever it is (`Follow.tla`'s `SwapTold`), save a row a stop or an owner's end took first:
  # nothing started, and the stop's caller has its own answer (`EndHolds`).
  defp swap(services, config, row, next, opts) do
    fields = Map.put(Map.take(next, ~w(slot copy worktree served)a), :state, "restarting")

    case end_service(services, row, fields, opts, %{claim: row.claim}) do
      {:refused, {:changed, _}} = changed ->
        changed

      {:ok, ended} ->
        answer = launch(services, ended, opts)
        {owner, text} = swapped(ended, answer)
        tell(config, row.name, owner, text)
        answer

      other ->
        tell(config, row.name, row.owner, unanswered(row.name, next.served, other))
        other
    end
  end

  # A started row's owner is the one it has now: an owner's end during the start may have handed
  # it on. A refused start has stopped the row. An end or a start with no answer leaves the row
  # for the settle, which runs, refuses or ends it (`Follow.tla`'s `SettleStart`).
  defp swapped(_row, {:ok, started}),
    do: {started.owner, "Service #{started.name} now serves #{started.served}."}

  defp swapped(row, {:refused, why}) do
    {row.owner,
     "Service #{row.name} did not start at #{row.served}: #{inspect(why)}. It is stopped."}
  end

  defp swapped(row, other), do: {row.owner, unanswered(row.name, row.served, other)}

  defp unanswered(name, commit, answer) do
    "Service #{name}'s swap to #{commit} answered #{inspect(answer)}. " <>
      "`services` shows its row as it stands."
  end

  # The commit is kept as failed, so no follow tries it again, and the owner hears why.
  defp failed(services, config, row, head, why) do
    with {:ok, row} <- put(services, row.name, %{failed: head}, %{claim: row.claim}) do
      text = "Service #{row.name} still serves #{row.served}: " <> said(why)
      tell(config, row.name, row.owner, text)
      {:refused, why}
    end
  end

  defp said({:prepare, head, {:exit, status, tail}}),
    do: "its prepare at #{head} exited #{status}. Its output ends:\n#{tail}"

  defp said({:prepare, head, {:timeout, ms}}),
    do: "its prepare at #{head} ran past its bound of #{ms} ms."

  defp said({:not_descendant, head}),
    do: "the branch's head #{head} does not descend from it, so it is not followed."

  # A tell the app did not deliver, or one to a row with no owner, is an act on the service,
  # `untold`, with the answer and the text, so a notice that never reached its owner is seen.
  defp tell(config, name, owner, text) do
    answer = if owner, do: config.tell.(owner, text), else: {:refused, :no_owner}

    if answer != :ok and config.acts do
      fields = [reason: answer, detail: %{owner: owner, text: text}]
      Acts.record(config.acts, "services", "service:" <> name, :untold, :not_verified, fields)
    end

    answer
  end

  # The slot's copy: its turn, its sync from the slot's checkout, then prepare in it; the turn
  # goes back after. A refusal of the sync or of the step has settled the turn already.
  defp prepare(services, row, opts) do
    sync = Held.copy_opts(opts) ++ [fetch: []]

    with {:ok, ctx} <- context(services, row, within(opts, :start_timeout, 5_000), :place),
         {:ok, :taken} <- Copies.take(ctx.copies, ctx.copy, ctx.run),
         {:ok, _} <- settled(ctx, Copies.sync(ctx.copies, ctx.copy, ctx.run, row.worktree, sync)),
         {:ok, _} <- settled(ctx, prepare_step(ctx, row, opts)) do
      Copies.give_back(ctx.copies, ctx.copy, ctx.run)
      :ok
    else
      {:refused, {:setup, _tree, {:exit, _, _} = why}} -> {:failed, why}
      {:refused, {:setup, _tree, {:timeout, _} = why}} -> {:failed, why}
      other -> other
    end
  end

  defp settled(_ctx, {:ok, _} = ok), do: ok
  defp settled(_ctx, {:refused, {:sync, _}} = refused), do: refused
  defp settled(_ctx, {:refused, {:setup, _, _}} = refused), do: refused

  defp settled(ctx, other) do
    Copies.give_back(ctx.copies, ctx.copy, ctx.run)
    other
  end

  defp prepare_step(_ctx, %{prepare: nil}, _opts), do: {:ok, :none}

  # A setup step whose key is the copy's `.git/HEAD`, which names the synced commit: a slot
  # already prepared at that commit is not prepared again.
  defp prepare_step(ctx, row, opts) do
    step = %{tree: ctx.copy.tree, n: "prepare", dir: ".", argv: row.prepare, key: [".git/HEAD"]}
    env = ctx.env ++ program_env(row)
    lock_wait = Keyword.get(opts, :lock_wait, 30_000)

    Copies.setup(ctx.copies, ctx.copy, ctx.run, step,
      timeout: row.bound,
      lock_wait: lock_wait,
      env: env
    )
  end

  # The program and its prepare read the commit they serve.
  defp program_env(%{served: nil, env: env}), do: env
  defp program_env(%{served: commit, env: env}), do: env ++ [{@commit_env, commit}]

  # The branch fetched into a slot's checkout on the workstation, and checked out there unless
  # it is the served or the failed commit: `{:ok, head}`, or `{:refused, {:not_descendant,
  # head}}`.
  defp checkout(config, row, slot) do
    with {:ok, ws} <- follow_host(config),
         {:ok, p} <- Programs.take(ws.programs, [:sh, :git, :env]) do
      dir = Path.join([config.dir, "follows", socket_key(row.name), slot])
      script = [p.sh, "-c", @checkout, "caf-follow", p.git, dir, row.source, row.follow]
      args = env_words(config) ++ script ++ [row.served || "", row.failed || ""]

      case Shell.run(ws.programs.host, p.env, args, timeout: @fetch_timeout) do
        {:ok, %{status: 0, output: out}} ->
          head_of(out)

        {:ok, %{status: 4, output: out}} ->
          with {:ok, h} <- head_of(out), do: {:refused, {:not_descendant, h}}

        {:ok, %{status: _, output: out}} ->
          {:refused, {:fetch, out}}

        other ->
          {:unknown, {:fetch, other}}
      end
    end
  end

  defp head_of(out) do
    case Enum.find(String.split(out, "\n"), &(&1 =~ ~r/\A[0-9a-f]{40,64}\z/)) do
      nil -> {:unknown, {:fetch, out}}
      head -> {:ok, head}
    end
  end

  defp env_words(config), do: for({name, value} <- config.follow_env, do: "#{name}=#{value}")

  defp follow_host(%{workstation: nil}), do: {:refused, {:follow, :no_workstation}}
  defp follow_host(config), do: host_of(config, config.workstation)

  # A start's `follow` and `prepare`, checked, and the repository the branch is fetched from:
  # the worktree's `origin`.
  defp follow_row(_services, %{follow: nil, prepare: nil} = row), do: {:ok, row}
  defp follow_row(_services, %{follow: nil}), do: {:refused, {:follow, :prepare_alone}}

  defp follow_row(services, row) do
    with :ok <- follow_ok(row),
         {:ok, config} <- call(services, :config),
         :ok <- if(config.tell, do: :ok, else: {:refused, {:follow, :no_tell}}),
         {:ok, ws} <- follow_host(config),
         {:ok, p} <- Programs.take(ws.programs, [:sh, :git]) do
      args = ["-c", @origin, "caf-origin", p.git, row.worktree]

      case Shell.run(ws.programs.host, p.sh, args, timeout: @call) do
        {:ok, %{status: 0, output: url}} -> {:ok, %{row | source: String.trim(url)}}
        {:ok, %{status: _}} -> {:refused, {:follow, :no_origin}}
        other -> {:unknown, {:origin, other}}
      end
    end
  end

  defp follow_ok(row) do
    cond do
      not (is_binary(row.follow) and row.follow =~ @branch and not (row.follow =~ "..")) ->
        {:refused, {:bad_follow, row.follow}}

      not (is_nil(row.prepare) or
               (is_list(row.prepare) and row.prepare != [] and
                  Enum.all?(row.prepare, &is_binary/1))) ->
        {:refused, {:bad_prepare, row.prepare}}

      row.bound not in 1..@prepare_max ->
        {:refused, {:bad_prepare_timeout, row.bound}}

      true ->
        :ok
    end
  end

  @doc "Every service's row."
  @spec list(GenServer.server()) :: [map] | {:unknown, term}
  def list(services), do: call(services, :rows)

  @doc """
  Settles the rows a restart or a call left, now, as each tick of its interval does. No other
  part's cue says that a host changed, so `Services` reads no topic. Answers `:ok` at once.
  """
  @spec cue(GenServer.server(), map) :: :ok
  def cue(services, %{topic: _}), do: GenServer.cast(services, :cue)

  defp fixable(services, caller, name, states) do
    with {:ok, row} <- row_of(services, name),
         :ok <- in_state(row, states),
         {:ok, grants} <- grants(services),
         :ok <- Grants.may_fix_service?(grants, caller, row.owner),
         do: {:ok, row}
  end

  defp in_state(row, states),
    do: if(row.state in states, do: :ok, else: {:refused, {:state, row.state}})

  # The copy's turn, the sync, then the hold; the turn goes back once the start is settled.
  defp launch(services, row, opts) do
    refused = fn _ -> put(services, row.name, %{state: "refused", owner: nil}) end
    start = within(opts, :start_timeout, 5_000)

    with {:ok, ctx} <- placed(context(services, row, start, :place), refused),
         ready = [
           clear: [ctx.from],
           sync_timeout: within(opts, :sync_timeout, 60_000),
           lock_wait: within(opts, :lock_wait, 30_000)
         ],
         {:ok, _} <- Held.ready(ctx, row.worktree, ready ++ opts, refused),
         until = now() + within(opts, :start_timeout, 5_000),
         fields = %{state: "starting", start_until: until, fwd: nil, opens: 0},
         {:ok, _} <- put(services, row.name, fields),
         :ok <- Held.starting(ctx, &started(services, row.name, &1, opts)) do
      args = ["caf-service", ctx.log, ctx.path, ctx.programs.paths.wc, ctx.from]
      held = Held.hold(ctx, @wrapper, args, row.argv, program_env(row), lowered(ctx, row))

      # Held or cut, the pid file says whether the wrapper ran.
      with {:ok, row} <-
             Held.settle(
               ctx,
               held,
               until,
               fn _ -> read_held(ctx, @call) end,
               &started(services, row.name, &1, opts)
             ),
           do: forward(services, row, opts)
    end
  end

  # A host that cannot take the work refuses the start: its row says so, and nothing ran.
  # A host whose programs name no `nice` runs the service at its launcher's niceness, and an act
  # says so (F-312): a missing program never refuses every service on that host.
  defp lowered(ctx, row) do
    case Held.nice(ctx, ctx.nice) do
      {:ok, n} ->
        n

      {:unlowered, n} ->
        fields = [reason: {:no_program, :nice}, detail: %{host: row.host, nice: n}]
        target = "service:" <> row.name

        if ctx.acts,
          do: Acts.record(ctx.acts, "services", target, :unlowered, :not_verified, fields)

        nil
    end
  end

  defp placed({:refused, _} = refusal, refused) do
    refused.(refusal)
    refusal
  end

  defp placed(other, _refused), do: other

  # A start its owner's end took is ended here, in the start's own call.
  defp started(services, name, seen, opts) do
    fwd_until = now() + within(opts, :forward_timeout, @fwd_timeout)

    with {:ok, row} <- call(services, {:started, name, seen, fwd_until}) do
      case seen do
        _ when row.state == "ending" ->
          with {:ok, _} <- end_service(services, row, %{state: "ending"}, opts),
               do: {:refused, {:start, :owner_ended}}

        {:ok, {_, _, _}} ->
          {:ok, row}

        {:ok, :gone} ->
          {:refused, {:start, :exited}}

        {:ok, :none} ->
          {:refused, {:start, :not_held}}

        {:refused, _} = refused ->
          refused
      end
    end
  end

  # The held program's record (waiting up to half of `timeout` for its wrapper to write it),
  # then the start's log offset: `{:ok, {pid, offset, start}}`, `{:ok, :gone}` when the
  # recorded process no longer runs, or `{:ok, :none}` with no record.
  defp read_held(ctx, timeout) do
    name = ctx.name

    case Holder.Process.read(ctx.procs, [name], wait: div(timeout, 2), timeout: timeout) do
      {:ok, %{^name => %{process: :live, record: %{pid: pid, start: start}}}} ->
        with {:ok, from} <- offset(ctx), do: {:ok, {pid, from, start}}

      {:ok, %{^name => %{process: gone}}} when gone in [:gone, :replaced] ->
        {:ok, :gone}

      {:ok, %{^name => %{process: :none}}} ->
        {:ok, :none}

      other ->
        {:unknown, {:read, other}}
    end
  end

  defp offset(ctx) do
    %{sh: sh, sleep: sleep} = ctx.programs.paths
    args = ["-c", @offset, "caf-offset", ctx.from, sleep]

    case Shell.run(ctx.programs.host, sh, args, timeout: @call) do
      {:ok, %{status: 0, output: out}} ->
        case Integer.parse(String.trim(out)) do
          {from, ""} -> {:ok, from}
          _ -> {:unknown, {:offset, out}}
        end

      other ->
        {:unknown, {:offset, other}}
    end
  end

  # The record a row keeps of its held program.
  defp record(%{pid: nil}), do: nil
  defp record(row), do: %{pid: row.pid, start: row.started}

  # The service runs, and its row says its forward is starting: only now is the forward held
  # (`ForwardEarly`), and the start answers once it is open. A forward that fails at its start
  # ends the service (`FailKeepsService`).
  defp forward(services, %{state: "running", fwd: "starting"} = row, opts) do
    with {:ok, ctx} <- context(services, row, @call),
         {:ok, row, held} <-
           call(services, {:hold_forward, row.name, claim(row), %{}, false}, @hold_call),
         do: settle_forward(services, ctx, row, held, opts)
  end

  defp forward(_services, row, _opts), do: {:ok, row}

  @doc """
  Opens service `name`'s forward again after a loss: its socket read dead while the row said
  `open`. `Recoveries` calls it with `claim`, `%{pid: pid, started: started, opens: opens}`
  read from the row with that loss. It acts only while that is still the row's: the service's
  current start and the forward's open count, so a claim reopens once (`Copy.tla`'s
  `ForwardReopened`, once per `Key`), and a claim a restart of the service made stale does
  nothing. Option: `:forward_timeout` (ms, default 10 s). Answers the row with its forward
  `open`; `{:refused, {:forward, reason}}` once a reopen that failed has left it `failed`,
  which stays until the service's next start; `{:refused, {:changed, _}}` for a stale claim.
  """
  @spec reopen(GenServer.server(), String.t(), map, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def reopen(services, name, %{pid: pid, started: started, opens: opens}, opts \\ []) do
    expect = %{state: "running", fwd: "open", pid: pid, started: started, opens: opens}

    fields = %{
      fwd: "reopening",
      start_until: now() + Keyword.get(opts, :forward_timeout, @fwd_timeout)
    }

    with {:ok, row} <- row_of(services, name),
         {:ok, %{ws: %{}} = ctx} <- context(services, row, @call),
         {:ok, row, held} <-
           call(services, {:hold_forward, name, expect, fields, true}, @hold_call),
         do: settle_forward(services, ctx, row, held, opts)
  end

  # The state a forward's settle claims: the row's current start, open count and forward state.
  defp claim(row), do: Map.take(row, [:state, :pid, :started, :opens, :fwd])

  defp settle_forward(services, ctx, row, held, opts) do
    deadline = if match?({:refused, _}, held), do: now(), else: row.start_until

    case forward_read(ctx.ws, row, deadline) do
      :open ->
        put(services, row.name, %{fwd: "open", opens: row.opens + 1}, claim(row))

      {:failed, reason} when row.fwd == "starting" ->
        with {:ok, _} <- end_service(services, row, %{state: "ending", fwd: "failed"}, opts),
             do: {:refused, {:forward, reason}}

      {:failed, reason} ->
        _ = end_forward(ctx.ws, row)

        with {:ok, _} <- put(services, row.name, %{fwd: "failed"}, claim(row)),
             do: {:refused, {:forward, reason}}
    end
  end

  # Open only when the forward's own ssh listens on the local port (`OpenByPort`); failed once
  # it is gone, or at the deadline.
  defp forward_read(ws, row, deadline) do
    case read_forward(ws, row) do
      {:open, _record} ->
        :open

      :gone ->
        {:failed, :exited}

      _ ->
        if now() >= deadline do
          {:failed, :not_open}
        else
          pause(min(@round, deadline - now()))
          forward_read(ws, row, deadline)
        end
    end
  end

  # The forward's record (`Holder.Process`), then whether that ssh's own pid listens on the
  # local port: `{:open, record}`, `{:held, record}` when it runs but does not listen, `:gone`,
  # or `:none` with no record.
  defp read_forward(ws, row) do
    name = socket_key(row.name)

    case Holder.Process.read(ws.procs, [name]) do
      {:ok, %{^name => %{process: :live, record: record}}} ->
        args = ["-c", @fwd_listens, "caf-forward", ws.lsof, "#{record.pid}", "#{row.local}"]

        case Shell.run(ws.programs.host, ws.programs.paths.sh, args, timeout: @call) do
          {:ok, %{status: 0}} -> {:open, record}
          {:ok, %{status: 1}} -> {:held, record}
          other -> {:unknown, {:forward, other}}
        end

      {:ok, %{^name => %{process: gone}}} when gone in [:gone, :replaced] ->
        :gone

      {:ok, %{^name => %{process: :none}}} ->
        :none

      other ->
        {:unknown, {:forward, other}}
    end
  end

  # The forward's ssh by its record: TERM, then KILL; done once it reads dead. Gone, or its
  # wrapper not yet written: the socket says when it ends.
  defp end_forward(ws, row) do
    case Holder.state(ws.holder, socket_key(row.name)) do
      {:ok, dead} when dead in [:absent, :stale] ->
        :ok

      {:ok, :live} ->
        record =
          case read_forward(ws, row) do
            {state, record} when state in [:open, :held] -> record
            _ -> nil
          end

        key = socket_key(row.name)
        ended(Holder.Process.end_held(ws.procs, key, record, @kill_wait, group: true))

      other ->
        {:unknown, {:forward, other}}
    end
  end

  defp ended({:ok, :ended}), do: :ok
  defp ended(other), do: other

  defp end_of({:ok, :ended}), do: :ok
  defp end_of({:unknown, why}), do: {:unknown, {:end, why}}

  defp end_forward_of(%{ws: nil}, _row), do: :ok
  defp end_forward_of(ctx, row), do: end_forward(ctx.ws, row)

  # The end is written before it is sent, and is done once both sockets read dead: the
  # forward's first (`ServiceEndFirst`), then the service's, TERM, then KILL once its grace has
  # passed.
  defp end_service(services, row, fields, opts, expect \\ %{}) do
    until = now() + Keyword.get(opts, :timeout, @grace)
    fields = Map.put(fields, :end_until, until)

    with {:ok, ctx} <- context(services, row, @call),
         {:ok, row} <- put(services, row.name, fields, Map.put(expect, :state, row.state)),
         :ok <- end_forward_of(ctx, row),
         grace = max(until - now(), 0),
         :ok <-
           end_of(Holder.Process.end_held(ctx.procs, ctx.name, record(row), grace, group: true)) do
      after_end(services, row)
    end
  end

  # A restart's end leaves the row asked, for its start, only while the row is still the
  # restart's. A settle or a stop that took it while the old program ended is the answer,
  # `{:refused, {:cut, taken}}`, never written over: that once started a program no one owned
  # (F-732).
  defp after_end(services, %{state: "restarting"} = row) do
    asked = %{state: "asked", pid: nil, started: nil}

    case put(services, row.name, asked, %{state: "restarting"}) do
      {:refused, {:changed, taken}} -> {:refused, {:cut, taken}}
      other -> other
    end
  end

  defp after_end(services, row), do: put(services, row.name, @ended)

  # One signal to the group the row's record leads; a row with no record has nothing to signal.
  defp send_end(_ctx, %{pid: nil}, _signal), do: :ok

  defp send_end(ctx, row, signal) do
    opts = [group: true, name: ctx.name, timeout: @call]

    case Holder.Process.signal(ctx.procs, record(row), signal, opts) do
      {:ok, _sent_or_gone} -> :ok
      {:unknown, why} -> {:unknown, {:end, why}}
    end
  end

  defp context(services, row, timeout, mode \\ :reach) do
    with {:ok, config} <- call(services, :config), do: context_of(config, row, timeout, mode)
  end

  # An earlier start of this name may have left its offset file: `Held.ready/4` clears it, and
  # `Holder.Process.hold/4` its record. `Held` names the socket and the record by its `name`,
  # the service's key; the log and the offset file, which a person reads or this part alone
  # uses, stay named by the service.
  # A start places new work on the host (`:place`); every later read reaches the work placed.
  defp context_of(config, row, timeout, mode \\ :reach) do
    where = %{host: row.host, project: row.project, copy: row.copy, kind: "services"}
    key = socket_key(row.name)

    with {:ok, %{dir: dir} = ctx} <-
           Held.context(
             config,
             Map.merge(where, %{name: key, run: "service:" <> row.name}),
             timeout,
             mode
           ),
         {:ok, ws} <- if(forwarded?(config, row), do: ws(config), else: {:ok, nil}),
         do:
           {:ok,
            Map.merge(ctx, %{
              log: Path.join(dir, row.name <> ".log"),
              from: Path.join(dir, row.name <> ".from"),
              ws: ws,
              nice: Map.get(config, :nice),
              acts: Map.get(config, :acts)
            })}
  end

  # Where forwards are held: the workstation's services directory, each socket named by its
  # service's key, with its record.
  defp ws(config) do
    with {:ok, %{programs: programs, dir: dir}} <- host_of(config, config.workstation),
         dir = Path.join(dir, "services"),
         {:ok, holder} <- Holder.new(programs, dir, timeout: @hold_read),
         {:ok, procs} <- Holder.Process.new(programs, holder),
         {:ok, %{lsof: lsof}} <- Programs.take(programs, [:lsof]),
         do: {:ok, %{programs: programs, holder: holder, procs: procs, dir: dir, lsof: lsof}}
  end

  defp host_of(config, name) do
    case Map.fetch(config.hosts, name) do
      {:ok, host} -> {:ok, host}
      :error -> {:refused, {:no_host, name}}
    end
  end

  # In this process, so a service's end, written here, comes wholly before the claim's check or
  # wholly after the hold: an end that reads the forward's socket dead never meets a forward
  # held after it. A reopen of a claim still current first reads the forward dead: a live one is
  # no loss.
  defp hold_forward(s, name, expect, fields, dead_first) do
    with {:ok, ws} <- ws(s.config),
         {:ok, _} <- put_row(s, name, %{}, expect),
         :ok <- if(dead_first, do: forward_dead(ws, name), else: :ok),
         {:ok, row} <- put_row(s, name, fields, expect),
         {:ok, on} <- Held.host(s.config.hosts, row.host, :reach, @hold_read) do
      %{sh: sh, mkdir: mkdir} = ws.programs.paths
      %{reach: {:ssh, ssh, destination}} = host = on.programs.host
      spec = "127.0.0.1:#{row.local}:127.0.0.1:#{row.port}"

      options =
        Host.ssh_options(host) ++ ["-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes"]

      argv = [ssh, "-N" | options] ++ ["-L", spec, "--", destination]
      env = Map.get(on, :ssh_env, [])

      held =
        case Shell.run(ws.programs.host, sh, ["-c", @fwd_dir, "caf-forward", mkdir, ws.dir],
               timeout: @hold_read
             ) do
          {:ok, %{status: 0}} -> Holder.Process.hold(ws.procs, socket_key(name), argv, env: env)
          other -> {:refused, {:clear, other}}
        end

      {:ok, row, held}
    end
  end

  defp forward_dead(ws, name) do
    case Holder.state(ws.holder, socket_key(name)) do
      {:ok, dead} when dead in [:absent, :stale] -> :ok
      {:ok, :live} -> {:refused, :forward_live}
      other -> other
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

  # A deadline that lives in one call (`wait/4`'s) is on the monotonic clock; one a row keeps
  # (`start_until`, `end_until`) is on `now/0`, which outlives a restart (F-218).
  defp mono, do: System.monotonic_time(:millisecond)

  defp grants(services),
    do: with({:ok, config} <- call(services, :config), do: {:ok, config.grants})

  defp row_of(services, name) do
    case call(services, {:get, name}) do
      nil -> {:refused, {:no_service, name}}
      %{} = row -> {:ok, row}
      other -> other
    end
  end

  # Writes `fields` only while the row still has each of `expect`'s values; answers the row.
  defp put(services, name, fields, expect \\ %{}),
    do: call(services, {:put, name, fields, expect})

  defp call(services, request, timeout \\ @call) do
    GenServer.call(services, request, timeout)
  catch
    :exit, reason -> {:unknown, {:services, reason}}
  end

  @impl true
  def init(opts) do
    dir = Keyword.fetch!(opts, :dir)

    with :ok <- File.mkdir_p(dir),
         {:ok, db} <- Table.open(Path.join(dir, Places.file(:services))) do
      keys = [:hosts, :copies, :grants, :ended]
      config = Map.new(keys, &{&1, Keyword.fetch!(opts, &1)})
      config = Map.put(config, :workstation, Keyword.get(opts, :workstation))
      config = Map.put(config, :acts, Keyword.get(opts, :acts))
      config = Map.put(config, :nice, Keyword.get(opts, :nice))

      config =
        Map.merge(config, %{
          dir: dir,
          tell: Keyword.get(opts, :tell),
          follow_env: Keyword.get(opts, :follow_env, []),
          follow_poll: Keyword.get(opts, :follow_poll)
        })

      # A start not yet sent lost its call with the restart: nothing runs.
      for %{state: "asked"} = row <- Table.all(db),
          do: Table.put(db, %{row | state: "refused", owner: nil})

      s = %{db: db, config: config, claims: %{}, polled: %{}}
      {:ok, Map.merge(s, Reader.loop(opts)), {:continue, :settle}}
    else
      {:error, reason} -> {:stop, {:dir, reason}}
      refused -> {:stop, refused}
    end
  end

  @impl true
  def handle_continue(:settle, s), do: {:noreply, s |> settle() |> kept()}

  # F-760: once its rows are settled, a turn kept `starting` for a service whose row is ended or
  # refused goes back. Any other holder is a job's.
  defp kept(s) do
    Held.give_back_kept(s.config.copies, "Services", fn
      "service:" <> name ->
        case Table.get(s.db, name) do
          nil -> :no_row
          %{state: state} when state in ~w(ended refused) -> :settled
          %{state: state} -> {:owed, state}
        end

      _job ->
        :other
    end)

    s
  end

  @impl true
  def handle_cast(:cue, s), do: {:noreply, Skip.tick(__MODULE__, s, &settle/1)}

  @impl true
  def handle_info(:tick, s), do: {:noreply, Reader.tick(__MODULE__, s, &{:ok, settle(&1)})}

  # A follow's process ended: its claim is cleared at the next settle, which clears every claim
  # no live follow holds.
  def handle_info({:DOWN, _ref, :process, pid, _reason}, s),
    do: {:noreply, %{s | claims: Map.delete(s.claims, pid)}}

  # Every write of a row after the start: the row, then its cue.
  defp written(s, row) do
    :ok = Table.put(s.db, row)
    s.notify.(%{topic: "services", ids: [row.name]})
    :ok
  end

  @impl true
  def handle_call(request, from, state) do
    # A read takes no write lock, so its answer never says the store is busy.
    if read?(request),
      do: handle_request(request, from, state),
      else: Skip.call(state, fn -> handle_request(request, from, state) end)
  end

  defp read?(:rows), do: true
  defp read?({:get, _name}), do: true
  defp read?(_request), do: false

  defp handle_request(:config, _from, s), do: {:reply, {:ok, s.config}, s}
  defp handle_request(:rows, _from, s), do: {:reply, Table.all(s.db), s}
  defp handle_request({:get, name}, _from, s), do: {:reply, Table.get(s.db, name), s}

  defp handle_request({:ask, %{name: name} = row}, _from, s) do
    case Table.get(s.db, name) do
      %{state: state} when state not in ~w(ended refused) ->
        {:reply, {:refused, {:service_exists, name}}, s}

      _ ->
        case local_holder(s.db, row) do
          nil -> {:reply, written(s, row), s}
          holder -> {:reply, {:refused, {:local_taken, holder}}, s}
        end
    end
  end

  defp handle_request({:put, name, fields, expect}, _from, s),
    do: {:reply, put_row(s, name, fields, expect), s}

  defp handle_request({:started, name, seen, fwd_until}, _from, s),
    do: {:reply, started_row(s, name, seen, fwd_until), s}

  defp handle_request({:hold_forward, name, expect, fields, dead_first}, _from, s),
    do: {:reply, hold_forward(s, name, expect, fields, dead_first), s}

  # One follow at a time (`Follow.tla`'s `OneFollow`): the claim is written only on a running
  # row with none, and the follow's process is watched, so its end frees the row.
  defp handle_request({:claim, name, pid}, _from, s) do
    case put_row(s, name, %{claim: claim_of(pid)}, %{state: "running", claim: nil}) do
      {:ok, row} ->
        ref = Process.monitor(pid)
        {:reply, {:ok, row}, %{s | claims: Map.put(s.claims, pid, ref)}}

      {:refused, {:changed, %{claim: held}}} when is_binary(held) ->
        {:reply, {:refused, {:following, held}}, s}

      other ->
        {:reply, other, s}
    end
  end

  defp handle_request({:unclaim, name, pid}, _from, s) do
    {ref, claims} = Map.pop(s.claims, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    {:reply, put_row(s, name, %{claim: nil}, %{claim: claim_of(pid)}), %{s | claims: claims}}
  end

  # The live service whose forward holds the local port the new row asks for.
  defp local_holder(_db, %{local: nil}), do: nil

  defp local_holder(db, %{local: local, name: name}) do
    Enum.find_value(Table.all(db), fn r ->
      if r.local == local and r.name != name and r.state not in ~w(ended refused), do: r.name
    end)
  end

  defp put_row(s, name, fields, expect) do
    case Table.get(s.db, name) do
      nil ->
        {:refused, {:no_service, name}}

      row ->
        if Map.take(row, Map.keys(expect)) == expect do
          row = Map.merge(row, fields)
          :ok = written(s, row)
          {:ok, row}
        else
          {:refused, {:changed, Map.take(row, Map.keys(expect))}}
        end
    end
  end

  # In this process, with short reads: a start a restart cut is settled once its deadline has
  # passed; then a forward's start or reopen past its deadline; then each end (one such a
  # start's owner's end made too) is sent again and done once both sockets read dead. A row
  # unread waits for the next cue.
  defp settle(s) do
    for states <- [~w(starting), ~w(running gone), ~w(ending restarting)],
        row <- Table.all(s.db),
        row.state in states do
      with {:ok, ctx} <- context_of(s.config, row, @settle_read) do
        settle_row(s, ctx, row)
      end
    end

    s |> unclaim_gone() |> poll()
  end

  defp claim_of(pid), do: inspect(pid)

  # A claim no live follow holds, as after a restart of the framework, is cleared
  # (`Follow.tla`'s `Settle`), so the next wake-up can follow.
  defp unclaim_gone(s) do
    live = Enum.map(Map.keys(s.claims), &claim_of/1)

    for %{claim: claim} = row <- Table.all(s.db),
        claim != nil,
        claim not in live,
        do: put_row(s, row.name, %{claim: nil}, %{claim: claim})

    s
  end

  # The bounded poll (`:follow_poll`, ms): each running following service with no follow under
  # way is woken once per period, in a process of its own, since a follow outlasts a settle.
  defp poll(%{config: %{follow_poll: nil}} = s), do: s

  defp poll(s) do
    at = mono()
    services = self()

    due =
      for %{follow: branch, state: "running", claim: nil, name: name} <- Table.all(s.db),
          branch != nil,
          at - Map.get(s.polled, name, at - s.config.follow_poll) >= s.config.follow_poll,
          do: name

    acts = s.config.acts
    for name <- due, do: spawn(fn -> polled(acts, name, follow(services, name)) end)

    %{s | polled: Map.merge(s.polled, Map.new(due, &{&1, at}))}
  end

  # A poll's follow has no caller to answer, so any answer but a swap, nothing to follow, or
  # another follow under way is an act on the service, `follow`: a fetch, a prepare or a swap
  # that failed or had no answer is seen, never dropped (F-732).
  defp polled(_acts, _name, {:ok, _}), do: :ok
  defp polled(_acts, _name, {:refused, {:following, _}}), do: :ok
  defp polled(nil, _name, _answer), do: :ok

  defp polled(acts, name, answer) do
    outcome = if match?({:refused, _}, answer), do: :failed, else: :unknown
    Acts.record(acts, "services", "service:" <> name, :follow, outcome, reason: answer)
  end

  # A service with no owner goes to its project's main session, or ends with it once it ended
  # ("Agents working together", F-752). With no main session, or more than one live, it waits.
  defp settle_row(s, _ctx, %{state: state, owner: nil} = row) when state in ~w(running gone) do
    with {:ok, mains} <- Grants.project_mains(s.config.grants, row.project) do
      case Enum.reject(mains, s.config.ended) do
        [main] -> adopt(s, row, %{owner: main}, main)
        [] when mains != [] -> adopt(s, row, ending(), hd(mains))
        _ -> {:refused, {:project_mains, mains}}
      end
    end
  end

  defp settle_row(s, ctx, %{state: "starting"} = row) do
    Held.settle_cut(ctx, row.start_until, fn :cut -> read_held(ctx, @settle_read) end, fn seen ->
      started_row(s, row.name, seen, now())
    end)
  end

  # A forward whose call a restart cut: open if its own ssh holds the port, else failed; a
  # forward that failed at its start ends the service.
  defp settle_row(s, %{ws: %{}} = ctx, %{state: "running", fwd: fwd} = row)
       when fwd in ~w(starting reopening) do
    if now() >= row.start_until do
      case forward_read(ctx.ws, row, now()) do
        :open ->
          put_row(s, row.name, %{fwd: "open", opens: row.opens + 1}, claim(row))

        {:failed, _} ->
          _ = end_forward(ctx.ws, row)
          put_row(s, row.name, failed(row), claim(row))
      end
    end
  end

  # A row whose process ended on its own says so, its forward ended (`Team.tla`'s GoneSaid). Its
  # owner stops or restarts it. A host unread leaves it for the next settle.
  defp settle_row(s, ctx, %{state: "running"} = row) do
    with {:ok, :ended} <- Holder.Process.dead_by(ctx.procs, ctx.name, mono()),
         :ok <- end_forward_of(ctx, row),
         do: put_row(s, row.name, %{state: "gone"}, Map.take(row, [:state, :pid, :started]))
  end

  defp settle_row(_s, _ctx, %{state: "gone"}), do: :ok

  # A swap under way holds its row: its follow's own call ends the old program and starts the
  # new one. Only a row no live follow holds was cut (`Follow.tla`'s `Settle`). Ending it here
  # cleared its owner under the swap (F-732).
  defp settle_row(s, ctx, %{state: "restarting", claim: claim} = row) when is_binary(claim) do
    if Enum.any?(Map.keys(s.claims), &(claim_of(&1) == claim)),
      do: :ok,
      else: settle_end(s, ctx, row)
  end

  defp settle_row(s, ctx, row), do: settle_end(s, ctx, row)

  # A restart a restart cut is ended, not started again; KILL once the end's grace has passed.
  # Every path in passes here: a restart's call may still run until its end's own bound
  # (`end_until`, KILL's wait and one call), and such a row is left to that call (F-752).
  defp settle_end(s, ctx, row) do
    signal = if now() < (row.end_until || 0), do: "TERM", else: "KILL"
    call = now() < (row.end_until || 0) + @restart_call

    with false <- row.state == "restarting" and call,
         :ok <- end_forward_of(ctx, row),
         :ok <- send_end(ctx, row, signal),
         :ok <- ended(Holder.Process.dead_by(ctx.procs, ctx.name, mono(), group: true)),
         do: put_row(s, row.name, @ended, %{state: row.state})
  end

  defp failed(%{fwd: "starting"}),
    do: %{fwd: "failed", state: "ending", end_until: now() + @grace}

  defp failed(_reopening), do: %{fwd: "failed"}

  # A settled start, written; one that lands after its owner's end is taken as that end takes
  # it (`Copy.tla`'s `OwnerSeen`): handed to the owner's parent with `keep`, else ended. Read in
  # the same call as the write, so the owner's end either sees `running` or is seen here. A
  # forwarded service's row says its forward is starting, until `fwd_until`, in the same write.
  defp started_row(s, name, seen, fwd_until) do
    fields = start_fields(seen)

    fields =
      if fields.state == "running" and forwarded?(s.config, Table.get(s.db, name) || %{}),
        do: Map.merge(fields, %{fwd: "starting", start_until: fwd_until}),
        else: fields

    with {:ok, row} <- put_row(s, name, fields, %{state: "starting"}) do
      if row.state == "running" and s.config.ended.(row.owner),
        do: put_row(s, name, taken(s.config.grants, row), %{state: "running"}),
        else: {:ok, row}
    end
  end

  defp taken(grants, row) do
    with true <- row.keep, {:ok, parent} <- Grants.parent(grants, row.owner) do
      %{owner: parent}
    else
      _ -> ending()
    end
  end

  defp ending, do: %{state: "ending", owner: nil, end_until: now() + @grace}

  # The rule's write, then an act that says it: actor `services`, act `adopted`, the main session
  # in its detail, and whether the row now ends.
  defp adopt(s, row, fields, main) do
    with {:ok, _} = ok <- put_row(s, row.name, fields, %{state: row.state, owner: nil}) do
      detail = %{main: main, project: row.project, ends: fields[:state] == "ending"}

      if s.config.acts,
        do:
          Acts.record(s.config.acts, "services", "service:" <> row.name, :adopted, :verified,
            detail: detail
          )

      ok
    end
  end

  # What a settled start says the row is.
  defp start_fields({:ok, {pid, from, started}}),
    do: %{state: "running", pid: pid, started: started, log_from: from}

  defp start_fields({:ok, :gone}), do: @ended
  defp start_fields(_none_or_refused), do: %{@ended | state: "refused"}
end
