defmodule CodingAgentFramework.Limits do
  @moduledoc """
  The healer of a usage limit (F-186; `docs/design.md`, "Usage limits" and "Metrics and
  healing"; `model/tla/Limit.tla`, which this is built against, action by action): each agent's
  limit read onto its row, and the remedies of its phases, each on the one shape of every
  remedy.

  **The evidence.** An interactive agent's limit is its transcript's last limit line
  (`Transcripts`' fold's `limit`: the record, its uuid, and `followed`, a turn ran after it);
  a headless one's is its stream's last `result` with `api_error: "usage_limit_reached"` and
  the stream's `rate_limit_event` (`Stream`'s fold). `StopFailure` is no record (F-181's
  new-1): its rows in `Intake`, and the `Notification` rows of `quota_auto_resume_*`, are cues
  to read the screen again, which is what this acts on. An agent whose evidence is unread
  decides nothing (`Limit.tla`'s `Current`: every act is decided on the newest record).

  **The row.** `Sessions` writes the row (`Sessions.put_limit/4`, from the step this read, so
  a person's answer taken meanwhile wins), and the field is `Sessions.Limit`'s. Per agent:

  - `Read`: a record newer than the row's, no turn run after it: the row is `limited` until the
    record's reset, its step `look`; a step `unknown` or `prompt` stays, so a record read late
    never makes a press go again or closes a person's prompt;
  - `Continued`: a turn ran after the newest record, the row's or a later one never read onto
    it (F-566): the limit clears, its counts kept (`Sessions.Limit.cleared/1`), and its prompt
    closes; `Ended`: a turn ended by itself after it, and the counts go;
  - `Foreign` (F-498): the row's limit names the session it was read from and the account it
    was read on (`session`, `read_on`). A row that runs as another session (a start under a new
    session id) or on another account (a resume or a move there) runs where that limit does not
    apply, and no turn of it can follow the record: the limit clears as by `Continued`, and
    `Mailbox` hands it its rows again (`Sessions.Limit.belongs?/2`);
  - `look`: the screen read (`look:`). Claude Code's own wait is `own`; the menu is `press` of
    its stop, found by its label, or `credits` where the record says the account can spend (a
    `usage_credits` prompt whose default at its deadline, `credits:` ms, is the stop); an ended
    turn, a gone process or a headless one is `idle`. A screen it cannot place (a footer that
    says a turn runs, a dialog of another kind, a read that fails) keeps the row at `look`, read
    again on a timer; past `look_after:` the `limit` prompt opens from the record alone,
    offering the move where the reset is far and another account has room (F-416a);
  - `own`: watched. The wait ended with no turn is `look` again (the menu's stop); the wait still
    shown at the reset plus the margin (`margin:` ms) is a `limit` prompt. Nothing is typed;
  - `press` (`limit_menu`, remedy `press_stop`): claimed, then `Sessions.press_limit/3`, the
    `Inlet`'s checked press. Sent is `idle`; refused as the screen moved, `look`, and refused
    otherwise, a `limit` prompt; unknown, `unknown`, never pressed again, and the menu still
    shown after it is a `limit` prompt;
  - `idle`: at the reset plus the margin, `send`, the go-on counted once per limit; past
    `bound:` go-ons in a row that each hit a limit again, a `limit` prompt in place of it;
  - `send` (`limit_reset`, remedy `go_on`): claimed, then the word stored through `Mailbox`
    under `limit:<agent>:<until>` (`word:`), so it is stored once per limit; a process that is
    gone is resumed then (`resume:`, a main's through `Mains`, under its lease), its first due
    row the word. A delegate's word is `Delegates`' (`go_on:`, F-186's new-1; an interactive
    one's too, F-187's new-2): its limited turn was not its report, the word is its word to go
    on, whose turn's reply is, and a gone process is resumed with it under its start's lease,
    not counted as the resume after a kill. Then `word`, until a turn shows. A delegate's word
    refused `{:not_limited, _}` (`Delegates` read a turn after the limit, later than this check
    did) is no person's prompt: the row waits at `word` for that turn, and `Continued` clears it
    (F-566);
  - before the reset, `idle` or `own` with the reset more than `move_after:` away and another
    account with room (`room:`), once per limit (`Limit.tla`'s Away, F-191): a delegate's
    move (`limit_far`, remedy `move`), claimed, the step `move` with its act on the row, the
    word to go on stored first under the limit's key and held (`go_on:` with `resume: false`,
    or `word:`), then `move:`, the `Mover`'s one move, which takes the claim as its own. A
    main's is its account's one `limit` prompt (F-416c: the row's `pool`, `<account>:<until>`,
    which `Prompts` lists as `limit:account:<account>:<until>` with every main of it ticked;
    a main past `look_after:` with its move offered joins it too); only that answer
    moves it, a claim of its own, however long the prompt waits (F-1089). The move's row in `Acts`, read
    once the row no longer moves, makes the step `moved`; refused, failed, unknown or cut by a
    restart, it is the `limit` prompt, never a second move; the word then goes at the reset.
  - `prompt` (F-441, `Limit.tla`'s PromptDeadline and AccountDeadline): a `limit` prompt no one
    answered has a deadline, the reset plus the margin, and never moves its agent (F-1089). Then
    the prompt, an agent's own or a main of its account's, goes on by itself: the row is `idle`, so the word goes. The process gone,
    or a screen read as an ended turn, goes on; the menu, Claude Code's own wait and a screen it
    could not place stay a person's (F-441c: the transcript says no turn ran yet, never that
    none will), and a prompt past its deadline reads the screen again every `look_after:`.
    After a word of this limit failed, the deadline is the next `look_after:`, and the word
    goes again as one more go-on. Past `bound:` go-ons in a row the
    prompt is a person's, with the symptom `stuck_limit`. An answer before then wins.
  - the account's weekly share (`share:`, F-686, `Share.tla`): an account whose weekly window
    reads at or over `share:` of its allowance moves each delegate on it, before any limit holds
    it, to the account the `room:` pick names, while that account is below the share and has
    more room (`Usage.Room.room/3`) than the source. Each agent moves once per crossing, the
    state `share_move:<agent>:<account>:<resets_at>` claimed in `Acts` (remedy `move`, on the
    list and within its cap), then handed to `move:`, as a limit's move is. An agent moving,
    limited, or with a dialog on its screen (or a screen not read) is left alone, and at most
    `share_cap:` such moves are open at once;
  - a main at that share (F-1089) is asked first, in place of the move: one prompt per main and
    crossing, kept on its row (`Sessions.Share`), listed by `Prompts` as
    `limit:share:<agent>:<account>:<resets_at>`. Unanswered, or answered "stay", the main stays
    for that window. "move" moves it once, as the person's, under the same claim, to the account
    the prompt named and no other: with no room there by then, or refused by the `Mover`, it
    stays, the claim settles failed, and the symptom `share_stays`, shown only, says why. The
    prompt goes at the window's reset, and is not shown while a limit holds the main;
  - the account's record (`usage:`, F-416b, `Limit.tla`'s Mark): `Usage`'s `limited_until` of
    an account, from any agent's evidence, marks each running delegate on it with no limit of
    its own `limited` until that reset (`account`, no line), its step `idle`; a model family's
    limit (`model_limits`, F-564) marks only the delegates on that model; once its turn
    reads ended, `away/4` moves it as above with no word, since it has no turn to go on. A
    delegate at `look` whose move is due is moved before its screen is read. Moved, or at the
    reset plus the margin, its mark clears. With no account to move to, its row says why;

  **On the one shape** (F-182), as `CodingAgentFramework.AbsentMains` is: each limit is the
  symptom `limited`, shown only (state `limited:<agent>:<until>`), and past the go-ons' bound
  also `stuck_limit`, shown only (F-441's new-1); each act's phase its own
  kind with state `<kind>:<agent>:<until>`, recorded in the `Watch` first; a kind off the list
  or past its cap is asked (`Watch.ask/4`), and the act waits; else it is claimed in `Acts`
  under this healer's actor, acts once, and its answer settles the claim. A press after a
  person's "go on" is a new claim (the row's `menu`). Where `Limit.tla` names the person's
  prompt for an outcome (an unknown press, a word refused, a claim a restart cut), that is the
  `limit` prompt on the row, not a `remedy` one, so a person is asked once. A person's answer
  of a `usage_credits` prompt is pressed as theirs, whatever the list says.

  The embedding app's tree starts one per host, after `Sessions`, `Mailbox` and `Watch`. It
  checks at start, at each cue `reads/0` names, at each row's next reset plus the margin or
  deadline, or by `check/2`.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.{Acts, Sessions, Usage, Watch}
  alias CodingAgentFramework.Sessions.{Agents, Limit, Share}
  alias CodingAgentFramework.Usage.Limit, as: Record
  alias CodingAgentFramework.Usage.{Reading, Room}
  alias CodingAgentFramework.Recoveries.Cut
  alias CodingAgentFramework.Store.Queued

  @margin 120_000
  @credits 600_000
  @bound 3
  @move_after 7_200_000
  @look_after 300_000
  @share 0.9
  @share_cap 3
  # A weekly window is 7 days; a claim older than that names a crossing already reset.
  @week 8 * 86_400_000
  @timeout 60_000
  # A check that could not read brings the next one this much later (F-860).
  @again_after 5_000
  @limit_api "usage_limit_reached"
  # One text for every agent (F-187's new-3): true whether it moved or waited for the reset.
  @word "Your turn stopped at a usage limit. Go on with your task from where it stopped."

  @doc """
  Starts the healer. Options: `agents:` (a `Sessions.Agents` reader), `sessions:`, `acts:`,
  `watch:`, `host:` (its actor, `limits:<host>`), and the functions it reads and acts by:

  - `transcript:`, `(account, session_id) ->` `Transcripts.session/4`'s answer;
  - `folds:`, `-> {:ok, %{rows: folds}}`, `Stream.rows/2`'s;
  - `look:`, agent row -> `Inlet.look/4`'s answer for its pane;
  - `word:`, `(name, text, key) ->` `Mailbox.notify/4`'s answer;
  - `resume:`, agent row -> an outcome, or `:none` where nothing resumes it (default);
  - `go_on:`, `(name, text, key, opts) ->` an outcome, a headless delegate's word in place of
    `word:` and `resume:` (`Delegates.go_on/5`; `resume: false` stores it with no resume, before
    a move; refused `:no_delegates` by default);
  - `press:`, `(name, label) ->` an outcome, by default `Sessions.press_limit/4` with no
    `press:` bound, which refuses `{:bad, :press}`: the tree passes one with the bound (F-828);
  - `room:`, agent row -> `{:ok, account}`, the account a move would go to now, or why none
    (`Mover.room/2`; refused `:no_mover` by default, so nothing moves);
  - `move:`, `(actor, name, to, act) ->` `Mover.move/4`'s answer, with the claim `act` made
    here (refused `:no_mover` by default);
  - `usage:`, `->` `Usage.readings/2`'s answer: each account's record, whose `limited_until`
    marks every running delegate on it with no limit of its own (F-416b; `:unread` by default,
    so none is).

  Optionally `margin:` (ms past the reset, default 2 min: Claude Code's own wait went on 50 s
  after it, F-181), `credits:` (the `usage_credits` prompt's deadline, ms, default 10 min),
  `bound:` (go-ons in a row, default 3), `move_after:` (ms: a reset further away than this is
  moved from, default 2 h), `look_after:` (ms: how long a screen the reading cannot place keeps
  a row at `look` before its `limit` prompt opens, default 5 min), `share:` (the share of an account's weekly
  allowance, above 0 and at most 1, at which its delegates move and its mains are
  asked, default 0.9: the design's 90 %),
  `share_cap:` (share moves open at once, default 3), `again_after:` (ms after a check that could
  not read, the `Watch` or the restart's cut not answering, before the next one, default 5 s)
  and `clock:` (ms).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Reads every agent's limit and takes each row's next step. Answers `{:ok, %{acted: ids}}`, the
  rows in `Acts` it claimed, or the `Watch`'s refusal or unknown.
  """
  @spec check(GenServer.server(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def check(healer, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    GenServer.call(healer, :check, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_healer}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @timeout)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc """
  The ms left until its next check on its own timer: `{:ok, ms}`, or `{:ok, nil}` with no timer
  set. A wait the timer holds, as `Limit.tla`'s deadlines and resets need it.
  """
  @spec next_check(GenServer.server()) :: {:ok, non_neg_integer | nil} | {:unknown, term}
  def next_check(healer) do
    GenServer.call(healer, :next_check, @timeout)
  catch
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc "Asks for a check without waiting for it. Answers `:ok` at once."
  @spec cue(pid, map) :: :ok
  def cue(healer, _cue \\ %{}) do
    send(healer, :check)
    :ok
  end

  @doc """
  What it reads, for `Cues`: the agent rows, the transcripts and streams (the records), `Intake`
  (a `StopFailure`, a `quota_auto_resume_*`, a waiter held at a turn's end: the screen to read
  again), the `Watch` and `Usage` (an account's record, F-416b).
  """
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(sessions transcripts stream intake watch usage), cue: &cue/2}

  @doc """
  The newest limit record of an agent, from what was read of it (pure): `%{rec, after?,
  ended?}`, `rec` nil or `%{line, until, window, spend}`; `after?` a turn ran after the record;
  `ended?` a turn ended by itself after it. Nil when nothing was read of the agent.

      iex> t = %{limit: %{record: %{"status" => "rejected", "resetsAt" => 1_800_000_000,
      ...>   "rateLimitType" => "five_hour"}, uuid: "a1", followed: false}, ends_with_reply: false}
      iex> CodingAgentFramework.Limits.evidence(%{role: "parent"}, t)
      %{rec: %{line: "a1", until: 1_800_000_000, window: "five_hour", spend: false},
        after?: false, ended?: false}
  """
  @spec evidence(map, map | nil) :: map | nil
  def evidence(_row, nil), do: nil

  def evidence(%{role: "delegate"}, fold) do
    result = fold[:last_result]

    case result && result[:api_error] == @limit_api && Record.parse(fold[:rate_limit]) do
      {:ok, r} ->
        line = "stream:" <> Enum.join(result[:user_message_uuids] || [], ",")
        %{rec: rec(line, r), after?: fold[:idle] == false, ended?: false}

      _ ->
        %{rec: nil, after?: true, ended?: fold[:idle] == true and result != nil}
    end
  end

  def evidence(_row, transcript) do
    case transcript[:limit] do
      %{record: record, uuid: uuid} = line ->
        case Record.parse(record) do
          {:ok, r} ->
            followed = line[:followed] == true
            %{rec: rec(uuid, r), after?: followed, ended?: followed and ended?(transcript)}

          _ ->
            nil
        end

      _ ->
        %{rec: nil, after?: false, ended?: ended?(transcript)}
    end
  end

  defp ended?(transcript), do: transcript[:ends_with_reply] == true

  defp rec(line, r),
    do: %{line: line, until: r.limited_until, window: r.window, spend: r.can_spend}

  @impl true
  def init(opts) do
    sessions = Keyword.fetch!(opts, :sessions)

    s = %{
      agents: Keyword.fetch!(opts, :agents),
      sessions: sessions,
      acts: Keyword.fetch!(opts, :acts),
      watch: Keyword.fetch!(opts, :watch),
      transcript: Keyword.fetch!(opts, :transcript),
      folds: Keyword.fetch!(opts, :folds),
      look: Keyword.fetch!(opts, :look),
      word: Keyword.fetch!(opts, :word),
      resume: Keyword.get(opts, :resume, fn _row -> :none end),
      go_on: Keyword.get(opts, :go_on, fn _, _, _, _ -> {:refused, :no_delegates} end),
      press: Keyword.get(opts, :press, &Sessions.press_limit(sessions, &1, &2)),
      room: Keyword.get(opts, :room, fn _row -> {:refused, :no_mover} end),
      move: Keyword.get(opts, :move, fn _, _, _, _ -> {:refused, :no_mover} end),
      usage: Keyword.get(opts, :usage, fn -> :unread end),
      move_after: Keyword.get(opts, :move_after, @move_after),
      look_after: Keyword.get(opts, :look_after, @look_after),
      share: Keyword.get(opts, :share, @share),
      share_cap: Keyword.get(opts, :share_cap, @share_cap),
      actor: "limits:#{Keyword.fetch!(opts, :host)}",
      margin: Keyword.get(opts, :margin, @margin),
      credits: Keyword.get(opts, :credits, @credits),
      bound: Keyword.get(opts, :bound, @bound),
      clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
      timer: nil,
      again: nil,
      again_after: Keyword.get(opts, :again_after, @again_after),
      cut: :owed
    }

    # The first check takes the restart's cut first (F-739, `Recoveries.Cut`).
    send(self(), :check)
    {:ok, s}
  end

  # A claim this actor wrote, or a person's it took (F-192), and did not settle: its act may have
  # gone. A press is never made again, and a word cut is a person's (`Limit.tla`'s Restart,
  # Heal.tla's Ask). No check acts before it is taken.
  defp take_cut(s), do: Cut.take(s, &cut_by_restart(s, &1))

  defp cut_by_restart(s, %{target: name, act: act}) do
    with %{} = row <- Agents.get(s.agents, name),
         %{} = l <- Agents.limit(row) do
      case act do
        "press_stop" ->
          put(s, name, l, %{"step" => "unknown"})

        "go_on" ->
          ask(s, row, l, "its word was cut by a restart")

        # A move claimed and never begun (`Limit.tla`'s Restart): a person's, never a second.
        "move" ->
          ask(s, row, l, "its move was cut by a restart")

        _ ->
          nil
      end
    end
  end

  @impl true
  def handle_call(:check, _from, s) do
    {reply, s} = check_now(s)
    {:reply, reply, s}
  end

  def handle_call(:next_check, _from, s) do
    left = if s.timer, do: Process.read_timer(s.timer)
    {:reply, {:ok, if(is_integer(left), do: left)}, s}
  end

  @impl true
  # One check answers every `:check` queued before its first read; one that comes after brings
  # one more (`model/tla/CueMerge.tla`, F-860). A check that could not read arms a bounded timer.
  def handle_info(:check, s) do
    Queued.take(:check)
    {outcome, s} = check_now(s)
    {:noreply, %{s | again: Queued.again(outcome, s.again, :check, s.again_after)}}
  end

  defp check_now(s) do
    case take_cut(s) do
      %{cut: :done} = s -> checked(s)
      s -> {s.cut, s}
    end
  end

  # F-860c: the statuses `healed?/1` keeps, read by the index, so a check reads no ended agent.
  @healed ["running", "stopped"]

  defp checked(s) do
    case Watch.remedies(s.watch, :list) do
      {:ok, list} ->
        rows = Enum.filter(Agents.with_status(s.agents, @healed), &healed?/1)
        read = reads(s, rows)

        acted =
          for row <- rows,
              id <- List.wrap(heal(s, list, row, read[row.name])),
              is_integer(id),
              do: id

        rows = Enum.filter(Agents.with_status(s.agents, @healed), &healed?/1)
        if mark(s, rows) != [], do: send(self(), :check)
        pass(s, rows)
        acted = acted ++ share(s, list)
        {{:ok, %{acted: acted}}, wake(s, rows)}

      other ->
        {other, s}
    end
  end

  # The agents a limit may hold: running, or gone by themselves or by a move of their limit
  # (F-191: one that failed leaves its process gone), and not moving.
  defp healed?(row) do
    row.kind in ["main", "delegate"] and row.move == nil and
      (row.status == "running" or
         (row.status == "stopped" and (row.reason == "exited" or moved_from?(row))))
  end

  defp moved_from?(row), do: is_integer((Agents.limit(row) || %{})["act"])

  # What was read of each agent: its transcript's row, or its stream's fold.
  defp reads(s, rows) do
    folds =
      case s.folds.() do
        {:ok, %{rows: folds}} -> Map.new(folds, &{&1.session, &1})
        _ -> %{}
      end

    {headless, interactive} = Enum.split_with(rows, &Agents.headless?/1)
    reads = Map.new(headless, &{&1.name, folds[&1.session_id]})
    reads = Map.merge(reads, transcripts(s, interactive))
    Map.new(rows, &{&1.name, evidence(&1, reads[&1.name])})
  end

  # Each agent's own transcript row, never its account's whole table (F-872): a check comes at
  # every cue, and that table keeps every ended session. After an `unknown` (a reader that does
  # not answer) the rest are left unread, so one check waits for the reader's bound once.
  defp transcripts(s, rows) do
    known = Enum.filter(rows, &(is_binary(&1.account) and is_binary(&1.session_id)))

    Enum.reduce_while(known, %{}, fn row, read ->
      case s.transcript.(row.account, row.session_id) do
        {:ok, t} -> {:cont, Map.put(read, row.name, t)}
        {:refused, _} -> {:cont, read}
        {:unknown, _} -> {:halt, read}
      end
    end)
  end

  # Limit.tla's Foreign (F-498): a limit read from another session, or on another account, than
  # the row runs as now (a start under a new session id, a resume or a move onto another
  # account). No turn of the row's conversation can follow its record, so Continued never comes:
  # it clears here as Continued clears one, its counts kept. `Agents.limit/1` already reads it as
  # none, so `Mailbox` holds no row by it meanwhile.
  defp heal(s, list, row, ev) do
    field = Limit.of(row)

    if is_integer(field["until"]) and Agents.limit(row) == nil do
      Sessions.put_limit(s.sessions, row.name, Limit.cleared(field), from: nil)
      nil
    else
      heal_own(s, list, row, ev)
    end
  end

  # A row limited by the account's record alone (F-416b) steps whether or not anything of the
  # agent was read: it has no record of its own to read.
  defp heal_own(s, list, row, nil) do
    case Agents.limit(row) do
      %{"account" => true} = cur -> step_limited(s, list, row, cur, nil)
      _ -> nil
    end
  end

  defp heal_own(s, list, row, ev) do
    field = Limit.of(row)
    cur = Agents.limit(row)

    cond do
      # Read: a newer record, no turn after it.
      ev.rec != nil and ev.rec.line != (cur && cur["line"]) and not ev.after? ->
        read_limit(s, row, cur, field, ev.rec)

      # Continued: a turn ran after the newest record, so after the row's too. The newest may be
      # a later line than the row's, never read onto it (F-566): a session that hit the limit
      # again and went on by itself has its prompt closed here.
      cur != nil and cur["account"] != true and ev.after? ->
        Sessions.put_limit(s.sessions, row.name, Limit.cleared(cur), from: cur["step"])
        nil

      # Ended: the go-ons in a row end with a turn that ended by itself.
      cur == nil and field != nil and ev.ended? ->
        Sessions.put_limit(s.sessions, row.name, nil, from: nil)
        nil

      cur != nil ->
        step_limited(s, list, row, cur, ev)

      true ->
        nil
    end
  end

  # The row's phase. A row limited by the account's record alone (`account`, F-416b) is not
  # limited past the reset plus the margin, unless its move is under way (Limit.tla's
  # AcctEnds): it has no turn to go on, so no word goes. Before that it moves only once its
  # turn reads ended (Limit.tla's Away): a running turn ends by itself, or at the limit, whose
  # own record then moves it with its word. Such a mark also clears once `Usage` no longer holds
  # that limit for the account (`AccountLimit.tla`'s Unmark, F-498c): dropped as not the
  # account's, or replaced. An idle delegate draws no reading of its own, so nothing else would.
  defp step_limited(s, list, row, cur, ev) do
    account? = cur["account"] == true

    cond do
      account? and cur["step"] != "move" and (due?(s, cur) or dropped?(s, row, cur)) ->
        Sessions.put_limit(s.sessions, row.name, Limit.cleared(cur), from: cur["step"])
        nil

      account? and cur["step"] == "idle" and not (ev != nil and ev.ended?) ->
        record_limited(s, row, cur)
        nil

      true ->
        record_limited(s, row, cur)
        step(s, list, row, cur)
    end
  end

  # Limit.tla's Mark (F-416b): `Usage`'s record of an account, from any agent's evidence, marks
  # each running delegate on it with no limit of its own `limited` until that reset, its step
  # `idle` and no line of its own (`account`). `Mailbox` then holds its rows until the reset
  # or its move, and `away/4` moves it where the reset is far and another account has room.
  # A model family's limit marks only the delegates on that model (F-564, `AccountLimit.tla`'s
  # MarkOwnModel); the row's `model` names the family, nil for the account's own limit.
  # Answers the names it marked.
  defp mark(s, rows) do
    readings = readings(s)

    for row <- rows,
        row.kind == "delegate" and Agents.running?(row) and Agents.limit(row) == nil,
        {family, r} <- [holding(readings[row.account], row, now(s))] do
      kept = Map.take(Limit.of(row) || %{}, ~w(goes noted))

      l =
        Map.merge(kept, %{
          "until" => r.until,
          "window" => r.window,
          "model" => family,
          "spend" => r.spend,
          "line" => nil,
          "account" => true,
          "read_on" => row.account,
          "step" => "idle"
        })

      Sessions.put_limit(s.sessions, row.name, l, from: nil)
      record_limited(s, row, l)
      row.name
    end
  end

  defp read_limit(s, row, cur, field, rec) do
    kept = Map.take(field || %{}, ~w(goes noted))
    # A move claimed on the account's record stays (Limit.tla's Read, F-416b): a running delegate
    # hit the limit itself first, and its row is now its own record's.
    stays =
      Limit.step(cur) in ["unknown", "prompt"] or
        (cur["account"] == true and cur["step"] == "move")

    limit =
      Map.merge(kept, %{
        "until" => rec.until,
        "window" => rec.window,
        "line" => rec.line,
        "spend" => rec.spend,
        # The record is the conversation's the row runs as, on its account (F-498): the reader
        # read that session's transcript or stream.
        "session" => row.session_id,
        "read_on" => row.account,
        "step" => if(stays, do: cur["step"], else: "look")
      })

    limit = if stays, do: Map.merge(Map.delete(cur, "account"), limit), else: limit
    Sessions.put_limit(s.sessions, row.name, limit, from: Limit.step(cur))
    record_limited(s, row, limit)
    nil
  end

  # The symptom `limited`, shown only: the agent's limit with its window, since the read.
  defp record_limited(s, row, l) do
    Watch.record(s.watch, %{
      kind: "limited",
      target: row.name,
      state: key("limited", row, l),
      source: s.actor,
      since: now(s),
      evidence: %{account: row.account, window: l["window"], until: l["until"], line: l["line"]}
    })
  end

  # The symptom `stuck_limit` (F-441's new-1), shown only, from `ask/5`: past the go-ons' bound
  # the prompt has no deadline, so the operator sees the agent among the symptoms, not only in the
  # inbox.
  defp record_stuck(s, row, l, goes) do
    Watch.record(s.watch, %{
      kind: "stuck_limit",
      target: row.name,
      state: key("stuck_limit", row, l),
      source: s.actor,
      since: now(s),
      evidence: %{account: row.account, window: l["window"], until: l["until"], goes: goes}
    })
  end

  # A delegate whose move is due is moved before its screen is read (F-416b, Limit.tla's Away
  # from `look`): the Mover's stop ends Claude Code's own wait or its menu. A move the `Watch`
  # does not let go leaves the screen to read.
  defp step(s, list, row, %{"step" => "look"} = l) do
    case delegate?(row) and move_to(s, row, l) do
      {:ok, to} -> own_move(s, list, row, l, to) || look(s, list, row, l)
      _ -> look(s, list, row, l)
    end
  end

  # Limit.tla's CreditsDefault and CreditsGone: the stop at the deadline, as the framework's;
  # the menu gone first (a person at the viewer, an exit), the screen read again.
  defp step(s, _list, row, %{"step" => "credits"} = l) do
    if now(s) >= (l["deadline"] || 0) do
      stop = Limit.stop_label(l["options"] || [])
      put(s, row.name, l, %{"step" => "press", "label" => stop, "by" => nil})
    else
      case screen(s, row) do
        :unread -> nil
        shown -> unless menu?(shown), do: put(s, row.name, l, %{"step" => "look"})
      end
    end
  end

  defp step(s, list, row, %{"step" => "press"} = l), do: press(s, list, row, l)

  defp step(s, _list, row, %{"step" => "unknown"} = l) do
    case screen(s, row) do
      :unread ->
        nil

      shown ->
        if menu?(shown),
          do:
            ask(s, row, l, "a press whose outcome is unknown, and the menu still shown", %{
              "deadline" => nil
            }),
          else: put(s, row.name, l, %{"step" => "look"})
    end
  end

  defp step(s, list, row, %{"step" => "own"} = l) do
    case screen(s, row) do
      %{state: :usage_limit_wait} ->
        if due?(s, l),
          do:
            ask(s, row, l, "Claude Code's own wait still shown past the reset", %{
              "deadline" => nil
            }),
          else: away(s, list, row, l)

      %{state: :running} ->
        nil

      :unread ->
        if Agents.running?(row), do: nil, else: put(s, row.name, l, %{"step" => "look"})

      _ended ->
        put(s, row.name, l, %{"step" => "look"})
    end
  end

  defp step(s, list, row, %{"step" => "idle"} = l) do
    goes = l["goes"] || 0

    cond do
      not due?(s, l) ->
        away(s, list, row, l)

      goes >= s.bound ->
        ask(s, row, l, "#{goes} go-ons in a row each hit a limit again")

      true ->
        goes = if l["noted"] != l["until"], do: goes + 1, else: goes
        put(s, row.name, l, %{"step" => "send", "goes" => goes, "noted" => l["until"]})
    end
  end

  defp step(s, list, row, %{"step" => "send"} = l), do: send_word(s, list, row, l)
  defp step(s, _list, row, %{"step" => "move"} = l), do: move(s, row, l)
  defp step(s, _list, row, %{"step" => "prompt"} = l), do: deadline(s, row, l)
  defp step(_s, _list, _row, _waits), do: nil

  # Limit.tla's Away, before the reset: a reset more than `move_after:` away and another
  # account with room (`room:`), once per limit (the row's `away`). A delegate moves on its
  # own: the remedy `move` of kind `limit_far`, on the list and within its cap, claimed first.
  # A main never does on its own: its `limit` prompt opens, offering the move beside the wait.
  # A delegate with no account to move to says why on its row (F-416b), and waits for the reset.
  defp away(s, list, row, l) do
    case move_to(s, row, l) do
      {:ok, to} when row.kind == "main" ->
        why = "its limit resets in more than #{div(s.move_after, 60_000)} min"
        ask(s, row, l, why, pooled(row, l, %{"away" => l["until"], "move_to" => to}))

      {:ok, to} ->
        own_move(s, list, row, l, to)

      {outcome, why} when outcome in [:refused, :unknown] and row.kind == "delegate" ->
        why = with {:kept_for_mains, at} <- why, do: CodingAgentFramework.Usage.kept_words(at)
        text = "no account to move to: #{if is_binary(why), do: why, else: inspect(why)}"
        if l["why"] != text, do: put(s, row.name, l, %{"why" => text})

      _near_or_asked ->
        nil
    end
  end

  # The account a move of this limit goes to now: `{:ok, to}`, `:asked` when this limit was
  # offered or claimed already (the row's `away`), `:near` when its reset is `move_after:` away
  # or less, or why no account has room (`room:`'s answer).
  defp move_to(s, row, l) do
    cond do
      l["away"] == l["until"] -> :asked
      l["until"] * 1000 - now(s) <= s.move_after -> :near
      true -> s.room.(row)
    end
  end

  defp own_move(s, list, row, l, to) do
    state = key("limit_far", row, l)

    # The healer's own, or a person's `act` on a state asked for its bound (F-190), as in
    # `send_word/4`.
    with {:ok, sym, actor} <- symptom(s, "limit_far", row, state, l),
         :go <- if(actor == s.actor, do: may_act(s, list, "limit_far", sym), else: :go),
         {:ok, id} <-
           Acts.claim(
             s.acts,
             actor,
             row.name,
             state,
             :move,
             [detail: %{to: to, symptom: state}] ++ healer(s, actor)
           ) do
      l = Map.merge(l, %{"away" => l["until"], "move_to" => to})
      claimed_move(s, id, row, l, if(actor == s.actor, do: "framework", else: actor))
    else
      _shown_asked_or_claimed -> nil
    end
  end

  # Limit.tla's MoveAct, once the claim is on the row: a person's answer is claimed here, as
  # theirs, a new act each time (`menu`); the framework's was claimed by `own_move/5`. Then the
  # move's end, read from its row in `Acts` once the row is no longer moving.
  defp move(s, row, %{"act" => id} = l) when is_integer(id) do
    case Acts.get(s.acts, id) do
      # A row limited by the account's record alone is no longer limited once moved: the
      # limit was the other account's (F-416b, Limit.tla's MoveAct).
      {:ok, %{status: "settled", outcome: "verified"}} ->
        if l["account"] == true,
          do: Sessions.put_limit(s.sessions, row.name, Limit.cleared(l), from: "move"),
          else: put(s, row.name, l, %{"step" => "moved"})

        nil

      {:ok, %{status: status} = act} when status in ["settled", "interrupted"] ->
        why = unmoved(row, act) || "its move did not go: #{act.outcome || status} #{act.reason}"
        ask(s, row, l, why)

      _open_or_unread ->
        nil
    end
  end

  defp move(s, row, l) do
    by = l["by"] || "framework"
    state = key("limit_far", row, l)
    claim = %{state: state, by: by, menu: l["menu"] || 0}
    detail = %{to: l["move_to"], by: by, symptom: state}

    case Acts.claim(s.acts, s.actor, row.name, claim, :move, detail: detail) do
      {:ok, id} -> claimed_move(s, id, row, l, by)
      _claimed -> ask(s, row, l, "its move could not be claimed")
    end
  end

  # F-932: a move whose target account could not be checked moved nothing, and its claim is
  # free, so the prompt says so and that it may be asked again, not an outcome to guess at.
  defp unmoved(row, %{outcome: "failed", reason: reason}) when is_binary(reason) do
    case JSON.decode(reason) do
      {:ok, ["kept_for_mains", at]} ->
        "#{row.name} was not moved: #{CodingAgentFramework.Usage.kept_words(at)}."

      {:ok, ["unknown", [why, _]]} when why in ["usable", "none_usable"] ->
        "#{row.name} was not moved: its account could not be checked. Try again."

      _other ->
        nil
    end
  end

  defp unmoved(_row, _act), do: nil

  # The claim on the row first, then the word to go on stored, so the move's resume carries it
  # as its first row (F-191, `Move.tla`'s WordStored), then the `Mover`. A refusal or an unknown
  # answer is the `limit` prompt, never a second move.
  defp claimed_move(s, id, row, l, by) do
    l = Map.merge(l, %{"step" => "move", "act" => id})

    with {:ok, _} <-
           Sessions.put_limit(s.sessions, row.name, l, from: Limit.step(Agents.limit(row))),
         {:ok, _} <- held_word(s, row, l) do
      case s.move.(by, row.name, l["move_to"], id) do
        {:ok, _} ->
          id

        {_refused_or_unknown, why} ->
          ask(s, row, l, "its move was not begun: #{inspect(why)}")
          id
      end
    else
      not_stored ->
        Acts.settle(s.acts, id, :failed, reason: {:word, not_stored})
        ask(s, row, l, "its word to go on was not stored: #{inspect(not_stored)}")
        id
    end
  end

  # The word to go on, stored before the move under the limit's key, held while the agent is
  # limited: a delegate's as `Delegates`' word (no resume of its own; a finished one's too, its
  # report left taken, F-415), a main's as a notice through `Mailbox`.
  # A row limited by the account's record alone has no turn to go on: no word (F-416b).
  defp held_word(_s, _row, %{"account" => true}), do: {:ok, :none}

  defp held_word(s, row, l) do
    key = "limit:#{row.name}:#{l["until"]}"

    if delegate?(row),
      do: s.go_on.(row.name, @word, key, resume: false),
      else: s.word.(row.name, @word, key)
  end

  # Limit.tla's Look: the screen as it is now decides the phase.
  defp look(s, _list, row, l) do
    if Agents.headless?(row) or not Agents.running?(row) do
      put(s, row.name, l, %{"step" => "idle"})
    else
      case screen(s, row) do
        %{state: :usage_limit_wait} ->
          put(s, row.name, l, %{"step" => "own"})

        %{state: :dialog, kind: :usage_limit_menu, options: options} ->
          menu(s, row, l, options)

        %{state: state} when state in [:idle, :exited] ->
          put(s, row.name, l, %{"step" => "idle"})

        unplaced ->
          look_bound(s, row, l, unplaced)
      end
    end
  end

  # Limit.tla's LookBound (F-416a): a screen this cannot place (a footer that says a turn runs,
  # a dialog of another kind, a read that fails) keeps the row at `look` from `look_at`, read
  # again by the timer; past `look_after:` the `limit` prompt opens from the record alone,
  # offering the move where `away/4` would. A main moves only by its answer.
  defp look_bound(s, row, l, shown) do
    cond do
      not is_integer(l["look_at"]) ->
        put(s, row.name, l, %{"look_at" => now(s)})

      now(s) - l["look_at"] >= s.look_after ->
        why = "its screen read #{placed(shown)} for #{div(s.look_after, 60_000)} min"
        ask(s, row, l, why, pooled(row, l, offer(s, row, l)))

      true ->
        nil
    end
  end

  # A main offered its move is asked in its account's one prompt (F-416c, Limit.tla's Away and
  # LookBound): `pool`, `<account>:<until>`, names it, and `Prompts` lists the mains of a pool
  # as one prompt in place of one each. A delegate, or a prompt with no move offered, is its own.
  defp pooled(%{kind: "main"} = row, l, %{"move_to" => _} = fields),
    do: Map.put(fields, "pool", "#{row.account}:#{l["until"]}")

  defp pooled(_row, _l, fields), do: fields

  defp placed(:unread), do: "as nothing it could place"
  defp placed(%{state: :dialog, kind: kind}), do: "as a dialog of kind #{kind}"
  defp placed(%{state: state}), do: "as #{state}"
  defp placed(_other), do: "as nothing it could place"

  defp offer(s, row, l) do
    case move_to(s, row, l) do
      {:ok, to} -> %{"away" => l["until"], "move_to" => to}
      _near_or_no_room -> %{}
    end
  end

  defp menu(s, row, l, options) do
    stop = Limit.stop_label(options)

    cond do
      stop == nil ->
        ask(s, row, l, "the menu shows no option to stop and wait")

      l["spend"] == true ->
        put(s, row.name, l, %{
          "step" => "credits",
          "options" => options,
          "deadline" => now(s) + s.credits
        })

      true ->
        put(s, row.name, l, %{
          "step" => "press",
          "label" => stop,
          "options" => options,
          "by" => nil
        })
    end
  end

  # Limit.tla's Press, on the one shape: a person's answer is pressed as theirs; the
  # framework's own press is the remedy `press_stop`, on the list and within its cap.
  defp press(s, list, row, l) do
    state = key("limit_menu", row, l)
    # Each record's menu, and each person's clear of a press, is a new state to claim.
    claim = %{state: state, line: l["line"], menu: l["menu"] || 0}

    with {:go, actor} <-
           if(is_binary(l["by"]), do: {:go, s.actor}, else: own_press(s, list, row, state, l)),
         detail = Map.put(by(s, l, actor), :symptom, state),
         {:ok, id} <-
           Acts.claim(
             s.acts,
             actor,
             row.name,
             claim,
             :press_stop,
             [detail: detail] ++ healer(s, actor)
           ) do
      case s.press.(row.name, l["label"]) do
        {:ok, _} ->
          Acts.settle(s.acts, id, :recovered, answer: "sent", acted: true)
          put(s, row.name, l, %{"step" => "idle"})

        # The screen moved first (a person at the viewer): read again, as Limit.tla's Press.
        {:refused, {:screen, _} = why} ->
          Acts.settle(s.acts, id, :failed, reason: {:refused, why})
          put(s, row.name, l, %{"step" => "look"})

        # Any other refusal pressed nothing, and its state is claimed: a person's (Heal's Ask).
        {:refused, why} ->
          Acts.settle(s.acts, id, :failed, reason: {:refused, why})
          ask(s, row, l, "its press was refused: #{inspect(why)}")

        {_unknown, why} ->
          Acts.settle(s.acts, id, :unknown, reason: {:unknown, why}, acted: true)
          put(s, row.name, l, %{"step" => "unknown"})
      end

      id
    else
      _shown_asked_or_claimed -> nil
    end
  end

  defp own_press(s, list, row, state, l) do
    with {:ok, sym, actor} <- symptom(s, "limit_menu", row, state, l),
         :go <- if(actor == s.actor, do: may_act(s, list, "limit_menu", sym), else: :go),
         do: {:go, actor}
  end

  # Limit.tla's Send: the word stored once under its key, a gone process resumed with it. A
  # word sent again after one that failed (`retry`) is a new claim.
  defp send_word(s, list, row, l) do
    state = key("limit_reset", row, l)
    claim = if is_integer(l["retry"]), do: "#{state}:retry-#{l["retry"]}", else: state

    with {:ok, sym, actor} <- symptom(s, "limit_reset", row, state, l),
         :go <- if(actor == s.actor, do: may_act(s, list, "limit_reset", sym), else: :go),
         {:ok, id} <-
           Acts.claim(
             s.acts,
             actor,
             row.name,
             claim,
             :go_on,
             [detail: %{symptom: state}] ++ healer(s, actor)
           ) do
      key = "limit:#{row.name}:#{l["until"]}"
      if delegate?(row), do: delegate_word(s, id, row, l, key), else: own_word(s, id, row, l, key)
      id
    else
      _shown_asked_or_claimed -> nil
    end
  end

  # A delegate's word is `Delegates`' (F-186's new-1; an interactive one's too, F-187's new-2):
  # it stores the word as the delegate's word to go on, whose turn's reply is its report, and
  # resumes a gone process with it under its start's lease, not as the resume after a kill.
  defp delegate?(row), do: row.kind == "delegate"

  defp delegate_word(s, id, row, l, key) do
    case s.go_on.(row.name, @word, key, []) do
      {:ok, answer} ->
        Acts.settle(s.acts, id, :recovered, answer: inspect(answer), acted: true)
        put(s, row.name, l, %{"step" => "word"})

      # `Delegates` reads the delegate's turn again as it takes the word, later than this check
      # read it, and finds no turn at the limit: it went on by itself (F-566, Limit.tla's
      # WordFails only while no turn ran). No person is asked: the row waits at `word` for the
      # turn this healer has not read yet, and Continued clears it once it does. The claim
      # stored nothing, so its state is free for a later limit with the same reset.
      {:refused, {:not_limited, what} = why} when what != :unread ->
        Acts.settle(s.acts, id, :not_verified, answer: {:refused, why}, free: true)
        put(s, row.name, l, %{"step" => "word"})

      {:refused, why} ->
        Acts.settle(s.acts, id, :failed, reason: {:refused, why}, acted: true)
        ask(s, row, l, "its word to go on was refused: #{inspect(why)}")

      {_unknown, why} ->
        Acts.settle(s.acts, id, :unknown, reason: {:unknown, why}, acted: true)
        ask(s, row, l, "its word's outcome is unknown")
    end
  end

  defp own_word(s, id, row, l, key) do
    case s.word.(row.name, @word, key) do
      {:ok, stored} ->
        resumed = if Agents.running?(row), do: :none, else: s.resume.(row)

        case resumed do
          {:unknown, why} ->
            Acts.settle(s.acts, id, :unknown, reason: {:resume, why}, acted: true)
            ask(s, row, l, "its resume's outcome is unknown")

          {:refused, why} ->
            Acts.settle(s.acts, id, :failed, reason: {:resume, why}, acted: true)
            ask(s, row, l, "its resume was refused: #{inspect(why)}")

          _ok_or_none ->
            Acts.settle(s.acts, id, :recovered, answer: inspect(stored), acted: true)
            put(s, row.name, l, %{"step" => "word"})
        end

      {:refused, why} ->
        Acts.settle(s.acts, id, :failed, reason: {:refused, why})
        ask(s, row, l, "its word was refused: #{inspect(why)}")

      {_unknown, why} ->
        Acts.settle(s.acts, id, :unknown, reason: {:unknown, why}, acted: true)
        ask(s, row, l, "its word's outcome is unknown")
    end
  end

  defp symptom(s, kind, row, state, l) do
    sym = %{
      kind: kind,
      target: row.name,
      state: state,
      source: s.actor,
      since: now(s),
      evidence: %{until: l["until"], window: l["window"], step: l["step"]}
    }

    # The healer's own, or for a state asked for its bound that a person answered `act`
    # (F-189's new-7), that person's, once: `Acts`' claim on the state lets one in.
    recorded = Watch.record(s.watch, sym)

    case Watch.acting(recorded, s.actor) do
      nil -> {:shown, recorded}
      actor -> {:ok, sym, actor}
    end
  end

  # The list's entry and its cap, a fold of this healer's rows of that remedy in the bound.
  defp may_act(s, list, kind, sym) do
    case list[kind] do
      %{remedy: remedy, allowed: true, cap: cap, bound: bound} when is_binary(remedy) ->
        from = now(s) - bound

        case Acts.rows(s.acts, actor: s.actor, act: remedy, since: from) do
          {:ok, rows} ->
            if Enum.count(rows, &(&1.claimed_at >= from)) >= cap,
              do: watch_ask(s, sym, {:cap, cap, bound}),
              else: :go

          _unread ->
            :wait
        end

      %{remedy: remedy} when is_binary(remedy) ->
        watch_ask(s, sym, :not_on_list)

      _none ->
        :wait
    end
  end

  defp watch_ask(s, sym, why) do
    Watch.ask(s.watch, Map.take(sym, [:kind, :target, :state]), why)
    :asked
  end

  # Limit.tla's AccountDeadline and PromptDeadline (F-441): a `limit` prompt no one answered, the
  # account's or the agent's own, moves nothing (F-1089). At the reset plus the margin, and at its
  # own deadline, it goes on by itself where `goes_on?/3` lets it: from `idle`, or, after a word of
  # this limit failed, its word sent again as one more go-on (`retry`). A prompt written before
  # prompts had deadlines gets one, once, from when its row was last written; one of the account's
  # prompt written when its deadline moved a main gets the reset's. A check that acted checks
  # again, so the next phase goes at once.
  defp deadline(s, row, l) do
    past? = is_integer(l["deadline"]) and now(s) >= l["deadline"]

    cond do
      not Map.has_key?(l, "deadline") or early?(s, l) ->
        at = deadline_for(s, l, Map.get(row, :updated_at) || now(s))
        put(s, row.name, l, Map.put(Map.take(l, ["pool"]), "deadline", at))
        send(self(), :check)

      due?(s, l) and past? ->
        case goes_on(s, row, l) do
          nil -> nil
          fields -> put(s, row.name, l, fields)
        end

      true ->
        nil
    end

    nil
  end

  defp early?(s, l) do
    pooled?(l) and l["noted"] != l["until"] and is_integer(l["deadline"]) and
      l["deadline"] < l["until"] * 1000 + s.margin
  end

  defp pooled?(l), do: is_binary(l["pool"]) and is_binary(l["move_to"])

  # Limit.tla's GoesOnAt, by what the reading saw: the fields that go on, or nil. Below the bound,
  # not a row limited by the account's record alone, and the process gone or headless, or the
  # screen read as an ended turn. The menu, Claude Code's own wait and a screen it could not
  # place stay a person's (F-441c): the transcript's witness says no turn ran yet, never that
  # none will, so only F-441b's read at delivery may lift it. After a word of this limit failed
  # (`noted`), its word again. The same write marks the row `deadline_went`, this limit's
  # `until`, so `Prompts` closes the prompt as the default (F-441c).
  defp goes_on(s, row, l) do
    went = %{"deadline_went" => l["until"]}

    seen =
      cond do
        l["account"] == true or (l["goes"] || 0) >= s.bound -> :no
        Agents.headless?(row) or not Agents.running?(row) -> :ended
        true -> seen(s, row)
      end

    cond do
      seen == :no ->
        nil

      l["noted"] == l["until"] ->
        send(self(), :check)
        retry = (l["retry"] || 0) + 1
        Map.merge(went, %{"step" => "send", "goes" => (l["goes"] || 0) + 1, "retry" => retry})

      true ->
        send(self(), :check)
        Map.put(went, "step", "idle")
    end
  end

  defp seen(s, row) do
    case screen(s, row) do
      %{state: state} when state in [:idle, :exited] -> :ended
      _menu_own_wait_or_unplaced -> :no
    end
  end

  # The `limit` prompt on the row, with its deadline (`deadline_for/3`, F-441), unless a caller
  # names one (nil for a screen only a person may end). Past the go-ons' bound the prompt is a
  # person's, and the operator sees it as the symptom `stuck_limit`.
  defp ask(s, row, l, why, fields \\ %{}) do
    asked = Map.merge(l, fields)

    deadline =
      if Map.has_key?(fields, "deadline"),
        do: fields["deadline"],
        else: deadline_for(s, asked, now(s))

    if asked["account"] != true and (asked["goes"] || 0) >= s.bound,
      do: record_stuck(s, row, asked, asked["goes"])

    # A new prompt has no deadline acted on yet: a mark from an earlier prompt of this limit
    # (its word failed after the deadline sent it) is not this one's.
    opened = %{"step" => "prompt", "why" => why, "deadline" => deadline, "deadline_went" => nil}
    fields = Map.merge(opened, fields)
    put(s, row.name, l, fields)
  end

  # A prompt's deadline, asked at `from` (ms): none past the go-ons' bound or for a row limited by the account's record alone; after a
  # word of this limit failed, the next `look_after:`; else the reset plus the margin.
  defp deadline_for(s, l, from) do
    cond do
      l["account"] == true or (l["goes"] || 0) >= s.bound -> nil
      l["noted"] == l["until"] -> from + s.look_after
      true -> l["until"] * 1000 + s.margin
    end
  end

  # A phase written from the step this check read; a person's answer meanwhile wins. A row that
  # leaves `look` drops the time it began there, so its next `look` is bounded afresh. A write
  # that does not name the account's prompt (`pool`, F-416c) takes the row out of it, so a later
  # prompt of its own (a move that did not go) is its own.
  defp put(s, name, l, fields) do
    new = Map.merge(l, fields)
    new = if new["step"] == "look", do: new, else: Map.delete(new, "look_at")
    new = if Map.has_key?(fields, "pool"), do: new, else: Map.delete(new, "pool")

    case Sessions.put_limit(s.sessions, name, new, from: l["step"]) do
      {:ok, _} ->
        nil

      other ->
        Logger.debug("limits: #{name} not moved to #{inspect(fields)}: #{inspect(other)}")
        nil
    end
  end

  # Share.tla's Claim and Hand (F-686): each delegate on an account at or over the share, by
  # `Usage`'s weekly reading, moves before a limit holds it; a main is asked first
  # (`share_main/6`). The claim of its crossing is `Acts`' once-only claim, so a restart, a
  # refusal or a failed move never moves it again from that window; a reset is a new window and a
  # new state. At most `share_cap:` are open at once.
  defp share(s, list) do
    readings = readings(s)
    now = now(s)

    with {:ok, rows} <- Acts.rows(s.acts, actor: s.actor, act: "move", since: now - @week) do
      mine = Enum.filter(rows, &String.starts_with?(&1.state || "", "share_move:"))
      claimed = MapSet.new(mine, & &1.state)
      open = Enum.count(mine, &(&1.status in ["claimed", "acted"]))

      {mains, delegates} =
        s.agents
        |> Agents.with_status(["running"])
        |> Enum.filter(&(&1.kind in ["main", "delegate"] and &1.move == nil))
        |> Enum.split_with(&(&1.kind == "main"))

      due =
        for row <- delegates,
            state = share_state(s, row, readings[row.account], now),
            do: {row, state}

      Watch.pass(s.watch, {s.actor, "share_move"}, %{
        targets: Enum.map(due, fn {row, _} -> row.name end),
        states: Enum.map(due, fn {_, state} -> state end)
      })

      asked = Enum.map(mains, &tidied(s, &1, readings, now))
      share_stays(s, asked)

      crossed =
        for row <- asked,
            state = share_state(s, row, readings[row.account], now),
            do: {row, state}

      Enum.reduce(due ++ crossed, [], fn {row, state}, acted ->
        claimed? = state in claimed
        room? = open + length(acted) < s.share_cap

        id =
          cond do
            row.kind == "main" -> share_main(s, row, claimed?, room?, readings, now)
            room? and not claimed? -> share_move(s, list, row, state, readings, now)
            true -> nil
          end

        acted ++ List.wrap(id)
      end)
    else
      _unread -> []
    end
  end

  # Share.tla's Outdated and Unsaid (F-1089), on each account the main was asked about: an entry
  # whose window reset goes, and a yes not yet acted on is a question again once a limit holds the
  # main, whose own prompt may ask now, or a person moved it. Answers the row as it is then.
  defp tidied(s, row, readings, now) do
    Enum.reduce(Share.of(row), row, fn {account, entry}, row ->
      at = (readings[account] || %{})[:resets_at]

      cond do
        entry["until"] * 1000 <= now or
            (is_integer(at) and at * 1000 > now and not Reading.same_window?(at, entry["until"])) ->
          put_share(s, row, account, nil)

        entry["step"] == "yes" and (account != row.account or Agents.limit(row) != nil) ->
          put_share(s, row, account, %{entry | "step" => "ask"})

        true ->
          row
      end
    end)
  end

  # A write from the entry this check read: a person's answer taken meanwhile wins.
  defp put_share(s, row, account, entry) do
    case Sessions.put_share(s.sessions, row.name, account, entry, Share.of(row)[account]) do
      {:ok, row} -> row
      _not_written -> row
    end
  end

  # A main at its crossing (F-1089, Share.tla's Offer and Yes): never asked, its prompt opens,
  # naming the account the pick gives now; answered "move", it moves, within `share_cap:`. Nothing
  # else moves it. The allow-list is for what the framework does alone, so it holds neither back.
  defp share_main(s, row, claimed?, room?, readings, now) do
    case Share.entry(row) do
      nil when not claimed? -> share_ask(s, row, readings, now)
      %{"step" => "yes"} = entry when room? -> share_yes(s, row, entry, readings, now)
      _asked_or_settled -> nil
    end
  end

  defp share_ask(s, row, readings, now) do
    from = readings[row.account]

    with {:ok, to} when to != row.account <- s.room.(row),
         true <- roomier?(s, readings[to], from, now) do
      put_share(s, row, row.account, %{
        "until" => from.resets_at,
        "to" => to,
        "used" => from.used,
        "opened_at" => now,
        "step" => "ask"
      })
    end

    nil
  end

  # The yes, taken once by the crossing's claim. The account agreed to is read again by the rule
  # that named it; with no room there, or refused by the `Mover`, the main stays, and the symptom
  # `share_stays` says why: no other account was agreed to.
  defp share_yes(s, row, %{"to" => to, "by" => by} = entry, readings, now) do
    from = row.account
    state = "share_move:#{row.name}:#{from}:#{entry["until"]}"
    detail = %{to: to, by: by, symptom: state, used: readings[from].used}

    with :clear <- share_screen(s, row),
         {:ok, id} <- Acts.claim(s.acts, s.actor, row.name, state, :move, detail: detail) do
      row = put_share(s, row, from, %{entry | "step" => "done"})

      answer =
        with {:ok, ^to} <-
               Usage.pick(readings, [to], div(now, 1000), model: Map.get(row, :model)),
             true <- roomier?(s, readings[to], readings[from], now) do
          s.move.(by, row.name, to, id)
        else
          _no_room ->
            Acts.settle(s.acts, id, :failed, reason: {:refused, {:no_room, to}})
            {:refused, {:no_room, to}}
        end

      case answer do
        {:ok, _} ->
          nil

        {_refused_or_unknown, why} ->
          stays = %{"step" => "stays", "why" => inspect(why)}
          put_share(s, row, from, Map.merge(entry, stays))
      end

      id
    else
      {:refused, _claimed} ->
        put_share(s, row, from, %{entry | "step" => "done"})
        nil

      _dialog_unread_or_unknown ->
        nil
    end
  end

  # The symptom `share_stays`, shown only, while the main is on the account it could not leave.
  defp share_stays(s, mains) do
    shown =
      for row <- mains, %{"step" => "stays"} = e <- [Share.entry(row)] do
        state = "share_stays:#{row.name}:#{row.account}:#{e["until"]}"

        Watch.record(s.watch, %{
          kind: "share_stays",
          target: row.name,
          state: state,
          source: s.actor,
          since: now(s),
          evidence: %{account: row.account, to: e["to"], why: e["why"], until: e["until"]}
        })

        {row.name, state}
      end

    {targets, states} = Enum.unzip(shown)
    Watch.pass(s.watch, {s.actor, "share_stays"}, %{targets: targets, states: states})
  end

  # The crossing an agent is due to move from, or nil: an agent running, not moving and not
  # held by a limit (the limit's own remedies are its), on an account whose weekly window reads
  # at or over the share and has not reset.
  defp share_state(s, row, r, now) do
    if row.kind in ["main", "delegate"] and row.status == "running" and row.move == nil and
         Agents.limit(row) == nil and is_map(r) and is_number(r[:used]) and
         r.used >= s.share * 100 and is_integer(r[:resets_at]) and r.resets_at * 1000 > now,
       do: "share_move:#{row.name}:#{row.account}:#{r.resets_at}"
  end

  defp share_move(s, list, row, state, readings, now) do
    from = row.account
    l = %{"until" => readings[from].resets_at, "window" => "seven_day", "step" => "share"}

    with :clear <- share_screen(s, row),
         {:ok, to} when to != from <- s.room.(row),
         true <- roomier?(s, readings[to], readings[from], now),
         {:ok, sym, actor} <- symptom(s, "share_move", row, state, l),
         :go <- if(actor == s.actor, do: may_act(s, list, "share_move", sym), else: :go),
         detail = %{to: to, symptom: state, used: readings[from].used},
         {:ok, id} <-
           Acts.claim(s.acts, actor, row.name, state, :move, [detail: detail] ++ healer(s, actor)) do
      by = if actor == s.actor, do: "framework", else: actor
      # The Mover settles the claim, a refusal included; its answer is read from `Acts`.
      s.move.(by, row.name, to, id)
      id
    else
      _not_moved -> nil
    end
  end

  # A dialog open on the screen is a person's or another remedy's; a screen not read is left
  # too. A headless agent has no screen.
  defp share_screen(s, row) do
    if Agents.headless?(row) do
      :clear
    else
      case s.look.(row) do
        {:ok, %{state: :dialog}} -> :dialog
        {:ok, %{}} -> :clear
        _unread -> :unread
      end
    end
  end

  # The target is below the share and has more room than the source, so no agent goes back to
  # an account it left in the same window (Share.tla's NoPingPong, MoreRoom).
  defp roomier?(s, to, from, now) do
    secs = div(now, 1000)
    below = not is_map(to) or not is_number(to[:used]) or to.used < s.share * 100

    below and
      case {Room.room(to, secs), Room.room(from, secs)} do
        {{:room, a}, {:room, b}} -> a > b
        {{:room, _}, {:spent, _}} -> true
        _spent -> false
      end
  end

  # The states each kind reads now: one per agent's limit; the others pass.
  defp pass(s, rows) do
    limited = for row <- rows, l = Agents.limit(row), do: {row, l}

    for kind <- ~w(limited limit_menu limit_reset limit_far stuck_limit) do
      # A main never moves for `limit_far` but by its own prompt (F-1089), so one asked in the
      # `Watch` by an earlier build passes.
      limited = for {row, _} = pair <- limited, kind != "limit_far" or delegate?(row), do: pair

      present = %{
        targets: Enum.map(limited, fn {row, _} -> row.name end),
        states: Enum.map(limited, fn {row, l} -> key(kind, row, l) end)
      }

      Watch.pass(s.watch, {s.actor, kind}, present)
    end
  end

  # One timer, to the earliest reset plus the margin or deadline still to come.
  defp wake(s, rows) do
    if s.timer, do: Process.cancel_timer(s.timer)
    now = now(s)

    times =
      for row <- rows,
          l = Agents.limit(row),
          at <- List.wrap(at(s, l)),
          is_integer(at) and at > now,
          do: at

    # A main's share prompt ends at its window's reset; a yes that waits on a dialog looks again.
    times =
      times ++
        for row <- rows,
            {_account, e} <- Share.of(row),
            at <- [e["until"] * 1000, if(e["step"] == "yes", do: now + s.look_after)],
            is_integer(at) and at > now,
            do: at

    timer = if times != [], do: Process.send_after(self(), :check, Enum.min(times) - now)
    %{s | timer: timer}
  end

  defp at(s, %{"step" => step} = l) when step in ["idle", "own"], do: l["until"] * 1000 + s.margin
  defp at(_s, %{"step" => "credits"} = l), do: l["deadline"]
  defp at(s, %{"step" => "look", "look_at" => at}) when is_integer(at), do: at + s.look_after
  # A prompt wakes at its deadline and at the reset plus the margin. One past its deadline that
  # is still a prompt (a screen read as the menu, an own wait or not at all) looks again every
  # `look_after:`, so a screen read later as an ended turn goes on (F-441c).
  defp at(s, %{"step" => "prompt"} = l) do
    past? = is_integer(l["deadline"]) and now(s) >= l["deadline"]
    [l["deadline"], l["until"] * 1000 + s.margin, if(past?, do: now(s) + s.look_after)]
  end

  defp at(_s, _l), do: nil

  defp due?(s, l), do: now(s) >= l["until"] * 1000 + s.margin

  # The account's record no longer holds the mark's limit, of the account or of the mark's model.
  # With no record read, nothing is known, so the mark stays.
  defp dropped?(s, row, l) do
    case s.usage.() do
      {:ok, %{readings: readings}} ->
        r = readings[row.account] || %{}

        case l["model"] do
          nil -> r[:limited_until] != l["until"]
          family -> (Record.models(r[:model_limits])[family] || %{})["until"] != l["until"]
        end

      _unread ->
        false
    end
  end

  # The limit in force at `now` (ms) on the account's reading `r` that holds the row's model,
  # the account's own or its model family's, whichever resets last: the row waits for both.
  # Answers `{family, limit}`, family nil for the account's, or nil for none.
  defp holding(nil, _row, _now), do: nil

  defp holding(r, row, now) do
    account =
      if is_integer(r[:limited_until]),
        do: [
          {nil, %{until: r.limited_until, window: r[:limit_window], spend: r[:can_spend] == true}}
        ],
        else: []

    models =
      for {family, %{"until" => until} = m} <- Record.models(r[:model_limits]),
          Record.holds?(family, Map.get(row, :model)),
          do: {family, %{until: until, window: m["window"], spend: m["can_spend"] == true}}

    (account ++ models)
    |> Enum.filter(fn {_, l} -> is_integer(l.until) and l.until * 1000 > now end)
    |> Enum.max_by(fn {_, l} -> l.until end, fn -> nil end)
  end

  defp readings(s) do
    case s.usage.() do
      {:ok, %{readings: readings}} -> readings
      _unread -> %{}
    end
  end

  defp screen(s, row) do
    case s.look.(row) do
      {:ok, screen} -> screen
      _ -> :unread
    end
  end

  defp menu?(%{state: :dialog, kind: :usage_limit_menu}), do: true
  defp menu?(_), do: false

  # Who a press is for: the `limit` prompt's answerer, else the claim's actor, a person's `act`
  # (F-192's new-2) or the framework's own.
  defp by(_s, %{"by" => by}, _actor) when is_binary(by), do: %{by: by}
  defp by(%{actor: actor}, _l, actor), do: %{by: "framework"}
  defp by(_s, _l, person), do: %{by: person}

  # A person's claim names this healer, whose restart closes it if cut (F-192).
  defp healer(%{actor: actor}, actor), do: []
  defp healer(s, _person), do: [healer: s.actor]

  defp key(kind, row, l), do: "#{kind}:#{row.name}:#{l["until"]}"

  defp now(s), do: s.clock.()
end
