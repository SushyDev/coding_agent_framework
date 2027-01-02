defmodule CodingAgentFramework.Stream.Fold do
  @moduledoc """
  The pure fold of one headless delegate: its event log read from an offset, and the rows of
  what the framework wrote to it. `model/tla/Stream.tla` models it; each function names the spec
  action it does.

  `take/2` reads whole lines only: a last line without its newline is still being written and
  waits for the next read. Each event writes what `Stream.tla`'s `Handle` says: a replay
  delivers its message, a `result` ends the turn, a `can_use_tool` request is held, an answer's
  replay answers it, a cancel cancels it. It also keeps the session id of `system`/`init` and the
  latest `rate_limit_event`, and the last `result` with its text and its `api_error`:
  `"usage_limit_reached"` for a turn that ended at a usage limit (F-181's measure: `is_error`
  true, `api_error_status` 429), the agent's evidence of a limited turn. Each result is also kept on the
  messages it names (`messages[uuid].result`), so a later one, such as a turn the delegate starts
  by itself, never replaces it. A result that names none of the framework's messages ends such a
  turn of the delegate's own (a background command of its own woke it, F-155): it is kept in
  `own`, in order, with its uuid, for `Delegates` to tell the parent once per turn; one with no
  uuid is counted as a problem. It keeps the delegate's own background commands (`tasks`, by
  task id): a `system` event `task_started` adds one and `task_notification` (its end, however
  it ended) removes it, so the turn is not idle while one runs (F-171). It keeps Claude Code's
  own list of them too, the last `background_tasks_changed` (`background`: its task ids and how
  many such events came), which `StuckBackgrounds` reads. A turn's `result` comes while its
  background command runs; the command's end then starts a turn of Claude Code's own, which
  begins with a new `system`/`init` (measured on 2.1.322, F-184): an init while the turn reads
  ended clears `idle` until that turn's result, so nothing is written into it. The command's
  end and that init are two events, and a read can fall between them (F-196's new-6), so a
  command's end while the turn reads ended clears `idle` already: the fold is `waking`, stamped
  with the read's time (`stamp/2`), until the init comes or a result ends the turn. A release
  that starts no turn at the end would leave it waking for ever, so `Stream` ends it past its
  bound (`unwake/3`), reads the turn ended and counts it in `unwoken`.

  A message whose turn's result came with a command of that turn still open has a chain (F-943,
  `Delegate.tla`'s OpenNow): that turn, then each turn of the delegate's own, until one ends with
  no command of the chain open. The message keeps it in `chain`, which `chain/2` reads.

  A request to the API that failed and is tried again writes a `system`/`api_retry` line per try
  (F-893). The fold keeps the newest in `retrying`: `since`, the time of the read that saw the
  first of them (`stamp/2`), `attempt`, `max` (the bound), `error` (the error's kind, such as
  `"overloaded"`) and `status` (the HTTP status, nil when no answer came). It ends with the next
  line of the turn's own (an assistant line or a tool's result), the turn's `result`, a new `init`
  or the exit. A subagent's line does not end it. It is the last thing seen, not proof that the
  session still retries: a try that worked writes no line before its answer's first one. A retry
  is no progress, so `progress/1` leaves its lines out.

  A compaction of the session writes a `system`/`status` line of `compacting` as it starts and
  every 30 s (F-884, `model/tla/Compaction.tla`). The fold keeps it in `compacting`: `state`
  (`:running`, or `:unknown` with its `why`) and `since`, the first line's own `written_at` in
  wall-clock ms, or the time of the read that saw it (`stamp/2`) on a release that writes none.
  A `status: null` line with a `compact_result` ends it, whatever the result, and so do
  `compact_boundary`, a `result`, a new `init`, the exit and a resume. A `status: null` line with
  no result says something else, such as a change of the permission mode. `compaction_unknown/2`
  and `compaction_read/1` are what a failed and a good read make of one.

  Each `system`/`init` says which MCP servers and plugins failed to load. The fold keeps them in
  `start_errors` (`start_errors/1`): the newest init's, also once the process is gone, and none
  after a resume before its own init.

  `start_hook` says whether the process's `SessionStart` hook wrote a `system`/`hook_started` line
  before its first init: true or false from that init on, and nil while it is not known. A fold
  an older build stored after its init stays nil. A later line does not count, since a compaction
  runs those hooks again. `first_init` is what that init says of the process: `release`, its
  Claude Code version, and `servers`, the name of every MCP server it lists, whatever its status,
  or names in an error. It is nil when `start_hook` is, by an older build's fold too.
  `other_account` is whether the process, before its init, said that another account began the
  conversation (`other_account?/1`). The fold is
  total: a line that is not a JSON object is counted as a problem.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = Fold.mark(Fold.new(), {:message, "u1", "hi"}, ~s({"x":1}\\n), 0)
      iex> fold = Fold.take(fold, ~s({"type":"user","isReplay":true,"uuid":"u1"}\\n{"type":"res))
      iex> {fold.offset, fold.messages["u1"].state, fold.idle}
      {44, :delivered, false}
  """

  alias CodingAgentFramework.Stream.Interrupt

  @type compacting :: %{
          state: :running | :unknown,
          since: integer | nil,
          why: String.t() | nil
        }

  @type t :: %{
          offset: non_neg_integer,
          session_id: String.t() | nil,
          idle: boolean,
          live_seen: boolean,
          gone: boolean,
          resumes: non_neg_integer,
          marks: boolean,
          ending: boolean,
          messages: %{String.t() => map},
          requests: %{String.t() => map},
          lines: %{String.t() => map},
          last_result: map | nil,
          error: String.t() | nil,
          own: [map],
          tasks: %{String.t() => map},
          started: [String.t()],
          background: %{tasks: [String.t()], changes: non_neg_integer},
          waking: %{at: integer | nil} | nil,
          began: integer | :unstamped | nil,
          unwoken: non_neg_integer,
          retrying: map | nil,
          retry_bytes: non_neg_integer,
          cuts: %{count: non_neg_integer, offset: non_neg_integer | nil, open: boolean},
          interrupt: Interrupt.t() | nil,
          compacting: compacting | nil,
          start_errors: [%{kind: String.t(), name: String.t(), reason: String.t()}],
          start_hook: boolean | nil,
          first_init: %{release: String.t() | nil, servers: [String.t()]} | nil,
          rate_limit: map | nil,
          events: non_neg_integer,
          other_account: boolean,
          problems: non_neg_integer
        }

  @doc "A delegate nothing was read from or written to. Its turn has ended (`Init`: idle)."
  @spec new() :: t
  def new do
    %{
      offset: 0,
      session_id: nil,
      idle: true,
      live_seen: false,
      gone: false,
      resumes: 0,
      marks: false,
      ending: false,
      messages: %{},
      requests: %{},
      lines: %{},
      last_result: nil,
      error: nil,
      own: [],
      tasks: %{},
      started: [],
      background: %{tasks: [], changes: 0},
      waking: nil,
      began: nil,
      unwoken: 0,
      retrying: nil,
      retry_bytes: 0,
      cuts: %{count: 0, offset: nil, open: false},
      interrupt: nil,
      compacting: nil,
      start_errors: [],
      start_hook: nil,
      first_init: nil,
      other_account: false,
      rate_limit: nil,
      events: 0,
      problems: 0
    }
  end

  @doc """
  `Read`: folds the whole lines of `bytes`, the log read from `offset`, and moves the offset past
  them. The caller saves the fold, offset and all, in one transaction.
  """
  @spec take(t, binary) :: t
  def take(fold, bytes) do
    case :binary.matches(bytes, "\n") do
      [] ->
        fold

      matches ->
        {at, 1} = List.last(matches)
        whole = binary_part(bytes, 0, at + 1)

        whole
        |> String.split("\n", trim: true)
        |> Enum.reduce(%{fold | offset: fold.offset + at + 1}, &line/2)
    end
  end

  # What a process says before its init, once it is gone, is why it stopped (F-1066).
  defp line(text, %{session_id: nil, other_account: false} = fold) do
    if other_account?(text),
      do: read_line(text, %{fold | other_account: true}),
      else: read_line(text, fold)
  end

  defp line(text, fold), do: read_line(text, fold)

  defp read_line(text, fold) do
    case JSON.decode(text) do
      {:ok, %{"type" => "system", "subtype" => "api_retry"} = event} ->
        bytes = fold.retry_bytes + byte_size(text) + 1
        event(%{fold | events: fold.events + 1, retry_bytes: bytes}, event)

      {:ok, %{} = event} ->
        event(%{fold | events: fold.events + 1}, event)

      _ ->
        %{fold | problems: fold.problems + 1}
    end
  end

  @doc """
  Whether `text` has the words with which `claude -p` stops before it goes on with a conversation
  that another account began (Claude Code 2.1.341, F-1066).

      iex> CodingAgentFramework.Stream.Fold.other_account?("This session was started with x")
      true
  """
  @spec other_account?(binary) :: boolean
  def other_account?(text), do: :binary.match(text, "This session was started with") != :nomatch

  @doc "`Handle`: what one event writes."
  @spec event(t, map) :: t
  # A later init while the turn reads ended begins a turn of Claude Code's own: a background
  # command's end woke it (measured on 2.1.322, F-184). Its result ends it, as any turn's. The
  # init a command's end waits for (`waking`) begins that turn too.
  def event(fold, %{"type" => "system", "subtype" => "init", "session_id" => id} = e)
      when is_binary(id) do
    fold = %{fold | retrying: nil, compacting: nil, start_errors: start_errors(e)}
    fold = Map.put(fold, :began, :unstamped)
    # Only the process's first init settles it; `again/1` cleared the session's id.
    fold =
      if fold.session_id,
        do: fold,
        else: %{fold | start_hook: fold.start_hook == true, first_init: first_init(e)}

    if fold.session_id != nil and fold.idle and not fold.gone,
      do: %{fold | session_id: id, idle: false, waking: nil},
      else: %{fold | session_id: id, waking: nil}
  end

  def event(
        %{session_id: nil} = fold,
        %{"type" => "system", "subtype" => "hook_started", "hook_event" => "SessionStart"}
      ),
      do: %{fold | start_hook: true}

  # `Watchdog.tla`'s Retry (F-893). Only the error's kind is kept, never its text.
  def event(fold, %{"type" => "system", "subtype" => "api_retry"} = e) do
    retry = %{
      since: fold.retrying && fold.retrying.since,
      attempt: int(e["attempt"]),
      max: int(e["max_retries"]),
      error: word(e["error"]),
      status: int(e["error_status"])
    }

    %{fold | retrying: retry}
  end

  # A compaction of the session's own (F-884). A subagent's line, which carries its call's
  # `parent_tool_use_id`, is none.
  def event(fold, %{"type" => "system", "subtype" => subtype, "parent_tool_use_id" => id})
      when subtype in ["status", "compact_boundary"] and id != nil,
      do: fold

  def event(fold, %{"type" => "system", "subtype" => "status", "status" => "compacting"} = e) do
    since = (fold.compacting && fold.compacting.since) || ms(e["written_at"])
    %{fold | compacting: %{state: :running, since: since, why: nil}}
  end

  def event(fold, %{"type" => "system", "subtype" => "status", "compact_result" => result} = e)
      when is_binary(result),
      do: if(e["status"] == nil, do: %{fold | compacting: nil}, else: fold)

  def event(fold, %{"type" => "system", "subtype" => "compact_boundary"}),
    do: %{fold | compacting: nil}

  # Claude Code's own list of its background tasks, as it last said it, and how many times.
  def event(fold, %{"type" => "system", "subtype" => "background_tasks_changed", "tasks" => t})
      when is_list(t) do
    ids = for %{"task_id" => id} <- t, is_binary(id), do: id
    changes = get_in(fold, [:background, :changes]) || 0
    Map.put(fold, :background, %{tasks: ids, changes: changes + 1})
  end

  # A background command of the delegate's own starts, and ends whatever its status.
  def event(fold, %{"type" => "system", "subtype" => "task_started", "task_id" => id} = e)
      when is_binary(id) do
    named = if is_binary(e["description"]), do: %{name: e["description"]}, else: %{}
    task = Map.put(named, :state, :running)
    fold = %{fold | tasks: Map.put(Map.get(fold, :tasks, %{}), id, task)}
    Map.update(fold, :started, [id], &[id | &1])
  end

  # Remedies.tla's CommandEnds: an end while the turn reads ended begins a turn of Claude
  # Code's own, whose init comes later; until then the fold reads it coming, not ended.
  def event(fold, %{"type" => "system", "subtype" => "task_notification", "task_id" => id} = e)
      when is_binary(id) do
    fold = if e["status"] == "stopped", do: Interrupt.stopped(fold, id), else: fold
    fold = %{fold | tasks: Map.delete(Map.get(fold, :tasks, %{}), id)}
    fold = in_chains(fold, &%{&1 | work: Map.delete(&1.work, id)})

    if fold.session_id != nil and fold.idle and not fold.gone,
      do: %{fold | idle: false, waking: %{at: nil}},
      else: fold
  end

  # One that was passed over and turns up after all is delivered (`PassedOver.tla`, TurnsUp).
  def event(fold, %{"type" => "user", "isReplay" => true, "uuid" => uuid}) do
    fold
    |> settle(:messages, uuid, :writing, :delivered)
    |> settle(:messages, uuid, :passed, :delivered)
  end

  # A tool's result in the turn's own thread: the turn goes on, so no request is being retried.
  def event(fold, %{"type" => "user"} = e) do
    if e["isReplay"] == true or e["parent_tool_use_id"] != nil,
      do: fold,
      else: Interrupt.line(%{fold | retrying: nil}, e)
  end

  def event(fold, %{"type" => "result"} = e) do
    fold = Interrupt.ended(fold)
    uuids = Map.get(e, "user_message_uuids", [])
    # `text` is the turn's last message, a finished delegate's report (`Delegates`).
    text = if is_binary(e["result"]), do: e["result"]
    result = %{subtype: e["subtype"], is_error: e["is_error"], user_message_uuids: uuids}
    result = Map.merge(result, %{text: text, api_error: e["api_error"], error: fold.error})
    # F-938: known only once a read stamped it before the read of this result.
    result = Map.put(result, :began, if(is_integer(fold[:began]), do: fold.began))
    fold = Map.put(fold, :began, nil)
    messages = Enum.reduce(uuids, fold.messages, &keep(&2, &1, result))
    # A turn no message began is known by its own uuid.
    named? = Enum.any?(uuids, &Map.has_key?(messages, &1))
    turn = if named? or not is_binary(e["uuid"]), do: %{}, else: %{uuid: e["uuid"]}
    # A hook's message first, so that work its turn leaves open begins a chain of it too (F-975).
    messages =
      messages |> hooked(Map.merge(result, turn)) |> chained(fold, uuids, e["uuid"], result)

    fold = Map.put(fold, :started, [])
    fold = %{fold | idle: true, waking: nil, last_result: result, error: nil, messages: messages}
    fold = %{fold | retrying: nil, compacting: nil}

    # The turn stays in `own` too: a message that is taken out again leaves it there.
    if named?, do: fold, else: own(fold, e["uuid"], result)
  end

  def event(fold, %{"type" => "control_request", "request_id" => id, "request" => r})
      when is_binary(id) and is_map(r) do
    if r["subtype"] == "can_use_tool" and not Map.has_key?(fold.requests, id) do
      held = %{state: :held, tool_name: r["tool_name"], tool_use_id: r["tool_use_id"]}
      %{fold | requests: Map.put(fold.requests, id, Map.put(held, :input, r["input"]))}
    else
      fold
    end
  end

  def event(fold, %{"type" => "control_cancel_request", "request_id" => id}) do
    # An answer that has not gone in by then never does (`Stream.tla`'s AnswerClaimed).
    %{fold | lines: Map.delete(fold.lines, id)}
    |> settle(:requests, id, :held, :canceled)
    |> settle(:requests, id, :answering, :canceled)
  end

  # The replay of an answer that settled a pending request (F-31: `--replay-user-messages`
  # passes it on). Measured on 2.1.322 (F-221): the answer comes back as written, with no
  # `isReplay`, so any `control_response` on its stdout settles it.
  def event(fold, %{"type" => "control_response", "response" => r})
      when is_map(r) do
    fold
    |> settle(:requests, r["request_id"], :answering, :answered)
    |> Interrupt.answered(r["request_id"])
  end

  def event(fold, %{"type" => "rate_limit_event", "rate_limit_info" => info}) when is_map(info),
    do: %{fold | rate_limit: info}

  # The `error` of the turn's last assistant line, which its `result` takes (F-857): a lost
  # login's line carries `"authentication_failed"`, and the result's text alone does not say it.
  # A subagent's line carries its call's `parent_tool_use_id`: it is no line of the turn's own,
  # so it neither sets nor clears the turn's error.
  def event(fold, %{"type" => "assistant", "parent_tool_use_id" => id}) when id != nil, do: fold

  def event(fold, %{"type" => "assistant"} = e),
    do: %{fold | retrying: nil, error: if(is_binary(e["error"]), do: e["error"])}

  def event(fold, _event), do: fold

  defp int(n) when is_integer(n), do: n
  defp int(_), do: nil

  # An ISO time as wall-clock ms.
  defp ms(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> DateTime.to_unix(at, :millisecond)
      _ -> nil
    end
  end

  defp ms(_), do: nil

  # One of Claude Code's own category names. Anything else could be free text, which may quote
  # what must not be kept, so it reads `"unknown"`, a category of theirs too.
  defp word(text) when is_binary(text),
    do: if(text =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/, do: text, else: "unknown")

  defp word(_), do: "unknown"

  # The statuses of 2.1.322 that are no failure: `cached` and `pending` still connect, and a
  # person turned a `disabled` server off. `failed`, `needs-auth` and any new word are kept.
  @no_failure ~w(connected cached pending disabled)

  @doc """
  The MCP servers and plugins an `init` event says failed to load (F-893), each its `kind`
  (`"mcp"` or `"plugin"`), `name` and `reason`: the error's `type` for a plugin (`plugin_errors`)
  and for a server whose config was skipped (`mcp_server_errors`), else the server's status
  (`mcp_servers`). An error's `message` and `path` are never kept, as they may quote a URL or a
  header. A name or reason that is not one of a plain name's characters reads `"unknown"`. Pure.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> Fold.start_errors(%{
      ...>   "mcp_servers" => [%{"name" => "a", "status" => "connected"},
      ...>                     %{"name" => "b", "status" => "needs-auth"}],
      ...>   "mcp_server_errors" => [%{"name" => "c", "type" => "url_missing_type",
      ...>                             "message" => "https://host/?key=1"}]})
      [%{kind: "mcp", name: "c", reason: "url_missing_type"},
       %{kind: "mcp", name: "b", reason: "needs-auth"}]
  """
  @spec start_errors(map) :: [%{kind: String.t(), name: String.t(), reason: String.t()}]
  def start_errors(init) do
    skipped = for e <- maps(init["mcp_server_errors"]), do: failed("mcp", e["name"], e["type"])

    servers =
      for s <- maps(init["mcp_servers"]),
          s["status"] not in @no_failure,
          do: failed("mcp", s["name"], s["status"])

    plugins = for e <- maps(init["plugin_errors"]), do: failed("plugin", e["plugin"], e["type"])
    skipped ++ servers ++ plugins
  end

  defp first_init(init) do
    listed = maps(init["mcp_servers"]) ++ maps(init["mcp_server_errors"])
    release = init["claude_code_version"]
    plain? = is_binary(release) and release =~ ~r/\A[A-Za-z0-9.+-]{1,64}\z/
    names = listed |> Enum.map(&name(&1["name"])) |> Enum.uniq()
    %{release: if(plain?, do: release), servers: names}
  end

  defp maps(list) when is_list(list), do: Enum.filter(list, &is_map/1)
  defp maps(_), do: []

  defp failed(kind, name, reason), do: %{kind: kind, name: name(name), reason: word(reason)}

  # A server's or a plugin's name, such as `claude.ai Mail`, `lint@tools` or `inline[0]`. No
  # `/`, so neither a URL nor a path passes.
  defp name(text) when is_binary(text),
    do: if(text =~ ~r/\A[A-Za-z0-9_.@:\[\] -]{1,128}\z/, do: text, else: "unknown")

  defp name(_), do: "unknown"

  # `HostNow.tla`'s Given: Claude Code does not name a message that a hook brought, so the next
  # result is its.
  defp hooked(messages, result) do
    Map.new(messages, fn
      {uuid, %{hook: true, result: nil} = m} -> {uuid, %{m | result: result}}
      other -> other
    end)
  end

  # `Delegate.tla`'s OwnTurnEnds: the turn of its own, by its result's uuid.
  defp own(fold, uuid, result) when is_binary(uuid),
    do: %{fold | own: fold.own ++ [Map.put(result, :uuid, uuid)]}

  defp own(fold, _uuid, _result), do: %{fold | problems: fold.problems + 1}

  # The first result that names a message is its own; a later one never replaces it. One that
  # names a message passed over says that it went in after all.
  defp keep(messages, uuid, result) do
    case messages do
      %{^uuid => %{state: :passed} = m} ->
        %{messages | uuid => %{m | state: :delivered, result: result}}

      %{^uuid => %{result: nil} = m} ->
        %{messages | uuid => %{m | result: result}}

      _ ->
        messages
    end
  end

  # `Delegate.tla`'s OpenNow (F-943): what one result makes of each message's chain. A turn at a
  # usage limit or with its login lost said nothing of the work, so it moves none.
  defp chained(messages, fold, uuids, uuid, result) do
    fresh =
      for {id, task} <- Map.take(fold.tasks, fold[:started] || []),
          into: %{},
          do: {id, task[:name]}

    own? = not Enum.any?(uuids, &is_map_key(messages, &1))
    turn = %{own: own? && (uuid || true), work: fresh, reply: result(result), uuids: uuids}

    if limited?(result) or logged_out(result) != nil do
      messages
    else
      Map.new(messages, fn {u, m} ->
        {u, chain(m, fold.messages[u][:result], own? or u in uuids, turn)}
      end)
    end
  end

  defp chain(%{result: %{}} = m, nil, _in?, %{work: work, reply: reply}) when work != %{},
    do: Map.put(m, :chain, %{work: work, reply: reply, own: [], outside: nil, closed: false})

  defp chain(%{chain: %{closed: false} = c} = m, _had, true, turn) do
    c = %{c | work: Map.merge(c.work, turn.work), reply: said(turn.reply, c.reply)}

    c =
      cond do
        c.work == %{} -> %{c | closed: turn.own || true}
        is_binary(turn.own) -> %{c | own: c.own ++ [turn.own]}
        true -> c
      end

    %{m | chain: c}
  end

  # A turn another message began, in which the chain's last command ended, closes it.
  defp chain(%{chain: %{closed: false, work: work} = c} = m, _had, false, turn) when work == %{},
    do: %{m | chain: %{c | outside: outside(turn), closed: true}}

  defp chain(m, _had, _in?, _turn), do: m

  defp outside(%{reply: reply, uuids: uuids}),
    do: with(%{} = said <- said(reply, nil), do: Map.put(said, :uuids, uuids))

  defp said(%{text: ""}, before), do: before
  defp said(reply, _before), do: reply

  defp in_chains(fold, change) do
    messages =
      Map.new(fold.messages, fn
        {u, %{chain: %{closed: false} = c} = m} -> {u, %{m | chain: change.(c)}}
        other -> other
      end)

    %{fold | messages: messages}
  end

  @doc """
  The chain of message `uuid` (F-943), nil when its own result closed it: `work`, the names of its
  commands still open by task id (nil for one with none), `reply`, the last result of it that has
  a text, as `outcome/2` answers one, `own`, the uuids of the results it went on after, and
  `closed`: false, or the uuid of the turn of the delegate's own that closed it, or true.
  `outside` is the reply of a turn that another message began and that closed it, with `uuids`, the
  messages its result names (F-1070; not there in a fold an earlier build stored), else nil.

   iex> alias CodingAgentFramework.Stream.Fold
   iex> fold = Fold.mark(Fold.new(), {:message, "u1", "hi"}, "", 0)
   iex> fold = Fold.event(fold, %{"type" => "system", "subtype" => "task_started",
   ...>   "task_id" => "t1", "description" => "the tests"})
   iex> fold = Fold.take(fold, ~s({"type":"user","isReplay":true,"uuid":"u1"}\\n))
   iex> fold = Fold.event(fold, %{"type" => "result", "result" => "They run.",
   ...>   "user_message_uuids" => ["u1"]})
   iex> {Fold.chain(fold, "u1").work, Fold.chain(fold, "u1").closed}
   {%{"t1" => "the tests"}, false}
   iex> fold = Fold.event(fold, %{"type" => "system", "subtype" => "task_notification",
   ...>   "task_id" => "t1"})
   iex> fold = Fold.event(fold, %{"type" => "result", "result" => "They pass.", "uuid" => "r1"})
   iex> {Fold.chain(fold, "u1").reply.text, Fold.chain(fold, "u1").closed}
   {"They pass.", "r1"}
  """
  @spec chain(t | map, String.t()) :: map | nil
  def chain(fold, uuid), do: fold.messages[uuid][:chain]

  @doc """
  The other messages whose reply is that of message `uuid`'s own turn (F-950), as a hook brings one
  into a turn that another began: by the turn's result, never by its text. The turn of a message
  with a chain is the one that closed it. Nil when that turn is not known.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = Fold.mark(Fold.new(), {:message, "u1", "hi"}, "", 0)
      iex> fold = Fold.take(fold, ~s({"type":"user","isReplay":true,"uuid":"u1"}\\n))
      iex> {:ok, fold} = Fold.hook(fold, ["u2"], 1)
      iex> Fold.same_turn(fold, "u1")
      nil
      iex> fold = Fold.event(fold, %{"type" => "result", "result" => "Done.",
      ...>   "user_message_uuids" => ["u1"]})
      iex> {Fold.same_turn(fold, "u1"), Fold.same_turn(fold, "u2")}
      {["u2"], ["u1"]}
  """
  @spec same_turn(t | map, String.t()) :: [String.t()] | nil
  def same_turn(fold, uuid) do
    if turn = turn_of(fold.messages[uuid]),
      do: for({u, m} <- fold.messages, u != uuid, turn_of(m) == turn, do: u)
  end

  # A result that names messages names them once, so they stand for its turn.
  # A hook's message is answered by the turn it went into, whatever closed its chain (F-975).
  defp turn_of(%{hook: true, result: %{} = result}),
    do: result[:uuid] || result.user_message_uuids

  defp turn_of(%{chain: %{closed: closed}}), do: if(is_binary(closed), do: closed)
  defp turn_of(%{result: %{uuid: uuid}}), do: uuid
  defp turn_of(%{result: %{user_message_uuids: uuids}}), do: uuids
  defp turn_of(_message), do: nil

  defp settle(fold, table, key, from, to) do
    case Map.fetch(Map.fetch!(fold, table), key) do
      {:ok, %{state: ^from} = row} ->
        Map.put(fold, table, Map.put(fold[table], key, %{row | state: to}))

      _ ->
        fold
    end
  end

  @doc """
  Whether `line` may be marked now, and why not (`Mark`, `EndMarked`). A message needs no end
  marked, the turn ended (`idle`) and every other message delivered: one waiting for its replay
  refuses it as `:message_waiting`, one found undelivered as `{:undelivered, uuid}`, since that
  one goes again first, under its own uuid. One in a state only a later build knows refuses it as
  `{:message_state, uuid, state}`. One passed over (`pass_over/2`) refuses nothing. A
  uuid already used is refused unless its message was found undelivered. An answer needs its request held. An end needs the turn ended and no
  message under way or found undelivered; behind `Sessions`' check of the report, this is
  defense in depth.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = Fold.mark(Fold.new(), {:message, "u1", "hi"}, "", 0)
      iex> fold = Fold.exit_seen(fold, fn _ -> false end) |> Fold.again()
      iex> {Fold.check(fold, {:message, "u2", "x"}), Fold.check(fold, {:message, "u1", "hi"})}
      {{:refused, {:undelivered, "u1"}}, :ok}
  """
  @spec check(t, tuple) :: :ok | {:refused, term}
  def check(%{gone: true}, _line), do: {:refused, :gone}

  def check(fold, {:message, uuid, _}) do
    cond do
      fold.ending ->
        {:refused, :ending}

      Map.has_key?(fold.messages, uuid) and
          fold.messages[uuid].state not in [:undelivered, :passed] ->
        {:refused, :duplicate_uuid}

      not fold.idle ->
        {:refused, :turn_running}

      true ->
        others(fold, uuid)
    end
  end

  def check(fold, {:answer, id, _}) do
    case fold.requests[id] do
      %{state: :held} -> :ok
      nil -> {:refused, :no_request}
      %{state: state} -> {:refused, {:request, state}}
    end
  end

  # An end cuts a running turn and drops what has not gone in ("Headless delegates", "Ending").
  def check(fold, {:end_session, _}) do
    cond do
      fold.ending -> {:refused, :ending}
      not fold.idle -> {:refused, :turn_running}
      true -> others(fold, nil)
    end
  end

  def check(_fold, _line), do: :ok

  defp others(fold, uuid) do
    case Enum.find(fold.messages, fn {u, m} ->
           u != uuid and m.state not in [:delivered, :passed]
         end) do
      nil -> :ok
      {_, %{state: :writing}} -> {:refused, :message_waiting}
      {u, %{state: :undelivered}} -> {:refused, {:undelivered, u}}
      # A later build's state (F-978): no write goes past a message that may still be under way.
      {u, %{state: state}} -> {:refused, {:message_state, u, state}}
    end
  end

  @doc """
  `Mark` (and `AnswerAsked` for an answer, `EndMarked` for an end): the row says writing before
  anything is written, and the line waits as `:marked` until it is spooled and claimed. The
  write's check found the socket live, so the process is seen (`live_seen`). A message clears
  `idle`; an end marks `ending`, which refuses every later message.
  """
  @spec mark(t, tuple, binary, integer) :: t
  def mark(fold, term, line, at) do
    id = elem(term, 1)
    line = %{kind: elem(term, 0), line: line, phase: :marked}
    fold = %{fold | live_seen: true, lines: Map.put(fold.lines, id, line)}

    case term do
      {:message, uuid, _} ->
        # The run it is written to, which its spool file keeps after the run's exit (`spool/2`).
        message = if fold.marks, do: Map.put(message(at), :run, fold.resumes), else: message(at)
        %{fold | idle: false, messages: Map.put(fold.messages, uuid, message)}

      {:answer, id, _} ->
        settle(fold, :requests, id, :held, :answering)

      {:end_session, _} ->
        %{fold | ending: true}

      _ ->
        fold
    end
  end

  defp message(at), do: %{state: :writing, at: at, result: nil, exited: false}

  @doc """
  The messages `uuids` go into the turn that runs, by the answer to a tool call's hook
  (`HostNow.tla`, Folds). Each reads delivered, and the next `result` is its. The caller holds that
  hook, and `fold` was read to the log's end, so no result of an earlier turn is still to come.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = Fold.mark(Fold.new(), {:message, "u1", "hi"}, "", 0)
      iex> {:ok, fold} = Fold.hook(fold, ["u2"], 5)
      iex> fold = Fold.event(fold, %{"type" => "result", "result" => "ok", "user_message_uuids" => ["u1"]})
      iex> {:result, %{text: "ok"}} = Fold.outcome(fold, "u2")
      iex> {Fold.hook(fold, ["u3"], 6), Fold.outcome(Fold.unhook(fold, ["u2"]), "u2")}
      {{:refused, :no_turn}, :none}
  """
  @spec hook(t, [String.t()], integer) ::
          {:ok, t} | {:refused, :gone | :no_turn | :duplicate_uuid}
  def hook(%{gone: true}, _uuids, _at), do: {:refused, :gone}
  def hook(%{idle: true}, _uuids, _at), do: {:refused, :no_turn}

  def hook(fold, uuids, at) do
    if Enum.any?(uuids, &Map.has_key?(fold.messages, &1)) do
      {:refused, :duplicate_uuid}
    else
      new = Map.new(uuids, &{&1, Map.merge(message(at), %{state: :delivered, hook: true})})
      {:ok, %{fold | messages: Map.merge(fold.messages, new)}}
    end
  end

  @doc """
  Takes the messages `uuids` out again that `hook/3` put in: they did not go in, or nobody can say
  that they did (`HostNow.tla`, Forgets). A message that went in as a line stays.
  """
  @spec unhook(t, [String.t()]) :: t
  def unhook(fold, uuids) do
    kept = Map.reject(fold.messages, fn {uuid, m} -> uuid in uuids and m[:hook] == true end)
    %{fold | messages: kept}
  end

  @doc "A line moves to `:spooled`, or is dropped from `lines` once `:claimed`."
  @spec phase(t, String.t(), :spooled | :claimed) :: t
  def phase(fold, id, :claimed), do: %{fold | lines: Map.delete(fold.lines, id)}

  def phase(fold, id, :spooled),
    do: %{fold | lines: Map.update!(fold.lines, id, &%{&1 | phase: :spooled})}

  @doc """
  Message `uuid` was taken out of the spool before any claim (`StreamLink.tla`, TakesBack): its
  line is dropped and it reads undelivered. The turn still reads as running: only an end that
  waits for nothing takes a message back, and it ends the process.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = Fold.mark(Fold.new(), {:message, "u1", "hi"}, "", 0) |> Fold.taken_back("u1")
      iex> {fold.lines, Fold.outcome(fold, "u1"), fold.idle}
      {%{}, :undelivered, false}
  """
  @spec taken_back(t, String.t()) :: t
  def taken_back(fold, uuid) do
    %{fold | lines: Map.delete(fold.lines, uuid)}
    |> settle(:messages, uuid, :writing, :undelivered)
    |> Interrupt.back(uuid)
  end

  @doc """
  Message `uuid`, found undelivered, is passed over (`PassedOver.tla`, Word): the others no longer
  wait for it. It still reads undelivered, and may be marked again. Any other message stays as it
  is, so the word given twice says the same.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = Fold.mark(Fold.new(), {:message, "u1", "hi"}, "", 0)
      iex> fold = Fold.exit_seen(fold, fn _ -> false end) |> Fold.again() |> Fold.pass_over("u1")
      iex> {Fold.check(fold, {:message, "u2", "x"}), Fold.outcome(fold, "u1")}
      {:ok, :undelivered}
      iex> {Fold.passed?(fold, "u1"), Fold.pass_over(fold, "u1") == fold}
      {true, true}
  """
  @spec pass_over(t, String.t()) :: t
  def pass_over(fold, uuid), do: settle(fold, :messages, uuid, :undelivered, :passed)

  @doc "Whether message `uuid` was passed over, and nothing was read of it since."
  @spec passed?(t, String.t()) :: boolean
  def passed?(fold, uuid), do: match?(%{state: :passed}, fold.messages[uuid])

  @doc """
  `ExitSeen`: the delegate is gone and its log read to its end. Each message still writing is
  delivered when the transcript holds its uuid (`taken?`) and undelivered otherwise. A delivered
  message no result named is marked `exited`: its turn began and the process ended first
  (`Team.tla`'s `fold[i] = "exited"`). A held or answering request is lost; an unclaimed line is
  dropped.
  """
  @spec exit_seen(t, (String.t() -> boolean)) :: t
  def exit_seen(fold, taken?) do
    messages =
      Map.new(fold.messages, fn
        {u, %{state: :writing} = m} ->
          {u, cut(%{m | state: if(taken?.(u), do: :delivered, else: :undelivered)})}

        {u, m} ->
          {u, cut(m)}
      end)

    requests =
      Map.new(fold.requests, fn
        {id, %{state: s} = r} when s in [:held, :answering] -> {id, %{r | state: :lost}}
        other -> other
      end)

    # A background command is a child of the process, and ended with it.
    %{fold | gone: true, messages: messages, requests: requests, lines: %{}, tasks: %{}}
    |> Map.merge(%{waking: nil, retrying: nil, compacting: nil})
    |> no_background()
    |> Interrupt.exited()
  end

  defp no_background(fold),
    do: Map.update(fold, :background, %{tasks: [], changes: 0}, &%{&1 | tasks: []})

  defp cut(%{state: :delivered, result: nil} = m), do: %{m | exited: true}
  defp cut(m), do: m

  @doc """
  `FollowAgain`: the row is followed again for a resume. Its offset, messages and requests stay;
  the resumed process reads the next FIFO (`fifo/1`), is not yet seen, has no session id read
  yet and no end marked, and its turn has not begun: a process that exited during a turn ran no
  `result`, and the resumed one starts none of its own.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = Fold.again(%{Fold.new() | idle: false, gone: true})
      iex> {Fold.fifo(fold), fold.idle, fold.gone}
      {"in.1", true, false}
  """
  @spec again(t) :: t
  def again(fold) do
    %{
      fold
      | resumes: fold.resumes + 1,
        gone: false,
        live_seen: false,
        session_id: nil,
        idle: true,
        ending: false,
        tasks: %{}
    }
    |> Map.merge(%{waking: nil, retrying: nil, compacting: nil, start_errors: []})
    |> Map.merge(%{start_hook: nil, first_init: nil, other_account: false})
    |> no_background()
  end

  @doc """
  The log ended before the offset, or is another file: the offset's place in it is gone
  (`StreamCut.tla`). `cuts` counts such places and keeps the offset of the last one; it is `open`
  until the place stands again (`stands/1`) or a follow again sets a new one (`from_end/2`), so a
  place that every read finds gone is counted once.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = Fold.place_gone(%{Fold.new() | offset: 812})
      iex> {fold.cuts, Fold.place_gone(fold) == fold}
      {%{count: 1, offset: 812, open: true}, true}
  """
  @spec place_gone(t) :: t
  def place_gone(%{cuts: %{open: true}} = fold), do: fold

  def place_gone(%{cuts: %{count: n}} = fold),
    do: %{fold | cuts: %{count: n + 1, offset: fold.offset, open: true}}

  @doc "The offset's place stands: a file that was away is back. What was counted stays."
  @spec stands(t) :: t
  def stands(%{cuts: %{open: true}} = fold), do: put_in(fold.cuts.open, false)
  def stands(fold), do: fold

  @doc """
  `FollowsCut`: the resumed process appends to a log of `size` bytes, whose last line is whole.
  What is before that was read, or was written after the cut and can't be told from it, so
  nothing of it is read again.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = Fold.from_end(%{Fold.new() | offset: 812}, 40)
      iex> {fold.offset, fold.cuts}
      {40, %{count: 1, offset: 812, open: false}}
  """
  @spec from_end(t, non_neg_integer) :: t
  def from_end(fold, size), do: stands(%{place_gone(fold) | offset: size, retry_bytes: 0})

  @doc """
  `HeldTold`: `Sessions` held the process, so a later exit is this process's, whether or not a
  read saw it live. An exit already seen stays seen.
  """
  @spec held(t) :: t
  def held(%{gone: true} = fold), do: fold
  def held(fold), do: %{fold | live_seen: true}

  @doc "The name of the current process's FIFO in the delegate's directory: `in.<resumes>`."
  @spec fifo(t) :: String.t()
  def fifo(fold), do: "in.#{fold.resumes}"

  @doc """
  The follow of a process whose wrapper marks its FIFO once it has opened it. `marks` is false in the
  fold of a process that an earlier release started, whose claims find no mark.
  """
  @spec marks(t) :: t
  def marks(fold), do: %{fold | marks: true}

  @doc """
  The name of line `id`'s spool file: it carries the run of the process the line is for, so a claim
  still waiting for an earlier process never finds the line written again. A line of a process that
  leaves no mark (`marks/1`) has the earlier releases' name.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> old = Fold.mark(Fold.new(), {:message, "u1", "hi"}, "", 0)
      iex> new = old |> Fold.again() |> Fold.marks() |> Fold.mark({:message, "u2", "hi"}, "", 0)
      iex> {Fold.spool(new, "u1"), Fold.spool(new, "u2"), Fold.spool(new, "an-answer")}
      {"u1.json", "u2.1.json", "an-answer.1.json"}
  """
  @spec spool(t, String.t()) :: String.t()
  def spool(fold, id) do
    run =
      case fold.messages do
        %{^id => message} -> message[:run]
        _ -> if fold.marks, do: fold.resumes
      end

    if run, do: "#{id}.#{run}.json", else: "#{id}.json"
  end

  @doc """
  What became of the message written under `uuid`, as each reader of a message's outcome reads
  it (`Delegates`' brief, `Mailbox`'s messages and their replies): `:none` when it was never
  marked, its state (`:writing`, `:undelivered`, `:delivered`), `{:result, result}` once it is
  delivered and a `result` named it in `user_message_uuids`, or `:exited` once it was delivered
  and its process ended with no result naming it. `result` is the turn's last message as `text`
  (`""` when it had none), its `subtype` and `is_error`, and the `error` of the turn's last
  assistant line (F-857), nil when it had none. It is kept on the message, so a later
  result never replaces it.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = Fold.mark(Fold.new(), {:message, "u1", "hi"}, "", 0)
      iex> Fold.outcome(fold, "u1")
      :writing
      iex> fold = Fold.take(fold, ~s({"type":"user","isReplay":true,"uuid":"u1"}\\n))
      iex> Fold.outcome(fold, "u1")
      :delivered
      iex> fold = Fold.event(fold, %{"type" => "result", "result" => "ok",
      ...>   "subtype" => "success", "user_message_uuids" => ["u1"]})
      iex> fold = Fold.event(fold, %{"type" => "result", "result" => "a turn of its own"})
      iex> {Fold.outcome(fold, "u1"), Fold.outcome(fold, "u2")}
      {{:result, %{text: "ok", subtype: "success", is_error: nil, error: nil, began: nil}}, :none}
  """
  @spec outcome(t | map, String.t()) ::
          :none | :writing | :undelivered | :delivered | :exited | {:result, map}
  def outcome(fold, uuid) do
    case fold.messages[uuid] do
      nil -> :none
      %{state: :delivered, result: %{} = r} -> {:result, result(r)}
      %{state: :delivered, exited: true} -> :exited
      # Whoever reads any other state as delivered would be wrong about this one.
      %{state: :passed} -> :undelivered
      %{state: state} -> state
    end
  end

  @doc "Whether a result ended its turn at a usage limit (F-181)."
  @spec limited?(map | nil) :: boolean
  def limited?(%{api_error: "usage_limit_reached"}), do: true
  def limited?(_result), do: false

  # `began` is its turn's start, which tells the turn apart (F-1104).
  defp result(r) do
    kept = %{text: r[:text] || "", subtype: r[:subtype], is_error: r[:is_error]}
    Map.merge(kept, %{error: r[:error], began: r[:began]})
  end

  # The lines Claude Code ends a turn on when the account's login is lost, as the screen's
  # reading table holds them for 2.1.322: F-545's fixtures `login-expired` and `not-logged-in`,
  # a helper's line seen on 23 December (F-857), and F-571's revoked token.
  @logged_out %{
    "Login expired · Please run /login" => :expired,
    "Login reached its time limit · Please run /login" => :expired,
    "OAuth token revoked · Please run /login" => :expired,
    "Not logged in · Please run /login" => :logged_out
  }

  @doc """
  Reads a `result` (`outcome/2`'s, or a fold's `last_result`) as a lost login (F-570,
  `Login.tla`'s `Lose` for a headless delegate). The turn's last assistant line decides it, not
  the text: its `error` is `"authentication_failed"` (F-857; the field's place is F-181's
  measure, its value the hooks reference's). The reason is `lost_reason/1`'s of the result's
  text. Any other result reads nil, so a reply that quotes a line reads nil.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> lost = %{error: "authentication_failed", text: "Not logged in · Please run /login"}
      iex> Fold.logged_out(lost)
      :logged_out
      iex> Fold.logged_out(%{is_error: true, text: "Login expired · Please run /login"})
      nil
      iex> Fold.logged_out(nil)
      nil
  """
  @spec logged_out(map | nil) :: :expired | :logged_out | nil
  def logged_out(%{error: "authentication_failed"} = result),
    do: elem(lost_reason(result[:text]), 1)

  def logged_out(_result), do: nil

  @doc """
  The reason a lost login's text gives: `{:known, reason}` for a line the table holds, else
  `{:unknown, :expired}`, so a release's new line still marks the login, and its reader logs
  the text (F-857). Pure.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> Fold.lost_reason("Login reached its time limit · Please run /login")
      {:known, :expired}
      iex> Fold.lost_reason("Session ended · Please run /login")
      {:unknown, :expired}
  """
  @spec lost_reason(String.t() | nil) :: {:known | :unknown, :expired | :logged_out}
  def lost_reason(text) do
    case @logged_out[String.trim(text || "")] do
      nil -> {:unknown, :expired}
      reason -> {:known, reason}
    end
  end

  @doc """
  A message a fold of an earlier build stored has no `result` or `exited`. `Stream.Table` loads
  such a fold through this (F-63): each is filled, the result from the last one when it names
  the message, as that build's `outcome/2` read it.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> old = %{Fold.new() | messages: %{"u1" => %{state: :delivered}},
      ...>   last_result: %{text: "ok", user_message_uuids: ["u1"]}}
      iex> Fold.outcome(Fold.upgrade(old), "u1")
      {:result, %{text: "ok", subtype: nil, is_error: nil, error: nil, began: nil}}
  """
  @spec upgrade(t) :: t
  def upgrade(%{messages: messages, last_result: last} = fold) when is_map(messages) do
    named = if is_map(last) and is_list(last[:user_message_uuids]), do: last.user_message_uuids

    messages =
      Map.new(messages, fn
        {u, %{} = m} ->
          {u, Map.merge(%{result: if(u in (named || []), do: last), exited: false}, m)}

        other ->
          other
      end)

    %{fold | messages: messages}
    |> Map.put_new(:tasks, %{})
    |> Map.put_new(:started, [])
    |> Map.put_new(:background, %{tasks: [], changes: 0})
    |> Map.put_new(:waking, nil)
    |> Map.put_new(:began, nil)
    |> Map.put_new(:unwoken, 0)
    |> Map.put_new(:retrying, nil)
    |> Map.put_new(:retry_bytes, 0)
    |> Map.put_new(:compacting, nil)
    |> Map.put_new(:start_errors, [])
    |> Map.put_new(:start_hook, nil)
    |> Map.put_new(:first_init, nil)
    |> Map.put_new(:other_account, false)
  end

  def upgrade(fold), do: fold

  @doc """
  Stamps each request with no `held_at` with `at` (wall-clock ms), the time of the read that
  folded it: when `Prompts` shows it opened (F-189's new-2). Each background command with no
  `at` is stamped the same way: when the tree shows it running since (F-259). A request or
  command stamped before keeps its time, and so does a `waking` fold: the read that saw the
  command's end, a `retrying` fold's `since`: the read that saw the first try, and `began`: the
  read that saw the running turn's init, which that turn's result keeps (F-938). A
  `compacting` one's is stamped when its line had no time. Pure.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = %{Fold.new() | requests: %{"r1" => %{state: :held}},
      ...>   tasks: %{"b1" => %{state: :running}}}
      iex> fold = Fold.stamp(Fold.stamp(fold, 5), 9)
      iex> {fold.requests, fold.tasks}
      {%{"r1" => %{state: :held, held_at: 5}}, %{"b1" => %{state: :running, at: 5}}}
      iex> init = %{"type" => "system", "subtype" => "init", "session_id" => "s1"}
      iex> fold = Fold.new() |> Fold.event(init) |> Fold.stamp(5) |> Fold.stamp(9)
      iex> result = %{"type" => "result", "uuid" => "r1", "result" => "ok"}
      iex> [one, two] = fold |> Fold.event(result) |> Fold.event(result) |> Map.get(:own)
      iex> {one.began, two.began}
      {5, nil}
  """
  @spec stamp(t, integer) :: t
  def stamp(fold, at) do
    requests = Map.new(fold.requests, fn {id, r} -> {id, Map.put_new(r, :held_at, at)} end)
    tasks = Map.new(Map.get(fold, :tasks, %{}), fn {id, t} -> {id, Map.put_new(t, :at, at)} end)
    fold = Map.put(%{fold | requests: requests}, :tasks, tasks)

    fold =
      case fold do
        %{waking: %{at: nil}} -> %{fold | waking: %{at: at}}
        _ -> fold
      end

    fold = if fold[:began] == :unstamped, do: %{fold | began: at}, else: fold

    fold =
      case fold do
        %{retrying: %{since: nil} = retry} -> %{fold | retrying: %{retry | since: at}}
        _ -> fold
      end

    case fold do
      %{compacting: %{since: nil} = c} -> %{fold | compacting: %{c | since: at}}
      _ -> fold
    end
  end

  @doc """
  A running compaction whose session was not read (F-884; `Compaction.tla`'s Written of a failed
  read, and its Up): unknown, for `why` (`"unread"`, or `"restart"` at `Stream`'s start). Any
  other fold is unchanged. Pure.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> line = %{"type" => "system", "subtype" => "status", "status" => "compacting"}
      iex> fold = Fold.new() |> Fold.event(line) |> Fold.stamp(5) |> Fold.compaction_unknown("unread")
      iex> fold.compacting
      %{state: :unknown, since: 5, why: "unread"}
      iex> Fold.compaction_read(fold).compacting
      %{state: :running, since: 5, why: nil}
  """
  @spec compaction_unknown(t, String.t()) :: t
  def compaction_unknown(%{compacting: %{state: :running} = c} = fold, why),
    do: %{fold | compacting: %{c | state: :unknown, why: why}}

  def compaction_unknown(fold, _why), do: fold

  @doc """
  A read reached the log's end with the process alive: a compaction with no end read runs still.
  Any other fold is unchanged. Pure.
  """
  @spec compaction_read(t) :: t
  def compaction_read(%{compacting: %{state: :unknown} = c} = fold),
    do: %{fold | compacting: %{c | state: :running, why: nil}}

  def compaction_read(fold), do: fold

  @doc """
  How far the delegate got, as the stall watch measures it (`Watchdog.tla`'s `mark`, F-893): the
  offset less the `api_retry` lines read. Every other line moves it. The offset falls only when
  the log lost its end, so a delegate whose log did answers a word that has the count of `cuts`
  too: it is never a mark from before (F-974). A map with no `retry_bytes`, such as an
  interactive delegate's hook mark, answers its offset.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> retry = ~s({"type":"system","subtype":"api_retry","attempt":1,"max_retries":10}\\n)
      iex> fold = Fold.take(Fold.new(), retry)
      iex> {fold.offset, Fold.progress(fold), fold.retrying.attempt}
      {69, 0, 1}
      iex> Fold.progress(%{offset: 7})
      7
      iex> Fold.progress(Fold.from_end(fold, 40))
      "40/1"
  """
  @spec progress(map) :: integer | String.t() | nil
  def progress(%{offset: offset, retry_bytes: retries, cuts: %{count: n}}) when n > 0,
    do: "#{offset - retries}/#{n}"

  def progress(%{offset: offset, retry_bytes: retries}), do: offset - retries
  def progress(%{offset: offset}), do: offset

  @doc """
  `Unwake`: a fold `waking` since a read `bound` ms or more before `now` (wall-clock ms) with
  no init read reads the turn ended again, and counts it in `unwoken`: the release started no
  turn at the command's end. Any other fold is unchanged. Pure.

      iex> alias CodingAgentFramework.Stream.Fold
      iex> fold = %{Fold.new() | idle: false, waking: %{at: 1_000}}
      iex> Fold.unwake(fold, 30_999, 30_000) == fold
      true
      iex> fold = Fold.unwake(fold, 31_000, 30_000)
      iex> {fold.idle, fold.waking, fold.unwoken}
      {true, nil, 1}
  """
  @spec unwake(t, integer, non_neg_integer) :: t
  def unwake(%{waking: %{at: at}} = fold, now, bound) when is_integer(at) and now - at >= bound,
    do:
      %{fold | idle: true, waking: nil, unwoken: fold.unwoken + 1}
      |> in_chains(&%{&1 | closed: &1.work == %{}})

  def unwake(fold, _now, _bound), do: fold

  @doc "Messages still waiting for their replay: the ones the transcript settles at the exit."
  @spec writing(t) :: [String.t()]
  def writing(fold), do: for({u, %{state: :writing}} <- fold.messages, do: u)
end
