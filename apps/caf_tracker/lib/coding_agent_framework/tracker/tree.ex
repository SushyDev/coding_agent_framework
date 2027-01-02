defmodule CodingAgentFramework.Tracker.Tree do
  @moduledoc """
  The tree (`docs/design.md`, "Concepts"), as a pure and total function of the `Tracker`'s view:
  what `agents()` answers. It keeps nothing; each call reads the view it is given.

  Which agents are in it is `Sessions`' rule, `Sessions.Agents.tree/1`, applied to the agent
  rows in the view (`Sessions.Table.meta/0`'s source), the same rule `Grants` reads from the
  table, so the two never disagree on who is an agent, only, for a moment after a write, on
  how fresh their read is (F-99's new-3).

  - **A main session** is a row of kind `main`, with its project and account. Its state is its
    session file's, as `Sessions.Turn.file_state/1` reads it from the view's `Registry` rows
    of its `{host, account}`, the file whose pid and start time are the row's: `working`,
    `waiting`, `idle`, `gone`, `unread`; `starting` while its start is under way and `gone`
    while no process of it may live (`declared`, `stopped`). The view holds no waiter, so this
    is one read, for a person to see, and never what decides a write (F-113's new-2).
  - **A headless delegate**'s state is its `Stream` row's (by session), as
    `Sessions.Turn.stream/1` reads it: `gone`, `waiting` while a `can_use_tool` request is held
    (`waits_on` names each), `working`, `logged_out` once its last `result` reads the account's
    login lost (F-570), or `idle`; `starting` while its agent row's start or resume is under
    way, `ended` once no process of it will run again (its start refused, or done for good),
    `unread` with no `Stream` row.
  - Each agent's `lost_login` says why its last start lost its login (F-589): `"expired"` or
    `"logged_out"`, else nil. It stays once the agent ended, so a reader still sees why. A
    headless delegate's is its `Stream` row's last `result` (`Sessions.Turn.lost_login/1`), and
    an interactive session's the look's record of the line on its row
    (`Sessions.Agents.lost_login/1`).
  - A headless delegate's `retrying` (F-893) says its last API request failed and was tried
    again, from its `Stream` row: `%{since, attempt, max, error, status}` (`Stream.Fold`), else
    nil. Its state stays `working`. It is the last thing seen: a try that worked writes no line
    before its answer's first one.
  - Each agent's `compacting` (F-884) says its session is compacted now: `%{state, since,
    trigger, why}` (`Sessions.Compaction.of/2`), from its row, or a headless one's `Stream` row,
    else nil. Its `state` is `:unknown` when one ran and nothing read its end. The agent's own
    state stays what its turn says.
  - A headless delegate's `start_errors` (F-893) names the MCP servers and plugins its newest
    init says failed to load, from its `Stream` row (`Stream.Fold.start_errors/1`), else `[]`.
    They stay once the agent ended, so a reader still sees what it ran without.
  - A headless delegate's `log_cuts` (F-974) says that its event log lost its end, so events of
    it may be lost: `%{count, offset, open}` from its `Stream` row (`Stream.Fold.place_gone/1`),
    else nil. While `open`, nothing of what it does is read. It stays, as `start_errors` does.
  - A headless delegate's `row_unreadable` (F-978) is true when its stored `Stream` row can't be
    read. Nothing it does is read then, so while its process runs its `state` is `"unread"`.
  - **An interactive delegate** (role `parent`) has no `Stream` row: its state is its session
    file's, as a main session's is (F-153's new-6).
  - **A session on a startup dialog** (its row `dialog`, F-140) is `dialog`, never `idle`
    (`Sessions.Turn.interactive/4`), and `waits_on` names the dialog's kind and options (F-180).
  - Each agent's `session_name` is the name Claude Code gave its running interactive session,
    as `Sessions` read it from the session file (F-427b): the launch's `--name`, another when a
    live session held that one, or a person's `/rename`; nil for a headless delegate, and
    until a read finds the file. `name` stays the agent's address. `cwd` is its row's working
    directory, nil when it has none (F-478: the context of the app's widget rules).
  - Each agent's `transcript` is the path its transcript row holds, nil while there is none, and
    its subagents (each with Claude Code's `agent_id`) are that transcript's. A subagent has its
    `agent_id` from its start, from its own file's meta (F-237), and its `tool`, the newest
    call of its own file not yet ended while it runs (`state` `:open` or `:background`);
    `not_read` is `:finished` for one whose file was not read, it having ended before the
    first read, and `partial` is true when the first read took only the file's last part.
    A subagent's `ended_at` is when it ended (ms): the time of the first end its transcript
    read, from its call's result, its end notice, a `TaskStop` or its meta's `finished`
    (`Transcripts.Fold.file_meta/3`, F-594). It is nil while it runs, and nil for an end no
    read entry dated, such as one whose file was not read. A subagent row has no other time:
    its agent's `last_event_at` is its parent's own last entry, never the subagent's end.
  - **What it does now** (F-235): `tool`, the call it runs now (`%{name, id, started_at}`),
    the newest call its transcript started and has not ended while it is `working`, else nil;
    and `last_event_at`, the newer of its transcript's last entry and its newest `Intake` row
    (ms), or nil. `tool_calls/3` answers its recent calls. `background` is its background
    commands, `%{count, since, source, groups}` or `{:unknown, reason}`
    (`CodingAgentFramework.Tracker.Background`, F-259): a headless delegate's from its
    `Stream` row, an interactive session's from its newest `Stop` row and its session file.
    `groups` is the host's read of its process groups, given as the `groups:` option.
    `background_open` and `subagents_open` itemize what it waits on, from its transcript
    (F-443; `Transcripts.Fold`'s `shells` and `subagents`), oldest first: each background
    command not yet ended, `%{id, summary, started_at, until}`, and each subagent not yet
    ended, `%{id, description, started_at, until}`. `id` is the task id or the subagent's
    `agent_id` (nil until read), `started_at` ms, and `until` the end the call names: its own
    `timeout`, or the whole seconds of a flag of a program `agents/2`'s `open_work:` lists, the
    nearest; else nil, and always nil for a subagent. An item started before the agent row's
    newest start (`started_at`, which a resume writes too) was its earlier process's, which
    Claude Code ended on exit with no notification, so it is left out. Both are empty once it
    is `ended` or `gone`. `partial` is true when its
    transcript's first read took only the file's last part (F-244): calls and subagents started
    before that part are absent, and a subagent the fold knows only from its file's meta has its
    `type` and `description` from the meta and no `started_at`.
  - **What the framework waits for in its place** (F-888): `held_waits`, the agent's open rows of
    `Waits`, oldest first, each `%{id, on, note, asked_at, until}`, the times in ms. A stopped
    session keeps them, as `Waits` does. `waits_on` is what the agent itself waits on.

  - **An agent on another host** (F-891) is a delegate with that `host`, from the rows of kind `:host_agents`
    (`HostSeats.Shown`). Its `state` is that row's, and `host_state` is `%{why, since}`: `starting`,
    `working`, `idle`, `gone`, `unread` or `ended`. While its host is not heard, one that read `starting`,
    `working` or `idle` is `unheard`: `host_state` then has that state as `last`, and `since` is when the host
    fell silent, or nil when nobody can say. A host is `unheard` only 15 s after its cut was noticed, or after
    the app's start, so for that time an old state looks current. All else that is read of an agent here is
    empty for it. `host_state` is nil for an agent here. Each name is in the tree once, by the rule that
    `Grants`' edges have too (`Sessions.Agents.with_hosts/2`).

  A delegate that ended keeps its place in the tree, but `agents/2` leaves it out unless asked
  (`all: true`): a busy day ends many (F-129's new-5).

  Which transcript, stream, event and session file is whose agent's is `Tracker.Join`'s rule.

  `stuck` is never answered: nothing reads it yet. A row of the wrong shape is named in
  `problems`, and the others still show. `sources` gives each source's age, `:unread` before
  its first read.

      iex> alias CodingAgentFramework.Tracker.Tree
      iex> m = %{id: 1, host: "h", name: "main", kind: "main", parent: nil, project: "app",
      ...>   account: "work", session_id: nil, status: "running"}
      iex> d = %{id: 2, host: "h", name: "app-fix", kind: "delegate", parent: "main",
      ...>   project: "app", account: "work", status: "running", session_id: "s1", role: "delegate"}
      iex> s = %{session: "s1", gone: false, idle: false, requests: %{}}
      iex> view = %{{"h", "agents"} => %{agents: [%{key: 1, row: m}, %{key: 2, row: d}], sources: %{}},
      ...>   {"h", "stream"} => %{stream: [%{key: 1, row: s}], sources: %{}}}
      iex> %{agents: [main, fix]} = Tree.agents(view)
      iex> {main.kind, fix.state, fix.parent}
      {"main", "working", "main"}
  """

  alias CodingAgentFramework.Sessions.{Agents, Compaction, Turn}
  alias CodingAgentFramework.Tracker.{Background, Join}

  @read ["sessions:", "registry:", "stream:", "transcripts:", "waits", "host_agents:"]
  # The states that only a host that is heard still vouches for.
  @now ["starting", "working", "idle"]
  # What is read of an agent here. Of one on a host nothing is, so each such field is empty.
  @no_evidence %{
    streams: %{},
    transcripts: %{},
    files: %{},
    full: %{},
    hooks: %{},
    stops: %{},
    groups: %{},
    until_flags: [],
    waits: %{}
  }
  @subagent [:agent_id, :type, :description, :state, :status, :tokens]

  @doc """
  The row kinds of a view that `agents/2`, `records/1` and `tool_calls/3` read: a view of
  these alone (`Tracker.view/2`'s `parts:`) gives each the answer the whole view gives (F-299).

      iex> CodingAgentFramework.Tracker.Tree.kinds()
      [:agents, :host_agents, :sessions, :stream, :transcripts, :events, :waits]
  """
  @spec kinds() :: [atom]
  def kinds, do: [:agents, :host_agents, :sessions, :stream, :transcripts, :events, :waits]

  @doc """
  The tree in `view`: `%{agents: rows, sources: ages, owing: topics, problems: problems}`.
  `owing` names the sources whose rows a failed read left to their next cue
  (`Tracker.Fold.owed/2`, F-766): while one is named, a state read from it may be old. Options: `all:`
  (false by default) keeps the delegates that ended, and `groups:`, a map of `{host, name}` to
  that agent's read of its process groups (`StuckBackgrounds.Groups.read/3`'s answer), for
  the agents `records/1` names, and `open_work: [until_flags: [{program, flag}]]` (the
  `Tracker`'s own, default none): the programs, by base name, whose `flag` takes whole
  seconds, so `flag 30` or `flag=30` after one gives a background command's `until`. `heard:` (the
  `Tracker`'s own) is a function of a host's name, `:heard`, `:removed` or `{:unheard, since}`
  (`Link.Heard.known/2`). It must not wait. Without it no host is heard. `now:` (the
  `Tracker`'s own, wall-clock ms) is when the framework's own side question is read past
  (`Sessions.Turn.behind/3`). Without it an open panel reads `waiting`. `hosts: false` leaves out the agents
  on other hosts, so one that ended here and has its name on a host now is there as it ended.
  """
  @spec agents(map, keyword) :: %{
          agents: [map],
          sources: map,
          owing: [String.t()],
          problems: [map]
        }
  def agents(view, opts \\ []) when is_map(view) do
    parts = Enum.filter(Map.values(view), &is_map/1)
    entries = fn kind -> for p <- parts, %{row: %{}} = e <- List.wrap(p[kind]), do: e end
    {good, bad} = Enum.split_with(entries.(:agents), &agent?(&1.row))

    streams =
      for %{row: r} <- entries.(:stream), k = Join.stream(r[:session]), into: %{}, do: {k, r}

    transcripts = for %{row: r} <- entries.(:transcripts), k = key(r), into: %{}, do: {k, r}

    # The session files by their process in `{host, account}`, the scope the view keys them by: a
    # session entry is the fold's own (`Tracker.Fold`), with no row inside it and no scope of its
    # own. The first of a process is its file, as in `Turn.file/2`.
    files =
      for {{_, _} = scope, %{sessions: entries}} <- view,
          is_list(entries),
          %{} = e <- Enum.reverse(entries),
          k = Join.process(scope, e),
          into: %{},
          do: {k, e}

    full = Map.new(good, &{{&1.row.host, &1.row.name}, &1.row})
    ev = %{streams: streams, transcripts: transcripts, files: files, full: full, now: opts[:now]}
    ev = Map.put(ev, :hooks, hooks(entries.(:events)))
    ev = Map.merge(ev, %{stops: stops(entries.(:events)), groups: opts[:groups] || %{}})
    ev = Map.merge(ev, %{until_flags: until_flags(opts), waits: held_waits(entries.(:waits))})

    # Each name once, before the ended ones are left out: one that ended here may be on a host now.
    {there, here} =
      good
      |> Enum.map(& &1.row)
      |> Agents.with_hosts(if(opts[:hosts] == false, do: [], else: there(entries.(:host_agents))))
      |> Enum.split_with(&is_map_key(&1, :fence))

    heard = opts[:heard] || fn _host -> {:unheard, nil} end
    here = if opts[:all], do: here, else: Enum.reject(here, &Agents.ended?/1)
    there = if opts[:all], do: there, else: Enum.reject(there, &(&1.state == "ended"))
    rows = Enum.map(Agents.tree(here), &row(&1, ev)) ++ Enum.map(there, &on_host(&1, heard))

    read =
      for p <- parts,
          {t, s} <- Map.get(p, :sources, %{}),
          String.starts_with?(t, @read),
          do: {t, s}

    %{
      agents: Enum.sort_by(rows, &{to_string(&1.project), &1.kind != "main", &1.name}),
      sources: for({t, s} <- read, into: %{}, do: {t, s[:age]}),
      owing: Enum.sort(for {t, s} <- read, s[:owed] not in [nil, []], do: t),
      problems: for(e <- bad, do: %{key: e.key, problem: :shape})
    }
  end

  @doc """
  The process of each running agent in `view` that a host can read the groups of, by
  `{host, name}`: its pid and start time, the record `StuckBackgrounds.Groups.read/3` takes.

      iex> alias CodingAgentFramework.Tracker.Tree
      iex> m = %{id: 1, host: "h", name: "main", kind: "main", parent: nil, project: "app",
      ...>   account: "work", status: "running", pid: 7, proc_start: "Sat Nov 21 09:00:00 2026"}
      iex> Tree.records(%{{"h", "agents"} => %{agents: [%{key: 1, row: m}]}})
      %{{"h", "main"} => %{pid: 7, start: "Sat Nov 21 09:00:00 2026"}}
  """
  @spec records(map) :: %{{String.t(), String.t()} => %{pid: pos_integer, start: String.t()}}
  def records(view) when is_map(view) do
    for p <- Map.values(view),
        is_map(p),
        %{row: %{} = r} <- List.wrap(p[:agents]),
        agent?(r),
        r.status == "running",
        is_integer(r[:pid]) and is_binary(r[:proc_start]),
        into: %{},
        do: {{r.host, r.name}, %{pid: r.pid, start: r.proc_start}}
  end

  defp agent?(%{id: id, name: n, kind: k, status: s}),
    do: is_integer(id) and is_binary(n) and k in ["main", "delegate"] and is_binary(s)

  defp agent?(_), do: false

  defp key(r), do: Join.session(r[:account], r[:session_id])

  # The newest start of each name over all hosts. One that was started here since still hides the older ones
  # of other hosts, so it goes only after them.
  defp there(entries) do
    for %{row: %{name: _, host: _, fence: _, here: _, state: _} = r} <- entries, reduce: %{} do
      newest -> Map.update(newest, r.name, r, &if(r.fence > &1.fence, do: r, else: &1))
    end
    |> Map.values()
    |> Enum.reject(& &1.here)
  end

  defp on_host(r, heard) do
    {state, host_state} = heard_state(r, heard)
    known = Map.take(r, [:name, :host, :project, :parent, :account, :session_id])
    # The shape of any entry, with nothing in it that is read here.
    empty = Map.merge(known, %{id: nil, kind: "delegate", role: "delegate", status: "ended"})
    Map.merge(row(empty, @no_evidence), %{state: state, host_state: host_state})
  end

  defp heard_state(%{state: state} = r, heard) when state in @now do
    case heard.(r.host) do
      {:unheard, since} -> {"unheard", %{why: r.why, since: since, last: state}}
      _ -> {state, %{why: r.why, since: r.since}}
    end
  end

  defp heard_state(r, _heard), do: {r.state, %{why: r.why, since: r.since}}

  # `entry` is the tree's entry; its full row holds the process the evidence names.
  defp row(entry, ev) do
    full = Map.get(ev.full, {entry.host, entry.name}, entry)
    {state, waits} = state(full, ev)

    Map.merge(Map.take(entry, [:name, :kind, :project, :parent, :account, :session_id, :host]), %{
      state: state,
      host_state: nil,
      waits_on: waits,
      held_waits: Map.get(ev.waits, {entry.host, entry.name}, []),
      lost_login: lost_login(full, ev),
      retrying: retrying(full, state, ev),
      compacting: compacting(full, state, ev),
      start_errors: start_errors(full, ev),
      log_cuts: log_cuts(full, ev),
      row_unreadable: row_unreadable?(full, ev),
      session_name: full[:session_name],
      cwd: full[:cwd],
      transcript: transcript(ev.transcripts[key(full)]),
      subagents: subagents(ev.transcripts[key(full)]),
      background: background(full, state, ev),
      # F-690: a move under way and what its drain waits on, as the Mover wrote it.
      move: Agents.move(full)
    })
    |> Map.merge(activity(full, state, ev))
    |> Map.merge(open_work(ev.transcripts[key(full)], state, full, ev.until_flags))
  end

  # The open waits by their agent, oldest first: the source answers no row that ended.
  defp held_waits(entries) do
    rows = for %{row: %{id: _, host: _, agent: _} = r} <- entries, do: r
    shown = &Map.take(&1, [:id, :on, :note, :asked_at, :until])
    rows |> Enum.sort_by(& &1.id) |> Enum.group_by(&{&1.host, &1.agent}, shown)
  end

  # The path the transcripts' source read, never one built from the cwd: nil until it has one.
  defp transcript(%{path: path}) when is_binary(path), do: path
  defp transcript(_), do: nil

  # What the session waits on, from its transcript (F-443): its background commands and
  # subagents not yet ended, oldest first. A session that ended waits on nothing. Claude Code
  # ends a process's commands when it exits and writes no notification of them, so an item
  # started before the row's newest start (a resume is a start) belonged to an earlier
  # process and is left out; the subagent's record in `subagents` stays.
  defp open_work(t, state, _row, _flags) when state in ["ended", "gone"] or not is_map(t),
    do: %{background_open: [], subagents_open: []}

  defp open_work(t, _state, row, flags) do
    shells = if is_map(t[:shells]), do: Map.values(t.shells), else: []
    agents = if is_map(t[:subagents]), do: Map.values(t.subagents), else: []

    current? =
      &(not (is_integer(row[:started_at]) and is_integer(&1.started_at) and
               &1.started_at < row.started_at))

    background =
      for %{} = s <- shells,
          do: s |> Map.take([:id, :summary, :started_at]) |> Map.put(:until, until(s, flags))

    subagents =
      for %{state: state} = a <- agents,
          state in [:open, :background],
          do: %{id: a[:agent_id], description: a[:description], started_at: ms(a[:started_at])}

    %{
      background_open: background |> Enum.filter(current?) |> Enum.sort_by(&(&1.started_at || 0)),
      subagents_open:
        subagents
        |> Enum.filter(current?)
        |> Enum.map(&Map.put(&1, :until, nil))
        |> Enum.sort_by(&(&1.started_at || 0))
    }
  end

  # The embedding app's `open_work: [until_flags: [{program, flag}]]`: a list of strings' pairs,
  # else none.
  defp until_flags(opts) do
    case Keyword.get(List.wrap(opts[:open_work]), :until_flags, []) do
      flags when is_list(flags) -> for {p, f} <- flags, is_binary(p) and is_binary(f), do: {p, f}
      _ -> []
    end
  end

  # The nearest of the call's own `timeout` (the fold's `until`) and the whole seconds a listed
  # program's flag names, `flag <s>` or `flag=<s>`, in the same simple command as a word whose
  # base name is the program (a part up to `;`, `&&`, `||`, `|` or a line's end).
  defp until(shell, flags) do
    bounds =
      for part <- String.split(shell[:command] || "", ~r/;|&&|\|\||\||\n/),
          words = String.split(part),
          {program, flag} <- flags,
          {word, i} <- Enum.with_index(words),
          Path.basename(word) == program,
          s <- seconds(Enum.drop(words, i + 1), flag),
          is_integer(shell[:started_at]),
          do: shell.started_at + s * 1_000

    case Enum.reject([shell[:until] | bounds], &is_nil/1) do
      [] -> nil
      found -> Enum.min(found)
    end
  end

  defp seconds(words, flag) do
    for [word, next] <- Enum.chunk_every(words, 2, 1, [nil]),
        value = if(word == flag, do: next, else: after_equals(word, flag)),
        is_binary(value) and value =~ ~r/^\d+$/,
        do: String.to_integer(value)
  end

  defp after_equals(word, flag) do
    case String.split(word, "=", parts: 2) do
      [^flag, value] -> value
      _ -> nil
    end
  end

  defp ms(stamp) when is_binary(stamp) do
    case DateTime.from_iso8601(stamp) do
      {:ok, at, _} -> DateTime.to_unix(at, :millisecond)
      _ -> nil
    end
  end

  defp ms(_), do: nil

  defp activity(row, state, ev) do
    t = ev.transcripts[key(row)] || %{}

    %{
      tool: if(state == "working", do: open_call(t[:tools])),
      last_event_at: newer(int(t[:last_event_at]), ev.hooks[key(row)]),
      partial: t[:partial] == true
    }
  end

  # A subagent runs a call while it has not ended, as an agent row does while it is `working`.
  defp running(%{state: state, agent_id: agent}, tools)
       when state in [:open, :background] and is_binary(agent),
       do: open_call(tools[agent])

  defp running(_subagent, _tools), do: nil

  defp open_call(calls) when is_list(calls) do
    case Enum.find(calls, &(is_map(&1) and is_nil(&1[:ended_at]))) do
      nil -> nil
      call -> Map.take(call, [:name, :id, :started_at])
    end
  end

  defp open_call(_), do: nil

  # Each agent's newest `Intake` row, by `{account, session_id}`.
  defp hooks(entries) do
    for %{row: r} <- entries,
        is_binary(r[:session_id]),
        is_integer(r[:written_at]),
        reduce: %{} do
      acc -> Map.update(acc, key(r), r.written_at, &max(&1, r.written_at))
    end
  end

  # Each session's `Stop` rows, by `{account, session_id}`.
  defp stops(entries) do
    for %{row: %{event: "Stop"} = r} <- entries, is_binary(r[:session_id]), reduce: %{} do
      acc -> Map.update(acc, key(r), [r], &[r | &1])
    end
  end

  defp background(row, state, ev) do
    shown =
      cond do
        state in ["ended", "gone"] -> Background.none()
        state == "starting" -> {:unknown, :starting}
        state == "dialog" -> {:unknown, :dialog}
        Agents.headless?(row) -> Background.headless(own_stream(row, ev))
        true -> Background.interactive(file(row, ev), ev.stops[key(row)] || [])
      end

    case Map.fetch(ev.groups, {row.host, row.name}) do
      {:ok, answer} -> Background.groups(shown, answer)
      :error -> shown
    end
  end

  # An atom is over every integer, so with no `now` no side question counts.
  defp file(row, ev) do
    file = ev.files[Join.process({row[:host], row[:account]}, row)]
    Turn.behind(ev.full[{row[:host], row[:name]}] || row, file, ev.now)
  end

  # One that can't be read has a new fold's fields, which say nothing of its session (F-978).
  defp own_stream(row, ev) do
    case ev.streams[Join.stream(row[:session_id])] do
      %{unreadable: true} -> nil
      stream -> stream
    end
  end

  defp row_unreadable?(row, ev) do
    Agents.headless?(row) and
      match?(%{unreadable: true}, ev.streams[Join.stream(row[:session_id])])
  end

  defp newer(nil, b), do: b
  defp newer(a, nil), do: a
  defp newer(a, b), do: max(a, b)

  defp int(n) when is_integer(n), do: n
  defp int(_), do: nil

  @doc """
  The recent tool calls of `agent` in `view`, newest first, each `%{id, name, started_at,
  ended_at, ms, duration_ms}` (`ended_at` and `ms` nil while it runs): `ms` is the call's result
  less its call in the transcript, so calls sent in one batch each show the batch's wait, and
  `duration_ms` is the call's own time, as Claude Code's `PostToolUse` or `PostToolUseFailure`
  hook reported it to `Intake` (`Intake.Event`), nil for a call with no such row. The two stay
  distinct: `ms` never stands in for `duration_ms`. An agent of the tree by name, or a
  subagent by its `agent_id`. Options: `limit:` (default 50; the transcript keeps at most 200
  per agent, `Transcripts.Fold`) and `host:` to choose among agents of one name on two hosts.
  An agent with no transcript read yet has none. `{:refused, {:not_read, :finished}}` for a
  subagent whose file was not read because it had finished before its first read (F-237),
  `{:refused, :unknown_agent}` for a name no agent or subagent has, `{:refused, :ambiguous}` for one on two hosts with no `host:`.

      iex> alias CodingAgentFramework.Tracker.Tree
      iex> m = %{id: 1, host: "h", name: "main", kind: "main", parent: nil, project: "app",
      ...>   account: "work", session_id: "s0", status: "running"}
      iex> call = %{id: "tu-1", name: "Bash", started_at: 1, ended_at: nil, ms: nil, duration_ms: nil}
      iex> t = %{account: "work", session_id: "s0", tools: [call], agent_tools: %{}}
      iex> view = %{{"h", "agents"} => %{agents: [%{key: 1, row: m}]},
      ...>   {"h", "work"} => %{transcripts: [%{key: 1, row: t}]}}
      iex> Tree.tool_calls(view, "main")
      {:ok, [call]}
      iex> Tree.tool_calls(view, "other")
      {:refused, :unknown_agent}
  """
  @spec tool_calls(map, String.t(), keyword) :: {:ok, [map]} | {:refused, term}
  def tool_calls(view, agent, opts \\ []) when is_map(view) do
    limit = Keyword.get(opts, :limit, 50)
    parts = Enum.filter(Map.values(view), &is_map/1)
    entries = fn kind -> for p <- parts, %{row: %{}} = e <- List.wrap(p[kind]), do: e.row end
    transcripts = for r <- entries.(:transcripts), k = key(r), into: %{}, do: {k, r}
    durations = durations(entries.(:events))

    named =
      for r <- entries.(:agents),
          agent?(r),
          r.name == agent,
          opts[:host] in [nil, r[:host]],
          do: r

    case named do
      [row] ->
        {:ok, take(transcripts[key(row)][:tools], limit, durations)}

      [_ | _] ->
        {:refused, :ambiguous}

      [] ->
        found =
          for t <- Map.values(transcripts),
              is_map(t[:agent_tools]),
              c = t.agent_tools[agent],
              do: c

        skipped =
          for t <- Map.values(transcripts),
              is_map(t[:files]),
              %{not_read: reason} when not is_nil(reason) <- [t.files[agent]],
              do: reason

        case {found, skipped} do
          {[calls | _], _} -> {:ok, take(calls, limit, durations)}
          {[], [reason | _]} -> {:refused, {:not_read, reason}}
          {[], []} -> {:refused, :unknown_agent}
        end
    end
  end

  defp take(calls, limit, durations) when is_list(calls) do
    calls
    |> Enum.filter(&is_map/1)
    |> Enum.take(limit)
    |> Enum.map(&Map.put(&1, :duration_ms, durations[&1[:id]]))
  end

  defp take(_, _, _), do: []

  # Each call's own time by its id. A row the view did not keep (`timed/1`) is decoded here.
  defp durations(rows),
    do: for(r <- rows, %{duration: {id, ms}} <- [had(r)], into: %{}, do: {id, ms})

  defp had(%{duration: _} = row), do: row
  defp had(row), do: timed(row)

  @doc """
  A row of `Intake` as the view keeps it (`Tracker.Fold.read/4`, F-935): a `PostToolUse` or
  `PostToolUseFailure` row gains `duration`, its call's `{tool_use_id, duration_ms}`, or nil for a
  body of another shape. So its body is decoded once. Any other row is kept as it is.

      iex> alias CodingAgentFramework.Tracker.Tree
      iex> Tree.timed(%{event: "PostToolUse", data: ~s({"tool_use_id":"tu1","duration_ms":40})}).duration
      {"tu1", 40}
      iex> Tree.timed(%{event: "PostToolUse", data: "not json"}).duration
      nil
  """
  @spec timed(term) :: term
  def timed(%{event: event} = row) when event in ["PostToolUse", "PostToolUseFailure"],
    do: Map.put(row, :duration, duration(row[:data]))

  def timed(row), do: row

  defp duration(data) when is_binary(data) do
    case JSON.decode(data) do
      {:ok, %{"tool_use_id" => id, "duration_ms" => ms}}
      when is_binary(id) and is_integer(ms) and ms >= 0 ->
        {:binary.copy(id), ms}

      _ ->
        nil
    end
  end

  defp duration(_), do: nil

  defp state(row, ev) do
    cond do
      Agents.ended?(row) ->
        {"ended", []}

      Agents.starting?(row) ->
        {"starting", []}

      Agents.headless?(row) ->
        stream(own_stream(row, ev))

      Agents.free?(row) ->
        {"gone", []}

      # No session file exists while a startup dialog is shown: the row is the evidence.
      Turn.interactive(row, [], false, ev.now) == :dialog ->
        {"dialog", dialog(row)}

      true ->
        {word(Turn.file_state(file(row, ev))), []}
    end
  end

  defp stream(stream) do
    case Turn.stream(stream) do
      :waiting -> {"waiting", held(stream)}
      turn -> {word(turn), []}
    end
  end

  defp held(stream) do
    requests = if is_map(stream[:requests]), do: stream.requests, else: %{}

    for {id, %{state: :held} = r} <- requests,
        do: %{request: id, tool: r[:tool_name], input: r[:input]}
  end

  defp dialog(row) do
    case Agents.dialog(row) do
      %{kind: kind, options: options} -> [%{dialog: kind, options: options}]
      _unreadable -> []
    end
  end

  # The view's words for a turn state: what a person reads, never what decides a write.
  defp word(:running), do: "working"
  # A turn ended with a background command still running (`shell`): still at work, as before
  # F-406 split the reading for `Mailbox`.
  defp word(:background), do: "working"
  defp word(:waiting), do: "waiting"
  defp word(:gone), do: "gone"
  defp word(:unread), do: "unread"
  defp word(:logged_out), do: "logged_out"
  defp word(_ended_idle_or_ending), do: "idle"

  # Why the agent's last start lost its login (F-589), on an ended row too: a headless row's
  # from its stream's last result, an interactive one's from its look's record of the line.
  defp lost_login(row, ev) do
    if Agents.headless?(row),
      do: Turn.lost_login(own_stream(row, ev)),
      else: Agents.lost_login(row)
  end

  defp retrying(row, state, ev) do
    with true <- state not in ["ended", "gone", "starting"] and Agents.headless?(row),
         %{retrying: %{} = retry} <- own_stream(row, ev) do
      retry
    else
      _ -> nil
    end
  end

  defp compacting(_row, state, _ev) when state in ["ended", "gone", "starting"], do: nil
  defp compacting(row, _state, ev), do: Compaction.of(row, own_stream(row, ev))

  defp start_errors(row, ev) do
    with true <- Agents.headless?(row),
         %{start_errors: errors} when is_list(errors) <- own_stream(row, ev) do
      errors
    else
      _ -> []
    end
  end

  defp log_cuts(row, ev) do
    with true <- Agents.headless?(row),
         %{cuts: %{count: n} = cuts} when n > 0 <- own_stream(row, ev) do
      cuts
    else
      _ -> nil
    end
  end

  defp subagents(%{subagents: %{} = agents} = t) do
    tools = if is_map(t[:agent_tools]), do: t.agent_tools, else: %{}
    files = if is_map(t[:files]), do: t.files, else: %{}

    for(%{} = a <- Map.values(agents), do: a)
    |> Enum.sort_by(&{to_string(&1[:started_at]), to_string(&1[:tool_use_id])})
    |> Enum.map(fn a ->
      file = if is_map(files[a[:agent_id]]), do: files[a[:agent_id]], else: %{}

      Map.merge(Map.take(a, @subagent), %{
        ended_at: ms(a[:ended_at]),
        tool: running(a, tools),
        not_read: file[:not_read],
        partial: file[:partial] == true
      })
    end)
  end

  defp subagents(_), do: []
end
