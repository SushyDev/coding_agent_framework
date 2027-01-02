defmodule CodingAgentFramework.Operator do
  @moduledoc """
  The operator's acts (`docs/design.md`, "Concepts"; `model/tla/Team.tla`, `Operators`): a
  person or the app acting on agents from outside the tree, from a view, say. A pure module of
  plain functions the embedding app calls with its `CodingAgentFramework.MCP` process. Each act
  is the agents' tool of the same name, through `MCP.operate/3`: the same `Grants` checks, the
  same claim on a fixed agent's state, the same `Mailbox` order for a message, and a row in the
  call log that names the operator as the actor. Nothing here checks, retries or waits on its
  own, so the operator can do nothing an agent's tool could not do in its place.

  The operator is a parent of every main session and so of every agent: it starts a delegate
  under any main session, messages and fixes any agent, and fixes any service. It owns nothing,
  so it starts no service; a main session's own fixes wait for `Mains`. Each answer is the
  tool's: `{:ok, value}`, `{:refused, reason}` or `{:unknown, reason}`.

      Operator.start_delegate(mcp, "app-main", "app", "unit/review", "opus", "Review it.")
      #=> {:ok, %{delegate: "app-unit-review"}}
      Operator.message(mcp, "app-unit-review", "Rebase on main first.")
      #=> {:ok, {:queued, 7}}
      Operator.interrupt(mcp, "app-unit-review")
      #=> {:ok, %{done: :sent, claim: 3, settled: {:ok, :verified}}}
  """

  alias CodingAgentFramework.MCP

  @type answer :: {:ok, term} | {:refused, term} | {:unknown, term}

  @doc """
  Starts a delegate of main session `parent` on `branch` of `project`; its report goes to
  `parent`. `opts` are the tool's own options (F-170), so an app never names the tool:
  `interactive:` (a boolean), `meta:` (the app's map on the agent row), `options:` (the
  delegate's launch options, `ClaudeCLI.Options`), `effort:` (how hard the model thinks, one of
  `ClaudeCLI.efforts/0`, which its resumes keep, F-200), `keep:` (an interactive delegate that
  never ends by itself once finished, F-437) and `wait:`. The
  operator's start waits for a queued lease by default; with `wait: false` it answers `{:ok, %{delegate: name, queued:
  position}}` at once, and the start's outcome is told to `parent` later as a notice, once. Any
  other option is refused `{:bad, {:option, key}}`, with no call made.

      Operator.start_delegate(mcp, "app-main", "app", "unit/api", "opus", "Build it.",
        meta: %{"card" => 41}, wait: false)
      #=> {:ok, %{delegate: "app-unit-api", queued: 2}}
  """
  @spec start_delegate(GenServer.server(), s, s, s, s, s, keyword) :: answer when s: String.t()
  def start_delegate(mcp, parent, project, branch, model, brief, opts \\ []) do
    args = %{"parent" => parent, "project" => project, "branch" => branch}
    args = Map.merge(args, %{"model" => model, "brief" => brief})

    with {:ok, args} <- options(opts, args, ~w(effort interactive keep meta options wait)a),
         do: MCP.operate(mcp, "start_delegate", args)
  end

  # The tool's options as its arguments, each named in `allowed`; any other refused, no call made.
  defp options(opts, args, allowed) do
    Enum.reduce_while(opts, {:ok, args}, fn
      {key, value}, {:ok, args} when is_atom(key) ->
        if key in allowed,
          do: {:cont, {:ok, Map.put(args, Atom.to_string(key), value)}},
          else: {:halt, {:refused, {:bad, {:option, key}}}}

      {key, _value}, _ ->
        {:halt, {:refused, {:bad, {:option, key}}}}

      other, _ ->
        {:halt, {:refused, {:bad, {:option, other}}}}
    end)
  end

  @doc """
  Starts main session `name` of `project` in its checkout, with `brief` from the operator as
  its first message (F-141, `CodingAgentFramework.Mains`), on `model` unless nil. `opts` are the
  tool's own options: `effort:` (how hard the model thinks, one of `ClaudeCLI.efforts/0`, which
  `Mains` checks and its resumes keep; F-361). Any other option is refused `{:bad, {:option,
  key}}`, with no call made.

      Operator.start_main(mcp, "app", "app-epic", "Plan the epic.")
      #=> {:ok, %{main: "app-epic"}}
      Operator.start_main(mcp, "app", "app-epic", "Plan the epic.", "opus", effort: "high")
      #=> {:ok, %{main: "app-epic"}}
  """
  @spec start_main(GenServer.server(), s, s, s, s | nil, keyword) :: answer when s: String.t()
  def start_main(mcp, project, name, brief, model \\ nil, opts \\ []) do
    args = %{"project" => project, "name" => name, "brief" => brief}
    args = if model, do: Map.put(args, "model", model), else: args

    with {:ok, args} <- options(opts, args, ~w(effort)a),
         do: MCP.operate(mcp, "start_main", args)
  end

  @doc """
  Ends `agent` for good, a delegate or a main session, by the target's kind (F-519). Only the
  operator ends a main session. `force: true` is the operator's, with its meaning for each kind.

  A delegate ends once its report is delivered, under a claim on its state. A delegate already
  stopped answers `{:ok, :already_stopped}` with no claim (F-461), a forced end too.

      Operator.end(mcp, "app-unit-api")
      #=> {:ok, %{done: :stopped, claim: 4, settled: {:ok, :verified}}}

  A main session (F-143) is refused while any delegate of it has not ended; otherwise it is
  stopped once idle, its agent row is `ended`, and what it owns ends with it.

      Operator.end(mcp, "app-epic")
      #=> {:ok, :ended}

  A forced end (F-170) does not wait for a row in flight to the agent, which a session that
  never takes a turn never settles. Each row still `sending` to it settles `unknown`
  (`ended_while_sending`), never resent and never counted delivered, and the answer names
  them (`unknown: ids`). A forced end of a delegate ends it whatever its report says (F-516),
  and one already stopped names none. The act and each row's settle are rows in `Acts`.

      Operator.end(mcp, "app-epic", force: true)
      #=> {:ok, %{done: :ended, act: 12, unknown: [7]}}

  A forced end also ends an interactive agent that waits at a dialog, read or not (F-1092). It
  presses no key, and the dialog gets no answer. It cuts the open turn, and any tool, subagent or
  background command beside the dialog. The session file does not say whether one runs, so a panel
  says this in its confirm. `done` then names what the file said just before the end: `{:stopped,
  at}` for a delegate, `{:ended, at}` for a main session. A turn that runs still refuses it
  (`{:not_idle, "busy"}`).

      Operator.end(mcp, "app-unit-api", force: true)
      #=> {:ok, %{done: {:stopped, %{session_file: "waiting", waiting_for: "permission prompt",
      #=>   cut: "the open turn, and any tool, …", report: :unreported}}, …}}
  """
  # `end` is a reserved word, so the definition quotes it; a caller writes `Operator.end(…)`.
  @spec unquote(:end)(GenServer.server(), String.t(), keyword) :: answer
  def unquote(:end)(mcp, agent, opts \\ []),
    do: MCP.operate(mcp, "end", forced(%{"agent" => agent}, opts))

  @doc """
  Sends `text` to agent `to`, stored first and typed into an ended turn, as any message. Option
  `:wake`: true by default; false for a message that never starts a turn; `"news"` for one that
  goes into a running turn or with the next message that wakes `to`, and wakes by itself after
  the Mailbox's `news_bound:` (F-1069).

      Operator.message(mcp, "app-main", "The release is out.", wake: "news")
      #=> {:ok, {:queued, 12}}
  """
  @spec message(GenServer.server(), String.t(), String.t(), keyword) :: answer
  def message(mcp, to, text, opts \\ []) do
    args = for {:wake, wake} <- opts, into: %{"to" => to, "text" => text}, do: {"wake", wake}
    MCP.operate(mcp, "message", args)
  end

  @doc """
  Takes back message `id`, the id that `message/4` answered, when no agent was handed it yet
  (F-1099). The agent never gets it, and it wakes no one. It answers the text as it was sent, so
  an app can put it back in its input box. The same call again answers the same.

      Operator.withdraw_message(mcp, 12)
      #=> {:ok, %{id: 12, to: "app-main", text: "Hold the release."}}

  Else nothing changes: `{:refused, {:already_sent, status}}` when the text is in, or may be
  (`"sending"`, `"delivered"` or `"unknown"`); `{:refused, {:not_waiting, status}}` when it was given
  up before (`"undelivered"` or `"ended"`); `{:refused, :not_yours}` for another sender's;
  `{:refused, :not_a_message}` for a brief or the answer to an ask; `{:refused,
  :unknown_message}` for no such id. `Mailbox.withdraw_message/4` has the details.

  The framework keeps no list of attached files. An app that wrote file paths into the text takes
  them out of it itself. No file is deleted: not one that the text names, nor one the framework
  wrote for a long text.
  """
  @spec withdraw_message(GenServer.server(), integer) :: answer
  def withdraw_message(mcp, id), do: MCP.operate(mcp, "withdraw_message", %{"id" => id})

  @doc """
  Interrupts `agent`'s turn, under a claim on its current state: a delegate's through
  `Delegates`, a main session's through `Mains.interrupt/3` (F-258). Answers `{:ok, %{done:
  :sent, claim, settled}}` once the turn has ended; refused `{:screen, reading}` when no turn
  runs (an interactive session's), and `{:unknown, reason}` when the screen still shows it.

  An agent on another host answers as `CodingAgentFramework.HostInterrupts.ask/4`, and `MCP.text/1` has the words.
  After a `late` one, `MCP.operate(mcp, "look", %{"agent" => agent})` has its outcome under `interrupt`.
  """
  @spec interrupt(GenServer.server(), String.t()) :: answer
  def interrupt(mcp, agent), do: fix(mcp, "interrupt", agent)

  @doc """
  Reloads interactive `agent`'s plugins (F-233): `/reload-plugins` typed into its idle session
  with an empty box, checked as a typed message is, and its result line read. The act is a row
  in `Acts`, actor the operator, settled by the answer; a reload claims no state, so it may be
  made again. Refused `:headless` for a headless delegate, which has no screen and loads its
  plugins at its next start; refused as the `Inlet` refuses a typed write for a session not
  idle, a dialog shown or a box not empty; unknown with no result line within its bound.

      Operator.reload_plugins(mcp, "app-main")
      #=> {:ok, %{done: :reloaded, act: 9}}
  """
  @spec reload_plugins(GenServer.server(), String.t()) :: answer
  def reload_plugins(mcp, agent), do: fix(mcp, "reload_plugins", agent)

  @doc """
  Reconnects an MCP server of interactive `agent`'s running session (F-781): `/mcp reconnect
  <server>` typed as `reload_plugins/2` types its command, with its checks, and its result line
  read within a bound. `server` is a name or `:all`. Never typed again here. The act is a row in
  `Acts`, actor the operator, with no state claimed, settled by the answer.

  By name it answers `{:ok, %{done: :reconnected | :failed, server: name, act: id}}`. It
  reconnects that server even when it is connected, so a server's changed tools reach the
  session. A call of the session open on that server is cut: the model is told the server's
  connection closed before the call was answered, and that the tool may have run. The server's
  own work goes on; only its answer is lost. `:all` reconnects only the servers not connected,
  so it cuts nothing, and answers `{:ok, %{done: :reconnected | :none_needed, act: id}}`, or
  `{:ok, %{done: :failed, connected: n, of: m, act: id}}`.

  Refused before anything is typed: `{:bad_server, name}` for a name with a space or a control
  character, or too long for the box; `{:bad_server, "all", :use_all}` for the name `all`, which
  is `:all`'s word; `{:unknown_command, "/mcp reconnect"}` for a Claude Code too old for it,
  whose wording is not known. Refused `{:no_server, name}` when the session has no such server,
  and as `reload_plugins/2` is otherwise. Unknown `{:line, line}` for a result line this
  release's wording does not know.

  `caf`, the framework's own server, is refused `{:open_calls, [tool]}` while the agent has a
  call open on it, read where the keys would go, with nothing typed: its reconnect would cut
  them, and most of those answers would be lost. Only a call whose request process is alive
  counts, so a call that raised or whose process was killed never holds a reconnect back. The
  operator's own call counts when it is that agent's. The window between the check and the
  Enter is one step of the `Inlet`; a call opened in it is cut.

      Operator.reconnect_mcp(mcp, "app-main", "docs")
      #=> {:ok, %{done: :reconnected, server: "docs", act: 12}}
  """
  @spec reconnect_mcp(GenServer.server(), String.t(), String.t() | :all) :: answer
  def reconnect_mcp(mcp, agent, :all),
    do: MCP.operate(mcp, "reconnect_mcp", %{"agent" => agent, "all" => true})

  def reconnect_mcp(mcp, agent, server),
    do: MCP.operate(mcp, "reconnect_mcp", %{"agent" => agent, "server" => server})

  @doc """
  The names of the MCP servers `agent`'s launch was given, sorted (F-781c,
  `Sessions.mcp_servers/3`), so a panel holds no list of its own. Read from the launch's config
  files now, which may have changed since it; the project's own `.mcp.json` is not among them.
  Names only. Refused `{:no_agent, name}`; unknown `:not_recorded` for an agent last started
  before the files were kept, or `{:unread, path}`.

      Operator.mcp_servers(mcp, "app-main")
      #=> {:ok, ["caf", "docs"]}
  """
  @spec mcp_servers(GenServer.server(), String.t()) :: answer
  def mcp_servers(mcp, agent), do: MCP.operate(mcp, "mcp_servers", %{"agent" => agent})

  @doc """
  Switches interactive `agent`'s running session to `model` (F-357): `/model <model>` typed
  into its idle turn, once a turn under way ends, and read back from its status line, through
  `Mailbox.set_model/4` (F-356). The act is a row in `Acts`, actor the operator, with no state
  claimed, settled by the answer, which is the mailbox's as it is: `{:ok, %{model: model}}`
  once a draw since names it (the agent row then keeps the word, which a resume launches at,
  and the reading's id as `model_id`); refused `:unknown_model`, `:headless`, `:ended`,
  `:no_status_line`, `:busy` (past the wait with nothing typed) or the rest `Mailbox` names;
  unknown `:no_read_back` when no draw since named it.

      Operator.set_model(mcp, "app-main", "sonnet")
      #=> {:ok, %{model: "sonnet"}}
  """
  @spec set_model(GenServer.server(), String.t(), String.t()) :: answer
  def set_model(mcp, agent, model),
    do: MCP.operate(mcp, "set_model", %{"agent" => agent, "model" => model})

  @doc """
  Switches interactive `agent`'s running session to effort `level`, one of
  `ClaudeCLI.efforts/0`, as `set_model/3` does (`Mailbox.set_effort/4`): `{:ok, %{effort:
  level}}`, the agent row's `effort` then the level with `effort_source` `"status_line"`;
  refused `:bad_effort` for a level not in the list, and the rest as `set_model/3`.

      Operator.set_effort(mcp, "app-main", "high")
      #=> {:ok, %{effort: "high"}}
  """
  @spec set_effort(GenServer.server(), String.t(), String.t()) :: answer
  def set_effort(mcp, agent, level),
    do: MCP.operate(mcp, "set_effort", %{"agent" => agent, "effort" => level})

  @doc """
  Answers `agent`'s open request `request` with `label`, `"allow"` or `"deny"`, under a claim:
  a delegate's through `Delegates`, as its parent would, and a main session's held
  `PermissionRequest` (`request` its row's id) through `Mains.answer/5` (F-147).

      Operator.answer(mcp, "app-main", "41", "allow")
      #=> {:ok, %{done: :sent, claim: 7, settled: {:ok, :verified}}}
  """
  @spec answer(GenServer.server(), String.t(), String.t(), String.t()) :: answer
  def answer(mcp, agent, request, label),
    do: MCP.operate(mcp, "answer", %{"agent" => agent, "request" => request, "label" => label})

  @doc """
  Withdraws an agent's open ask `ask` (F-172): a person dismissed it in the app's inbox, and
  the agent reads `reason` once, in the answer's place. The answer and the withdrawal race to
  one settle: the second is refused `:settled`.

      Operator.withdraw(mcp, 12, "Dismissed: the release went out without it.")
      #=> {:ok, {:queued, 13}}
  """
  @spec withdraw(GenServer.server(), integer, String.t()) :: answer
  def withdraw(mcp, ask, reason),
    do: MCP.operate(mcp, "withdraw", %{"ask" => ask, "reason" => reason})

  @doc """
  Answers the startup dialog `agent`'s start waits on (F-140): `kind` `"trust"`, `"imports"` or
  `"add_dir"` (F-1097, a directory of `--add-dir`, which the operator's rule never names), as the agent row shows it, by its option's `label`. In a folder the operator's
  rule names (a worktree the framework made for the start, or a main session's configured
  checkout), the framework presses the first two itself before the app's callback is asked (F-286,
  F-313), so no row there waits on those. Anywhere else nothing answers one unless the operator
  does, or the app's callback chose to.

      Operator.answer_startup(mcp, "app-main", "trust", "Yes, I trust this folder")
      #=> {:ok, :sent}
  """
  @spec answer_startup(GenServer.server(), String.t(), String.t(), String.t()) :: answer
  def answer_startup(mcp, agent, kind, label) do
    args = %{"agent" => agent, "kind" => kind, "label" => label}
    MCP.operate(mcp, "answer_startup", args)
  end

  @doc """
  Allows exactly the call refused in `refusal_id`, agent `agent`'s (F-385, `Allow.tla`): the
  narrowest rule for it goes into the agent's `<cwd>/.claude/settings.local.json`, and once the
  agent's session posts `ConfigChange` for that file the agent is told once, through the
  `Mailbox`, to retry the call it names. One act in `Acts` per refusal, actor the operator.
  Answers `{:ok, %{rule_id, rule}}`; `{:ok, %{rule_id, rule, already: true}}` when rule
  `rule_id`, read back after the call was refused, already lets it through (nothing written;
  the agent is told to retry); `{:unknown, :no_read_back}` when no read-back came by the
  deadline (no notice; the rule stays written and listed); or refused with nothing written:
  `:not_found`, `:ended`, `:denied_by_rule`, `:classifier_only`, `:input_cut`,
  `{:no_narrow_rule, reason}`, `:no_worktree`, `:shared_directory`,
  `{:not_git, cwd, why}` (the agent's folder and git's message), `:tracked`,
  `:bad_settings`, `{:allowed, rule_id}` (rule `rule_id`, not removed, already puts the same
  text in the same file and is not read back), `{:removing, rule_id}` (rule `rule_id`'s
  removal of that text still waits on its read-back), `:classifier_holds` (the call was
  refused while its rule was in force, so auto mode's classifier holds it and no rule lets it
  through), `{:already_claimed, by}` (`CodingAgentFramework.Refusals.allow_action/5`).

      Operator.allow_action(mcp, "app-unit", "refusal:work:s1:toolu_1")
      #=> {:ok, %{rule_id: 3, rule: "Bash(mix test --only unit)"}}

  Option `once: true` writes no rule and allows the call once again, after an allow once that
  ended unused (F-1078): `{:ok, :allowed_once}`, or that function's refusals of it.
  """
  @spec allow_action(GenServer.server(), String.t(), String.t(), once: boolean) :: answer
  def allow_action(mcp, agent, refusal_id, opts \\ []) do
    args = %{"agent" => agent, "refusal_id" => refusal_id}
    args = if opts[:once], do: Map.put(args, "once", true), else: args
    MCP.operate(mcp, "allow_action", args)
  end

  @doc """
  Takes rule `rule_id` an allow wrote out of its file, keeping every other key and rule, and
  marks it removed: `{:ok, %{rule_id, removed_at}}`, `{:unknown, :no_read_back}` when the
  session still running did not read the file back, or refused `:not_found`, `:removed` or
  `:waiting` (its allow still waits on its read-back).

      Operator.remove_allowed(mcp, 3)
      #=> {:ok, %{rule_id: 3, removed_at: 1_796_029_200_000}}
  """
  @spec remove_allowed(GenServer.server(), integer) :: answer
  def remove_allowed(mcp, rule_id),
    do: MCP.operate(mcp, "remove_allowed", %{"rule_id" => rule_id})

  @doc """
  The rules the operator's allows wrote, newest first: `{:ok, %{rules: rows}}`, each row as
  `CodingAgentFramework.Refusals.allowed/3` says. `opts`: `agent:` and `limit:` (1 to 200).

      Operator.allowed_actions(mcp, agent: "app-unit")
      #=> {:ok, %{rules: [%{rule_id: 3, rule: "Bash(mix test --only unit)", removed: nil}]}}
  """
  @spec allowed_actions(GenServer.server(), keyword) :: answer
  def allowed_actions(mcp, opts \\ []) do
    with {:ok, args} <- options(opts, %{}, ~w(agent limit)a),
         do: MCP.operate(mcp, "allowed_actions", args)
  end

  @doc """
  Holds `host` (F-465, F-624, `Scheduler.hold_host/4`): a pool host, the workstation, or a host
  a resource names. No new run is placed there until `release_host/2`, a restart too. `why` is
  shown with the host. With `end: true`, on a pool host only, each job running there is ended
  on its host, and its run ends `lost held`; otherwise it goes on. Answers `{:ok, %{hold:
  :held | :already_held, state: state, open: n}}` with the host's drain (F-716,
  `Scheduler.held_hosts/2`): `:draining` with `open` leases, `:drained` when it may be powered
  off, nil for a host outside the pool, or `:unread` when the read after the hold failed. A
  hold asked again reads the drain and changes nothing. Refused `{:unknown_host, host}`,
  `{:no_end, host}`, `:no_scheduler`, or `{:bad, {:option, key}}` for any other option, with
  no call made.

      Operator.hold_host(mcp, "pi", "power off", end: true)
      #=> {:ok, %{hold: :held, state: :draining, open: 2}}
  """
  @spec hold_host(GenServer.server(), String.t(), String.t(), keyword) :: answer
  def hold_host(mcp, host, why, opts \\ []) do
    with {:ok, args} <- options(opts, %{"host" => host, "why" => why}, [:end]),
         do: MCP.operate(mcp, "hold_host", args)
  end

  @doc """
  Lets new runs go to `host` again (F-465, F-1003, `Scheduler.release_host/3`): takes its hold away
  and lifts its running quiet window until that window's end. Answers `{:ok, :released}`, `{:ok,
  {:lifted, until}}`, `{:ok, :not_held}`, or what a window that never ends gives.

      Operator.release_host(mcp, "laptop")
      #=> {:ok, :released}
  """
  @spec release_host(GenServer.server(), String.t()) :: answer
  def release_host(mcp, host), do: MCP.operate(mcp, "release_host", %{"host" => host})

  @doc """
  Sets back the quiet window of `host` that `release_host/2` lifted (F-1003,
  `Scheduler.resume_quiet/3`). Answers `{:ok, {:quiet, until}}`, or refuses `:not_lifted` or
  `{:unknown_host, host}`.

      Operator.resume_quiet(mcp, "laptop")
      #=> {:ok, {:quiet, 1_796_020_200_000}}
  """
  @spec resume_quiet(GenServer.server(), String.t()) :: answer
  def resume_quiet(mcp, host), do: MCP.operate(mcp, "resume_quiet", %{"host" => host})

  @doc """
  One tidy pass over the worktrees (F-689, `Sessions.tidy/2`): `scope:` `:ended` (default) or
  `:all`, every folder under the worktrees root, a row long gone or none; `dry:` true by
  default, which removes nothing; `cap:` the trees it reads. A tree is removed once it is clean,
  unused, and its head is landed or pushed; each other stays, with the reason. Any other option
  is refused `{:bad, {:option, key}}`, with no call made.

      Operator.tidy_worktrees(mcp, scope: :all)
      #=> {:ok, [%{path: "/srv/caf/worktrees/app/app-fix", name: "app-fix",
      #           verdict: {:keep, :unpushed}}]}
  """
  @spec tidy_worktrees(GenServer.server(), keyword) :: answer
  def tidy_worktrees(mcp, opts \\ []) do
    opts = Keyword.update(opts, :scope, "ended", &to_string/1)

    with {:ok, args} <- options(opts, %{}, ~w(scope dry cap)a),
         do: MCP.operate(mcp, "tidy_worktrees", args)
  end

  @doc """
  Resumes `agent` whose process died, once per state, under a claim. `model:` is for a main session
  only, the model it runs on from then: its way on when its own is refused, `{:model_refused,
  name}` (F-915). A delegate's is refused `{:model_of_a_delegate, agent}`.
  """
  @spec resume(GenServer.server(), String.t(), keyword) :: answer
  def resume(mcp, agent, opts \\ []),
    do: MCP.operate(mcp, "resume", %{"agent" => agent, "model" => opts[:model]})

  defp forced(args, opts),
    do: if(Keyword.get(opts, :force) == true, do: Map.put(args, "force", true), else: args)

  @doc """
  Moves `agent`, a main session or a delegate, to account `to`, or with `nil` to the one with
  the most room for the days until its reset among the usable ones: drained, ended once idle, its transcript copied, resumed there under
  the same name and session (`CodingAgentFramework.Mover`). Answers at once with the move's act,
  which settles when the move ends or its pick refuses it, and with `blockers`, what holds the
  drain now: each background command with the `task` that `stop_background/4` takes (F-888).
  """
  @spec move(GenServer.server(), String.t(), String.t() | nil) :: answer
  def move(mcp, agent, to \\ nil) do
    args = if to, do: %{"agent" => agent, "to" => to}, else: %{"agent" => agent}
    MCP.operate(mcp, "move", args)
  end

  @doc "Sends text or keys to service `name`'s terminal (`\\n` is Enter); never resent."
  @spec service_send(GenServer.server(), String.t(), String.t()) :: answer
  def service_send(mcp, name, input),
    do: MCP.operate(mcp, "service_send", %{"name" => name, "input" => input})

  @doc "Restarts service `name`."
  @spec service_restart(GenServer.server(), String.t()) :: answer
  def service_restart(mcp, name), do: MCP.operate(mcp, "service_restart", %{"name" => name})

  @doc "Ends service `name`."
  @spec service_stop(GenServer.server(), String.t()) :: answer
  def service_stop(mcp, name), do: MCP.operate(mcp, "service_stop", %{"name" => name})

  @doc """
  Starts `claude auth login` on `account` in a window of its own (F-482): `{:ok, login_id}`, or
  refused `:unknown_account`, `{:login_running, id}` (`login_screen/2` opens login `id`),
  `:login_starting` or `:already_logged_in`.

      Operator.login_start(mcp, "home")
      #=> {:ok, "home-12"}
  """
  @spec login_start(GenServer.server(), String.t()) :: answer
  def login_start(mcp, account), do: MCP.operate(mcp, "login_start", %{"account" => account})

  @doc "Login `id`'s screen: its text, its URL when it shows one, and its state."
  @spec login_screen(GenServer.server(), String.t()) :: answer
  def login_screen(mcp, id), do: MCP.operate(mcp, "login_screen", %{"login" => id})

  @doc """
  The screen of `account`'s newest login, running or ended, as `login_screen/2` answers;
  refused `:no_login` when the account has had none, or `:unknown_account`.

      Operator.login_of(mcp, "home")
      #=> {:ok, %{id: "home-12", account: "home", state: :running, url: "https://…", …}}
  """
  @spec login_of(GenServer.server(), String.t()) :: answer
  def login_of(mcp, account), do: MCP.operate(mcp, "login_screen", %{"account" => account})

  @doc "Types `text`, one line, into login `id`, then Enter; the call log keeps no text."
  @spec login_send(GenServer.server(), String.t(), String.t()) :: answer
  def login_send(mcp, id, text),
    do: MCP.operate(mcp, "login_send", %{"login" => id, "text" => text})

  @doc """
  Ends the background command `task` of `agent`'s session, with every process of it (F-888,
  `Backgrounds.stop/5`, which says each answer). With `ask: true`, for a command whose process is not
  known, it asks the agent to end it instead. The row of `background_commands/2` says before the
  call whether a run ends with it (`cancels_run`).

      Operator.stop_background(mcp, "app-main", "b12")
      #=> {:ok, %{stopped: true, runs: [], spared: []}}
  """
  @spec stop_background(GenServer.server(), String.t(), String.t(), keyword) :: answer
  def stop_background(mcp, agent, task, opts \\ []) do
    args = %{"agent" => agent, "task" => task, "ask" => Keyword.get(opts, :ask, false)}
    MCP.operate(mcp, "stop_background", args)
  end

  @doc """
  Keeps the background command `task` of `agent`'s session for `timeout` ms, 24 h at most, and says
  `why` (F-888, `Backgrounds.keep/5`): until then no notice says that it still runs.

      Operator.keep_background(mcp, "app-main", "b12", 14_400_000, "the soak test runs all day")
      #=> {:ok, %{kept: "b12", until: ~U[2026-12-25 18:00:00.000Z]}}
  """
  @spec keep_background(GenServer.server(), String.t(), String.t(), pos_integer, String.t()) ::
          answer
  def keep_background(mcp, agent, task, timeout, why) do
    args = %{"agent" => agent, "task" => task, "timeout" => timeout, "why" => why}
    MCP.operate(mcp, "keep_background", args)
  end

  @doc """
  Cancels the held wait `id` of any agent (F-888, `Waits.cancel/4`) and wakes that agent, which
  may have ended its turn on it. What it waited on goes on. The rows of
  `CodingAgentFramework.waits/2` name the ids.

      Operator.cancel_wait(mcp, 7)
      #=> {:ok, {:canceled, 7}}
  """
  @spec cancel_wait(GenServer.server(), integer) :: answer
  def cancel_wait(mcp, id), do: MCP.operate(mcp, "cancel_wait", %{"id" => id})

  defp fix(mcp, tool, agent), do: MCP.operate(mcp, tool, %{"agent" => agent})
end
