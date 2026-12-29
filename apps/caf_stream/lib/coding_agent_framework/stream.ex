defmodule CodingAgentFramework.Stream do
  @moduledoc """
  The host's one writer for headless delegates: it writes lines into each delegate's stdin and
  reads its event log, built against `model/tla/Stream.tla` ("Headless delegates" in
  `docs/design.md`). The caller's supervision tree starts one per host, with no name. It writes
  `CodingAgentFramework.Stream.Table`, which it alone writes, and after a write that changed rows
  `notify` gets a cue `%{topic: "stream:<host>", ids: ids}`.

  Each delegate has a directory `<home>/streams/<session>/` with a FIFO `in.<n>` per process, the
  log `events.jsonl` and spool files `out/<uuid>.json`; `follow/5` makes them before the
  delegate is held. A write marks its row, spools the line, and starts the claim command
  `exec 3<spool && rm spool && exec cat <&3 >fifo`, only for a live delegate and under the
  write's deadline. Removing the spool is the claim: a line is never written twice, never cut by
  the framework, and a restart claims again only what no claim took. `take_back/4` takes a line
  that no claim took out of the spool for good. `read/2` folds the whole
  lines of each log from its saved offset (`CodingAgentFramework.Stream.Fold`).

  A read that fails changes one thing: a compaction that ran reads unknown (F-884,
  `Compaction.tla`), as it does at this process's start, until a read reaches the log's end again.

  The log is not synced as its row is, so a loss of power can take its end, and a person can cut
  it (F-974, `StreamCut.tla`). Before each read the byte before the offset is looked at. It is a
  newline: `Fold.take/2`, the one that moves an offset, stops behind one. Another byte, or none,
  says that the offset's place is gone. No read goes on from there: with the process alive it
  answers `{:unknown, {:log_place_gone, offset}}` and the offset stays; with the process gone
  the log counts as read, so its exit settles as any other. A follow again then starts at the
  log's end. The row counts such places (`cuts`), and each is said once in the app's log. Lines
  lost behind the offset can't be seen. `Stream` reads the file itself, so its host is the one
  it runs on: programs of a host over ssh stop its start with `{:not_local, host}`.

  Nothing here kills a process: an end is the `end_session` line, and a claim still waiting past
  its deadline is `Shell`'s to end, by its pid.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Store.Skip
  alias CodingAgentFramework.{Holder, Host, Programs, Reader, Shell}
  alias CodingAgentFramework.Stream.{Fold, Interrupt, Line, Spool, Table}

  @timeout 5_000
  # How long a background command's end waits for the init of the turn it begins (F-204).
  @wake 30_000
  # The process's own FIFO ($4), and a last line a death cut ended with a newline, so the next
  # process's first event is a line of its own. `$(…)` drops a trailing newline, so it is empty
  # when the log already ends with one. A mark an earlier FIFO of that name left (a lost store, a
  # folder used again) goes first: it would let a claim go before this process has opened its own.
  @follow ~S"""
  "$2" -p "$1/out" && "$6" -f "$1/$4.open" && { [ -p "$1/$4" ] || "$3" "$1/$4"; } || exit
  log="$1/events.jsonl"
  [ -s "$log" ] || exit 0
  [ -z "$("$5" -c 1 "$log")" ] || printf '\n' >> "$log"
  """
  @tail ~S"""
  [ -f "$1" ] || { printf 'nofile'; exit 0; }
  printf 'file'
  exec "$2" -c "+$3" "$1"
  """

  @doc """
  Starts a `Stream`. A session whose stored row is no fold at all (F-978) is logged here, once, and
  neither read nor written: where its log was read to, and which messages went in, is not known,
  and a new fold in its place would send them again. Every call that names it answers
  `{:unknown, {:row_unreadable, session}}`, and the host's other sessions are followed as before.

  Options: `programs:` (naming sh, rm, mv, cat, tail, mkdir, mkfifo and sleep),
  `holder:` (the `Holder` whose sockets hold the delegates), `home:` (the framework home on the
  host), `db:`, and optionally `notify:`, `read_mark:` (`Reader.mark/3`), `interval:` (ms between reads, as `read/2` reads;
  without it, reads happen only on `read/2`, and a `Delegates` given this `Stream` refuses to
  start, since it never asks for a read of every log: `interval/2`), `timeout:` (ms per shell
  run, default 5 s) and
  `wake:` (ms a delegate whose background command ended while its turn read ended reads busy,
  waiting for the `system`/`init` of the turn the end begins, default 30 s; past it the turn
  reads ended again and the fold counts it in `unwoken`, `Fold.unwake/3`).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `stream:<host>`.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(stream:*)

  @doc ~S"""
  A delegate's directory under `home`.

      iex> CodingAgentFramework.Stream.dir("/h", "s1")
      "/h/streams/s1"
  """
  @spec dir(String.t(), String.t()) :: String.t()
  def dir(home, session), do: Path.join([home, "streams", session])

  @doc ~S"""
  A delegate's event log under `home`, which `Stream` reads by byte offset.

      iex> CodingAgentFramework.Stream.log("/h", "s1")
      "/h/streams/s1/events.jsonl"
  """
  @spec log(String.t(), String.t()) :: String.t()
  def log(home, session), do: Path.join(dir(home, session), "events.jsonl")

  @doc """
  Every delegate's event log there is under `home`. `Stream` keeps an offset into each and
  nothing that tells it the bytes before it moved, so a home move keeps these files as they
  are and journals them, never rewriting a path in them (F-815).
  """
  @spec logs(String.t()) :: [String.t()]
  def logs(home) do
    case File.ls(Path.join(home, "streams")) do
      {:ok, names} ->
        for name <- Enum.sort(names), path = log(home, name), File.regular?(path), do: path

      {:error, _} ->
        []
    end
  end

  @doc """
  Makes `session`'s directory and its next process's FIFO and starts following it: its dtach
  socket is `socket` in the holder, and `transcript` is its transcript's path, read only to
  settle a message at its exit. Answers `{:ok, %{dir: dir, fifo: fifo}}`; the process reads
  `fifo` (`ClaudeCLI.wrapper/4`), and every claim from now on names it.

  Following a session again, for a resume, keeps its row and offset, so the resumed process's
  events are read from where the last one's ended. An exit not yet seen is seen first, so its
  messages settle; a last line the exit cut is ended with a newline; the row's turn is ended
  and it waits for the new process: `held/3`, or its socket seen live, then its own
  `system`/`init`. The new FIFO is `in.<n>`, `n` the resumes so far, so a line left waiting
  for an earlier process never reaches this one. A session whose socket still lives is refused
  as `{:live, socket}`.

      Stream.follow(stream, "6f1c…", "reviewer", "/…/6f1c….jsonl")
      #=> {:ok, %{dir: "/srv/caf/home/streams/6f1c…", fifo: "/srv/caf/home/streams/6f1c…/in.0"}}
  """
  def follow(stream, session, socket, transcript, opts \\ []),
    do: call(stream, {:follow, session, socket, transcript}, opts)

  @doc """
  Tells `Stream` that `Sessions` held `session`'s process: its exit is seen from now on, even if
  no read finds its socket live first. Answers `{:ok, :seen}`, or `{:refused, :gone}` when its
  exit was already seen, or `{:refused, :not_followed}`.
  """
  def held(stream, session, opts \\ []), do: call(stream, {:held, session}, opts)

  @doc """
  Writes one line: `{:message, text}` (or `{:message, uuid, text}` to keep a uuid on a resend),
  `{:answer, request_id, :allow | {:deny, message}}`, `:interrupt` or `:end_session`. Option
  `:timeout` is the write's deadline (default 5 s).

  Answers `{:ok, %{uuid: uuid}}` once the line is in the pipe; `{:refused, reason}` when nothing
  was written and the row is as it was (`{:spool, posix}` when the line's file could not be written, as
  on a full disk, `:not_live`, `:turn_running`, `:message_waiting`,
  `{:undelivered, uuid}`, `:ending`, `:no_request`, `:gone`, …, as `Fold.check/2` says);
  `{:unknown, reason}` when the row is marked and the line may or may not go in: the replay, a
  later claim or the exit settles it. A message found undelivered at an exit goes again, first,
  as `{:message, uuid, text}` with its own uuid.
  """
  def write(stream, session, line, opts \\ []) do
    deadline = Keyword.get(opts, :timeout, @timeout)
    call(stream, {:write, session, line, deadline}, timeout: 3 * deadline)
  end

  @doc """
  Takes message `uuid` back, so that it can go in no more (`StreamLink.tla`, rule 5), also once
  its process is gone. For an end that waits for nothing: the caller ends the process next, so
  the turn the message was marked for still reads as running. Option `:timeout` bounds the
  rename (default 5 s); a write under way is waited for first, within its own deadline.

  Answers `{:ok, :back}` when no claim took the line and none ever will: the message reads
  `undelivered`. Asked again, it answers the same, until the message is written again.
  `{:refused, :claimed}` when a claim was first: the log and the transcript say what became of
  the message. `{:refused, :no_message}` when it was never marked, `{:refused, :not_followed}`,
  or `{:unknown, reason}` when it may or may not be back: ask again.

  A loss of power may undo a claim's remove, so after one `{:ok, :back}` proves nothing of a
  message marked before it (rule 4). The caller knows of it, not `Stream`.

      Stream.take_back(stream, "6f1c…", "0b7e…")
      #=> {:ok, :back}
  """
  def take_back(stream, session, uuid, opts \\ []) do
    deadline = Keyword.get(opts, :timeout, @timeout)
    call(stream, {:take_back, session, uuid, deadline}, timeout: 3 * deadline)
  end

  @doc """
  Passes over message `uuid`, which reads undelivered, so that others go in though it never does
  (`PassedOver.tla`). Only for a caller that stored what became of the message: a node, which sends
  none again. `Mailbox` writes its own again instead.

  Answers `{:ok, :passed}`, and the same when asked again. `{:refused, {:message, state}}` when the
  message does not read undelivered, `{:refused, :no_message}` when it was never marked,
  `{:refused, :not_followed}`, or `{:unknown, reason}`: ask again.

      Stream.pass_over(stream, "6f1c…", "0b7e…")
      #=> {:ok, :passed}
  """
  def pass_over(stream, session, uuid), do: call(stream, {:pass_over, session, uuid}, [])

  @doc """
  Puts the messages `uuids` into the fold of `session`'s turn that runs, before the answer to a tool
  call's hook takes their text there (`HostNow.tla`, Folds). The log is read to its end first, so the
  next result is that turn's, and `Fold` gives it to them. The caller holds the hook meanwhile.

  The read and the wait for `Stream` end within `timeout:` (ms, required). A read's shell run gets
  what is left of it less `Shell.bound/1`'s 1.5 s, so with less than about 2 s it is `unknown`.
  `{:ok, :in}`, or
  `{:refused, reason}` when nothing was put in: `:late`, `:no_turn`, `:gone`, `:not_followed`, or
  `:duplicate_uuid`. After `{:unknown, reason}` they may be in: the caller calls `unhook/3`.

      Stream.hook(stream, "6f1c…", ["0b7e…"], timeout: 3_000)
      #=> {:ok, :in}
  """
  def hook(stream, session, uuids, opts) do
    ends = System.monotonic_time(:millisecond) + Keyword.fetch!(opts, :timeout)
    call(stream, {:hook, session, uuids, ends}, opts)
  end

  @doc """
  Takes the messages out of the fold that `hook/4` put in. Answers `{:ok, :out}`, also when none was
  there, or `{:unknown, reason}`: ask again. `opts`: `timeout:` (ms).

      Stream.unhook(stream, "6f1c…", ["0b7e…"])
      #=> {:ok, :out}
  """
  def unhook(stream, session, uuids, opts \\ []),
    do: call(stream, {:unhook, session, uuids}, opts)

  @doc """
  Interrupts the turn that message `uuid` began, and no other message's (`HostInterrupt.tla`). In one step
  it reads the log to its end, looks (`Interrupt.ask/3`), and writes one line with the request id `id`.

  `{:ok, :asked}`: the row has the interrupt, and `Interrupt.outcome/2` says from the fold what came of it.
  The same `id` again answers the same and writes nothing. `{:refused, reason}` when nothing was written:
  `:late`, `:not_followed`, or a reason of `ask/3`. `{:unknown, reason}` when the log could not be read, and
  nothing was written, or when `Stream` did not answer: ask again with the same `id`.

  All of it ends within `timeout:` (ms, required). A line that may not have been written by then is never
  written later, since another turn may run: the next read takes it back, or finds that it went in.

      Stream.interrupt_turn(stream, "6f1c…", "interrupt-5f:17:2", "0b7e…", timeout: 5_000)
      #=> {:ok, :asked}
  """
  def interrupt_turn(stream, session, id, uuid, opts) do
    ends = System.monotonic_time(:millisecond) + Keyword.fetch!(opts, :timeout)
    call(stream, {:interrupt_turn, session, id, uuid, ends}, opts)
  end

  @doc "Interrupts the delegate's turn: `write(stream, session, :interrupt, opts)`."
  def interrupt(stream, session, opts \\ []), do: write(stream, session, :interrupt, opts)

  @doc """
  Answers held request `request_id` by the label an agent's `answer` names: `"allow"`, or
  `"deny"` with a message that says its parent denied it, or `{"deny", message}` with a
  message of the answerer's own (a person's, through `Prompts`). Any other label is refused as
  `{:bad, :label}` before anything is marked; otherwise it answers as `write/4`.

      Stream.answer(stream, "6f1c…", "req-1", "allow")
      #=> {:ok, %{uuid: "req-1"}}
  """
  def answer(stream, session, request_id, label, opts \\ [])

  def answer(stream, session, id, "allow", opts),
    do: write(stream, session, {:answer, id, :allow}, opts)

  def answer(stream, session, id, "deny", opts),
    do: write(stream, session, {:answer, id, {:deny, "Your parent denied this."}}, opts)

  def answer(stream, session, id, {"deny", message}, opts)
      when is_binary(message) and message != "",
      do: write(stream, session, {:answer, id, {:deny, message}}, opts)

  def answer(_stream, _session, _id, _label, _opts), do: {:refused, {:bad, :label}}

  @doc """
  Ends the session. It cuts a running turn and drops what has not gone in, so it goes in only
  after the turn ended with no message under way or found undelivered; once it is marked, a
  message is refused as `:ending`. The caller (`Sessions`) checks first that the report is
  delivered. While the place of the offset in the log is gone, no row can say that the turn ended,
  so it is refused `{:log_place_gone, offset}`.
  """
  def end_session(stream, session, opts \\ []), do: write(stream, session, :end_session, opts)

  @doc """
  Reads each followed delegate's log, claims again what a restart left unclaimed, and sees its
  exit. Answers `{:ok, %{ids: ids, failed: [{session, reason}]}}`; a failed read changes nothing
  but a running compaction, which it makes unknown (F-884). A session whose row is unreadable is
  in `failed` at each read.
  A read that changes no row writes nothing, its time included, except the host's first, which
  records that it was read (F-322).
  """
  def read(stream, opts \\ []), do: call(stream, :read, opts)

  @doc """
  Reads `session`'s log alone, now, as `read/2` reads each log, and answers `{:ok, row}`, its
  row as `rows/2` gives it, the fold saved first when the read moved it; a gone session's row is
  answered with no read. A stop's act reads it this way just before it acts (F-355), so a turn
  the delegate began since `Stream`'s last read is seen without a read of every log.
  `{:refused, :not_followed}` for a session it does not follow; a failed read changes nothing.

  Each shell run of the read takes what is left of `timeout:` (less the time `Shell` may take
  past a run's own timeout), at most `Stream`'s own per run, so a slow run answers `{:unknown,
  {:timeout, ms}}` inside the caller's bound rather than waiting it out (F-363).

      Stream.read_session(stream, "6f1c…", timeout: 4_000)
      #=> {:ok, %{session: "6f1c…", offset: 9100, gone: false, …}}
  """
  def read_session(stream, session, opts \\ []) do
    ends = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 6 * @timeout)
    call(stream, {:read_session, session, ends}, opts)
  end

  @doc """
  The ms between its own reads, as `interval:` gave them: `{:ok, ms}`, or `{:ok, nil}` when it
  reads only on `read/2`. `Delegates` asks it once, at its start, and refuses a `Stream` with
  none (F-393).

      Stream.interval(stream)
      #=> {:ok, 2_000}
  """
  def interval(stream, opts \\ []), do: call(stream, :interval, opts)

  @doc "The rows, as `Table.rows/2` gives them."
  def rows(stream, opts \\ []), do: call(stream, :rows, opts)

  @doc """
  `session`'s event log from byte `from`, as it is now: `{:ok, %{bytes: bytes, from: from}}`.
  With `{:last, n}` in place of `from`, from `n` bytes before the offset read so far. It changes
  no row; `{:refused, :not_followed}` for a session it does not follow.

      Stream.log(stream, "6f1c…", {:last, 4096})
      #=> {:ok, %{bytes: "…}\\n{\\"type\\":\\"result\\",…}\\n", from: 9001}}
  """
  def log(stream, session, from, opts \\ []), do: call(stream, {:log, session, from}, opts)

  defp call(stream, request, opts) do
    timeout = Keyword.get(opts, :timeout, 6 * @timeout)

    try do
      GenServer.call(stream, request, timeout)
    catch
      :exit, {:noproc, _} -> {:refused, :no_stream}
      :exit, {:timeout, _} -> {:unknown, {:timeout, timeout}}
      :exit, {reason, _} -> {:unknown, {:exit, reason}}
    end
  end

  @impl true
  def init(opts) do
    %Programs{host: host} = programs = Keyword.fetch!(opts, :programs)

    with :ok <- local(host),
         {:ok, paths} <-
           Programs.take(programs, [:sh, :rm, :mv, :cat, :tail, :mkdir, :mkfifo, :sleep]),
         {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)) do
      {bad, delegates} =
        Map.split_with(Table.delegates(db, host.name), fn {_, d} -> d == :unreadable end)

      for {session, _} <- bad do
        Logger.error(
          "Stream: the stored row of #{session} can't be read; it is left as it is, and nothing " <>
            "is read from its event log or written to its process"
        )
      end

      {:ok,
       %{
         host: host,
         db: db,
         p: paths,
         holder: %Holder{} = Keyword.fetch!(opts, :holder),
         home: Keyword.fetch!(opts, :home),
         timeout: Keyword.get(opts, :timeout, @timeout),
         wake: Keyword.get(opts, :wake, @wake),
         delegates: delegates,
         unreadable: bad,
         read?: Table.last_read(db, host.name) != :unread,
         # The open lines whose file a read could not write, each told once.
         unspooled: MapSet.new()
       }
       |> Map.merge(Reader.loop(opts)), {:continue, :restarted}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  defp local(%Host{reach: :local}), do: :ok
  defp local(%Host{name: name}), do: {:refused, {:not_local, name}}

  # A compaction read before this start may have ended since (`Compaction.tla`'s Up). One write
  # for all: a busy store skips it whole, and the first read then writes what it finds.
  @impl true
  def handle_continue(:restarted, s) do
    {:noreply,
     Skip.tick(__MODULE__, s, fn s ->
       case Enum.flat_map(s.delegates, fn {session, d} -> unread(session, d, "restart") end) do
         [] ->
           s

         unread ->
           ids = Table.write(s.db, s.host.name, unread, nil)
           s.notify.(%{topic: topic(s), ids: ids})
           %{s | delegates: Map.merge(s.delegates, Map.new(unread))}
       end
     end)}
  end

  # Each request that names a session names it first.
  @impl true
  def handle_call(request, _from, s)
      when is_tuple(request) and is_map_key(s.unreadable, elem(request, 1)),
      do: {:reply, unreadable(elem(request, 1)), s}

  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  defp handle_request({:follow, session, socket, transcript}, _from, s) do
    d = dir(s.home, session)

    # The old process is gone before the log's last line is ended: no one else writes it.
    with {:ok, delegate} <- again(s, session, s.delegates[session]),
         fifo = Fold.fifo(delegate.fold),
         args = [d, s.p.mkdir, s.p.mkfifo, fifo, s.p.tail, s.p.rm],
         {:ok, %{status: 0}} <- sh(s, @follow, args, s.timeout),
         {:ok, delegate} <- from_end(log(s.home, session), session, delegate) do
      new = %{socket: socket, transcript: transcript, fold: Fold.marks(delegate.fold)}

      {:reply, {:ok, %{dir: d, fifo: Path.join(d, fifo)}},
       save(s, session, Map.merge(delegate, new))}
    else
      other -> {:reply, failed(other), s}
    end
  end

  defp handle_request({:held, session}, _from, s) do
    case fetch(s, session) do
      {:ok, d} -> {:reply, {:ok, :seen}, save(s, session, %{d | fold: Fold.held(d.fold)})}
      refused -> {:reply, refused, s}
    end
  end

  defp handle_request({:write, session, term, deadline}, _from, s) do
    ends = System.monotonic_time(:millisecond) + deadline

    with {:ok, d} <- fetch(s, session),
         {:ok, line_term} <- with_id(term),
         {:ok, line} <- Line.encode(line_term),
         :ok <- Fold.check(d.fold, line_term),
         :ok <- live(s, d),
         :ok <- in_place(term, log(s.home, session), d) do
      # Mark (AnswerAsked for an answer): the row first, before anything is written.
      marked = Fold.mark(d.fold, line_term, line, System.os_time(:millisecond))
      s = save(s, session, %{d | fold: marked})
      {reply, s} = claim(s, session, elem(line_term, 1), ends, looks(ends))
      {reply, s} = unmark(reply, s, session, d.fold)
      {:reply, with({:ok, _} <- reply, do: {:ok, %{uuid: elem(line_term, 1)}}), s}
    else
      other -> {:reply, other, s}
    end
  end

  defp handle_request({:take_back, session, uuid, deadline}, _from, s) do
    case s.delegates[session] do
      nil -> {:reply, {:refused, :not_followed}, s}
      %{fold: %{messages: %{^uuid => m}}} -> take_back(s, session, uuid, m.state, deadline)
      _ -> {:reply, {:refused, :no_message}, s}
    end
  end

  defp handle_request({:pass_over, session, uuid}, _from, s) do
    case s.delegates[session] do
      nil ->
        {:reply, {:refused, :not_followed}, s}

      %{fold: %{messages: %{^uuid => %{state: :undelivered}}}} ->
        {:reply, {:ok, :passed}, save(s, session, &Fold.pass_over(&1, uuid))}

      %{fold: %{messages: %{^uuid => %{state: :passed}}}} ->
        {:reply, {:ok, :passed}, s}

      %{fold: %{messages: %{^uuid => %{state: state}}}} ->
        {:reply, {:refused, {:message, state}}, s}

      _ ->
        {:reply, {:refused, :no_message}, s}
    end
  end

  defp handle_request({:hook, session, uuids, ends}, _from, s) do
    now = System.os_time(:millisecond)

    # A request that waited past its bound does nothing: its caller has gone on.
    with :ok <- within?(ends),
         {:ok, d} <- fetch(s, session),
         {:ok, d} <- read_one(s, session, d, ends),
         :ok <- within?(ends),
         {:ok, fold} <- Fold.hook(d.fold, uuids, now) do
      {:reply, {:ok, :in}, save(s, session, %{d | fold: fold})}
    else
      {:cut, d} -> cut(s, session, d)
      other -> {:reply, other, s}
    end
  end

  defp handle_request({:unhook, session, uuids}, _from, s) do
    d = s.delegates[session]
    fold = d && Fold.unhook(d.fold, uuids)
    changed? = d != nil and fold != d.fold
    {:reply, {:ok, :out}, if(changed?, do: save(s, session, %{d | fold: fold}), else: s)}
  end

  defp handle_request({:interrupt_turn, session, id, uuid, ends}, _from, s) do
    term = {:interrupt, id}

    with :ok <- within?(ends),
         {:ok, d} <- fetch(s, session),
         {:new, d} <- if(Interrupt.asked?(d.fold, id), do: {:ok, :asked}, else: {:new, d}),
         {:ok, d} <- read_one(s, session, d, ends),
         :ok <- within?(ends),
         {:ok, fold} <- Interrupt.ask(d.fold, id, uuid),
         {:ok, line} <- Line.encode(term) do
      fold = Fold.mark(fold, term, line, System.os_time(:millisecond))
      s = save(s, session, %{d | fold: fold})

      # The save may have waited for the store. The caller looks at the row once the bound is over, and
      # when there was none yet, it told that nothing is written.
      case within?(ends) do
        :ok ->
          # Whether it was written or not, the row says what came of it from here on.
          {_reply, s} = claim(s, session, id, ends, looks(ends))
          {:reply, {:ok, :asked}, s}

        late ->
          {:reply, late, save(s, session, &Fold.taken_back(&1, id))}
      end
    else
      {:cut, d} -> cut(s, session, d)
      other -> {:reply, other, s}
    end
  end

  defp handle_request(:read, _from, s) do
    {reply, s} = read_now(s)
    {:reply, reply, s}
  end

  defp handle_request(:rows, _from, s), do: {:reply, Table.rows(s.db, s.host.name), s}

  defp handle_request(:interval, _from, s), do: {:reply, {:ok, s.interval}, s}

  defp handle_request({:read_session, session, ends}, _from, s) do
    case s.delegates[session] do
      nil ->
        {:reply, {:refused, :not_followed}, s}

      %{fold: %{gone: true}} ->
        {:reply, session_row(s, session), s}

      d ->
        case read_one(s, session, d, ends) do
          {:ok, ^d} ->
            {:reply, session_row(s, session), s}

          {:ok, read} ->
            s = save(s, session, read)
            {:reply, session_row(s, session), s}

          {:cut, read} ->
            cut(s, session, read)

          failed ->
            {:reply, failed, s}
        end
    end
  end

  defp handle_request({:log, session, from}, _from, s) do
    with %{fold: fold} <- s.delegates[session] || {:refused, :not_followed},
         at = with({:last, n} <- from, do: max(fold.offset - n, 0)),
         {:ok, bytes} <- tail(s, log(s.home, session), at) do
      {:reply, {:ok, %{bytes: bytes, from: at}}, s}
    else
      other -> {:reply, other, s}
    end
  end

  @impl true
  def handle_info(:tick, s), do: {:noreply, Reader.tick(__MODULE__, s, &read_now/1)}

  defp read_now(s) do
    {s, ids, failed} =
      Enum.reduce(s.delegates, {s, [], []}, fn
        {_session, %{fold: %{gone: true}}}, acc ->
          acc

        {session, d}, {s, ids, failed} ->
          case read_one(s, session, d) do
            {:ok, ^d} -> {s, ids, failed}
            {:ok, d} -> {s, [{session, d} | ids], failed}
            {:cut, now} -> {s, changed(session, d, now) ++ ids, [{session, gone(now)} | failed]}
            other -> {s, unread(session, d, "unread") ++ ids, [{session, other} | failed]}
          end
      end)

    # A read that changed no row writes nothing, not even its time (F-322): an idle host's
    # read every interval held the file's write lock for nothing. Only the first records the
    # read, so the rows stop being `:unread`.
    at = System.os_time(:millisecond)
    written = if ids == [] and s.read?, do: [], else: Table.write(s.db, s.host.name, ids, at)

    s = %{s | delegates: Map.merge(s.delegates, Map.new(ids)), read?: true}
    if written != [], do: s.notify.(%{topic: topic(s), ids: written})
    # Every read, idle or not, tells the `Tracker` its time (F-712).
    Reader.mark(s, topic(s), at)
    # Claim again what a restart, or a write whose process had not opened its FIFO in time, left
    # marked or spooled, for a live delegate only. This read comes each interval, cue or not. Each
    # line's claim is a step (F-469): a busy store stops there and keeps the claims saved before it.
    {_ok_or_busy, s} = Skip.steps(__MODULE__, still_open(s), reclaims(s), &reclaim(&2, &1))
    unreadable = for {session, _} <- s.unreadable, do: {session, unreadable(session)}
    {{:ok, %{ids: written, failed: Enum.reverse(failed, unreadable)}}, s}
  end

  # The delegate to write when its compaction ran and was not read, for `why`; else none.
  defp unread(session, d, why) do
    fold = Fold.compaction_unknown(d.fold, why)
    if fold == d.fold, do: [], else: [{session, %{d | fold: fold}}]
  end

  # A live delegate whose place is gone, to write when this read changed its row.
  defp changed(session, d, now) do
    case unread(session, now, "unread") do
      [] when now != d -> [{session, now}]
      unread -> unread
    end
  end

  defp gone(d), do: {:unknown, {:log_place_gone, d.fold.offset}}
  defp unreadable(session), do: {:unknown, {:row_unreadable, session}}

  # The answer to a caller that asked for this session's read. Its row is written once.
  defp cut(s, session, d) do
    s = if d == s.delegates[session], do: s, else: save(s, session, d)
    {:reply, gone(d), s}
  end

  # `ends`, a caller's deadline (`read_session/3`), bounds each shell run of the read; nil, for
  # `Stream`'s own reads, leaves each its `timeout:`.
  defp read_one(s, session, d, ends \\ nil) do
    log = log(s.home, session)

    # The pid is checked before the log is read, so a delegate seen gone has written its last
    # whole line before this read.
    with {:ok, state} <- Holder.state(within(s, ends).holder, d.socket),
         {:ok, place} <- place(log, d.fold.offset),
         d = placed(d, session, place),
         :ok <- if(place == :gone and state == :live, do: {:cut, d}, else: :ok),
         {:ok, bytes} <- rest(within(s, ends), log, d.fold.offset, place) do
      # Read: the whole lines, handled; the offset is saved with them in one transaction.
      fold = %{Fold.take(d.fold, bytes) | live_seen: d.fold.live_seen or state == :live}
      now = System.os_time(:millisecond)
      fold = fold |> Fold.stamp(now) |> Fold.unwake(now, s.wake)
      fold = if state == :live, do: Fold.compaction_read(fold), else: fold

      if state != :live and fold.live_seen,
        do: exit_seen(within(s, ends), %{d | fold: fold}),
        else: {:ok, %{d | fold: fold}}
    end
  end

  # Whether the log is still the one the offset was read from: the byte before it is a newline.
  # A log that is not there is gone too, as one cut to nothing. It is looked at anew by each
  # read, so a file that comes back is read on.
  defp place(_log, 0), do: {:ok, :stands}

  defp place(log, offset) do
    case File.open(log, [:read, :raw, :binary], &:file.pread(&1, offset - 1, 1)) do
      {:ok, {:ok, "\n"}} -> {:ok, :stands}
      {:ok, {:ok, _byte}} -> {:ok, :gone}
      {:ok, :eof} -> {:ok, :gone}
      {:error, :enoent} -> {:ok, :gone}
      {:ok, {:error, why}} -> {:unknown, {:log, why}}
      {:error, why} -> {:unknown, {:log, why}}
    end
  end

  # An end cuts a turn that runs, and a row whose place is gone can't say that none does. It is
  # refused, since nothing was written.
  defp in_place(:end_session, log, d) do
    case place(log, d.fold.offset) do
      {:ok, :stands} -> :ok
      {:ok, :gone} -> {:refused, {:log_place_gone, d.fold.offset}}
      {:unknown, why} -> {:refused, {:unread, why}}
    end
  end

  defp in_place(_term, _log, _d), do: :ok

  defp placed(d, _session, :stands), do: %{d | fold: Fold.stands(d.fold)}

  defp placed(d, session, :gone) do
    unless d.fold.cuts.open do
      Logger.warning(
        "Stream: the event log of #{session} no longer reaches byte #{d.fold.offset}, up to " <>
          "which it was read, or is another file; events of it may be lost"
      )
    end

    %{d | fold: Fold.place_gone(d.fold)}
  end

  defp rest(_s, _log, _offset, :gone), do: {:ok, ""}
  defp rest(s, log, offset, :stands), do: tail(s, log, offset)

  # FollowsCut: the last line was just ended, and the new process has not started, so the size
  # is where its first line begins.
  defp from_end(log, session, d) do
    with {:ok, :gone} <- place(log, d.fold.offset),
         d = placed(d, session, :gone),
         {:ok, size} <- size(log) do
      {:ok, %{d | fold: Fold.from_end(d.fold, size)}}
    else
      {:ok, :stands} -> {:ok, placed(d, session, :stands)}
      other -> other
    end
  end

  defp size(log) do
    case File.stat(log) do
      {:ok, %{size: size}} -> {:ok, size}
      {:error, :enoent} -> {:ok, 0}
      {:error, why} -> {:unknown, {:log, why}}
    end
  end

  # ExitSeen: a message still writing is settled by the transcript; a failed read decides
  # nothing.
  defp exit_seen(s, d) do
    case Fold.writing(d.fold) do
      [] ->
        {:ok, %{d | fold: Fold.exit_seen(d.fold, fn _ -> false end)}}

      _ ->
        with {:ok, bytes} <- tail(s, d.transcript, 0),
             do: {:ok, %{d | fold: Fold.exit_seen(d.fold, &String.contains?(bytes, &1))}}
    end
  end

  defp again(_s, _session, nil), do: {:ok, %{fold: Fold.new()}}

  # A row not yet seen gone is read first, whether or not it was seen live: a live socket is
  # refused, and an exit already seen as such settles its messages.
  defp again(s, session, d) do
    seen = if d.fold.gone, do: {:ok, d}, else: read_one(s, session, d)

    case seen do
      {:ok, %{fold: %{live_seen: true, gone: false}}} -> {:refused, {:live, d.socket}}
      {:cut, _d} -> {:refused, {:live, d.socket}}
      {:ok, d} -> {:ok, %{d | fold: Fold.again(d.fold)}}
      other -> other
    end
  end

  # Its replay was read, so a claim took it. The rename comes before the row's write: a busy store
  # or a death between them loses the answer alone, since the file says it again.
  defp take_back(s, _session, _uuid, :delivered, _deadline), do: {:reply, {:refused, :claimed}, s}

  defp take_back(s, session, uuid, _state, deadline) do
    phase = get_in(s.delegates[session].fold.lines, [uuid, :phase])
    {script, args} = Spool.take_back(s.p, out(s, session, uuid), phase)

    case sh(s, script, args, deadline) do
      {:ok, %{status: 0}} -> {:reply, {:ok, :back}, save(s, session, &Fold.taken_back(&1, uuid))}
      {:ok, %{status: 9}} -> {:reply, {:refused, :claimed}, s}
      other -> {:reply, failed(other), s}
    end
  end

  defp out(s, session, id),
    do: Path.join([dir(s.home, session), "out", Fold.spool(s.delegates[session].fold, id)])

  # Each line to claim again, with its session's one deadline, read before the first claim.
  defp reclaims(s) do
    for {session, d} <- s.delegates,
        d.fold.lines != %{} and not d.fold.gone and live(s, d) == :ok,
        ends = System.monotonic_time(:millisecond) + s.timeout,
        id <- Map.keys(d.fold.lines),
        do: {session, id, ends}
  end

  defp reclaim(s, {session, id, ends}) do
    if Interrupt.asked?(s.delegates[session].fold, id) do
      settle_line(s, session, id, ends)
    else
      {reply, s} = claim(s, session, id, ends, 1)
      tell_unspooled(s, {session, id}, reply)
    end
  end

  # No caller waits for a read's claim, so the log says that a line's file can't be written: once,
  # not at each read, and once more when the line went in.
  defp tell_unspooled(s, {session, id} = line, reply) do
    case {reply, line in s.unspooled} do
      {{:unknown, {:spool, why}}, false} ->
        Logger.warning(
          "Stream: line #{id} to #{session} waits: its file can't be written (#{inspect(why)}); " <>
            "each read tries again"
        )

        %{s | unspooled: MapSet.put(s.unspooled, line)}

      {{:ok, _}, true} ->
        Logger.info("Stream: line #{id} to #{session}, whose file could not be written, went in")
        %{s | unspooled: MapSet.delete(s.unspooled, line)}

      _ ->
        s
    end
  end

  # A line that an exit or a take-back settled is told no more.
  defp still_open(s) do
    open? = fn {session, id} -> is_map_key(s.delegates[session].fold.lines, id) end
    %{s | unspooled: MapSet.filter(s.unspooled, open?)}
  end

  # The line of `interrupt_turn/5` is not claimed again: another turn may run by now (`HostInterrupt.tla`,
  # TakesBack).
  defp settle_line(s, session, id, ends) do
    case take_back(s, session, id, nil, left(ends)) do
      {:reply, {:refused, :claimed}, s} -> save(s, session, &Fold.phase(&1, id, :claimed))
      {:reply, _back_or_unknown, s} -> s
    end
  end

  # WriteFails: the line has no file, so nothing can claim it, and the row goes back to what it was
  # before this call's mark. Nothing else changed it since: it is one call. Only that the process was
  # seen live stays, or its exit could be missed. With the store busy the row stays marked, and
  # a later read writes the line.
  defp unmark({:unknown, {:spool, why}} = unknown, s, session, before) do
    undo = fn -> save(s, session, &%{before | live_seen: &1.live_seen}) end

    case Skip.write(__MODULE__, s, undo) do
      {:ok, s} -> {{:refused, {:spool, why}}, s}
      {:busy, s} -> {unknown, s}
    end
  end

  defp unmark(reply, s, _session, _before), do: {reply, s}

  # Claim: spool the line (again, whole, if no claim can have taken it), then run the claim
  # command, which removes the spool before it writes. Answers the outcome and the state. Only a
  # write waits for the FIFO's mark (`looks/1`). A claim made again looks once: a process that never
  # opens its FIFO holds `Stream` up for one write's deadline, and not again at each read.
  defp claim(s, session, id, ends, looks) do
    d = s.delegates[session]
    %{line: line, phase: phase} = d.fold.lines[id]
    out = out(s, session, id)

    with {:ok, s} <- spool(s, session, id, phase, out, line),
         {:ok, s} <- run_claim(s, session, id, out, ends, looks) do
      {{:ok, :written}, s}
    end
  end

  defp spool(s, _session, _id, :spooled, _out, _line), do: {:ok, s}

  defp spool(s, session, id, :marked, out, line) do
    case Spool.write(out, line) do
      :ok -> {:ok, save(s, session, &Fold.phase(&1, id, :spooled))}
      {:error, why} -> {{:unknown, {:spool, why}}, s}
    end
  end

  # The claim names the FIFO of the process this write found live; lines are dropped at its
  # exit, so a line never outlives the process it was marked for.
  defp run_claim(s, session, id, out, ends, looks) do
    fold = s.delegates[session].fold
    fifo = Path.join(dir(s.home, session), Fold.fifo(fold))
    {script, args} = Spool.claim(s.p, out, fifo, if(fold.marks, do: looks, else: :unmarked))

    case sh(s, script, args, left(ends)) do
      # CatWrites: the line is in the pipe, whole; or an earlier claim took it.
      {:ok, %{status: status}} when status in [0, 9] ->
        {:ok, save(s, session, &Fold.phase(&1, id, :claimed))}

      # Taken back by a run that ended before it saved the row. Only a message ever is.
      {:ok, %{status: 10}} ->
        {{:refused, :taken_back}, save(s, session, &Fold.taken_back(&1, id))}

      # Nothing went in, and the file waits for the next read's claim.
      {:ok, %{status: 11}} ->
        {{:unknown, :pipe_not_open}, s}

      other ->
        {failed(other), s}
    end
  end

  defp left(ends), do: max(ends - System.monotonic_time(:millisecond), 1)

  # The looks a write's claim takes for the FIFO's mark. They are 50 ms apart, so they use at least
  # half of what is left, and a busy host has the rest for the shells they start.
  defp looks(ends), do: max(div(left(ends), 100), 1)

  defp within?(ends),
    do: if(System.monotonic_time(:millisecond) < ends, do: :ok, else: {:refused, :late})

  # The state for one shell run within `ends`: what is left, less what `Shell` may take past a
  # run's timeout (`Shell.bound/1`), at most the run's own timeout. Only the run's timeouts
  # change, and the state it gives is never kept.
  defp within(s, nil), do: s

  defp within(s, ends) do
    run = min(s.timeout, max(left(ends) - (Shell.bound(1) - 1), 1))
    %{s | timeout: run, holder: %{s.holder | timeout: run}}
  end

  defp live(s, d) do
    case Holder.state(s.holder, d.socket) do
      {:ok, :live} -> :ok
      {:ok, state} -> {:refused, {:not_live, state}}
      other -> other
    end
  end

  defp fetch(s, session) do
    case s.delegates[session] do
      %{fold: %{gone: true}} -> {:refused, :gone}
      nil -> {:refused, :not_followed}
      d -> {:ok, d}
    end
  end

  defp with_id({:message, text}), do: {:ok, {:message, uuid(), text}}
  defp with_id({:message, uuid, text}) when is_binary(uuid), do: {:ok, {:message, uuid, text}}
  defp with_id({:answer, id, decision}) when is_binary(id), do: {:ok, {:answer, id, decision}}
  defp with_id(kind) when kind in [:interrupt, :end_session], do: {:ok, {kind, uuid()}}
  defp with_id(_), do: {:refused, :bad_line}

  defp save(s, session, fun) when is_function(fun),
    do: save(s, session, Map.update!(s.delegates[session], :fold, fun))

  defp save(s, session, d) do
    ids = Table.write(s.db, s.host.name, [{session, d}], nil)
    s.notify.(%{topic: topic(s), ids: ids})
    %{s | delegates: Map.put(s.delegates, session, d)}
  end

  defp tail(s, path, offset) do
    case sh(s, @tail, [path, s.p.tail, Integer.to_string(offset + 1)], s.timeout) do
      {:ok, %{status: 0, output: "nofile"}} -> {:ok, ""}
      {:ok, %{status: 0, output: "file" <> bytes}} -> {:ok, bytes}
      other -> failed(other)
    end
  end

  defp sh(s, script, args, timeout),
    do: Shell.run(s.host, s.p.sh, ["-c", script, "sh" | args], timeout: timeout)

  defp failed({:ok, %{status: status, output: out}}),
    do: {:unknown, {:sh, status, String.slice(out, 0, 200)}}

  defp failed(other), do: other

  defp topic(s), do: "stream:#{s.host.name}"

  defp session_row(s, session) do
    with {:ok, %{rows: rows}} <- Table.rows(s.db, s.host.name) do
      case Enum.find(rows, &(&1.session == session)) do
        nil -> {:refused, :not_followed}
        row -> {:ok, row}
      end
    end
  end

  @doc "A random (version 4) uuid, as a line's or a session's id."
  @spec uuid() :: String.t()
  def uuid do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<u::128>> = <<a::48, 4::4, b::12, 2::2, c::62>>
    hex = u |> Integer.to_string(16) |> String.pad_leading(32, "0") |> String.downcase()

    Enum.map_join([0..7, 8..11, 12..15, 16..19, 20..31], "-", &String.slice(hex, &1))
  end
end
