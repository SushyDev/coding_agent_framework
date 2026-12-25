defmodule CodingAgentFramework.Registry do
  @moduledoc """
  Reads Claude Code's `<config>/sessions/*.json` for every account the framework holds on one
  host, and writes what it reads to `CodingAgentFramework.Registry.Table`, which it alone
  writes. A reader on `CodingAgentFramework.Reader`.

  The caller's supervision tree starts one `Registry` per host, with no name, over every
  account, so an agent is found whichever account it runs in, and a move between accounts never
  hides one. The files are read through `CodingAgentFramework.Shell`, so a host over ssh is read
  the same way. A held agent's pid comes from here: dtach does not report it.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> File.mkdir_p!(Path.join(dir, "sessions"))
      iex> File.write!(Path.join(dir, "sessions/7.json"), ~s({"pid": 7, "sessionId": "s7"}))
      iex> me = self()
      iex> host = CodingAgentFramework.Host.local("laptop", CodingAgentFramework.TestHost.program!(:kill))
      iex> {:ok, reg} = CodingAgentFramework.Registry.start_link(
      ...>   programs: CodingAgentFramework.TestHost.programs(host), accounts: %{"work" => dir},
      ...>   db: Path.join(dir, "registry.db"), notify: &send(me, &1))
      iex> CodingAgentFramework.Registry.rows(reg, "work")
      :unread
      iex> {:ok, %{files: 1, problems: 0, ids: [id]}} = CodingAgentFramework.Registry.read(reg)
      iex> receive do: (cue -> cue)
      %{topic: "registry:laptop:work", ids: [id]}

  Each read lists every account's files and reads them in one shell command, checks every pid,
  and writes only the rows that changed, in one transaction.

  A row's `proc_start` is always in `Holder.Process`' one form, `LC_ALL=C TZ=UTC ps -o lstart=`
  with its runs of spaces made one, the form every check and signal of a start compares. Claude
  Code 2.1.322 writes that form on macOS, and on Linux a start in clock ticks since boot (F-246).
  A start in the `ps` form, or none, is checked by one `ps` for all of them
  (`Holder.Process.liveness/3`).

  **A start in ticks** (F-898, `model/tla/RegistryStart.tla`) is checked at every read by the
  shell that reads the files. After `<pid>.json` it reads that pid's stat file, with no program
  started, and the ticks are compared exactly, so a reused pid never passes. The `ps` form comes
  from `Holder.Process.from_ticks/3`, one more shell and one `ps` for all of them, and is kept in
  this process. So a read in which nothing moved starts one shell and no `ps`.

    * A kept form is used only at the boot time it was kept under, read after the stat files:
      `ps` counts from the boot time, and a clock step moves it.
    * When any live pair has no such form, one `ps` gives them all again, so a read never mixes
      the forms of two clocks. When that `ps` fails, each of them is `:unknown`.
    * A boot time that cannot be read keeps nothing. A pair leaves when its file does, and a
      start of this process begins with none.

  A process not live by its ticks has a row with no start, and its `alive` says why
  (`:replaced`, `:gone` or `:unknown`).

  A file that is gone has its row deleted. A file that cannot be
  parsed (half written, not JSON, a required key missing or of the wrong type) is not dropped:
  its row keeps the last good data, if any, and names the problem in `problem`. A read whose
  shell fails writes nothing and answers `{:unknown, reason}`.

  **The status line's reading** (F-347). Each session's row also has the effort and model its
  newest status line input named (`line_effort`, `line_model`): the same read takes
  `<config>/framework/status/<session id>.json` for each file's session, which the status line
  command that `CodingAgentFramework.Accounts.prepare/3` writes keeps
  (`CodingAgentFramework.Registry.SessionFile.line/1`).
  A session that drew none, a headless one say, reads nil for both; a reading half written keeps
  the last good one. A changed reading is a changed row, so it is cued as any change is. The row
  also keeps a digest of the reading's bytes (`line_digest`) and when a read first found them
  (`line_at`, ms), so a caller tells a draw made since a moment from one made before it
  (F-356): each draw's input names the session's running time, so no two draws have the same
  bytes.

  **A turn is followed** (F-281). With an `interval:`, a read that leaves a live file reading a
  turn in flight (`busy`, `shell` or `waiting`) reads again `follow:` ms after it (1 s by
  default, never later than the interval), at a tick or a call alike. So a turn's end shows in
  the table, and in the `Tracker`'s tree, within `follow` and one read's own time of the file
  saying it, whatever the interval: no other part's read is waited for. With every file idle
  or gone, the next read is the interval's.

  After a write that changed an account's rows, or its first read, it calls `notify` with a cue
  per account that names the topic and the row ids, never the data:
  `%{topic: "registry:<host>:<account>", ids: ids}`. The cue is a plain function so the library
  needs no PubSub; an embedding app passes, for example,
  `&Phoenix.PubSub.broadcast(MyApp.PubSub, &1.topic, &1)`. It must not raise.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Store.Skip
  alias CodingAgentFramework.{Holder, Programs, Reader, Shell, Store}
  alias CodingAgentFramework.Registry.{SessionFile, Table}

  @timeout 10_000
  @follow 1_000
  # The statuses of a turn in flight, whose end a read follows (F-281).
  @in_flight ~w(busy shell waiting)
  @account "\0caf-account\0"
  @mark "\0caf-file\0"
  @stat "\0caf-stat\0"
  @boot "\0caf-boot\0"
  @line "\0caf-line\0"
  @line_keys [:line_effort, :line_model, :line_digest, :line_at]
  # Per account, a marker, then one listing and every file's bytes, each after a marker no JSON
  # text holds (a raw NUL). The arguments are the directory that stands for /proc, then the
  # accounts' config directories, in order. After the bytes of `<pid>.json`, that pid's stat
  # line, and after everything the boot time, so a clock step before a stat read shows (F-898).
  # After a file's stat line, the status line reading of the session it names (F-347), if any:
  # its id is cut out of the bytes by sh alone, as the status line's command cuts it, and only
  # an id of letters, digits and dashes names a file, so no text in a file names a path.
  # sh's own `read` takes every file, so a read starts no process per file (F-850): a session
  # file's bytes with their trailing newlines cut, as `$(cat …)` gave them, and a status line
  # reading's as they are. A file that cannot be opened fails its redirection alone: `if !` is
  # not used for it, since bash then takes neither branch.
  @read Holder.Process.stat_sh() <>
          ~S"""
          n='
          '
          r=$1; shift
          for a in "$@"; do
            printf '\0caf-account\0'
            d="$a/sessions"
            if [ ! -d "$d" ]; then printf 'nodir'; continue; fi
            printf 'dir'
            for f in "$d"/*.json; do
              [ -f "$f" ] || continue
              printf '\0caf-file\0%s\0' "${f##*/}"
              t= l=
              { while IFS= read -r l; do t=$t$l$n; done; t=$t$l; } 2>/dev/null <"$f" ||
                { printf '\0caf-unreadable'; continue; }
              while :; do case $t in *"$n") t=${t%"$n"} ;; *) break ;; esac; done
              printf '%s' "$t"
              p=${f##*/}; p=${p%.json}
              case "$p" in ''|*[!0-9]*) ;; *) printf '\0caf-stat\0'; caf_stat "$r" "$p" ;; esac
              case "$t" in *'"sessionId"'*) ;; *) continue ;; esac
              i=${t#*'"sessionId"'}; i=${i#*'"'}; i=${i%%'"'*}
              case "$i" in ''|*[!A-Za-z0-9-]*) continue ;; esac
              s="$a/framework/status/$i.json"
              [ -f "$s" ] || continue
              printf '\0caf-line\0'
              l=
              { while IFS= read -r l; do printf '%s\n' "$l"; done; printf '%s' "$l"; } 2>/dev/null <"$s"
            done
          done
          printf '\0caf-boot\0'; caf_boot "$r"
          """

  @doc """
  Starts a `Registry`. Options: `programs:` (the host's `Programs`, naming its sh, env and
  ps), `accounts:` (each account's name to its config directory on the host), `db:` (this
  instance's SQLite path), and optionally `notify:` (a function of one cue), `read_mark:`
  (`Reader.mark/3`), `timeout:` (ms per shell run, default 10 s), `interval:` (ms between
  reads; without it, reads happen only on `read/2`), `follow:` (ms to the next read while a
  turn is in flight, default 1 s; only with an interval) and `proc:` (the directory read for a
  start in clock ticks, default `"/proc"`; a test names one of its own). It fails to start with
  `{:no_program, names}` when a program is missing.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The ms between its own reads, as `interval:` gave them: `{:ok, ms}`, or `{:ok, nil}` when it
  reads only on `read/2`. `Delegates` asks it once, at its start, and refuses a `Registry` with
  none (F-877): no cue would tell it that a process ended.

      Registry.interval(registry)
      #=> {:ok, 2_000}
  """
  @spec interval(GenServer.server(), keyword) ::
          {:ok, pos_integer | nil} | {:refused, term} | {:unknown, term}
  def interval(registry, opts \\ []), do: call(registry, :interval, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `registry:<host>:<account>`.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(registry:*:*)

  @doc """
  Reads every account's session files, with a read that begins after this call. Returns `{:ok,
  %{files: n, problems: n, ids: ids}}` once that read's rows are written, where `ids` are the
  rows written, or `{:unknown, reason}` when the read failed. The calls made while a read runs
  share the next one, so a call waits for at most the rest of one read and one more (F-847).
  """
  @spec read(GenServer.server(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def read(registry, opts \\ []), do: call(registry, :read, opts)

  @doc """
  An account's rows as `Table.rows/3` gives them: `:unread` before its first read. It never
  waits for a read under way: the table holds every read that answered.
  """
  @spec rows(GenServer.server(), String.t(), keyword) ::
          :unread | {:ok, map} | {:refused, term} | {:unknown, term}
  def rows(registry, account, opts \\ []), do: call(registry, {:rows, account}, opts)

  @doc """
  The Claude Code processes that may run by the session files of config directories `dirs`, read
  once as a read of a `Registry` reads them, with `programs`' sh, env and ps, and nothing
  written (F-177): for a caller that holds no `Registry` of those directories, such as
  `bin/caf-import`. Each pid is checked by its start time (`Holder.Process.liveness/3`), never by
  its name. Answers `{:ok, %{live: pids, unknown: pids}}`: `unknown` holds a pid `ps` lists
  whose start time is not known, its file half written or naming none, or every pid when `ps`
  failed, so a caller that must be sure counts it as running. Or `{:unknown, reason}` when the
  read failed, and `{:refused, {:no_program, names}}`. It keeps no start, so it turns every live
  one in ticks into the `ps` form. Options `timeout:` (ms, default 10 s) and
  `proc:` (as `start_link/1` takes it).
  """
  @spec running(Programs.t(), [Path.t()], keyword) ::
          {:ok, %{live: [pos_integer], unknown: [pos_integer]}}
          | {:refused, term}
          | {:unknown, term}
  def running(%Programs{host: host} = programs, dirs, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    proc = proc_dir(opts)

    with {:ok, paths} <- Programs.take(programs, [:sh, :env, :ps]),
         {:ok, by_dir, seen} <- read_files(host, paths, proc, dirs, timeout) do
      procs =
        for files <- by_dir, {file, {bytes, _line}} <- files, uniq: true, do: proc(file, bytes)

      procs = Enum.reject(procs, &is_nil(elem(&1, 0)))
      reader = %{host: host, programs: paths, timeout: timeout, proc: proc, kept: nil}
      {judged, _kept} = judged(reader, procs, seen)
      alive = Map.new(judged, fn {proc, {alive, _start}} -> {proc, alive} end)
      pids = fn want -> for({{pid, _}, ^want} <- alive, uniq: true, do: pid) |> Enum.sort() end
      {:ok, %{live: pids.(:live), unknown: pids.(:unknown) -- pids.(:live)}}
    end
  end

  # A file that cannot be parsed still names its process: `<pid>.json`, with no start time.
  defp proc(file, bytes) do
    case parse(bytes, nil) do
      {%{pid: pid, proc_start: start}, _problem} when is_integer(pid) -> {pid, start}
      _ -> {file_pid(file), nil}
    end
  end

  defp file_pid(file) do
    case Integer.parse(Path.rootname(file)) do
      {pid, ""} when pid > 0 -> pid
      _ -> nil
    end
  end

  defp proc_dir(opts), do: Keyword.get(opts, :proc, "/proc")

  # Each `{pid, start}` as a file gives it, to whether that process runs and its start in the
  # `ps` form, or nil, with the forms to keep: a start in ticks by its stat file, any other by
  # one `ps`.
  defp judged(reader, procs, seen) do
    {ticks, rest} = Enum.split_with(procs, fn {_, start} -> Holder.Process.ticks?(start) end)
    rest = Enum.map(rest, fn {pid, start} -> {{pid, start}, normal(start)} end)
    opts = Map.to_list(reader.programs) ++ [timeout: reader.timeout, proc: reader.proc]

    checked = for {{pid, _}, start} <- rest, do: {pid, start}
    alive = Holder.Process.liveness(reader.host, checked, opts)
    by_ps = Map.new(rest, fn {{pid, _} = proc, start} -> {proc, {alive[{pid, start}], start}} end)

    {by_ticks, kept} = by_ticks(reader, ticks, seen, opts)
    {Map.merge(by_ps, by_ticks), kept}
  end

  # F-898 (`RegistryStart.tla`): each pair is judged by its stat file's ticks at every read, a
  # kept one too (Break "TrustKept"). The live ones' forms are the kept ones only when each has
  # one under this read's boot time (Break "KeepAcrossStep"); else one `ps` gives them all anew.
  # Only pairs of this read's files are kept (Break "KeepGone").
  defp by_ticks(reader, ticks, seen, opts) do
    verdicts = Map.new(ticks, fn {pid, t} = proc -> {proc, by_stat(seen.stats[pid], t)} end)
    live = for {proc, verdict} <- verdicts, verdict in [:live, :unread], do: proc
    kept = kept_at(reader.kept, seen.boot)

    {forms, keep} =
      if Enum.all?(live, &(verdicts[&1] == :live and is_map_key(kept, &1))) do
        {Map.new(live, &{&1, {:live, kept[&1]}}),
         %{boot: seen.boot, forms: Map.take(kept, ticks)}}
      else
        {boot, forms} = Holder.Process.from_ticks(reader.host, live, opts)
        keep = for {proc, {:live, form}} <- forms, into: %{}, do: {proc, form}
        {forms, %{boot: boot, forms: keep}}
      end

    judged =
      Map.new(verdicts, fn {proc, verdict} ->
        case Map.get(forms, proc, verdict) do
          {:live, form} -> {proc, {:live, form}}
          other -> {proc, {other, nil}}
        end
      end)

    {judged, keep}
  end

  # A pid that no file is named by has no stat line in this read: `from_ticks/3` reads it.
  defp by_stat(nil, _ticks), do: :unread
  defp by_stat(readings, ticks), do: Holder.Process.judge_stats(readings, ticks)

  defp kept_at(%{boot: boot, forms: forms}, boot) when is_binary(boot), do: forms
  defp kept_at(_kept, _boot), do: %{}

  defp normal(nil), do: nil
  defp normal(start), do: Holder.Process.normal(start)

  defp call(registry, request, opts),
    do: Reader.call(registry, request, Keyword.get(opts, :timeout, 2 * @timeout), :no_registry)

  @impl true
  def init(opts) do
    %Programs{host: host} = programs = Keyword.fetch!(opts, :programs)
    accounts = opts |> Keyword.fetch!(:accounts) |> Enum.sort()

    with {:ok, paths} <- Programs.take(programs, [:sh, :env, :ps]),
         {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)) do
      cache =
        for {account, _} <- accounts,
            {:ok, %{rows: rows}} <- [Table.rows(db, host.name, account)],
            into: %{},
            do: {account, Map.new(rows, &{&1.file, Map.take(&1, Table.data_columns())})}

      state = %{
        host: host,
        accounts: accounts,
        db: db,
        cache: cache,
        programs: paths,
        timeout: Keyword.get(opts, :timeout, @timeout),
        proc: proc_dir(opts),
        follow: Keyword.get(opts, :follow, @follow),
        # The `ps` form of each start in ticks, and the boot time it holds at (F-898). Never
        # taken from the table, so nothing kept outlives this process.
        kept: nil,
        timer: nil,
        reading: nil,
        waiting: [],
        answer: nil
      }

      {:ok, Map.merge(state, Reader.loop(opts))}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  # A read's shell, parse and `ps` run in a process of their own, so `rows` never waits behind
  # them (F-847, `RegistryRead.tla`). A `read` made while one runs waits for the next, which
  # begins once that one ends and serves every call that waits: that read began after each of
  # them (`Fresh`). Only this process writes the table, and it writes a read's rows before it
  # answers any call that read serves (`RowsFresh`).
  @impl true
  def handle_call(:read, from, state),
    do: {:noreply, begin(%{state | waiting: [from | state.waiting]}, false)}

  def handle_call(:interval, _from, state), do: {:reply, {:ok, state.interval}, state}

  def handle_call({:rows, account}, _from, state),
    do:
      Skip.call(state, fn -> {:reply, Table.rows(state.db, state.host.name, account), state} end)

  @impl true
  # The first tick is `Reader.loop/1`'s; each later one names its timer, so a tick a nearer one
  # replaced, sent before its timer was canceled, reads nothing. A tick that comes during a read
  # takes that read as its own: its end arms the next tick.
  def handle_info(:tick, state), do: {:noreply, tick(state)}
  def handle_info({:tick, ref}, %{timer: {_, ref, _}} = state), do: {:noreply, tick(state)}
  def handle_info({:tick, _replaced}, state), do: {:noreply, state}

  # The reading process ends with its outcome. Any other end is a crash of its own: each call it
  # serves answers unknown, and this process lives on, as at a failed shell.
  def handle_info({:DOWN, ref, :process, _, why}, %{reading: %{ref: ref} = reading} = state) do
    outcome =
      case why do
        {:read, outcome} ->
          outcome

        crash ->
          Logger.error("Registry's read ended: #{inspect(crash)}")
          {:unknown, {:read_down, crash}}
      end

    {:noreply, ended(state, reading, outcome)}
  end

  defp tick(%{reading: nil} = state), do: begin(%{state | timer: nil}, true)
  defp tick(state), do: %{state | timer: nil, reading: %{state.reading | tick: true}}

  # A read begins when none runs, for every call that waits, or for a tick.
  defp begin(%{reading: nil, waiting: waiting} = state, tick) when waiting != [] or tick do
    reader = Map.take(state, [:host, :programs, :timeout, :proc, :accounts, :cache, :kept])
    {pid, ref} = spawn_monitor(fn -> exit({:read, take(reader)}) end)
    reading = %{pid: pid, ref: ref, sharers: waiting, tick: tick}
    %{state | reading: reading, waiting: []}
  end

  defp begin(state, _tick), do: state

  # Writes a read's rows, then answers each call it serves. A busy store answers them
  # `{:unknown, :store_busy}` and, for a tick's read, skips it (F-469); the next tick is armed
  # either way, and a read begins for the calls that came during this one.
  defp ended(state, reading, outcome) do
    # The starts a read found hold whether or not its rows could be written.
    state = with {:ok, {_, _, kept}} <- outcome, do: %{state | kept: kept}, else: (_ -> state)

    run = fn state ->
      case outcome do
        {:ok, taken} -> write(state, taken)
        other -> %{state | answer: other}
      end
    end

    busy = %{state | answer: {:unknown, :store_busy}}

    state =
      if reading.tick,
        do: Skip.tick(__MODULE__, busy, run),
        else: elem(Skip.call(busy, fn -> {:reply, :ok, run.(busy)} end), 2)

    for from <- reading.sharers, do: GenServer.reply(from, state.answer)
    %{state | answer: nil, reading: nil} |> schedule(reading.tick) |> begin(false)
  end

  # The next tick: the interval's, or `follow`'s while a file reads a turn in flight, so its end
  # is read soon whichever part read last (F-281). A call's read only brings an armed tick nearer.
  defp schedule(%{interval: nil} = state, _ticked), do: state

  defp schedule(state, ticked) do
    delay =
      if in_flight?(state.cache), do: min(state.follow, state.interval), else: state.interval

    due = System.monotonic_time(:millisecond) + delay

    case state.timer do
      {_, _, at} when not ticked and at <= due ->
        state

      armed ->
        with {timer, _, _} <- armed, do: Process.cancel_timer(timer)
        ref = make_ref()
        %{state | timer: {Process.send_after(self(), {:tick, ref}, delay), ref, due}}
    end
  end

  defp in_flight?(cache) do
    Enum.any?(cache, fn {_account, files} ->
      Enum.any?(files, fn {_file, row} -> row[:alive] == :live and row[:status] in @in_flight end)
    end)
  end

  # In the reading process: every account's files, parsed against the rows as they were when the
  # read began (no other read writes them meanwhile), and each process judged.
  defp take(reader) do
    {names, dirs} = Enum.unzip(reader.accounts)

    case read_files(reader.host, reader.programs, reader.proc, dirs, reader.timeout) do
      {:ok, by_dir, seen} -> {:ok, judge(reader, names |> Enum.zip(by_dir) |> Map.new(), seen)}
      other -> other
    end
  end

  # Each directory's session files, by file name, in one shell command, in the order given, and
  # what that shell saw of the processes: each pid's stat readings, one per file named by it,
  # and the boot time.
  defp read_files(host, programs, proc, dirs, timeout) do
    args = ["-c", @read, "sh", proc | dirs]

    case Shell.run(host, programs.sh, args, timeout: timeout) do
      {:ok, %{status: 0, output: out}} ->
        with [out, boot] <- :binary.split(out, @boot),
             [_ | parts] when length(parts) == length(dirs) <-
               :binary.split(out, @account, [:global]) do
          {by_dir, stats} = parts |> Enum.map(&files/1) |> Enum.unzip()
          stats = stats |> Enum.concat() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
          {:ok, by_dir, %{stats: stats, boot: Holder.Process.boot(boot)}}
        else
          _ -> {:unknown, {:sh, 0, out}}
        end

      {:ok, %{status: status, output: out}} ->
        {:unknown, {:sh, status, out}}

      other ->
        other
    end
  end

  defp files("nodir"), do: {%{}, []}

  # Each file's name to its bytes and its session's status line reading, nil for none; and the
  # stat reading of each pid that names a file.
  defp files("dir" <> rest) do
    read =
      for chunk <- :binary.split(rest, @mark, [:global]), chunk != "" do
        [name | bytes] = :binary.split(chunk, "\0")
        {bytes, line} = cut(List.first(bytes, ""), @line)
        {bytes, stat} = cut(bytes, @stat)
        {name, {bytes, line}, stat}
      end

    {Map.new(read, fn {name, file, _} -> {name, file} end),
     for({name, _, stat} <- read, stat, do: {file_pid(name), Holder.Process.stat(stat)})}
  end

  defp cut(bytes, mark) do
    case :binary.split(bytes, mark) do
      [bytes, rest] -> {bytes, rest}
      [bytes] -> {bytes, nil}
    end
  end

  # Each file's row, with its process judged, the time of the read, and the starts to keep.
  defp judge(reader, by_account, seen) do
    at = System.os_time(:millisecond)

    parsed =
      Map.new(by_account, fn {account, files} ->
        cached = Map.get(reader.cache, account, %{})

        {account,
         Map.new(files, fn {file, {bytes, line}} ->
           {row, problem} = parse(bytes, cached[file])
           {file, {Map.merge(row, line(line, cached[file], at)), problem}}
         end)}
      end)

    procs =
      for {_, files} <- parsed,
          {_, {row, _}} <- files,
          is_integer(row.pid),
          uniq: true,
          do: {row.pid, row.proc_start}

    {judged, kept} = judged(reader, procs, seen)

    rows =
      Map.new(parsed, fn {account, files} ->
        {account,
         Map.new(files, fn {file, {row, problem}} ->
           {live, start} = Map.get(judged, {row.pid, row.proc_start}, {:unknown, nil})
           {file, Map.merge(row, %{problem: problem, alive: live, proc_start: start})}
         end)}
      end)

    {rows, at, kept}
  end

  # The table's write of a read's rows, then their cues; the answer for its calls in `answer`.
  defp write(state, {rows, at, _kept}) do
    writes =
      for {account, files} <- rows do
        problems = Enum.count(files, fn {_, row} -> row.problem end)
        read = [read_at: at, files: map_size(files), problems: problems]
        changes = Reader.diff(Map.get(state.cache, account, %{}), files)
        {[host: state.host.name, account: account], changes, read}
      end

    results = Reader.write(Table.meta(), state.db, writes)

    for %{scope: [host: host, account: account]} = result <- results do
      topic = "registry:#{host}:#{account}"
      Reader.cue(state.notify, topic, result)
      Reader.mark(state, topic, at)
    end

    all = rows |> Map.values() |> Enum.flat_map(&Map.values/1)
    summary = %{files: length(all), problems: Enum.count(all, & &1.problem)}
    answer = {:ok, Map.put(summary, :ids, Enum.flat_map(results, & &1.ids))}
    %{state | cache: rows, answer: answer}
  end

  # A row's data and its problem as text; a file that cannot be parsed keeps its last good data.
  defp parse(bytes, cached) do
    {bytes, unreadable} =
      case :binary.split(bytes, "\0caf-unreadable") do
        [bytes, _] -> {bytes, true}
        [bytes] -> {bytes, false}
      end

    case {unreadable, SessionFile.parse(bytes)} do
      {true, _} -> {last_good(cached), Store.text(:unreadable)}
      {false, {:ok, row}} -> {Map.drop(row, [:problems]), problems(row.problems)}
      {false, {:malformed, reason}} -> {last_good(cached), Store.text(reason)}
    end
  end

  # The session's status line reading: none without its file, and the last good one while the
  # file is half written (the command writes it in place). Its digest tells one draw from
  # another (F-356): each draw's input has the session's running time, so two never have the
  # same bytes. `line_at` is when this read first found those bytes, kept while they stay.
  defp line(nil, _cached, _at), do: Map.new(@line_keys, &{&1, nil})

  defp line(bytes, cached, at) do
    case SessionFile.line(bytes) do
      {:ok, line} ->
        digest = :crypto.hash(:sha256, bytes) |> binary_part(0, 16) |> Base.encode16(case: :lower)
        same = cached != nil and cached[:line_digest] == digest
        Map.merge(line, %{line_digest: digest, line_at: if(same, do: cached[:line_at], else: at)})

      {:malformed, _} ->
        Map.merge(line(nil, nil, at), Map.take(cached || %{}, @line_keys))
    end
  end

  defp problems([]), do: nil
  defp problems(list), do: Store.text(list)

  defp last_good(nil), do: SessionFile.fields() |> Map.new(&{&1, nil}) |> Map.put(:extra, %{})
  defp last_good(row), do: Map.drop(row, [:problem, :alive])
end
