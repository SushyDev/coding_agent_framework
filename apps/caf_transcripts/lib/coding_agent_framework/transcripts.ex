defmodule CodingAgentFramework.Transcripts do
  @moduledoc """
  Reads the transcripts of the sessions on one host, of every account the framework holds, each
  from where the last read stopped, and writes what it folds to
  `CodingAgentFramework.Transcripts.Table`, which it alone writes. A reader on
  `CodingAgentFramework.Reader`. The caller's supervision tree starts one per host, with no
  name, so a session is found whichever account it runs in.

  A transcript is `<config>/projects/<project>/<session id>.jsonl` (see `path/3`); a hook's
  `transcript_path` names it too. Each read runs the host's `tail -c +<byte>` (with `head -c` when
  it takes a bounded part) through
  `CodingAgentFramework.Shell`, so a host over ssh is read the same way and a restart never reads
  a whole log again: the offset is in the table. A session with no stored fold is read the first
  time from at most its last `first_read:` bytes, from a whole line, and its fold says
  `partial: true` (F-244): a long-running session is not folded from its first byte. What a read answers per session is in
  `CodingAgentFramework.Transcripts.Fold`.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> file = Path.join(dir, "s1.jsonl")
      iex> File.write!(file, ~s({"type":"user","promptId":"p1","message":{"content":"go"}}\\n))
      iex> me = self()
      iex> host = CodingAgentFramework.TestHost.host()
      iex> {:ok, t} = CodingAgentFramework.Transcripts.start_link(
      ...>   programs: CodingAgentFramework.TestHost.programs(host), accounts: ["work"],
      ...>   db: Path.join(dir, "t.db"), notify: &send(me, &1))
      iex> {:ok, %{ids: [id], failed: []}} =
      ...>   CodingAgentFramework.Transcripts.read(t, [{"work", "s1", file}])
      iex> receive do: (cue -> cue)
      %{topic: "transcripts:test:work", ids: [id]}
      iex> {:ok, row} = CodingAgentFramework.Transcripts.session(t, "work", "s1")
      iex> {row.offset, hd(row.prompts).prompt_id}
      {59, "p1"}

  **A subagent's own file** (F-237): Claude Code 2.1.322 writes each subagent's entries to
  `<session id>/subagents/agent-<agent id>.jsonl` beside the transcript, and its
  `agent-<agent id>.meta.json` with the parent's `Agent` call's id, both when it starts. Each
  read lists that directory (one `wc -c` over its files), reads each file that changed from its
  own stored offset, and folds it into the session's fold (`Fold.take_file/3`), so its calls are
  in `agent_tools` under its agent id; a new file's meta gives the subagent's `agent_id` while
  it runs. A file never read whose meta says `finished: true` is not read: its calls are absent
  and its entry says `not_read: :finished`. A known file's meta is read again when the listing
  finds its size changed, so a meta that now says `finished` ends the subagent before its end
  notice reaches the parent's file (`Fold.file_meta/3`, F-594). The first read of a running one takes at most its
  last `first_read:` bytes, from a whole line, and its entry says `partial: true`. A file that disappears keeps what was read of it, and its `files` entry says
  `no_file`; a line of it the fold cannot read is a problem naming the file.

  **A read sizes first** (F-743, `model/tla/TranscriptPass.tla`): one shell run of the host's wc
  per 200 sessions sizes each main file and every file in its `subagents/`. A session whose
  sizes are those its fold read to (the main file at its offset, each subagent's file at its
  own, no file gone or new) is not read. A session that could not be sized is named in `failed` as `{:unsized, reason}` and
  sized again by the next read. The one change the sizes cannot see is a file rewritten to
  exactly the size its fold read to; Claude Code only appends, and the next line shows it.

  A read whose shell fails leaves that session as it was and names it in `failed`. A file
  that shrank or was replaced is folded again from its start, and its row says `rewritten` and
  counts it in `rewrites`. After a write that changed an account's rows, or its first read,
  `notify` gets a cue with the account's topic and the row ids, never the data, as `Registry`'s
  does: `%{topic: "transcripts:<host>:<account>", ids: ids}`.

  **A call carries its caller's deadline** (F-758): its `timeout:` from when it was sent. A
  call the reader takes once that has passed answers `{:unknown, :late}` and reads nothing, so
  a caller that gave up adds no read to the queue that held it. The deadline is this node's
  monotonic time, which is right because the reader's offsets are this node's too (`offset/4`).

  **The live sessions** (F-819): with `live:`, a function the app hands it, each timed pass
  reads the sessions that function names. So a session is read once its agent runs, after a
  start, a resume, a move or a restart, with no message sent and no caller telling the reader.
  The function runs in the reader's process. One that raises, exits or refuses never ends the
  pass, and the reader logs one warning when it starts to fail and one line when it answers
  again. A live session whose file is not there yet gets no row until the file comes, as
  before its start.

  **A pass reads only what can still change** (F-845, `model/tla/TranscriptTick.tla`). With
  `live:`, a pass sizes the sessions of the last list that answered, and the settling ones,
  and no other:

    * A session the list no longer names settles. The pass reads the list before it sizes, so
      that pass's sizing comes after the list that dropped it.
    * A read by name that makes a session known, or finds it changed, settles it too, unless
      the list names it. So a pass reads it once more, after its last line.
    * A whole sizing that finds a settling session unchanged, or finds no file, ends its
      settling, but only in a pass whose list answered. After a refusal it may be live again,
      so while the list keeps failing, every settling session goes on being sized.
    * A start settles every known session, so the first pass sizes each once.

  Every other known session is quiet: no pass sizes it, and only a read by name reads it.
  Without `live:`, every pass sizes every known session, as before.

  A headless delegate's session is never in the app's list, so no pass follows it while it
  runs: it is read by name only (`Delegates`), and a pass reads it once more after a read by
  name that found it changed. A run that starts and stops between two answers of the list is
  never named: its lines wait for a read by name, the session's next run or a restart. The
  fold keeps its offset, so they are late, not lost.

  **Turn costs** (F-487): each read writes the cost rows of the turns it read
  (`CodingAgentFramework.TurnCosts`) in the transaction that saves the folds, so a restart
  neither loses nor doubles a turn (`model/tla/TurnCost.tla`), and cues
  `turn_costs:<host>` with their ids. A file whose turns an earlier build keyed by account is
  copied to today's key a step at a time between the other work
  (`CodingAgentFramework.TurnCosts.Repair`, F-892), and a cue with no `ids` says it is done.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Store.Skip
  alias CodingAgentFramework.{Programs, Reader, Shell}
  alias CodingAgentFramework.Transcripts.{AppPages, Fold, Shows, Table}
  alias CodingAgentFramework.TurnCosts.Fold, as: TurnFold
  alias CodingAgentFramework.TurnCosts.Repair

  @timeout 10_000
  # The label of each reader's table of offsets (`offset/4`); not a registered name.
  @offsets CodingAgentFramework.Transcripts.Offsets
  @first_read 1_048_576
  # `$2` is the host's tail, by its path from `Programs`; `-c +N` prints from byte N (POSIX).
  # With a bound (`$4`, bytes, and `$5`, the host's head) only that many bytes are read; a pipe
  # hides the tail's own status, so a file that cannot be read is refused before it; the tail's
  # broken-pipe complaint, once head has its bytes, goes to /dev/null, not into the text.
  @read ~S"""
  [ -f "$1" ] || { printf 'nofile'; exit 0; }
  [ -r "$1" ] || exit 1
  printf 'file'
  if [ -n "$4" ]; then "$2" -c "+$3" "$1" 2>/dev/null | "$5" -c "$4"; else exec "$2" -c "+$3" "$1"; fi
  """
  # One line from byte `$3`, whole however long: head stops at its newline (F-834). As in
  # `@read`, a file that cannot be read is refused before the pipe hides tail's status.
  @line ~S"""
  [ -f "$1" ] || { printf 'nofile'; exit 0; }
  [ -r "$1" ] || exit 1
  printf 'file'
  "$2" -c "+$3" "$1" 2>/dev/null | "$4" -n 1
  """
  # The most bytes of a seam: the last bytes before a place, which show the file is the same.
  @seam 64
  # Between two steps of the turn costs' copy: another writer that waits for the file's lock
  # tries every 5 ms (`Store`), so it gets in. After a step that failed, the rest.
  @copy_pause 10
  @copy_rest 5_000
  # A main file's first read: its size from the host's wc (`$3`), then from one byte before its
  # last `$4` bytes, so a line that starts at the bound is kept whole, to its end; the byte it
  # starts at is printed first. A file that grows between the two runs only gives more bytes.
  @last ~S"""
  [ -f "$1" ] || { printf 'nofile'; exit 0; }
  [ -r "$1" ] || exit 1
  s=$("$3" -c < "$1") || exit 1
  f=$(($s > $4 ? $s - $4 - 1 : 0))
  printf 'file%s\n' "$f"
  exec "$2" -c "+$((f + 1))" "$1"
  """
  # A conversation's first read (F-267): the file's size from the host's wc (`$3`), then its last
  # `$4` bytes and the one before them, through the host's head (`$5`), so the bytes are bounded
  # even when the file grows between the two runs; the byte they start at is printed first.
  @ending ~S"""
  [ -f "$1" ] || { printf 'nofile'; exit 0; }
  [ -r "$1" ] || exit 1
  s=$("$3" -c < "$1") || exit 1
  f=$(($s > $4 ? $s - $4 - 1 : 0))
  printf 'file%s\n' "$f"
  "$2" -c "+$((f + 1))" "$1" 2>/dev/null | "$5" -c "$(($s - $f))"
  """
  # `$1` is a session's `subagents/` directory, `$2` the host's wc. Each subagent's file and meta
  # with its size, in one run however many there are. A file removed between the glob and wc is
  # left out (its complaint goes to /dev/null), so the reader sees it gone, as on its next read.
  # A meta grows when Claude Code adds `finished: true` to it, so its size says to read it again.
  @list ~S"""
  d="$1"; w="$2"
  set -- "$d"/agent-*.jsonl
  [ -f "$1" ] || { printf 'none'; exit 0; }
  set -- "$@" "$d"/agent-*.meta.json
  printf 'list\n'
  "$w" -c -- "$@" 2>/dev/null
  exit 0
  """

  # `$1` is the host's wc, the rest the main files of a read's sessions. A main file that is not
  # there is named `nofile`; then one wc sizes every main file and every file in its session's
  # `subagents/`. A file wc cannot size is left out (its complaint goes to /dev/null): a main
  # file is then unsized, and a subagent's file is gone, as `@list` has it.
  #
  # The shell becomes the wc, so a run is one program, and its status is wc's: 1 when a file could
  # not be sized. `$c` names each argument by its number, `"${3}" "${3%.jsonl}"/subagents/agent-*`,
  # and never holds a path, so the list is made once. One `set -- "$@" …` for each session copied
  # the whole list each time (F-898).
  @sizes ~S"""
  w="$1"; shift
  i=0 c=
  for f; do
    [ -f "$f" ] || printf 'nofile %s\n' "$f"
    i=$((i + 1)); c="$c \"\${$i}\" \"\${$i%.jsonl}\"/subagents/agent-*"
  done
  eval "exec \"\$w\" -c -- $c" 2>/dev/null
  """
  # Sessions per sizing run: the run's arguments, with every subagent's file, stay far below
  # the host's argument limit. Past it wc does not start, and the shell's status says so.
  @sizes_per_run 200

  @doc """
  Starts a `Transcripts`. Options: `programs:` (the host's, naming sh, tail, head and wc),
  `accounts:` (the names of the accounts it reads), `db:` (this instance's SQLite path), and
  optionally `notify:` (a function of one cue), `read_mark:` (`Reader.mark/3`), `timeout:` (ms per shell run, default 10 s),
  `first_read:` (the bytes the first read of a main transcript or a subagent's file takes at
  most, from its end; default 1 MB), `interval:` (ms between timed passes; without it, reads
  happen only on `read/3`) and `live:` (a function of no argument answering `{:ok, [{account,
  session_id, path}]}`, the sessions that can still change, or `{:refused, reason}`; with it a
  pass reads those and the settling ones, without it every known session). It fails to start
  with `{:no_program, names}`.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The ms between its own passes, as `interval:` gave them: `{:ok, ms}`, or `{:ok, nil}` when it
  reads only on `read/3`. `Delegates` asks it once, at its start, and refuses a `Transcripts`
  with none (F-877): it walks a row whose transcript this reader has read further. It is read from
  the reader's own table, so a reader in the middle of a long pass answers at once.

      Transcripts.interval(transcripts)
      #=> {:ok, 2_000}
  """
  @spec interval(GenServer.server()) :: {:ok, pos_integer | nil} | {:refused, :no_transcripts}
  def interval(transcripts) do
    with {:ok, table} <- offsets(transcripts),
         [{:interval, ms}] <- :ets.lookup(table, :interval) do
      {:ok, ms}
    else
      [] -> {:refused, :no_transcripts}
      refused -> refused
    end
  rescue
    # The reader ended between finding its table and reading it: the table ended with it.
    ArgumentError -> {:refused, :no_transcripts}
  end

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `transcripts:<host>:<account>`, and `turn_costs:<host>` with the
  ids of the turn rows a read wrote (`CodingAgentFramework.TurnCosts`).
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(transcripts:*:* turn_costs:*)

  @doc """
  The transcript's path for a session started in `cwd`: every character other than a letter or
  digit becomes `-`. Claude Code shortens a name over 200 characters and adds a hash this does
  not compute, so such a `cwd` is refused; the hook's `transcript_path` names that file.

      iex> CodingAgentFramework.Transcripts.path("/h/accounts/a/claude", "/src/my_app", "s1")
      {:ok, "/h/accounts/a/claude/projects/-src-my-app/s1.jsonl"}
  """
  @spec path(String.t(), String.t(), String.t()) :: {:ok, String.t()} | {:refused, term}
  def path(config_dir, cwd, session_id) do
    with {:ok, dir} <- project_dir(config_dir, cwd),
         do: {:ok, Path.join(dir, session_id <> ".jsonl")}
  end

  @doc """
  Whether session `session_id`'s transcript is a file in that account's config directory
  (`path/3`), so a resume there takes up its conversation (F-692).

      iex> CodingAgentFramework.Transcripts.present?("/nowhere/claude", "/src/my_app", "s1")
      false
  """
  @spec present?(String.t(), String.t(), String.t()) :: boolean
  def present?(config_dir, cwd, session_id) do
    case path(config_dir, cwd, session_id) do
      {:ok, file} -> File.regular?(file)
      _refused -> false
    end
  end

  @doc """
  The directory Claude Code keeps a working directory's sessions in, for an account's config
  directory: `<config>/projects/<cwd, each character other than a letter or a digit as ->`.
  Its `memory/` is that directory's agent memory (F-155). `{:refused, :long_cwd}` past 200
  characters, where Claude Code shortens the name in a way not read here.

      iex> CodingAgentFramework.Transcripts.project_dir("/caf/accounts/a/claude", "/caf/checkouts/demo")
      {:ok, "/caf/accounts/a/claude/projects/-caf-checkouts-demo"}
  """
  @spec project_dir(Path.t(), Path.t()) :: {:ok, Path.t()} | {:refused, :long_cwd}
  def project_dir(config_dir, cwd) do
    case String.replace(cwd, ~r/[^a-zA-Z0-9]/, "-") do
      key when byte_size(key) <= 200 -> {:ok, Path.join([config_dir, "projects", key])}
      _ -> {:refused, :long_cwd}
    end
  end

  @doc """
  Reads these `{account, session_id, path}` transcripts now, or with `:known` what a timed pass
  reads: every session read before, or with `live:` the live and settling ones. Answers `{:ok, %{ids: ids, failed: [{account, session_id, reason}]}}`; a session id a
  move copied is in two accounts, so a failure names both. A read records a read
  of each account it names, and `:known` of every account. Only a session whose sizes changed
  is read; one that could not be sized fails with `{:unsized, reason}`.
  """
  @spec read(GenServer.server(), [{String.t(), String.t(), String.t()}] | :known, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def read(transcripts, sessions \\ :known, opts \\ []),
    do: call(transcripts, {:read, sessions}, opts)

  @doc "An account's rows as `Table.rows/3` gives them: `:unread` before its first read."
  @spec rows(GenServer.server(), String.t(), keyword) ::
          :unread | {:ok, map} | {:refused, term} | {:unknown, term}
  def rows(transcripts, account, opts \\ []), do: call(transcripts, {:rows, account}, opts)

  @doc "One session's row, `{:refused, :unknown_session}` for one never read."
  @spec session(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def session(transcripts, account, session_id, opts \\ []),
    do: call(transcripts, {:session, {account, session_id}}, opts)

  @doc """
  Whether a prompt holding both `mark` and `text` appears in the transcript of the session
  `{account, session_id}` after
  byte `offset`: how a report marked "sending" is settled from the parent's transcript. It reads
  the file through `Shell` and changes no row. Answers `{:ok, boolean}`.
  """
  @spec contains(
          GenServer.server(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer,
          keyword
        ) :: {:ok, boolean} | {:refused, term} | {:unknown, term}
  def contains(transcripts, account, session_id, mark, text, offset, opts \\ []),
    do: call(transcripts, {:contains, {account, session_id}, mark, text, offset}, opts)

  @doc """
  The account's session's transcript from byte `from`, as it is now: `{:ok, %{bytes: bytes, from:
  from, folded: boolean}}`. `folded` is true when the file holds the fold's last bytes (its seam)
  where the reader's offset ends them: the text is of the file the reader folded, so a caller may
  keep what it found while `reached/4` stands (F-758). The host reads from the seam, at most
  64 bytes before `from`; a `from` past the offset, or a fold at offset 0, is never `folded`.
  With `{:last, n}` in place of `from`, from `n` bytes before the offset read so far. It changes
  no row; `{:refused, :unknown_session}` for one never read, `{:refused, :no_file}`. Option
  `:max` (bytes): the host reads at most that many, so a long transcript does not move whole;
  without it the read runs to the end.

      Transcripts.text(transcripts, "work", "s1", 0)
      #=> {:ok, %{bytes: "{\\"type\\":\\"user\\",…}\\n", from: 0, folded: true}}
  """
  @spec text(
          GenServer.server(),
          String.t(),
          String.t(),
          non_neg_integer | {:last, pos_integer},
          keyword
        ) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def text(transcripts, account, session_id, from, opts \\ []),
    do: call(transcripts, {:text, {account, session_id}, from, Keyword.get(opts, :max)}, opts)

  @doc """
  The transcript at `path` from byte `from`, as it is now, read in the caller's process
  (F-767), as `conversation/3` reads: it never waits behind the reader's own reads. It runs the
  host and programs the reader set at its start, and changes nothing the reader keeps.

  Options: `timeout:` (ms, #{@timeout} by default), the whole call's bound, and `max:` (bytes),
  as `text/5`'s. Answers `{:ok, %{bytes: bytes, from: from}}`, `{:refused, :no_file}`,
  `{:refused, :no_transcripts}` when `transcripts` is not a running reader on this node,
  `{:refused, {:bad, :timeout}}`, or `{:unknown, reason}`, `{:timeout, ms}` once the call's
  time has passed.

      Transcripts.file_text(transcripts, path, 812, timeout: 5_000)
      #=> {:ok, %{bytes: "{\\"type\\":\\"user\\",…}\\n", from: 812}}
  """
  @spec file_text(GenServer.server(), Path.t(), non_neg_integer, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def file_text(transcripts, path, from, opts \\ []) when is_integer(from) and from >= 0 do
    timeout = Keyword.get(opts, :timeout, @timeout)

    with true <- (is_integer(timeout) and timeout >= 0) or {:refused, {:bad, :timeout}},
         {:ok, state} <- reader(transcripts, timeout),
         {:ok, bytes} <- tail(state, path, from, Keyword.get(opts, :max)) do
      {:ok, %{bytes: bytes, from: from}}
    else
      :no_file -> {:refused, :no_file}
      {:deadline, ms} -> {:unknown, {:timeout, ms}}
      other -> other
    end
  end

  @doc """
  The whole lines of the transcript at `path` from a caller's stored place, at most `max:`
  bytes of them, read in the caller's process as `file_text/4` reads (F-834,
  `model/tla/TurnPlace.tla`). A caller that reads a long file in chunks keeps the answer's
  `to` and `seam` as its next place, so a read cut by its budget loses only that read.

  The place is `%{offset: bytes, seam: bytes}`: the seam is the last bytes before the offset,
  at most 64, as the answer gives them, and a place at 0 has none. The seam is read in the same
  read as the chunk. When the file no longer holds it there, the file is not the one the place
  was read in: the read starts again at byte 0 and the answer says `rewritten: true`. The seam
  cannot tell apart a new file whose bytes just before the place are the old file's; neither
  can the reader's own seam (`text/5`'s `folded`).

  Only whole lines are taken: a line cut at the chunk's end is left for the next read, which
  starts at it. A chunk that holds no whole line is a line longer than `max:`: that line is
  read whole, by itself, so the reading still moves. A last line with no newline yet is not
  taken. `at_end: true` says the read met the file's end, with no whole line past `to`.

  Options: `max:` (bytes, required) and `timeout:` (ms, #{@timeout} by default), the whole
  call's bound. Answers `{:ok, %{bytes: lines, from: from, to: to, seam: seam, rewritten:
  boolean, at_end: boolean}}`, `{:refused, :no_file}`, `{:refused, :no_transcripts}`,
  `{:refused, {:bad, option}}`, or `{:unknown, reason}`.

      Transcripts.chunk(transcripts, path, %{offset: 0, seam: ""}, max: 262_144)
      #=> {:ok, %{bytes: "{…}\\n{…}\\n", from: 0, to: 812, seam: "…}\\n", rewritten: false, at_end: true}}
  """
  @spec chunk(GenServer.server(), Path.t(), %{offset: non_neg_integer, seam: binary}, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def chunk(transcripts, path, %{offset: offset, seam: seam}, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    max = Keyword.get(opts, :max)

    with :ok <- chunk_options(offset, seam, max, timeout),
         {:ok, state} <- reader(transcripts, timeout) do
      reply =
        case chunk_at(state, path, offset, seam, max) do
          :seam -> with {:ok, c} <- chunk_at(state, path, 0, "", max), do: {:ok, rewritten(c)}
          other -> other
        end

      case reply do
        :no_file -> {:refused, :no_file}
        {:deadline, ms} -> {:unknown, {:timeout, ms}}
        other -> other
      end
    end
  end

  defp chunk_options(offset, seam, max, timeout) do
    cond do
      not (is_integer(max) and max > 0) -> {:refused, {:bad, :max}}
      not (is_integer(timeout) and timeout >= 0) -> {:refused, {:bad, :timeout}}
      not (is_integer(offset) and offset >= 0) -> {:refused, {:bad, :offset}}
      not is_binary(seam) or byte_size(seam) > @seam -> {:refused, {:bad, :seam}}
      # A place past 0 with no seam could go on in any file: it is not a place.
      offset == 0 != (seam == "") or byte_size(seam) > offset -> {:refused, {:bad, :seam}}
      true -> :ok
    end
  end

  defp rewritten(chunk), do: %{chunk | rewritten: true}

  # One read of the seam and the chunk after it: `:seam` when the bytes before the offset are
  # not the seam, or the file ends before them.
  defp chunk_at(state, path, offset, seam, max) do
    n = byte_size(seam)

    with {:ok, read} <- tail(state, path, offset - n, n + max) do
      if byte_size(read) >= n and binary_part(read, 0, n) == seam,
        do: lines(state, path, offset, seam, binary_part(read, n, byte_size(read) - n), max),
        else: :seam
    end
  end

  defp lines(state, path, offset, seam, chunk, max) do
    case :binary.matches(chunk, "\n") do
      [] when byte_size(chunk) < max ->
        {:ok, taken(offset, seam, "", true)}

      [] ->
        with {:ok, line} <- line(state, path, offset) do
          whole = if String.ends_with?(line, "\n"), do: line, else: ""
          {:ok, taken(offset, seam, whole, whole == "")}
        end

      newlines ->
        {at, 1} = List.last(newlines)
        whole = binary_part(chunk, 0, at + 1)
        {:ok, taken(offset, seam, whole, byte_size(chunk) < max)}
    end
  end

  # The lines taken, and the place after them: its seam is the last bytes before it, from
  # the old seam too when the lines are shorter than one.
  defp taken(offset, seam, whole, at_end) do
    read = seam <> whole
    kept = min(@seam, byte_size(read))

    %{
      bytes: whole,
      from: offset,
      to: offset + byte_size(whole),
      seam: binary_part(read, byte_size(read), -kept),
      rewritten: false,
      at_end: at_end
    }
  end

  # The one line from byte `from`, however long: head stops at its newline.
  defp line(state, path, from) do
    args = ["-c", @line, "sh", path, state.programs.tail, Integer.to_string(from + 1)]

    case run(state, args ++ [state.programs.head]) do
      {:ok, %{status: 0, output: "nofile"}} ->
        :no_file

      {:ok, %{status: 0, output: "file" <> bytes}} ->
        {:ok, bytes}

      {:ok, %{status: status, output: out}} ->
        {:unknown, {:sh, status, String.slice(out, 0, 200)}}

      other ->
        other
    end
  end

  @doc """
  How far the reader has read the session `{account, session_id}`'s transcript: its fold's
  offset in bytes, with no file read (F-261). A caller that read the transcript before keeps
  what it found while this has not moved. Answers `{:ok, offset}`, `{:refused,
  :unknown_session}` for a session never read, or `{:refused, :no_transcripts}` when
  `transcripts` is not a running `Transcripts` on this node.

  It is read in the caller's process, from the table of offsets the reader keeps (F-405), so
  it never waits behind the reader's file reads: during a read it answers the offset as the
  last read that finished left it, as a call queued before that read would have. The table
  belongs to the reader's process and ends with it; a reader started again fills its own from
  its stored folds. The options are taken for the shape of the other reads and not used.

      Transcripts.offset(transcripts, "work", "s1")
      #=> {:ok, 812}
  """
  @spec offset(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, non_neg_integer} | {:refused, term}
  def offset(transcripts, account, session_id, opts \\ []) do
    with {:ok, %{offset: offset}} <- reached(transcripts, account, session_id, opts),
         do: {:ok, offset}
  end

  @doc """
  `offset/4` with the rewrites the reader has found in the file (F-758, `TurnKept.tla`): what a
  caller keeps a read of the transcript with. A read can find a file rewritten back to the
  offset its fold read to, and fold the new file to that same offset; only the count moves.

      Transcripts.reached(transcripts, "work", "s1")
      #=> {:ok, %{offset: 812, rewrites: 0}}
  """
  @spec reached(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, %{offset: non_neg_integer, rewrites: non_neg_integer}} | {:refused, term}
  def reached(transcripts, account, session_id, _opts \\ []) do
    with {:ok, table} <- offsets(transcripts) do
      case :ets.lookup(table, {account, session_id}) do
        [{_key, offset, rewrites}] -> {:ok, %{offset: offset, rewrites: rewrites}}
        [] -> {:refused, :unknown_session}
      end
    end
  rescue
    # The reader ended between finding its table and reading it: the table ended with it.
    ArgumentError -> {:refused, :no_transcripts}
  end

  @doc """
  `reached/4` of every session the reader has read, by `{account, session_id}` (F-870): for a
  caller of many sessions, which would else look for the reader's table once for each. A cue
  comes after what it tells of is here.

      Transcripts.all_reached(transcripts)
      #=> {:ok, %{{"work", "s1"} => %{offset: 812, rewrites: 0}}}
  """
  @spec all_reached(GenServer.server()) ::
          {:ok, %{{String.t(), String.t()} => map}} | {:refused, :no_transcripts}
  def all_reached(transcripts) do
    with {:ok, table} <- offsets(transcripts) do
      rows = :ets.select(table, [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])
      {:ok, Map.new(rows, fn {key, at, n} -> {key, %{offset: at, rewrites: n}} end)}
    end
  rescue
    # As `reached/4`: the reader ended between finding its table and reading it.
    ArgumentError -> {:refused, :no_transcripts}
  end

  # The reader's table is found by its process among the node's tables, by the label every
  # reader gives its own and the process that owns it. The label is no registered name: each
  # reader's table is its own, so two readers in one VM never share one.
  defp offsets(transcripts) do
    pid = GenServer.whereis(transcripts)

    found =
      is_pid(pid) and
        Enum.find(
          :ets.all(),
          &(:ets.info(&1, :name) == @offsets and :ets.info(&1, :owner) == pid)
        )

    if found, do: {:ok, found}, else: {:refused, :no_transcripts}
  end

  @doc """
  A session's conversation from the transcript at `path`, read on this reader's host (F-260):
  each read runs the host's tail and head through `Shell`, so over ssh for another host, and
  only the bytes read cross. It changes no row and needs no read of the session before.

  Answers `{:ok, %{entries: entries, next: cursor, older: cursor, reset: reset, queue: queue,
  file: file}}`, the entries as `Fold.entries/2` gives them, in file order. A read with no cursor answers the
  newest entries (F-267): it reads the file's last `max_bytes:` and keeps the newest lines'
  entries within `limit:`, so a long transcript is never read from its start.

  - `next` is an opaque cursor that a later call passes as `from:` to read what came since,
    forward from the newest line read, up to `limit` and `max_bytes` again.
  - `older` is an opaque cursor that a later call passes as `before:` to read the entries
    before the oldest one answered, backward, one block of at most `max_bytes` each call; nil
    when the file's start was read. A `before:` read answers its own `older`, and `next` and
    `queue` nil: the app keeps the `next` it has. A line cut by a block's edge is read whole by
    the next older read, which ends where the oldest line kept begins.
  - `reset` is nil, or why the read began the file again from its end: `:rewritten` when the
    bytes at the cursor are not the ones it read (the file shrank or was replaced), `:new_file`
    when the cursor was of another file (a resumed session's new transcript).
  - `queue` is Claude Code's own queue after the newest line read: the texts its
    `queue-operation` lines enqueued and did not yet take (`Fold.entries/2`). A first read
    finds only what its block holds.
  - `file` is true when the read found the transcript, false when there is none yet (only with
    `no_file: :empty`), and nil for a `before:` read, which may need no file to answer.

  Entries are merged by `id` across reads: a call whose result is in a newer read than its call
  comes in each, and the one with `done: true` holds the result.

  Bounded: a call reads at most `max_bytes:` of each file (default 1 MB), and one byte more,
  and answers at most `limit:` entries (default 100, at most 1000), never the whole file again.
  A line longer than `max_bytes` is not read: it is one `system` entry, `subtype`
  `"unread_line"` (its `offset` nil when read backward), and the read goes on past it.

  With `subagents: true` each subagent's own file (`<session id>/subagents/agent-<id>.jsonl`)
  is read too, after the session's own, in its id's order, within the same `limit`, each entry
  with its `agent`. A first read reads each from its end, as the session's own (F-453): its
  newest entries while `limit` has room, and for the rest only its size from the one listing,
  so a later read answers only what came after. The `older` cursor pages back through the
  session's own file and each subagent's together, one block of each a call. A subagent file
  that appears after the first read is read forward from its start: all of it is newer. With
  `subagents: false` (the default) no subagent file is listed or read.

  The read runs in the caller's process, through the reader's host and programs, so it never
  waits behind the reader's own reads of the folds: it reads files and no row (F-453). Option
  `timeout:` (ms, an integer of 0 or more, default 60 s) bounds the read: no run of the host's
  shell starts once it has passed, and a run it ends answers as it does. Past it the call
  answers `{:unknown, {:timeout, ms}}`. A run the deadline ends may take the shell's own close
  grace past it (`Shell.run/4`). `{:refused, :no_transcripts}` when `transcripts` is not a
  running `Transcripts` on this node.

  With `widgets:`, a function of a list of delivery uuids that answers `{:ok, %{uuid =>
  widget}}` (`Mailbox.widgets/4`), each prompt of a delivered message gets its widget
  (`Fold.join/2`, F-449). The function runs in the caller, after the read and outside its
  `timeout:`, and its other answers are the call's.

  With `widget_rules:`, the app's rules as `{module, opts}` (`CodingAgentFramework.WidgetRules`),
  every call whose result the read holds gets the app's `show.*` widgets, or its problems
  (`Transcripts.Shows`, F-478). `widget_context:` is the context, `%{agent, session, project,
  cwd, rules_version}`; with no `rules_version`, the rules' `version/1` answers it. An answer
  is kept while the reader runs, so a read again asks only for calls it has not answered. The
  rules run in the caller, after the read and outside its `timeout:`, each within
  `widget_bound:` (ms, default 500) and all within `widget_budget:` (ms, default 2,000). A
  call's name and input come only from its tool_use line, as a read of this reader read it:
  never from a cursor. A call whose result comes in a later read than its call gets
  `:input_gone` when the reader no longer holds that input. A call whose result is in a newer
  `before:` block than its call, across the blocks' edge, gives no widget.

  With `app_widgets:`, a function of a query that answers `{:ok, %{widgets, top}}`
  (`AppWidgets.read/3` on the agent), the app's widgets for events outside the transcript are
  entries too, `kind: "widget"`, merged with the session's own entries by time, at most
  `limit` of them a page; the cursors carry where they are, so the pages hold each one once
  (`Transcripts.AppPages`, F-479). It runs in the caller after the read, as `widgets:` does.

  With `no_file: :empty` (default `:refuse`) a transcript with no file yet is an answer, not a
  refusal (F-861): `file: false`, `queue: []` and no entries but the app's widgets. Its `next`
  is the `from:` cursor at the file's start, so once the file is there it reads every entry
  from the first, `limit` a call. `path` is `""` for a session not known yet, and a cursor of
  such a read goes on in the path the next call names, with no `reset`. A `from:` cursor that
  has read some of the file, and a `before:` cursor of its entries, are still refused
  `:no_file`: their file was there and is gone.

  `{:refused, :no_file}` for a path with no file, `{:refused, {:bad, key}}` for an option or a
  cursor out of shape (both `from:` and `before:` is `{:bad, :before}`), `{:unknown, {:host,
  reason}}` when the host's shell fails or cannot be reached, `{:refused, {:host, reason}}`
  when it cannot be run.

      {:ok, %{entries: newest, next: next, older: older}} =
        Transcripts.conversation(t, path, limit: 50)
      {:ok, %{entries: later, next: _}} = Transcripts.conversation(t, path, from: next)
      {:ok, %{entries: earlier, older: _}} = Transcripts.conversation(t, path, before: older)
  """
  @spec conversation(GenServer.server(), String.t(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def conversation(transcripts, path, opts \\ []) do
    widgets = Keyword.get(opts, :widgets)
    app = Keyword.get(opts, :app_widgets)

    with true <- widgets == nil or is_function(widgets, 1) or {:refused, {:bad, :widgets}},
         true <- app == nil or is_function(app, 1) or {:refused, {:bad, :app_widgets}},
         {:ok, read} <- conversation_opts(opts),
         {:ok, cursor} <- cursor(read),
         cursor = in_path(cursor, path),
         {:ok, state} <- reader(transcripts, read.timeout),
         {:ok, got} <- read_conversation(state, path, cursor, read),
         {:ok, got} <- AppPages.merge(got, cursor, path, read.limit, app),
         {:ok, got} <- joined(shown(got, read, path, state.shows), widgets) do
      {:ok, closed(got)}
    end
  end

  @doc """
  Adds to `page`, which another host's reader answered (F-891), what only this host has: the widgets of
  `app_widgets:` and of `widgets:`. `opts` are those of that read, with these two, and both do as in
  `conversation/3`. The cursors that it answers hold where both reads go on. The `show.*` widgets of
  `widget_rules:` are not made here: they need each call's whole input, which only the reader holds.

      {:ok, page} = Transcripts.with_widgets(page, limit: 50, app_widgets: posted)
  """
  @spec with_widgets(map, keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def with_widgets(page, opts) do
    app = Keyword.get(opts, :app_widgets)

    with {:ok, read} <- conversation_opts(opts),
         {:ok, cursor} <- cursor(read),
         {:ok, next} <- cursor(%{from: page.next, before: nil}),
         {:ok, older} <- cursor(%{from: nil, before: page.older}),
         # A page back has no `next`, and its own cursor names the file.
         %{path: path} = next || cursor,
         page = %{page | next: next, older: older},
         {:ok, got} <- AppPages.merge(page, cursor, path, read.limit, app),
         {:ok, got} <- joined(got, Keyword.get(opts, :widgets)) do
      {:ok, closed(got)}
    end
  end

  defp closed(got) do
    older = got.older && encode_cursor(got.older)
    %{got | next: got.next && encode_cursor(got.next), older: older}
  end

  # A cursor of a session not known yet read no file, so it goes on in the one now known.
  defp in_path(%{path: ""} = cursor, path), do: %{cursor | path: path}
  defp in_path(cursor, _path), do: cursor

  # The reader's host, programs and run timeout, which it never changes after its start, read
  # from its table, with the call's deadline: what a conversation read needs, and nothing the
  # reader's folds write.
  defp reader(transcripts, timeout) do
    with {:ok, table} <- offsets(transcripts),
         [{:reader, reader}] <- :ets.lookup(table, :reader) do
      {:ok, Map.merge(reader, %{deadline: now() + timeout, total: timeout})}
    else
      [] -> {:refused, :no_transcripts}
      refused -> refused
    end
  rescue
    # The reader ended between finding its table and reading it: the table ended with it.
    ArgumentError -> {:refused, :no_transcripts}
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp read_conversation(state, path, cursor, read) do
    reply =
      case cursor do
        nil -> from_end(state, path, read, nil)
        %{path: other} when other != path -> from_end(state, path, read, :new_file)
        %{older: _} -> older(state, path, cursor, read)
        %{main: main, files: files} -> newer(state, path, main, files, read)
      end

    passed = state.deadline <= now()

    case reply do
      {:ok, answer} ->
        {:ok, answer}

      :no_file ->
        no_file(path, cursor, read)

      {:deadline, ms} ->
        {:unknown, {:timeout, ms}}

      # A run the call's deadline cut short is the call's timeout, not the host's.
      {:unknown, {:timeout, _}} when passed ->
        {:unknown, {:timeout, state.total}}

      {:unknown, reason} ->
        {:unknown, {:host, reason}}

      {:refused, reason} ->
        {:refused, {:host, reason}}
    end
  end

  # No file: the start of one to come (F-861), unless the cursor shows it was there.
  defp no_file(path, cursor, %{no_file: :empty}) do
    case cursor do
      nil -> {:ok, no_line(path, nil)}
      %{older: _} -> {:refused, :no_file}
      %{path: other} when other != path -> {:ok, no_line(path, :new_file)}
      %{main: %{offset: 0}, files: files} when files == %{} -> {:ok, no_line(path, nil)}
      _read -> {:refused, :no_file}
    end
  end

  defp no_file(_path, _cursor, _read), do: {:refused, :no_file}

  defp no_line(path, reset) do
    next = %{path: path, main: position(), files: %{}}
    %{entries: [], next: next, older: nil, reset: reset, queue: [], file: false}
  end

  defp shown(got, %{rules: nil}, _path, _tables), do: got

  defp shown(got, read, path, tables) do
    bounds = %{bound: read.bound, budget: read.budget, path: path, tables: tables}
    %{got | entries: Shows.shown(got.entries, read.rules, read.context, bounds)}
  end

  defp joined(got, widgets) do
    uuids = for %{kind: "prompt", message: u} <- got.entries, is_binary(u), uniq: true, do: u

    if widgets == nil or uuids == [] do
      {:ok, got}
    else
      with {:ok, found} <- widgets.(uuids),
           do: {:ok, %{got | entries: Fold.join(got.entries, found)}}
    end
  end

  @max_limit 1_000

  defp conversation_opts(opts) do
    read = %{
      from: Keyword.get(opts, :from),
      before: Keyword.get(opts, :before),
      limit: Keyword.get(opts, :limit, 100),
      max: Keyword.get(opts, :max_bytes, @first_read),
      subagents: Keyword.get(opts, :subagents, false),
      timeout: Keyword.get(opts, :timeout, 6 * @timeout),
      rules: Keyword.get(opts, :widget_rules),
      context: Keyword.get(opts, :widget_context, %{}),
      bound: Keyword.get(opts, :widget_bound, 500),
      budget: Keyword.get(opts, :widget_budget, 2_000),
      no_file: Keyword.get(opts, :no_file, :refuse)
    }

    cond do
      read.from != nil and read.before != nil ->
        {:refused, {:bad, :before}}

      not (is_integer(read.timeout) and read.timeout >= 0) ->
        {:refused, {:bad, :timeout}}

      not (is_integer(read.limit) and read.limit in 1..@max_limit) ->
        {:refused, {:bad, :limit}}

      not (is_integer(read.max) and read.max > 0) ->
        {:refused, {:bad, :max_bytes}}

      not is_boolean(read.subagents) ->
        {:refused, {:bad, :subagents}}

      not match?(nil, read.rules) and not match?({m, _} when is_atom(m), read.rules) ->
        {:refused, {:bad, :widget_rules}}

      not is_map(read.context) ->
        {:refused, {:bad, :widget_context}}

      not (is_integer(read.bound) and read.bound > 0) ->
        {:refused, {:bad, :widget_bound}}

      not (is_integer(read.budget) and read.budget > 0) ->
        {:refused, {:bad, :widget_budget}}

      read.no_file not in [:refuse, :empty] ->
        {:refused, {:bad, :no_file}}

      true ->
        {:ok, read}
    end
  end

  defp cursor(%{from: nil, before: nil}), do: {:ok, nil}
  defp cursor(%{before: nil, from: from}), do: decode_cursor(from, :from)
  defp cursor(%{before: before}), do: decode_cursor(before, :before)

  # The cursor is the reader's own term, so an app keeps it as a string and never reads it.
  defp decode_cursor(text, key) when is_binary(text) do
    with {:ok, bytes} <- Base.url_decode64(text, padding: false),
         cursor when is_map(cursor) <- :erlang.binary_to_term(bytes, [:safe]),
         true <- cursor?(cursor, key) do
      {:ok, cursor}
    else
      _ -> {:refused, {:bad, key}}
    end
  rescue
    ArgumentError -> {:refused, {:bad, key}}
  end

  defp decode_cursor(_text, key), do: {:refused, {:bad, key}}

  defp cursor?(%{path: path, main: main, files: files} = cursor, :from)
       when is_binary(path) and is_map(files),
       do:
         Enum.all?([main | Map.values(files)], &position?/1) and
           AppPages.cursor?(cursor, :from)

  defp cursor?(%{path: path, older: older, agents: agents} = cursor, :before)
       when is_binary(path) and is_map(agents),
       do:
         (older == nil or older?(older)) and Enum.all?(Map.values(agents), &older?/1) and
           AppPages.cursor?(cursor, :before)

  defp cursor?(_cursor, _key), do: false

  defp older?(%{end: e, seam: s, skip: k}),
    do: is_integer(e) and e > 0 and is_binary(s) and is_boolean(k)

  defp older?(_), do: false

  defp position?(%{offset: o, seam: s, skip: k, open: open, queue: queue}),
    do:
      is_integer(o) and o >= 0 and is_binary(s) and is_boolean(k) and is_map(open) and
        is_list(queue)

  defp position?(%{edge: edge}), do: is_integer(edge) and edge >= 0
  defp position?(_), do: false

  defp encode_cursor(cursor),
    do: cursor |> :erlang.term_to_binary() |> Base.url_encode64(padding: false)

  defp call(transcripts, request, opts) do
    timeout = Keyword.get(opts, :timeout, 6 * @timeout)
    Reader.call(transcripts, {:by, now() + timeout, request}, timeout, :no_transcripts)
  end

  @impl true
  def init(opts) do
    %Programs{host: host} = programs = Keyword.fetch!(opts, :programs)

    with {:ok, paths} <- Programs.take(programs, [:sh, :tail, :head, :wc]),
         {:ok, db} <- Table.open_writer(Keyword.fetch!(opts, :db)) do
      folds = Table.folds(db, host.name)
      # Protected: only this process writes it, any process reads it. No heir, so it ends
      # with this process, and no caller trusts an offset a reader that died left behind.
      offsets = :ets.new(@offsets, [:set, :protected, read_concurrency: true])
      true = :ets.insert(offsets, for({key, s} <- folds, do: {key, s.fold.offset, s.rewrites}))
      # Each `conversation/3` caller keeps the app's widget rules' answers and the calls'
      # inputs here (F-478, `Shows`). The tables end with this process, as the offsets do.
      shows = Shows.tables()

      reader = %{
        host: host,
        programs: paths,
        timeout: Keyword.get(opts, :timeout, @timeout),
        shows: shows
      }

      # What `conversation/3` reads with, in the caller's process (F-453): set once, here.
      true = :ets.insert(offsets, {:reader, reader})
      true = :ets.insert(offsets, {:interval, Keyword.get(opts, :interval)})

      state =
        Map.merge(reader, %{
          accounts: opts |> Keyword.fetch!(:accounts) |> Enum.sort(),
          db: db,
          folds: folds,
          offsets: offsets,
          first_read: Keyword.get(opts, :first_read, @first_read),
          live: Keyword.get(opts, :live),
          # Why the live function last failed, or nil: a change either way is logged once.
          live_failed: nil,
          # Why the last step of the turn costs' copy failed, or nil; logged as `live_failed` is.
          copy_failed: nil,
          # F-845: the last answered list, and the sessions that left it (or a read by name
          # found changed) not yet found unchanged by a whole read; each by key, to its path.
          # A start settles every known session, so its first pass reads each once.
          live_now: %{},
          settling:
            if(Keyword.get(opts, :live),
              do: Map.new(folds, fn {key, s} -> {key, s.path} end),
              else: %{}
            )
        })

      if Repair.left?(db), do: send(self(), :copy_turns)
      {:ok, Map.merge(state, Reader.loop(opts))}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  @impl true
  # F-758: a call taken past its caller's deadline is not run; its caller has its timeout.
  def handle_call({:by, deadline, request}, from, state) do
    if now() >= deadline,
      do: {:reply, {:unknown, :late}, state},
      else: Skip.call(state, fn -> handle_request(request, from, state) end)
  end

  defp handle_request({:read, sessions}, _from, state) do
    {reply, state} = read_now(state, sessions)
    {:reply, reply, state}
  end

  defp handle_request({:rows, account}, _from, state),
    do: {:reply, Table.rows(state.db, state.host.name, account), state}

  defp handle_request({:session, {account, sid}}, _from, state) do
    reply =
      case Table.row(state.db, state.host.name, account, sid) do
        nil -> {:refused, :unknown_session}
        row -> {:ok, row}
      end

    {:reply, reply, state}
  end

  defp handle_request({:contains, key, mark, text, offset}, _from, state) do
    reply =
      case state.folds[key] do
        nil ->
          {:refused, :unknown_session}

        %{path: path} ->
          case tail(state, path, offset) do
            {:ok, bytes} -> {:ok, Fold.contains?(bytes, mark, text)}
            :no_file -> {:ok, false}
            other -> other
          end
      end

    {:reply, reply, state}
  end

  # F-758 (`TurnKept.tla`'s KeepUnfolded): read from the fold's seam too, at most its 64 bytes
  # more, so the answer says whether the text is of the file the reader folded. Past the
  # offset no seam is read: that would move every byte between them.
  defp handle_request({:text, key, from, max}, _from, state) do
    reply =
      with %{path: path, fold: fold} <- state.folds[key] || {:refused, :unknown_session},
           at = with({:last, n} <- from, do: max(fold.offset - n, 0)),
           start = if(at > fold.offset, do: at, else: min(at, Fold.read_from(fold))),
           {:ok, read} <- tail(state, path, start, max && max + at - start) do
        skip = min(at - start, byte_size(read))
        bytes = binary_part(read, skip, byte_size(read) - skip)
        {:ok, %{bytes: bytes, from: at, folded: folded?(read, start, fold)}}
      else
        :no_file -> {:refused, :no_file}
        other -> other
      end

    {:reply, reply, state}
  end

  # The fold's seam is in `read`, read from byte `start`, where the fold's offset ends it. A
  # fold at 0 has no seam to show it, and the reader counts no rewrite there: never folded.
  defp folded?(read, start, fold) do
    {at, size} = {Fold.read_from(fold) - start, byte_size(fold.seam)}

    fold.offset > 0 and at >= 0 and byte_size(read) >= at + size and
      binary_part(read, at, size) == fold.seam
  end

  @impl true
  def handle_info(:tick, state),
    do: {:noreply, Reader.tick(__MODULE__, state, &read_now(&1, :known))}

  # F-892: one step a message, so calls and passes run between two. A step that failed kept
  # nothing, and never ends this process. A second message would only run a second chain: each
  # step reads its place under the lock, and at worst the cue at the end is sent twice.
  def handle_info(:copy_turns, state) do
    case copy_step(state.db) do
      {:ok, :more} ->
        Process.send_after(self(), :copy_turns, @copy_pause)
        {:noreply, %{state | copy_failed: nil}}

      {:ok, :done} ->
        # No ids: a reader of the newest rows reads them again.
        state.notify.(%{topic: "turn_costs:#{state.host.name}"})
        {:noreply, %{state | copy_failed: nil}}

      {:failed, reason} ->
        if state.copy_failed == nil,
          do:
            Logger.warning(
              "caf: transcripts on #{state.host.name} cannot copy the older turn costs " <>
                "(#{inspect(reason)}); it tries again every #{@copy_rest} ms"
            )

        Process.send_after(self(), :copy_turns, @copy_rest)
        {:noreply, %{state | copy_failed: reason}}
    end
  end

  defp copy_step(db) do
    {:ok, Repair.step(db)}
  catch
    kind, reason -> {:failed, {kind, reason}}
  end

  # A file's place in a newer read: the whole lines read, the bytes before them as a fold's
  # seam, whether a line too long to read is being passed over, the calls open, and Claude
  # Code's queue after those lines.
  defp position, do: %{offset: 0, seam: "", skip: false, open: %{}, queue: []}

  # A read with no place to go on from (F-267): the file's last `max_bytes`, of which the
  # newest entries within `limit`. Its `next` goes on from the last whole line, its `older`
  # reads back from the oldest line it kept; each subagent's file the same way (F-453).
  defp from_end(state, path, read, reset) do
    with {:ok, from, chunk} <- ending(state, path, read.max) do
      back = back(chunk, from, false, read.limit, nil)
      main = place(back, chunk, from)

      with {:ok, files, agents, more} <-
             subagents_from_end(state, path, read, length(back.entries)) do
        {:ok,
         %{
           entries: back.entries ++ more,
           next: %{path: path, main: main, files: files},
           older: older_cursor(path, back.older, agents),
           reset: reset,
           queue: main.queue,
           file: true
         }}
      end
    end
  end

  # Where a newer read goes on from, after a backward read of `chunk` from byte `from`.
  defp place(back, chunk, from) do
    %{
      offset: back.offset,
      seam: seam_before(chunk, back.offset - from),
      skip: back.skip,
      open: back.open,
      queue: back.queue
    }
  end

  # Each subagent's file from its end, in its id's order, within what is left of `limit`. One
  # with no room left is not read: its size from the listing is where a newer read goes on
  # from (`edge`) and an older one reads back from.
  defp subagents_from_end(_state, _path, %{subagents: false}, _count),
    do: {:ok, %{}, %{}, []}

  defp subagents_from_end(state, path, read, count) do
    dir = Path.join(Path.rootname(path), "subagents")

    with {:ok, {listed, _metas}} <- list(state, dir) do
      Enum.reduce_while(Enum.sort(listed), {:ok, %{}, %{}, []}, fn {agent, size}, acc ->
        {:ok, files, agents, got} = acc
        left = read.limit - count - length(got)
        file = Path.join(dir, "agent-#{agent}.jsonl")

        case left > 0 and ending(state, file, read.max) do
          false ->
            edge = %{end: size, skip: false, seam: ""}
            agents = if size > 0, do: Map.put(agents, agent, edge), else: agents
            {:cont, {:ok, Map.put(files, agent, %{edge: size}), agents, got}}

          {:ok, from, chunk} ->
            back = back(chunk, from, false, left, agent)
            files = Map.put(files, agent, place(back, chunk, from))
            agents = if back.older, do: Map.put(agents, agent, back.older), else: agents
            {:cont, {:ok, files, agents, got ++ back.entries}}

          :no_file ->
            {:cont, acc}

          other ->
            {:halt, other}
        end
      end)
    end
  end

  defp newer(state, path, main, files, read) do
    case read_position(state, path, main, read, nil) do
      {:ok, main, entries} ->
        with {:ok, files, more} <- read_subagents(state, path, files, read, length(entries)) do
          next = %{path: path, main: main, files: files}

          {:ok,
           %{
             entries: entries ++ more,
             next: next,
             older: nil,
             reset: nil,
             queue: main.queue,
             file: true
           }}
        end

      :rewritten ->
        from_end(state, path, read, :rewritten)

      other ->
        other
    end
  end

  # One block back from the session's own older place, then from each subagent's, in its id's
  # order, within what is left of `limit`. A subagent's file that is gone or rewritten has no
  # past left to read; one with no room left keeps its place for the next call.
  defp older(state, path, cursor, read) do
    main =
      case cursor.older do
        nil -> {:ok, %{entries: [], older: nil}}
        older -> block(state, path, older, read, read.limit, nil)
      end

    case main do
      {:ok, back} ->
        with {:ok, agents, more} <- older_subagents(state, path, cursor.agents, read, back) do
          {:ok,
           %{
             entries: back.entries ++ more,
             next: nil,
             older: older_cursor(path, back.older, agents),
             reset: nil,
             queue: nil,
             file: nil
           }}
        end

      :rewritten ->
        from_end(state, path, read, :rewritten)

      other ->
        other
    end
  end

  defp older_subagents(state, path, agents, read, main) do
    dir = Path.join(Path.rootname(path), "subagents")

    Enum.reduce_while(Enum.sort(agents), {:ok, agents, []}, fn {agent, older}, acc ->
      {:ok, agents, got} = acc
      left = read.limit - length(main.entries) - length(got)
      file = Path.join(dir, "agent-#{agent}.jsonl")

      case left > 0 and block(state, file, older, read, left, agent) do
        false ->
          {:cont, acc}

        {:ok, %{older: nil} = back} ->
          {:cont, {:ok, Map.delete(agents, agent), got ++ back.entries}}

        {:ok, back} ->
          {:cont, {:ok, Map.put(agents, agent, back.older), got ++ back.entries}}

        gone when gone in [:rewritten, :no_file] ->
          {:cont, {:ok, Map.delete(agents, agent), got}}

        other ->
          {:halt, other}
      end
    end)
  end

  # The block of at most `max_bytes` before an older place's line, and the place's own first
  # bytes after it, which must be the ones it read; else the file was rewritten.
  defp block(state, path, older, read, limit, agent) do
    from = max(older.end - read.max - 1, 0)
    size = older.end - from
    seam = older.seam

    case tail(state, path, from, size + byte_size(seam)) do
      {:ok, <<chunk::binary-size(^size), ^seam::binary>>} ->
        {:ok, back(chunk, from, older.skip, limit, agent)}

      {:ok, _other} ->
        :rewritten

      other ->
        other
    end
  end

  defp older_cursor(path, older, agents) do
    if older == nil and agents == %{},
      do: nil,
      else: %{path: path, older: older, agents: agents}
  end

  # Reads `chunk`, the bytes from `from` up to a line's start or the file's end, backward
  # (F-267). Unless `from` is 0 its first byte is the one before the first line it may keep, so
  # a line that starts there is kept whole. The bytes up to its first newline end a line that
  # began before it, and the bytes after its last newline are a line not yet whole (the file's
  # end) or, with `skip`, the rest of a line too long to read: neither is read here. The older
  # read ends where the oldest line kept begins, so a line cut by the block's edge is read whole
  # by that read. Answers the entries, the older place (nil at the file's start), and the place
  # a newer read goes on from, with the calls open and Claude Code's queue there.
  defp back(chunk, from, skip, limit, agent) do
    whole =
      case :binary.matches(chunk, "\n") do
        [] -> 0
        found -> found |> List.last() |> elem(0) |> Kernel.+(1)
      end

    first =
      cond do
        from == 0 -> 0
        whole == 0 -> nil
        true -> chunk |> :binary.match("\n") |> elem(0) |> Kernel.+(1)
      end

    none = %{entries: [], older: nil, offset: from + whole, skip: false, open: %{}, queue: []}

    cond do
      whole == 0 and from == 0 ->
        none

      # The block is inside one line longer than it: one entry for the line, once.
      whole == 0 ->
        %{
          none
          | entries: if(skip, do: [], else: [unread_line(agent)]),
            older: %{end: from, skip: true, seam: seam_at(chunk, 0)},
            offset: from + byte_size(chunk),
            skip: true
        }

      # The one line that ends in the block began before it, and fills it: too long to read.
      first == whole and whole == byte_size(chunk) ->
        %{
          none
          | entries: [unread_line(agent)],
            older: %{end: from, skip: true, seam: seam_at(chunk, 0)}
        }

      # The one line that ends in the block began before it: the next older read has it.
      first == whole ->
        %{none | older: %{end: from + whole, skip: false, seam: seam_at(chunk, whole)}}

      true ->
        start = from + first
        region = binary_part(chunk, first, whole - first)
        # Every line of the block is read: a line's entries are fewer than its bytes.
        all = Fold.entries(region, limit: byte_size(region) + 1, at: start, agent: agent)
        {cut, entries} = newest(region, start, all.entries, limit, agent)
        older = if cut > 0, do: %{end: cut, skip: false, seam: seam_at(chunk, cut - from)}
        %{none | entries: entries, older: older, open: all.open, queue: all.queue}
    end
  end

  defp unread_line(agent),
    do: %{
      kind: "system",
      subtype: "unread_line",
      text: "",
      at: nil,
      uuid: nil,
      offset: nil,
      agent: agent
    }

  # The newest lines' entries within `limit`, a line's entries never split, and the byte the
  # oldest kept line begins at. Read again from there, so a call of a line not kept whose
  # result is kept comes as a newer read gives it: again under its id, with its name and start.
  defp newest(region, start, entries, limit, agent) do
    groups = Enum.chunk_by(entries, & &1.offset)
    {kept, dropped} = keep(Enum.reverse(groups), 0, limit, [])

    if dropped == [],
      do: {start, entries},
      else: from_cut(region, start, dropped, kept, limit, agent)
  end

  defp keep([group | rest], count, limit, kept) when kept == [] or count + length(group) <= limit,
    do: keep(rest, count + length(group), limit, [group | kept])

  defp keep(rest, _count, _limit, kept), do: {kept, Enum.reverse(rest)}

  defp from_cut(region, start, dropped, [oldest | newer], limit, agent) do
    cut = hd(oldest).offset

    open =
      for %{kind: "tool_call", id: id} = call <- List.flatten(dropped),
          into: %{},
          do: {id, %{name: call.name, started_at: call.at}}

    bytes = binary_part(region, cut - start, byte_size(region) - (cut - start))
    got = Fold.entries(bytes, limit: byte_size(bytes) + 1, at: cut, open: open, agent: agent)

    if length(got.entries) > limit and newer != [],
      do: from_cut(region, start, dropped ++ [oldest], newer, limit, agent),
      else: {cut, got.entries}
  end

  defp seam_at(chunk, at), do: binary_part(chunk, at, min(@seam, byte_size(chunk) - at))

  defp seam_before(chunk, at) do
    kept = min(at, @seam)
    binary_part(chunk, at - kept, kept)
  end

  defp read_position(state, path, pos, read, agent) do
    seam = byte_size(pos.seam)

    case tail(state, path, pos.offset - seam, seam + read.max) do
      {:ok, <<before::binary-size(^seam), chunk::binary>>} when before == pos.seam ->
        {pos, entries} = advance(pos, chunk, read, agent)
        {:ok, pos, entries}

      {:ok, _other} ->
        :rewritten

      other ->
        other
    end
  end

  defp advance(pos, chunk, read, agent) do
    {skipped, rest} =
      case {pos.skip, :binary.split(chunk, "\n")} do
        {false, _} -> {0, chunk}
        {true, [_no_end]} -> {byte_size(chunk), ""}
        {true, [cut, rest]} -> {byte_size(cut) + 1, rest}
      end

    start = pos.offset + skipped

    got =
      Fold.entries(rest,
        limit: read.limit,
        open: pos.open,
        queue: pos.queue,
        at: start,
        agent: agent
      )

    {used, entries, skip} =
      cond do
        pos.skip and skipped == byte_size(chunk) ->
          {skipped, [], true}

        # Only a line that begins the read and fills it is longer than the bound; one that
        # begins after a passed-over line's end is read whole by the next call.
        skipped == 0 and got.used == 0 and byte_size(chunk) >= read.max and
            not String.contains?(rest, "\n") ->
          unread = %{kind: "system", subtype: "unread_line", text: "", at: nil, uuid: nil}
          {skipped + byte_size(rest), [Map.merge(unread, %{offset: start, agent: agent})], true}

        true ->
          {skipped + got.used, got.entries, false}
      end

    read_bytes = pos.seam <> binary_part(chunk, 0, used)
    kept = min(byte_size(read_bytes), 64)

    {%{
       offset: pos.offset + used,
       seam: binary_part(read_bytes, byte_size(read_bytes), -kept),
       skip: skip,
       open: got.open,
       queue: got.queue
     }, entries}
  end

  # Each subagent's own file after the session's, in its id's order, within what is left of
  # `limit`. A file listed with no more bytes than were read is not read; one gone keeps its
  # place; a rewritten one, or one the first read did not list, is read from its start.
  defp read_subagents(_state, _path, files, %{subagents: false}, _count), do: {:ok, files, []}

  defp read_subagents(state, path, files, read, count) do
    dir = Path.join(Path.rootname(path), "subagents")

    with {:ok, {listed, _metas}} <- list(state, dir) do
      Enum.reduce_while(Enum.sort(listed), {:ok, files, []}, fn {agent, size},
                                                                {:ok, files, got} ->
        left = read.limit - count - length(got)
        pos = Map.get(files, agent, position())

        cond do
          left <= 0 or Map.get(pos, :offset, pos[:edge]) == size ->
            {:cont, {:ok, files, got}}

          true ->
            file = Path.join(dir, "agent-#{agent}.jsonl")

            case subagent(state, file, pos, %{read | limit: left}, agent) do
              {:ok, pos, entries} ->
                {:cont, {:ok, Map.put(files, agent, pos), got ++ entries}}

              :no_file ->
                {:cont, {:ok, files, got}}

              other ->
                {:halt, other}
            end
        end
      end)
    end
  end

  # A subagent's file is read forward from its place, and from its start when rewritten.
  defp subagent(state, file, pos, read, agent) do
    got =
      case pos do
        %{edge: edge} -> from_edge(state, file, edge, read, agent)
        pos -> read_position(state, file, pos, read, agent)
      end

    case got do
      :rewritten -> read_position(state, file, position(), read, agent)
      other -> other
    end
  end

  # Forward from the size a first read listed and did not read (F-453). The line that holds
  # that byte, when the size fell inside one being written, is read whole here: the older read
  # from that size keeps only whole lines. So the bytes before it are read too, at most
  # `max_bytes`, to find that line's start; a line longer than that is passed over.
  defp from_edge(state, file, edge, read, agent) do
    from = max(edge - read.max - 1, 0)
    size = edge - from

    case tail(state, file, from, size + read.max) do
      {:ok, <<before::binary-size(^size), _::binary>> = bytes} ->
        case {:binary.matches(before, "\n"), from} do
          {[], 0} ->
            {pos, entries} = advance(position(), bytes, read, agent)
            {:ok, pos, entries}

          {[], _} ->
            pos = %{position() | offset: edge, seam: seam_before(before, size), skip: true}

            {pos, entries} =
              advance(pos, binary_part(bytes, size, byte_size(bytes) - size), read, agent)

            {:ok, pos, entries}

          {found, _} ->
            at = found |> List.last() |> elem(0) |> Kernel.+(1)
            pos = %{position() | offset: from + at, seam: seam_before(before, at)}

            {pos, entries} =
              advance(pos, binary_part(bytes, at, byte_size(bytes) - at), read, agent)

            {:ok, pos, entries}
        end

      {:ok, _shorter} ->
        :rewritten

      other ->
        other
    end
  end

  # Reads each session, then writes, per account it read, the rows that changed and the read.
  # Without `live:`, a pass reads every known session: nothing tells which can still change.
  defp read_now(%{live: nil} = state, :known) do
    sessions = for {{account, sid}, s} <- state.folds, do: {account, sid, s.path}
    {reply, state, _whole} = read_now(state, sessions, state.accounts, %{})
    {reply, state}
  end

  # F-845 (`model/tla/TranscriptTick.tla`): a pass reads the live sessions and the settling
  # ones, and no other. The list is read first, so a whole read here comes after the list that
  # dropped the session; it ends that settling only when this pass's list answered (Break
  # "SettleUnheard": after a refusal the session may be live again).
  defp read_now(state, :known) do
    {heard, state} = live(state)
    covered = Map.merge(state.settling, state.live_now)

    # A known one is read by its stored path; one not known yet, once per key, by the list's.
    sessions =
      for {{a, sid} = key, path} <- covered,
          do: {a, sid, if(known = state.folds[key], do: known.path, else: path)}

    fresh =
      for {a, sid, _} = s <- sessions,
          not is_map_key(state.folds, {a, sid}),
          into: %{},
          do: {{a, sid}, s}

    {reply, state, whole} = read_now(state, sessions, state.accounts, fresh)
    settled = if heard, do: whole, else: []
    {reply, %{state | settling: Map.drop(state.settling, settled)}}
  end

  defp read_now(state, sessions) do
    accounts = sessions |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    {reply, state, _whole} = read_now(state, sessions, accounts, %{})
    {reply, state}
  end

  # `fresh`: the live sessions this pass reads for the first time, by key (F-819). Answers the
  # reply, the state, and the keys a whole read found unchanged or with no file (F-845).
  defp read_now(state, sessions, accounts, fresh) do
    sizes = sizes(state, for({_, _, path} <- sessions, do: path))

    {puts, failed, folds} =
      Enum.reduce(sessions, {%{}, [], state.folds}, fn {account, sid, path},
                                                       {puts, failed, folds} ->
        key = {account, sid}
        before = Map.get(folds, key, %{path: path, fold: Fold.new(), rewrites: 0, problem: nil})

        case read_sized(state, %{before | path: path}, sizes[path]) do
          :unchanged ->
            {puts, failed, folds}

          # A live session whose file is not there yet stays unknown, with no row, as before
          # its start: no fault shows, and every reader of the rows decides as with none.
          {:ok, %{problem: "no_file"}} when is_map_key(fresh, key) ->
            {puts, failed, folds}

          {:ok, ^before} ->
            {puts, failed, folds}

          {:ok, s} ->
            # The turns read since the last save go with this save, and leave the fold kept.
            {taken, costs} = TurnFold.take(s.fold.costs)
            s = %{s | fold: %{s.fold | costs: costs}}
            put = {sid, Map.put(s, :turns, taken)}
            {Map.update(puts, account, [put], &[put | &1]), failed, Map.put(folds, key, s)}

          {_, reason} ->
            {puts, [{account, sid, reason} | failed], folds}
        end
      end)

    writes =
      for account <- Enum.uniq(accounts ++ Map.keys(puts)),
          do:
            {account,
             for(
               {sid, s} <- puts |> Map.get(account, []) |> Enum.reverse(),
               do: {sid, Map.delete(s, :turns)}
             )}

    turns =
      for {account, put} <- puts,
          {sid, %{turns: taken}} <- put,
          taken.rows != [] or taken.results != [],
          do: {account, sid, taken}

    host = state.host.name
    at = System.os_time(:millisecond)
    {results, turn_ids} = Table.write(state.db, host, writes, at, turns)

    # Each session that changed, its offset and rewrites for `reached/4`: after the rows are
    # written and before any cue, so a part that a cue wakes finds each changed session moved
    # (F-870). A part that skips an unmoved session would else skip the change it was cued for.
    changed = for {account, put} <- puts, {sid, _} <- put, uniq: true, do: {account, sid}
    reached = for key <- changed, do: {key, folds[key].fold.offset, folds[key].rewrites}
    true = :ets.insert(state.offsets, reached)

    for %{scope: [host: host, account: account]} = result <- results do
      topic = "transcripts:#{host}:#{account}"
      Reader.cue(state.notify, topic, result)
      Reader.mark(state, topic, at)
    end

    Reader.cue(state.notify, "turn_costs:#{host}", %{ids: turn_ids, first: false})

    ids = Enum.flat_map(results, & &1.ids)
    failed = Enum.reverse(failed)
    state = settle_named(%{state | folds: folds}, sessions, changed)
    {{:ok, %{ids: ids, failed: failed}}, state, whole(sessions, sizes, changed, failed)}
  end

  # F-845: a read that made a session known or found it changed settles it, unless it is live,
  # so a pass reads it once more after its last line (Break "NamedQuiet"). A read that found a
  # known session unchanged changes neither set, so repeated reads by name add no pass work.
  defp settle_named(%{live: nil} = state, _sessions, _changed), do: state

  defp settle_named(state, sessions, changed) do
    paths = Map.new(sessions, fn {a, sid, path} -> {{a, sid}, path} end)

    new =
      for key <- changed, not is_map_key(state.live_now, key), into: %{}, do: {key, paths[key]}

    %{state | settling: Map.merge(state.settling, new)}
  end

  # The sessions a whole sizing found unchanged or with no file: a sizing that failed, a read
  # that failed and a read that found more are not whole. No file ends a settling too, or a
  # session whose file was removed would settle for ever (Break "GoneSettles").
  defp whole(sessions, sizes, changed, failed) do
    out = MapSet.new(changed ++ for({a, sid, _} <- failed, do: {a, sid}))

    for {a, sid, path} <- sessions,
        key = {a, sid},
        whole?(sizes[path], MapSet.member?(out, key)),
        uniq: true,
        do: key
  end

  defp whole?({:ok, %{main: :no_file}}, _out?), do: true
  defp whole?({:ok, _sized}, out?), do: not out?
  defp whole?(_unsized, _out?), do: false

  # F-819: the app's live sessions, in this process. Whatever the function does, the pass goes
  # on, and only a change between failing and answering is logged, so a function that keeps
  # failing is seen once and fills no log. An answer is the new live set: each session it no
  # longer names settles (F-845), and one it names is not settling. A failure changes neither
  # set, and `false` says no list answered this pass.
  defp live(state) do
    answer =
      try do
        state.live.()
      rescue
        error -> {:refused, {:raised, Exception.message(error)}}
      catch
        kind, reason -> {:refused, {kind, reason}}
      end

    case answer do
      {:ok, sessions} when is_list(sessions) ->
        if state.live_failed,
          do:
            Logger.info(
              "caf: transcripts on #{state.host.name} read the live sessions again, " <>
                "after #{inspect(state.live_failed)}"
            )

        now = Map.new(sessions, fn {a, sid, path} -> {{a, sid}, path} end)
        left = Map.drop(state.live_now, Map.keys(now))
        settling = state.settling |> Map.merge(left) |> Map.drop(Map.keys(now))
        {true, %{state | live_failed: nil, live_now: now, settling: settling}}

      other ->
        reason = with {:refused, reason} <- other, do: reason

        if state.live_failed == nil,
          do:
            Logger.warning(
              "caf: transcripts on #{state.host.name} cannot read the live sessions " <>
                "(#{inspect(reason)}); each pass reads the sessions of the last list and " <>
                "the settling ones, and settles none"
            )

        {false, %{state | live_failed: reason}}
    end
  end

  defp read_sized(_state, _s, {:unsized, reason}), do: {:unknown, {:unsized, reason}}

  defp read_sized(state, s, {:ok, sized}) do
    if unchanged?(s, sized), do: :unchanged, else: read_one(state, s, {sized.files, sized.metas})
  end

  # Whether a read of `s` would find nothing, by `read_file/6`'s own rules: its main file is at
  # its fold's offset (or still gone), and each subagent's file at the size its fold read to,
  # its meta at the size last folded, none new and none gone. The offset, not a size kept
  # from an earlier pass, so a file rewritten between its sizing and its read is compared with
  # what was read of it (`TranscriptPass.tla`'s Break "SeenSized").
  defp unchanged?(%{problem: "no_file"}, sized), do: sized.main == :no_file

  defp unchanged?(s, sized) do
    files = s.fold.files

    sized.main == s.fold.offset and
      Enum.all?(sized.files, fn {agent, size} ->
        file_unchanged?(files[agent], size, sized.metas[agent])
      end) and
      Enum.all?(files, fn {agent, f} ->
        f.problem == "no_file" or is_map_key(sized.files, agent)
      end)
  end

  defp file_unchanged?(%{not_read: :finished, size: size}, size, _meta), do: true

  defp file_unchanged?(%{not_read: nil, offset: size, problem: problem} = f, size, meta)
       when problem != "no_file",
       do: meta == nil or meta == f.meta_size

  defp file_unchanged?(_file, _size, _meta), do: false

  # Each main path's sizes, `{:ok, %{main: bytes | :no_file, files: ..., metas: ...}}` with
  # `list/2`'s maps, or `{:unsized, reason}`: one run per `@sizes_per_run` paths.
  defp sizes(state, paths) do
    paths
    |> Enum.uniq()
    |> Enum.chunk_every(@sizes_per_run)
    |> Enum.reduce(%{}, fn chunk, acc ->
      run = run(state, ["-c", @sizes, "sh", state.programs.wc | chunk])
      Map.merge(acc, sized(chunk, run))
    end)
  end

  # wc ends 1 when it could not size a file, which its output leaves out. Any other status is a wc
  # that did not start or did not end: what it printed may be a part, so it sizes no session.
  defp sized(chunk, {:ok, %{status: status, output: out}}) when status in [0, 1] do
    lines = String.split(out, "\n", trim: true)
    gone = MapSet.new(for "nofile " <> path <- lines, do: path)

    listed =
      for line <- lines,
          [_, n, path] <- [Regex.run(~r/^\s*(\d+) (.+)$/, line)],
          do: {path, String.to_integer(n)}

    main = Map.new(listed)
    roots = Map.new(chunk, &{String.replace_suffix(&1, ".jsonl", ""), &1})

    found =
      for {path, n} <- listed,
          dir = Path.dirname(path),
          Path.basename(dir) == "subagents",
          owner = roots[Path.dirname(dir)],
          owner != nil,
          [_, agent, kind] <-
            [Regex.run(~r/^agent-(.+)\.(jsonl|meta\.json)$/, Path.basename(path))],
          do: {owner, kind, agent, n}

    subagents = Enum.group_by(found, &elem(&1, 0))

    Map.new(chunk, fn path ->
      found = Map.get(subagents, path, [])
      files = for {_, "jsonl", agent, n} <- found, into: %{}, do: {agent, n}
      metas = for {_, "meta.json", agent, n} <- found, into: %{}, do: {agent, n}

      cond do
        MapSet.member?(gone, path) -> {path, {:ok, %{main: :no_file, files: %{}, metas: %{}}}}
        is_map_key(main, path) -> {path, {:ok, %{main: main[path], files: files, metas: metas}}}
        true -> {path, {:unsized, :no_size}}
      end
    end)
  end

  defp sized(chunk, run) do
    reason =
      case run do
        {:ok, %{status: status, output: out}} -> {:sh, status, String.slice(out, 0, 200)}
        {_, reason} -> reason
      end

    Map.new(chunk, &{&1, {:unsized, reason}})
  end

  defp read_one(state, s, listing) do
    case main(state, s.path, s.fold) do
      {:ok, fold} ->
        subagent_files(state, %{s | fold: fold, problem: nil}, listing)

      :rewritten ->
        with {:ok, s} <- again(state, s), do: subagent_files(state, s, listing)

      :no_file when s.fold.offset == 0 ->
        {:ok, %{s | problem: "no_file"}}

      :no_file ->
        {:ok, %{s | fold: Fold.new(), rewrites: s.rewrites + 1, problem: "no_file"}}

      other ->
        other
    end
  end

  # A fold that has read nothing, with no stored fold or after the file was rewritten or gone,
  # takes at most the file's last `first_read` bytes (F-244); one with an offset goes on from it.
  defp main(state, path, %{offset: 0}) do
    with {:ok, from, bytes} <- last(state, path), do: Fold.take_from(from, bytes)
  end

  defp main(state, path, fold) do
    with {:ok, bytes} <- tail(state, path, Fold.read_from(fold)), do: Fold.take(fold, bytes)
  end

  defp again(state, s) do
    case main(state, s.path, Fold.new()) do
      {:ok, fold} ->
        {:ok, %{s | fold: fold, rewrites: s.rewrites + 1, problem: "rewritten"}}

      :no_file ->
        {:ok, %{s | fold: Fold.new(), rewrites: s.rewrites + 1, problem: "no_file"}}

      other ->
        other
    end
  end

  defp subagent_files(_state, %{problem: "no_file"} = s, _listing), do: {:ok, s}

  # `listing` is the `subagents/` directory's sizes from the read's sizing run.
  defp subagent_files(state, s, {listed, metas}) do
    dir = Path.join(Path.rootname(s.path), "subagents")

    with {:ok, fold} <- read_files(state, dir, s.fold, listed, metas) do
      gone =
        for {agent, f} <- fold.files,
            f.problem != "no_file",
            not is_map_key(listed, agent),
            do: agent

      {:ok, %{s | fold: Enum.reduce(gone, fold, &Fold.file_problem(&2, &1, "no_file"))}}
    end
  end

  defp read_files(state, dir, fold, listed, metas) do
    Enum.reduce_while(Enum.sort(listed), {:ok, fold}, fn {agent, size}, {:ok, fold} ->
      case read_file(state, dir, fold, agent, size, metas[agent]) do
        {:ok, fold} -> {:cont, {:ok, fold}}
        other -> {:halt, other}
      end
    end)
  end

  # A new file's meta is read first, so a subagent that finished before the fold read its file
  # is not read; one marked so is looked at again only once it grows. A file whose size is its
  # offset has nothing new. A known file's meta is read again, after its file, when its size
  # differs from the one last folded: a meta not yet whole, or one that now says `finished`,
  # which ends the subagent before its end notice reaches the parent's file (F-594).
  defp read_file(state, dir, fold, agent, size, meta_size) do
    path = Path.join(dir, "agent-#{agent}.jsonl")
    meta = Path.join(dir, "agent-#{agent}.meta.json")

    case fold.files[agent] do
      %{not_read: :finished, size: ^size} ->
        {:ok, fold}

      known when known == nil or known.not_read == :finished ->
        with {:ok, fold} <- meta(state, meta, fold, agent),
             do: first(state, path, fold, agent, size)

      _known ->
        with {:ok, fold} <- grow(state, path, fold, agent, size) do
          if is_integer(meta_size) and meta_size != fold.files[agent][:meta_size],
            do: meta(state, meta, fold, agent),
            else: {:ok, fold}
        end
    end
  end

  defp first(state, path, fold, agent, size) do
    if match?(%{finished: true}, fold.files[agent]),
      do: {:ok, Fold.skip_file(fold, agent, size)},
      else: bounded(state, path, fold, agent, size)
  end

  # At most the file's last `first_read` bytes, as `text/5`'s `{:last, n}` reads the main file's
  # last part; from one byte before them, so a line that starts at the bound is kept whole.
  defp bounded(state, path, fold, agent, size) do
    from = max(size - state.first_read - 1, 0)

    case tail(state, path, from) do
      {:ok, bytes} -> Fold.take_file_from(fold, agent, from, bytes)
      :no_file -> {:ok, Fold.file_problem(fold, agent, "no_file")}
      other -> other
    end
  end

  defp grow(state, path, fold, agent, size) do
    case fold.files[agent] do
      # One that was gone is read through its seam, so a file made again at the same size is
      # still found to be another.
      %{offset: ^size, problem: problem} when problem != "no_file" ->
        {:ok, fold}

      _ ->
        case tail(state, path, Fold.file_read_from(fold, agent)) do
          {:ok, bytes} ->
            case Fold.take_file(fold, agent, bytes) do
              {:ok, fold} -> {:ok, fold}
              :rewritten -> grow_again(state, path, fold, agent, size)
            end

          :no_file ->
            {:ok, Fold.file_problem(fold, agent, "no_file")}

          other ->
            other
        end
    end
  end

  defp grow_again(state, path, fold, agent, size) do
    with {:ok, fold} <- bounded(state, path, Fold.restart_file(fold, agent), agent, size) do
      if fold.files[agent].problem == "no_file",
        do: {:ok, fold},
        else: {:ok, Fold.file_problem(fold, agent, "rewritten")}
    end
  end

  defp meta(state, path, fold, agent) do
    case tail(state, path, 0) do
      {:ok, bytes} ->
        case Fold.file_meta(fold, agent, bytes) do
          {:ok, fold} -> {:ok, fold}
          :unreadable -> {:ok, fold}
        end

      :no_file ->
        {:ok, fold}

      other ->
        other
    end
  end

  # `{files, metas}`, each `%{agent_id => bytes}`, of the `agent-<id>.jsonl` and
  # `agent-<id>.meta.json` files in `dir`; none without the directory.
  defp list(state, dir) do
    case run(state, ["-c", @list, "sh", dir, state.programs.wc]) do
      {:ok, %{status: 0, output: "none"}} ->
        {:ok, {%{}, %{}}}

      {:ok, %{status: 0, output: "list\n" <> out}} ->
        sizes =
          for line <- String.split(out, "\n", trim: true),
              [size, file] <- [String.split(String.trim_leading(line), " ", parts: 2)],
              [_, agent, kind] <-
                [Regex.run(~r/^agent-(.+)\.(jsonl|meta\.json)$/, Path.basename(file))],
              {n, ""} <- [Integer.parse(size)],
              do: {kind, agent, n}

        {:ok,
         {for({"jsonl", agent, n} <- sizes, into: %{}, do: {agent, n}),
          for({"meta.json", agent, n} <- sizes, into: %{}, do: {agent, n})}}

      {:ok, %{status: status, output: out}} ->
        {:unknown, {:sh, status, String.slice(out, 0, 200)}}

      other ->
        other
    end
  end

  defp last(state, path) do
    args = [path, state.programs.tail, state.programs.wc, Integer.to_string(state.first_read)]
    from_end_run(state, @last, args)
  end

  defp ending(state, path, max) do
    %{tail: tail, wc: wc, head: head} = state.programs
    from_end_run(state, @ending, [path, tail, wc, Integer.to_string(max), head])
  end

  # Runs a script that prints the byte it starts at on its first line, then the bytes.
  defp from_end_run(state, script, args) do
    args = ["-c", script, "sh" | args]

    case run(state, args) do
      {:ok, %{status: 0, output: "nofile"}} ->
        :no_file

      {:ok, %{status: 0, output: "file" <> out} = result} ->
        with [at, bytes] <- :binary.split(out, "\n"),
             {from, ""} <- Integer.parse(at) do
          {:ok, from, bytes}
        else
          _ -> {:unknown, {:sh, result.status, String.slice(out, 0, 200)}}
        end

      {:ok, %{status: status, output: out}} ->
        {:unknown, {:sh, status, String.slice(out, 0, 200)}}

      other ->
        other
    end
  end

  # `max` nil reads to the end: a fold must see every new event, and `contains` every prompt.
  defp tail(state, path, from, max \\ nil) do
    args = [
      "-c",
      @read,
      "sh",
      path,
      state.programs.tail,
      Integer.to_string(from + 1),
      if(max, do: Integer.to_string(max), else: ""),
      state.programs.head
    ]

    case run(state, args) do
      {:ok, %{status: 0, output: "nofile"}} ->
        :no_file

      {:ok, %{status: 0, output: "file" <> bytes}} ->
        {:ok, bytes}

      {:ok, %{status: status, output: out}} ->
        {:unknown, {:sh, status, String.slice(out, 0, 200)}}

      other ->
        other
    end
  end

  # One run of the host's sh. A conversation read, run in its caller, has a deadline for the
  # whole call: each run gets what is left of it, and none starts once it has passed.
  defp run(%{deadline: deadline} = state, args) do
    case deadline - now() do
      left when left > 0 ->
        Shell.run(state.host, state.programs.sh, args, timeout: min(state.timeout, left))

      _passed ->
        {:deadline, state.total}
    end
  end

  defp run(state, args),
    do: Shell.run(state.host, state.programs.sh, args, timeout: state.timeout)
end
