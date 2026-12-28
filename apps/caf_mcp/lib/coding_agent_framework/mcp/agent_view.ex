defmodule CodingAgentFramework.MCP.AgentView do
  @moduledoc """
  The tree as an agent reads it from the `agents` tool (F-436), apart from the panel's map
  (`CodingAgentFramework.Tracker.Tree`): pure, with the time it is read at given.

  An answer stays in the agent's context and is read again on every later turn, so this view
  keeps what an agent decides on and leaves out what only the panel draws. Each agent always
  has `name`, `kind`, `project`, `parent`, `account` and `state`: who it is, where it sits and
  what it does. The rest shows only when set:

  - `waits_on`, when it waits on something: what to answer, or tell a person to answer.
  - `dialog`, the startup dialog's prompt an agent in state `dialog` waits on (F-310).
  - `held`, when rows to it wait in `Mailbox` with none being typed (F-503b): `why`, what holds
    them (a usage limit and whose, a turn running, an unreadable screen, a move), and `since`,
    the age of the oldest. Past two minutes the short line's state says so too.
  - `retrying`, when a headless delegate's last API request failed and was tried again (F-893):
    the `error`'s kind, its HTTP `status` when one came, the `attempt`, its bound `max`, and
    `since` as an age. It is the last thing seen, not proof that it still retries.
  - `start_errors`, the MCP servers and plugins a headless delegate runs without, as its newest
    start said (F-893): each its `kind`, `name` and `reason`.
  - `log_cuts`, when a headless delegate's event log lost its end (F-974): how often (`count`),
    the `offset` it was read to last, and `open` while nothing of it can be read.
  - `row_unreadable`, true when what the framework stored of a headless delegate can't be read
    (F-978): nothing it does is read, and nothing is sent to it.
  - `session_name`, the name Claude Code shows for the session (F-427b), when it is not `name`:
    a title, a name Claude Code chose when a live session held the launch's, or a `/rename`.
  - `tool`, the call it runs now, as its name and age (`"Bash 3s"`): whether it is stuck.
  - `last`, the age of the last thing it did (`"4m"`): whether it is quiet.
  - `bg`, its background commands while there is one (`count`, and `since` as an age, `groups`
    when read), or the reason no source can know, unless the state already says it.
  - `bg_open` and `subagents_open`, what it waits on between its messages (F-443): each
    background command and subagent its transcript shows open, oldest first, with its `id`,
    its `summary` or `description`, `since` as an age, and `until`, the end its call names, as
    a time left (`"in 4m"`) or past (`"over 2m"`), when it names one.
  - `held_waits`, what the framework waits for in its place (F-888), oldest first: each its `id`
    (what `cancel_wait` takes), `on`, `note`, `since` as an age and `until` as a time left or past.
  - `partial: true` when its transcript's first read took only the file's end.
  - `move`, a move under way (F-690): its `phase`, `to`, `deadline` and the drain's `bound` as a
    time left or past, `waits_on`, each thing its drain waits on (a background command's `pid`,
    `command` and `for`, how long it has run; the `turn`; a `dialog`; rows `sending`; `call`s),
    and `escalated`, how long ago the move told the agent and the operator.
  - `subagents`, each with its set fields, its `tool` as `"Read 2s"`, and `ended`, the age of
    its end (`"40s"`) once it ended at a known time (the tree's `ended_at`).

  The tree's `stale` names only the sources unread or read more than a minute ago, each with its
  age, and at once a source owing rows a failed read left, as `"owes rows"` (the tree's
  `owing`, F-766): its states may be old until its next cue. `problems` shows only when a row
  had the wrong shape.

  Left out, each one call away: the transcript's path is in `look` (`path`); the panel's map,
  with the call's id, epoch times, each source's age and the background's source, is
  `agents(full: true)`.

  The `agents` tool answers this shape for one agent, with `detail: true` (`detail/3`). Its
  default answer is `page/3`: one short line per agent (`line/2`), filtered and paged (F-489).

      iex> alias CodingAgentFramework.MCP.AgentView
      iex> fix = %{name: "app-fix", kind: "delegate", project: "app", parent: "main",
      ...>   account: "work", state: "working", waits_on: [], transcript: "/t/s1.jsonl",
      ...>   subagents: [], tool: %{name: "Bash", id: "tu-1", started_at: 7_000},
      ...>   last_event_at: 9_000, partial: false,
      ...>   background: %{count: 0, since: nil, source: "stream", groups: nil}}
      iex> AgentView.tree(%{agents: [fix], sources: %{"stream:h" => 5}, problems: []}, 10_000)
      %{agents: [%{name: "app-fix", kind: "delegate", project: "app", parent: "main",
        account: "work", state: "working", tool: "Bash 3s", last: "1s"}]}
  """

  @always [:name, :kind, :project, :parent, :account, :state]
  @subagent [:agent_id, :type, :description, :state, :status, :tokens, :not_read]
  # A source the `Tracker` read more than this ago is named: it refreshes them on every read,
  # so an older one did not answer.
  @stale 60_000
  # A page of lines (F-489) holds at most this many bytes of JSON, and each value of a line at
  # most these many characters, so no name, tool or reason lengthens a page past the limit.
  @page_bytes 20_000
  # F-503b: a hold this old shows on the short line, so one about to go in makes no noise.
  @held_line 120_000
  @cut %{
    name: 64,
    kind: 64,
    state: 64,
    parent: 64,
    project: 64,
    account: 64,
    tool: 40,
    dialog: 60,
    retrying: 60,
    held: 120,
    host: 64
  }

  @doc "The tree `Tracker.agents/2` answered, as an agent reads it at `now` (ms)."
  @spec tree(map, integer) :: map
  def tree(%{agents: agents} = tree, now) when is_integer(now) do
    %{agents: Enum.map(agents, &agent(&1, now))}
    |> set(:stale, stale(tree, now))
    |> set(:problems, Map.get(tree, :problems, []))
  end

  @doc """
  One page of the tree as short lines (F-489), the `agents` tool's default answer: the agents
  `filter` keeps, in name order, after the name `after`, at most `limit` of them and as many
  as fit in 20,000 bytes of JSON, under Claude Code's tool-output limit.

  `filter` holds `name` (`{:exact, name}` or `{:prefix, text}`), `parent`, `project` and
  `state`, each nil to keep every agent, `limit`, `after`, and `all`. The answer has `agents`,
  one line each (`line/2`), then only when set: `next` when more agents are left (the name to
  pass as `after`) with `left`, how many are (F-587); `ended`, how many agents the filters
  keep that ended and are left out, unless `all` is true; and the tree's `stale` and
  `problems` as `tree/2` shows them. Name order keeps a page stable when
  the tree changes between calls: a page starts after a name, never at a position. A name is
  unique on a host, but two hosts' trees may share one, so a page never splits the agents of
  one name: it ends after the last of them.

      iex> alias CodingAgentFramework.MCP.AgentView
      iex> row = fn name -> %{name: name, kind: "delegate", project: "app", parent: "main",
      ...>   state: "idle"} end
      iex> tree = %{agents: [row.("app-b"), row.("lib-a"), row.("app-a")]}
      iex> filter = %{name: {:prefix, "app-"}, parent: nil, project: nil, state: nil,
      ...>   limit: 1, after: nil}
      iex> AgentView.page(tree, filter, 0)
      %{agents: ["app-a delegate idle parent=main project=app"], next: "app-a", left: 1}
      iex> AgentView.page(tree, %{filter | after: "app-a"}, 0)
      %{agents: ["app-b delegate idle parent=main project=app"]}
      iex> tree = %{agents: [row.("app-a"), %{row.("app-old") | state: "ended"}]}
      iex> AgentView.page(tree, %{filter | limit: 25}, 0)
      %{agents: ["app-a delegate idle parent=main project=app"], ended: 1}
  """
  @spec page(map, map, integer) :: map
  def page(%{agents: agents} = tree, filter, now) when is_integer(now) do
    kept = Enum.filter(agents, &keep?(&1, filter))

    {ended, kept} =
      if filter[:all], do: {[], kept}, else: Enum.split_with(kept, &(&1[:state] == "ended"))

    groups =
      kept
      |> Enum.sort_by(& &1.name)
      |> Enum.drop_while(&(filter.after != nil and &1.name <= filter.after))
      |> Enum.chunk_by(& &1.name)

    {lines, last, rest} = fill(groups, filter.limit, now, {[], 0, 0, nil})

    %{agents: lines}
    |> set(:next, if(rest != [], do: last))
    |> set(:left, count(Enum.concat(rest)))
    |> set(:ended, count(ended))
    |> set(:stale, stale(tree, now))
    |> set(:problems, Map.get(tree, :problems, []))
  end

  # Takes whole groups of one name while the page holds at most `limit` lines and `@page_bytes`
  # of JSON; the first group always, so a page is never empty while agents are left. It also
  # answers the groups after the page, so the page can say how many agents they hold.
  defp fill([], _limit, _now, {lines, _count, _bytes, last}),
    do: {Enum.reverse(lines), last, []}

  defp fill([group | rest], limit, now, {lines, count, bytes, last}) do
    added = Enum.map(group, &line(&1, now))
    size = Enum.sum(Enum.map(added, &(byte_size(JSON.encode!(&1)) + 1)))

    if lines == [] or (count + length(added) <= limit and bytes + size <= @page_bytes) do
      fill(
        rest,
        limit,
        now,
        {Enum.reverse(added, lines), count + length(added), bytes + size, hd(group).name}
      )
    else
      {Enum.reverse(lines), last, [group | rest]}
    end
  end

  # A count of none is left out of the page, as every unset field is.
  defp count([]), do: nil
  defp count(agents), do: length(agents)

  defp keep?(a, filter) do
    name?(a.name, filter.name) and
      Enum.all?([:parent, :project, :state], fn key ->
        filter[key] == nil or a[key] == filter[key]
      end)
  end

  defp name?(_name, nil), do: true
  defp name?(name, {:exact, wanted}), do: name == wanted
  defp name?(name, {:prefix, text}), do: String.starts_with?(name, text)

  @doc """
  One agent as one line: its name, kind and state, then `parent=`, `project=` and
  `account=` (F-587), then only what is set and short: `waits_on=` the count of what it waits
  on, `held_waits=` the count of waits the framework holds for it (F-888), `dialog=` the
  startup dialog's id, `retrying=` its last API request's error,
  `start_errors=` the count of servers and plugins that failed to load, `log_cuts=` how often its
  event log lost its end, with `open` while it can't be read, `row_unreadable=true` when what is
  stored of it can't be read, `tool=` the call it runs with its age, and `last=` the age of its
  last act. Lists and paths are in `detail: true`
  (F-489). A name, kind, state, parent, project or account longer than 64 characters, a tool
  longer than 40 and a dialog longer than 60 are cut and end in `…`.

      iex> CodingAgentFramework.MCP.AgentView.line(%{name: "app-fix", kind: "delegate",
      ...>   state: "working", parent: "main", project: "app", account: "work",
      ...>   tool: %{name: "Bash", started_at: 7_000}, last_event_at: 9_000}, 10_000)
      "app-fix delegate working parent=main project=app account=work tool=Bash(3s) last=1s"
  """
  @spec line(map, integer) :: String.t()
  def line(a, now) do
    tool =
      case a[:tool] do
        %{name: name} = call ->
          name <> if(age = ago(call[:started_at], now), do: "(#{age})", else: "")

        _none ->
          nil
      end

    [
      cut(a.name, :name),
      cut(a[:kind], :kind),
      held_state(cut(a[:state], :state), a[:held], now),
      flag("parent", cut(a[:parent], :parent)),
      flag("project", cut(a[:project], :project)),
      flag("account", cut(a[:account], :account)),
      flag("waits_on", if(List.wrap(a[:waits_on]) != [], do: length(List.wrap(a[:waits_on])))),
      flag("held_waits", if(List.wrap(a[:held_waits]) != [], do: length(a.held_waits))),
      flag("dialog", cut(dialog(a[:dialog]), :dialog)),
      flag("retrying", cut(retry_word(a[:retrying], now), :retrying)),
      flag("start_errors", if(List.wrap(a[:start_errors]) != [], do: length(a.start_errors))),
      flag("log_cuts", log_cuts(a[:log_cuts])),
      flag("row_unreadable", a[:row_unreadable] || nil),
      # F-690: a move under way, and how many things its drain waits on.
      flag("move", a[:move] && phase(a.move.phase)),
      flag("move_waits_on", move_waits(a[:move])),
      flag("tool", cut(tool, :tool)),
      flag("last", ago(a[:last_event_at], now)),
      # F-891: on another host, and since when it only waits for its end.
      flag("host", a[:host_state] && cut(a[:host], :host)),
      flag("finished", a[:finished] && (ago(a.finished.since, now) || "?"))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  # `idle · message waiting 3m: <why>`, past the line's bound.
  defp held_state(state, %{since: since, why: why}, now) when now - since >= @held_line,
    do: "#{state} · message waiting #{ago(since, now)}: #{cut(why, :held)}"

  defp held_state(state, _held, _now), do: state

  # `overloaded(4/10,3m)`: the error's kind, the try of how many, and since when.
  defp retry_word(%{error: error} = r, now) do
    age = ago(r[:since], now)
    "#{error}(#{r[:attempt] || "?"}/#{r[:max] || "?"}#{if age, do: "," <> age})"
  end

  defp retry_word(_none, _now), do: nil

  # `1(open)`: how often its log lost its end, and that it can't be read now.
  defp log_cuts(%{count: n, open: true}), do: "#{n}(open)"
  defp log_cuts(%{count: n}), do: n
  defp log_cuts(_none), do: nil

  defp move_waits(%{waits: %{"blockers" => [_ | _] = b}}), do: length(b)
  defp move_waits(_move), do: nil

  # F-982: a phase that a later build wrote, which this one's `Mover` does not step.
  defp phase({:unknown, text}), do: "unknown(#{text})"
  defp phase(phase), do: phase

  defp flag(_key, nil), do: nil
  defp flag(key, value), do: "#{key}=#{value}"

  # A value longer than its bound ends in `…`, the bound counting it.
  defp cut(nil, _key), do: nil

  defp cut(value, key) do
    value = to_string(value)
    max = Map.fetch!(@cut, key)
    if String.length(value) > max, do: String.slice(value, 0, max - 1) <> "…", else: value
  end

  # A dialog's id, or the reason the inbox gave instead of one, by its name alone: a line
  # holds no space inside a value. The whole reason is in `detail: true`.
  defp dialog(%{id: id}), do: id
  defp dialog({outcome, reason}) when is_atom(reason), do: "#{outcome}:#{reason}"

  defp dialog({outcome, reason}) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: "#{outcome}:#{elem(reason, 0)}"

  defp dialog({outcome, _reason}), do: "#{outcome}"
  defp dialog(_none), do: nil

  @doc """
  The one agent named `name`, with everything `tree/2` shows for it (`detail: true`, F-489),
  or `{:unknown, {:not_in_tree, name}}` when the tree has no such agent.
  """
  @spec detail(map, String.t(), integer) :: {:ok, map} | {:unknown, {:not_in_tree, String.t()}}
  def detail(%{agents: agents} = tree, name, now) do
    case Enum.filter(agents, &(&1.name == name)) do
      [] -> {:unknown, {:not_in_tree, name}}
      one -> {:ok, tree(%{tree | agents: one}, now)}
    end
  end

  defp agent(a, now) do
    Enum.reduce(
      [
        waits_on: a[:waits_on],
        dialog: a[:dialog],
        held: held(a[:held], now),
        retrying: retrying(a[:retrying], now),
        start_errors: a[:start_errors],
        log_cuts: a[:log_cuts],
        row_unreadable: a[:row_unreadable] == true,
        session_name: if(a[:session_name] != a[:name], do: a[:session_name]),
        tool: call(a[:tool], now),
        last: ago(a[:last_event_at], now),
        bg: background(a[:background], a[:state], now),
        bg_open: Enum.map(List.wrap(a[:background_open]), &open(&1, :summary, now)),
        subagents_open: Enum.map(List.wrap(a[:subagents_open]), &open(&1, :description, now)),
        held_waits: Enum.map(List.wrap(a[:held_waits]), &held_wait(&1, now)),
        partial: a[:partial] == true,
        move: move(a[:move], now),
        subagents: Enum.map(List.wrap(a[:subagents]), &subagent(&1, now))
      ],
      Map.take(a, @always),
      fn {key, value}, shown -> set(shown, key, value) end
    )
  end

  @doc """
  A move under way as an agent reads it (F-690), from `Sessions.Agents.move/1`'s map, or nil.

      iex> CodingAgentFramework.MCP.AgentView.move(%{phase: "stopping", to: "spare",
      ...>   deadline: 70_000, waits: %{"bound" => 5_000, "escalated" => 6_000, "blockers" =>
      ...>   [%{"kind" => "background", "pid" => 42, "command" => "serve .", "started_at" => 1_000}]}},
      ...>   10_000)
      %{phase: "stopping", to: "spare", deadline: "in 1m", bound: "over 5s", escalated: "4s",
        waits_on: [%{kind: "background", pid: 42, command: "serve .", for: "9s"}]}
  """
  @spec move(map | nil, integer) :: map | nil
  def move(%{phase: phase} = m, now) do
    waits = m[:waits] || %{}

    %{phase: phase}
    |> set(:to, m[:to])
    |> set(:deadline, left(m[:deadline], now))
    |> set(:bound, left(waits["bound"], now))
    |> set(:escalated, ago(waits["escalated"], now))
    |> set(:waits_on, Enum.map(List.wrap(waits["blockers"]), &blocker(&1, now)))
  end

  def move(_none, _now), do: nil

  @doc """
  The retry of a failed API request as an agent reads it (F-893), from the tree's `retrying`, or
  nil.

      iex> CodingAgentFramework.MCP.AgentView.retrying(%{since: 1_000, attempt: 4, max: 10,
      ...>   error: "overloaded", status: 529}, 181_000)
      %{error: "overloaded", status: 529, attempt: 4, max: 10, since: "3m"}
  """
  @spec retrying(map | nil, integer) :: map | nil
  def retrying(%{error: error} = r, now) do
    %{error: error}
    |> set(:status, r[:status])
    |> set(:attempt, r[:attempt])
    |> set(:max, r[:max])
    |> set(:since, ago(r[:since], now))
  end

  def retrying(_none, _now), do: nil

  defp blocker(b, now) do
    b
    |> Map.drop(["started_at"])
    |> Map.new(fn {k, v} -> {String.to_atom(k), v} end)
    |> set(:for, ago(b["started_at"], now))
  end

  defp left(at, now) when is_integer(at) and at > now, do: "in " <> ago(now, at)
  defp left(at, now) when is_integer(at), do: "over " <> ago(at, now)
  defp left(_at, _now), do: nil

  defp held(%{why: why, since: since}, now), do: %{why: why, since: ago(since, now)}
  defp held(_none, _now), do: nil

  defp subagent(s, now) do
    s
    |> Map.take(@subagent)
    |> Map.reject(fn {_, v} -> v in [nil, false] end)
    |> set(:tool, call(s[:tool], now))
    |> set(:ended, ago(s[:ended_at], now))
    |> set(:partial, s[:partial] == true)
  end

  defp call(%{name: name} = call, now) do
    case ago(call[:started_at], now) do
      nil -> name
      age -> "#{name} #{age}"
    end
  end

  defp call(_none, _now), do: nil

  # A count of 0 with no groups read is nothing running; a reason the state gives is not
  # repeated.
  defp background(%{count: 0, groups: groups}, _state, _now) when groups in [nil, 0], do: nil

  defp background(%{count: count} = b, _state, now) do
    %{count: count} |> set(:since, ago(b[:since], now)) |> set(:groups, b[:groups])
  end

  defp background({:unknown, reason}, state, _now) when reason in [:starting, :dialog] do
    if Atom.to_string(reason) == state, do: nil, else: {:unknown, reason}
  end

  defp background(other, _state, _now), do: other

  # An open command or subagent as an agent reads it: its id and words, its age, and the end
  # its call names as a time left (`"in 4m"`) or past (`"over 2m"`).
  defp open(item, words, now) do
    %{}
    |> set(:id, item[:id])
    |> set(words, item[words])
    |> set(:since, ago(item[:started_at], now))
    |> set(:until, left(item[:until], now))
  end

  defp held_wait(wait, now) do
    %{id: wait.id, on: wait.on}
    |> set(:note, wait[:note])
    |> set(:since, ago(wait[:asked_at], now))
    |> set(:until, left(wait[:until], now))
  end

  # A source owing rows a failed read left is named at once, whatever its age (F-766).
  defp stale(tree, now) do
    old =
      for {topic, age} <- Map.get(tree, :sources, %{}),
          age == :unread or (is_integer(age) and age > @stale),
          into: %{},
          do: {topic, if(age == :unread, do: "unread", else: ago(now - age, now))}

    Enum.reduce(Map.get(tree, :owing, []), old, &Map.put_new(&2, &1, "owes rows"))
  end

  @doc """
  The age of epoch ms `at` at `now`, in its largest whole unit: `"40s"`, `"3m"`, `"5h"`,
  `"2d"`; nil for no time.

      iex> CodingAgentFramework.MCP.AgentView.ago(1_000, 181_000)
      "3m"
  """
  @spec ago(integer | nil, integer) :: String.t() | nil
  def ago(at, now) when is_integer(at) do
    case div(max(now - at, 0), 1_000) do
      s when s < 60 -> "#{s}s"
      s when s < 3_600 -> "#{div(s, 60)}m"
      s when s < 172_800 -> "#{div(s, 3_600)}h"
      s -> "#{div(s, 86_400)}d"
    end
  end

  def ago(_at, _now), do: nil

  defp set(map, _key, value) when value in [nil, false, [], %{}], do: map
  defp set(map, key, value), do: Map.put(map, key, value)
end
