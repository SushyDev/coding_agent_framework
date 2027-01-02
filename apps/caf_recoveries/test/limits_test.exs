defmodule CodingAgentFramework.LimitsTest do
  @moduledoc """
  The usage limit's healer (`Limits`) on real `Acts`, `Watch` and `Sessions` files in this
  test's own directory, against `model/tla/Limit.tla`. The agent rows are written as `Sessions`
  leaves a running one, with no pid, so its settle decides nothing about them. The transcript's
  row, the screen, the press, the word and the resume are stand-ins the test sets, each call
  told to the test; their own contracts are `TranscriptsTest`'s, `ScreenTest`'s, `InletTest`'s
  and `MailboxTest`'s. A clock the test moves is every part's, so no test sleeps. Each test
  names the property of `Limit.tla` it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, AskingMains, Limits, Mains, Sessions, Watch}
  alias CodingAgentFramework.Mains.{Question, Starts}
  alias CodingAgentFramework.Sessions.{Agents, Share}
  alias CodingAgentFramework.Tmux.Fake

  doctest Limits

  @until 1_000_100
  @margin 1_000
  @stop "Stop and wait for limit to reset"
  @wait "Wait here, then continue automatically at 9pm"
  @menu %{state: :dialog, kind: :usage_limit_menu, options: [@stop, @wait, "Upgrade your plan"]}

  setup do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    time = :counters.new(1, [:atomics])
    :counters.put(time, 1, 1_000_000_000)
    clock = fn -> :counters.get(time, 1) end

    {:ok, acts} =
      Acts.start_link(db: db, start_id: "s1", host: "test", instance: "a", clock: clock)

    {:ok, watch} = Watch.start_link(db: db, remedies: Watch.default_remedies(), clock: clock)
    {:ok, fake} = Fake.start_link(key: {"test", "fake"})
    tmux = Fake.new(fake, {"test", "fake"})
    File.mkdir_p!(Path.join(dir, "d"))

    {:ok, sessions} =
      Sessions.start_link(programs: programs(), dir: Path.join(dir, "d"), tmux: tmux, db: db)

    {:ok, table} = Sessions.Table.open(db)
    {:ok, agents} = Sessions.Agents.open(db, "test")
    {:ok, world} = Agent.start_link(fn -> %{screen: {:ok, @menu}, press: {:ok, :sent}} end)

    %{
      acts: acts,
      watch: watch,
      sessions: sessions,
      table: table,
      agents: agents,
      world: world,
      time: time,
      clock: clock,
      dir: dir
    }
  end

  # A running interactive main of the test, with the transcript's row `limit` (nil: none).
  defp agent!(ctx, name, fields \\ []) do
    row = %{host: "test", name: name, socket: name, account: "work", cwd: ctx.dir}
    id = Sessions.Table.starting(ctx.table, Map.merge(row, %{role: "parent", resume: nil}))
    fields = Keyword.merge([status: "running", session_id: "sid-" <> name], fields)
    Sessions.Table.update(ctx.table, id, fields)
    id
  end

  defp healer!(ctx, extra \\ []) do
    me = self()
    w = ctx.world

    opts = [
      agents: ctx.agents,
      sessions: ctx.sessions,
      acts: ctx.acts,
      watch: ctx.watch,
      host: "test",
      margin: @margin,
      credits: 5_000,
      clock: ctx.clock,
      transcript: fn account, sid ->
        send(me, {:read, account, sid})
        found = Enum.find(Agent.get(w, &Map.get(&1, :transcripts, [])), &(&1.session_id == sid))

        Agent.get(w, & &1[:unread]) ||
          if(found, do: {:ok, found}, else: {:refused, :unknown_session})
      end,
      folds: fn -> {:ok, %{rows: Agent.get(w, &Map.get(&1, :folds, []))}} end,
      go_on: fn name, text, key, opts ->
        if opts[:resume] == false,
          do: send(me, {:held, name, text, key}),
          else: send(me, {:go_on, name, text, key})

        Agent.get(w, &Map.get(&1, {:go_on, name}, {:ok, :resumed}))
      end,
      # The Mover's pick and its move, told to the test; the move's end is the test's write of
      # the claim it was handed, as the Mover settles it.
      room: fn _row -> Agent.get(w, &Map.get(&1, :room, {:refused, :no_mover})) end,
      usage: fn -> Agent.get(w, &Map.get(&1, :usage, :unread)) end,
      move: fn actor, name, to, act ->
        send(me, {:move, actor, name, to, act})
        Agent.get(w, &Map.get(&1, {:move, name}, {:ok, %{act: act}}))
      end,
      look: fn row ->
        send(me, {:looked, row.name})
        Agent.get(w, & &1.screen)
      end,
      # The screen after a press is `after`, when the test sets one.
      press: fn name, label ->
        send(me, {:pressed, name, label})
        Agent.get_and_update(w, &{&1.press, Map.put(&1, :screen, Map.get(&1, :after, &1.screen))})
      end,
      word: fn name, text, key ->
        send(me, {:word, name, text, key})
        {:ok, {:queued, 1}}
      end,
      resume: fn row ->
        send(me, {:resumed, row.name})
        {:ok, %{name: row.name}}
      end
    ]

    {:ok, healer} = Limits.start_link(Keyword.merge(opts, extra))
    healer
  end

  # The transcript's last limit line of `name`: its reset, uuid, and whether a turn followed.
  defp hit!(ctx, name, uuid, opts \\ []) do
    record = %{
      "status" => "rejected",
      "resetsAt" => Keyword.get(opts, :until, @until),
      "rateLimitType" => "five_hour",
      "overageStatus" => Keyword.get(opts, :overage, "rejected")
    }

    t = %{
      session_id: "sid-" <> name,
      limit: %{record: record, uuid: uuid, followed: Keyword.get(opts, :followed, false)},
      ends_with_reply: Keyword.get(opts, :ended, false)
    }

    Agent.update(ctx.world, fn w ->
      others = Enum.reject(Map.get(w, :transcripts, []), &(&1.session_id == t.session_id))
      Map.put(w, :transcripts, [t | others])
    end)
  end

  # The transcript's row of `name` with no limit line: its turn ended (a reply last) or runs.
  defp turn!(ctx, name, ended) do
    t = %{session_id: "sid-" <> name, limit: nil, ends_with_reply: ended}

    Agent.update(ctx.world, fn w ->
      others = Enum.reject(Map.get(w, :transcripts, []), &(&1.session_id == t.session_id))
      Map.put(w, :transcripts, [t | others])
    end)
  end

  # `Usage`'s record of the account "work": limited until `until` (s).
  defp usage!(ctx, until) do
    reading = %{limited_until: until, limit_window: "seven_day", can_spend: false}
    Agent.update(ctx.world, &Map.put(&1, :usage, {:ok, %{readings: %{"work" => reading}}}))
  end

  defp screen!(ctx, screen), do: Agent.update(ctx.world, &Map.put(&1, :screen, screen))
  defp limit(ctx, name), do: Agents.limit(Agents.get(ctx.agents, name))
  defp step(ctx, name), do: limit(ctx, name)["step"]

  # Checks until the row's step stops moving: each write is a cue in the app's tree.
  defp settle(healer, ctx, name, n \\ 8) do
    Enum.reduce_while(1..n, step(ctx, name), fn _, before ->
      assert {:ok, _} = Limits.check(healer)
      now = step(ctx, name)
      if now == before, do: {:halt, now}, else: {:cont, now}
    end)
  end

  defp past_reset!(ctx), do: :counters.put(ctx.time, 1, @until * 1000 + @margin)

  # MenuPressedOnce, GoOnOnce and NoAgentLeftLimited: the menu is pressed once, by its stop's
  # label; at the reset plus the margin one word goes, under its key; a turn after it clears.
  test "a check reads each interactive agent's own transcript, and none after an unknown (F-872)",
       ctx do
    agent!(ctx, "app-epic")
    agent!(ctx, "app-other")
    fields = [kind: "delegate", role: "delegate", status: "stopped", reason: "exited"]
    agent!(ctx, "app-delegate", fields)
    healer = healer!(ctx)
    assert {:ok, _} = Limits.check(healer)
    flush()

    assert {:ok, _} = Limits.check(healer)
    assert flush() == [{"work", "sid-app-epic"}, {"work", "sid-app-other"}]

    Agent.update(ctx.world, &Map.put(&1, :unread, {:unknown, :timeout}))
    assert {:ok, _} = Limits.check(healer)
    assert length(flush()) == 1
  end

  # The transcripts read since the last call, sorted.
  defp flush(read \\ []) do
    receive do
      {:read, account, sid} -> flush([{account, sid} | read])
    after
      0 -> Enum.sort(read)
    end
  end

  test "a menu is pressed once, the word goes once at the reset, and a turn clears it", ctx do
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1")
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "idle"
    assert_received {:pressed, "app-epic", @stop}
    refute_received {:pressed, _, _}
    assert %{"until" => @until, "window" => "five_hour", "line" => "a1"} = limit(ctx, "app-epic")

    assert {:ok, [%{act: "press_stop", outcome: "recovered", state: state}]} =
             Acts.rows(ctx.acts, actor: "limits:test")

    assert state =~ "limit_menu:app-epic:#{@until}"
    assert {:ok, [%{status: "open"}]} = Watch.read(ctx.watch, kind: "limited")

    # Before the reset nothing more goes; after it and the margin, one word.
    assert settle(healer, ctx, "app-epic") == "idle"
    refute_received {:word, _, _, _}
    past_reset!(ctx)

    # The Watch's digest by account (F-193): the account's window and reset, and the agent with
    # how long it has waited since the limit was read.
    waited = @until * 1000 + @margin - 1_000_000_000

    assert {:ok, [%{account: "work", window: "five_hour", until: @until, agents: [agent]}]} =
             Watch.limited(ctx.watch)

    assert %{agent: "app-epic", until: @until, waited: ^waited} = agent
    assert settle(healer, ctx, "app-epic") == "word"
    key = "limit:app-epic:#{@until}"
    assert_received {:word, "app-epic", _text, ^key}
    assert settle(healer, ctx, "app-epic") == "word"
    refute_received {:word, _, _, _}
    refute_received {:resumed, _}
    assert limit(ctx, "app-epic")["goes"] == 1

    # A turn ran after the line: the limit clears, its count kept, and the symptom passes.
    hit!(ctx, "app-epic", "a1", followed: true)
    assert {:ok, _} = Limits.check(healer)
    assert limit(ctx, "app-epic") == nil

    assert Sessions.Limit.of(Agents.get(ctx.agents, "app-epic")) == %{
             "goes" => 1,
             "noted" => @until
           }

    assert {:ok, [%{status: "passed"}]} = Watch.read(ctx.watch, kind: "limited")
    assert {:ok, []} = Watch.limited(ctx.watch)

    # It ended by itself: the go-ons in a row end.
    hit!(ctx, "app-epic", "a1", followed: true, ended: true)
    assert {:ok, _} = Limits.check(healer)
    assert Sessions.Limit.of(Agents.get(ctx.agents, "app-epic")) == nil
  end

  # MenuPressedOnce (RetryUnknown): a press whose outcome is unknown is never made again; the
  # menu still shown is a person's prompt, whose "go on" lets one more press go.
  test "an unknown press is a person's prompt, and only their answer presses again", ctx do
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1")
    Agent.update(ctx.world, &Map.put(&1, :press, {:unknown, {:not_selected, :menu}}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "prompt"
    assert_received {:pressed, "app-epic", @stop}
    refute_received {:pressed, _, _}
    assert limit(ctx, "app-epic")["why"] =~ "unknown"

    # A record read late changes nothing: the prompt stays.
    hit!(ctx, "app-epic", "a2")
    assert settle(healer, ctx, "app-epic") == "prompt"
    refute_received {:pressed, _, _}

    assert {:refused, {:bad, :choice}} =
             Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "spend", "sam")

    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "go_on", "sam")

    assert {:refused, :settled} =
             Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "go_on", "sam")

    Agent.update(ctx.world, &Map.put(&1, :press, {:ok, :sent}))
    assert settle(healer, ctx, "app-epic") == "idle"
    assert_received {:pressed, "app-epic", @stop}

    assert {:ok, [%{outcome: "unknown"}, %{outcome: "recovered"}]} =
             Acts.rows(ctx.acts, actor: "limits:test", act: "press_stop")
  end

  # TrustOwnWait and IgnoreOwnWait: Claude Code's own wait is watched, never typed into; still
  # shown past the reset and the margin, it is a person's prompt; ended with no turn, the
  # screen is read again.
  test "Claude Code's own wait is watched, and asked about only past the reset", ctx do
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1")
    screen!(ctx, {:ok, %{state: :usage_limit_wait, at: "9pm"}})
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "own"
    past_reset!(ctx)
    assert settle(healer, ctx, "app-epic") == "prompt"
    refute_received {:pressed, _, _}
    refute_received {:word, _, _, _}

    # Another agent's wait ended with no turn (an Esc): the stop, and the word at the reset.
    agent!(ctx, "app-api")
    hit!(ctx, "app-api", "b1")
    :counters.put(ctx.time, 1, 1_000_000_000)
    assert settle(healer, ctx, "app-api") == "own"
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    assert settle(healer, ctx, "app-api") == "idle"
    past_reset!(ctx)
    assert settle(healer, ctx, "app-api") == "word"
    assert_received {:word, "app-api", _, _}
  end

  # PromptOpensLimited (F-566, StalePrompt): the incident's shape. An interactive delegate hit
  # the limit, its row read one line; it hit the limit again and went on by itself after the
  # reset, before this check read its transcript. `Delegates` reads the turn as it takes the
  # word, finds it not at the limit, and refuses: that is no person's prompt. The row waits for
  # the turn, and clears once this healer reads it. A refusal whose read failed (`:unread`) is
  # still asked.
  test "a word refused as the delegate went on by itself opens no prompt", ctx do
    for name <- ["app-unit-d", "app-unit-e"], do: agent!(ctx, name, kind: "delegate")
    hit!(ctx, "app-unit-d", "d1")
    hit!(ctx, "app-unit-e", "e1")
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})

    Agent.update(ctx.world, fn w ->
      w
      |> Map.put({:go_on, "app-unit-d"}, {:refused, {:not_limited, :none}})
      |> Map.put({:go_on, "app-unit-e"}, {:refused, {:not_limited, :unread}})
    end)

    healer = healer!(ctx)
    assert settle(healer, ctx, "app-unit-d") == "idle"
    past_reset!(ctx)
    assert settle(healer, ctx, "app-unit-d") == "word"
    assert_received {:go_on, "app-unit-d", _, _}
    refute_received {:go_on, "app-unit-d", _, _}
    assert Sessions.Limit.prompt(limit(ctx, "app-unit-d")) == nil

    assert {:ok, [%{outcome: "not_verified", acted_at: nil}]} =
             Acts.rows(ctx.acts, act: "go_on", target: "app-unit-d")

    # This healer's reading catches up with the turn `Delegates` read: Continued clears it.
    hit!(ctx, "app-unit-d", "d2", followed: true)
    assert settle(healer, ctx, "app-unit-d") == nil
    assert limit(ctx, "app-unit-d") == nil
    refute_received {:go_on, "app-unit-d", _, _}
    assert step(ctx, "app-unit-e") == "prompt"
    assert limit(ctx, "app-unit-e")["why"] =~ "unread"
  end

  # PromptOpensLimited and Continued (F-566): a prompt already open closes once a turn runs after
  # the newest record, even when that record is a later line than the row's, never read onto it.
  # Before, only a turn after the row's own line cleared it: a delegate's prompt stayed open four
  # hours while it worked, and another waited for a person after the CLI went on by itself.
  test "an open prompt closes when the session goes on after a later limit line", ctx do
    agent!(ctx, "app-unit-w", kind: "delegate")
    hit!(ctx, "app-unit-w", "w1")
    screen!(ctx, {:ok, %{state: :usage_limit_wait, at: "9pm"}})
    healer = healer!(ctx)
    assert settle(healer, ctx, "app-unit-w") == "own"
    past_reset!(ctx)
    assert settle(healer, ctx, "app-unit-w") == "prompt"
    assert Sessions.Limit.prompt(limit(ctx, "app-unit-w")) == "limit"

    # Claude Code went on by itself after a second limit line, both read in one check.
    hit!(ctx, "app-unit-w", "w2", followed: true)
    assert {:ok, %{acted: []}} = Limits.check(healer)
    assert limit(ctx, "app-unit-w") == nil
    assert Sessions.Limit.prompt(limit(ctx, "app-unit-w")) == nil
    refute_received {:go_on, _, _, _}
    refute_received {:word, _, _, _}
  end

  # The same before the prompt step: the session went on after a later line before the reset
  # plus the margin, so at the reset no word goes and no prompt opens.
  test "a session that went on after a later limit line gets no word and no prompt", ctx do
    agent!(ctx, "app-unit-v", kind: "delegate")
    hit!(ctx, "app-unit-v", "v1")
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    healer = healer!(ctx)
    assert settle(healer, ctx, "app-unit-v") == "idle"

    hit!(ctx, "app-unit-v", "v2", followed: true)
    past_reset!(ctx)
    assert {:ok, %{acted: []}} = Limits.check(healer)
    assert limit(ctx, "app-unit-v") == nil
    refute_received {:go_on, _, _, _}
    assert {:ok, []} = Acts.rows(ctx.acts, act: "go_on")
  end

  # NeverSpends and DefaultSpends: where the account can spend, a person is asked first; the
  # deadline's default is the stop, and the credits are pressed only as a person's answer.
  test "an account able to spend asks first; its deadline presses the stop", ctx do
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1", overage: "allowed")
    menu = %{@menu | options: [@stop, @wait, "Use usage credits"]}
    screen!(ctx, {:ok, menu})
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "credits"
    refute_received {:pressed, _, _}
    assert Sessions.Limit.options(limit(ctx, "app-epic")) == [@stop, "Use usage credits"]

    # The deadline passes: the stop, as the framework's.
    :counters.add(ctx.time, 1, 5_000)
    assert settle(healer, ctx, "app-epic") == "idle"
    assert_received {:pressed, "app-epic", @stop}

    # Another agent: a person answers the credits, pressed as theirs.
    agent!(ctx, "app-api")
    hit!(ctx, "app-api", "b1", overage: "allowed")
    assert settle(healer, ctx, "app-api") == "credits"

    assert {:ok, _} =
             Sessions.answer_limit(
               ctx.sessions,
               "app-api",
               "usage_credits",
               "Use usage credits",
               "sam"
             )

    assert settle(healer, ctx, "app-api") == "idle"
    assert_received {:pressed, "app-api", "Use usage credits"}

    assert {:ok, [_, %{detail: detail}]} =
             Acts.rows(ctx.acts, actor: "limits:test", act: "press_stop")

    assert detail =~ "sam"
  end

  # BoundedRetries and NoResumeOnLimited's word by launch: past the bound of go-ons in a row,
  # a person's prompt; a gone process is resumed with its word.
  test "go-ons past the bound are asked, and a gone main is resumed with its word", ctx do
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1")
    healer = healer!(ctx)
    assert settle(healer, ctx, "app-epic") == "idle"

    l = limit(ctx, "app-epic")
    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "app-epic", Map.put(l, "goes", 3))
    past_reset!(ctx)
    assert settle(healer, ctx, "app-epic") == "prompt"
    assert limit(ctx, "app-epic")["why"] =~ "3 go-ons"
    refute_received {:word, _, _, _}

    # F-441's new-1: the bound's prompt has no deadline, and the operator sees `stuck_limit`.
    assert limit(ctx, "app-epic")["deadline"] == nil
    assert {:ok, [%{status: "open", state: stuck}]} = Watch.read(ctx.watch, kind: "stuck_limit")
    assert stuck == "stuck_limit:app-epic:#{@until}"

    agent!(ctx, "app-api", status: "stopped", reason: "exited")
    hit!(ctx, "app-api", "b1")
    assert settle(healer, ctx, "app-api") == "word"
    assert_received {:word, "app-api", _, _}
    assert_received {:resumed, "app-api"}
    refute_received {:pressed, "app-api", _}
  end

  # Limit.tla's Report and Deliver (F-186's new-1): a headless delegate's limit is its stream's
  # result and event; at the reset its word is `Delegates`' (`go_on:`), which stores it and
  # resumes the gone process, never a notice and a resume here. Refused, it is a person's.
  test "a gone headless delegate's word at the reset is Delegates', once", ctx do
    for name <- ["app-unit-a", "app-unit-b"] do
      fields = [kind: "delegate", role: "delegate", status: "stopped", reason: "exited"]
      agent!(ctx, name, fields)
    end

    record = %{"status" => "rejected", "resetsAt" => @until, "rateLimitType" => "five_hour"}

    folds =
      for name <- ["app-unit-a", "app-unit-b"] do
        limit = %{api_error: "usage_limit_reached", user_message_uuids: ["b-" <> name]}
        %{session: "sid-" <> name, idle: true, last_result: limit, rate_limit: record}
      end

    Agent.update(ctx.world, &Map.put(&1, :folds, folds))

    Agent.update(
      ctx.world,
      &Map.put(&1, {:go_on, "app-unit-b"}, {:refused, {:status, "finished"}})
    )

    healer = healer!(ctx)
    assert settle(healer, ctx, "app-unit-a") == "idle"
    refute_received {:looked, _}

    past_reset!(ctx)
    assert settle(healer, ctx, "app-unit-a") == "word"
    key = "limit:app-unit-a:#{@until}"
    assert_received {:go_on, "app-unit-a", _text, ^key}
    assert settle(healer, ctx, "app-unit-a") == "word"
    refute_received {:go_on, "app-unit-a", _, _}
    refute_received {:word, _, _, _}
    refute_received {:resumed, _}

    assert step(ctx, "app-unit-b") == "prompt"
    assert limit(ctx, "app-unit-b")["why"] =~ "refused"
  end

  # Unchecked: a press refused as the screen moved reads it again; refused otherwise, it is a
  # person's, never pressed again in its state.
  test "a press refused is read again, or asked, never made twice", ctx do
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1")
    # A person answered the menu at the viewer just before the press.
    idle = {:ok, %{state: :idle, box: :empty}}
    refused = {:refused, {:screen, %{state: :idle}}}
    Agent.update(ctx.world, &Map.merge(&1, %{press: refused, after: idle}))
    healer = healer!(ctx)
    assert settle(healer, ctx, "app-epic") == "idle"
    assert_received {:pressed, "app-epic", @stop}
    refute_received {:pressed, _, _}

    # A new hit shows the menu again, with a press that fails for another reason.
    menu = {:ok, @menu}

    Agent.update(
      ctx.world,
      &Map.merge(&1, %{press: {:refused, :no_server}, screen: menu, after: menu})
    )

    hit!(ctx, "app-epic", "a2")
    assert settle(healer, ctx, "app-epic") == "prompt"
    assert_received {:pressed, "app-epic", @stop}
    refute_received {:pressed, _, _}
    assert limit(ctx, "app-epic")["why"] =~ "no_server"
  end

  # Limit.tla's Away and MoveAct, MoveOnce (F-191): a delegate whose reset is more than
  # `move_after` away, with another account that has room, moves once per limit: the claim on
  # its row first, the word stored and held, then the Mover's one move, which settles the claim.
  # A move refused is a person's prompt, never a second move; the word then goes at the reset.
  test "a delegate far from its reset moves once, its word first; a refused move is asked", ctx do
    far = 1_000_000 + 3 * 3600
    fields = [kind: "delegate"]
    agent!(ctx, "app-unit-m", fields)
    agent!(ctx, "app-unit-n", fields)
    hit!(ctx, "app-unit-m", "m1", until: far)
    hit!(ctx, "app-unit-n", "n1", until: far)
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    refused = {:refused, {:none_usable, []}}

    Agent.update(
      ctx.world,
      &Map.merge(&1, %{:room => {:ok, "spare"}, {:move, "app-unit-n"} => refused})
    )

    healer = healer!(ctx)

    assert settle(healer, ctx, "app-unit-m") == "move"
    key = "limit:app-unit-m:#{far}"
    assert_received {:held, "app-unit-m", _text, ^key}
    assert_received {:move, "framework", "app-unit-m", "spare", id}
    assert %{"act" => ^id, "move_to" => "spare", "away" => ^far} = limit(ctx, "app-unit-m")

    assert {:ok, %{act: "move", actor: "limits:test", status: "claimed", state: state}} =
             Acts.get(ctx.acts, id)

    assert state =~ "limit_far:app-unit-m:#{far}"

    # The Mover takes the claim as its own and settles it once the agent runs there.
    assert {:ok, _} = Acts.acted(ctx.acts, id)
    assert {:ok, :verified} = Acts.answered(ctx.acts, id, {:ok, "spare"})
    assert settle(healer, ctx, "app-unit-m") == "moved"
    refute_received {:move, _, "app-unit-m", _, _}

    # The other's move was refused: a person's, and no second move after their "go on".
    assert step(ctx, "app-unit-n") == "prompt"
    assert_received {:move, "framework", "app-unit-n", "spare", _}
    assert limit(ctx, "app-unit-n")["why"] =~ "none_usable"
    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-unit-n", "limit", "go_on", "sam")
    assert settle(healer, ctx, "app-unit-n") == "idle"
    refute_received {:move, _, "app-unit-n", _, _}

    # At the reset its word is Delegates' under the same key, stored once.
    :counters.put(ctx.time, 1, far * 1000 + @margin)
    assert settle(healer, ctx, "app-unit-n") == "word"
    key = "limit:app-unit-n:#{far}"
    assert_received {:go_on, "app-unit-n", _, ^key}
  end

  # Limit.tla's Hold and MoveEnds (F-415): a delegate whose report was taken, its session live,
  # a later turn of it at a limit far from its reset. `Delegates.go_on/5` stores its word for a
  # finished row too (`{:ok, :stored}`, `DelegatesInteractiveTest`'s), so it moves once and its
  # record ends `moved`. A word refused (as it was for such a row) is the `limit` prompt.
  test "a finished delegate far from its reset moves once; a word refused is asked", ctx do
    far = 1_000_000 + 3 * 3600
    agent!(ctx, "app-unit-f", kind: "delegate")
    agent!(ctx, "app-unit-g", kind: "delegate")
    hit!(ctx, "app-unit-f", "f1", until: far)
    hit!(ctx, "app-unit-g", "g1", until: far)
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})

    Agent.update(
      ctx.world,
      &Map.merge(&1, %{
        :room => {:ok, "spare"},
        {:go_on, "app-unit-f"} => {:ok, :stored},
        {:go_on, "app-unit-g"} => {:refused, {:status, "finished"}}
      })
    )

    healer = healer!(ctx)
    assert settle(healer, ctx, "app-unit-f") == "move"
    key = "limit:app-unit-f:#{far}"
    assert_received {:held, "app-unit-f", _text, ^key}
    assert_received {:move, "framework", "app-unit-f", "spare", id}
    assert {:ok, _} = Acts.acted(ctx.acts, id)
    assert {:ok, :verified} = Acts.answered(ctx.acts, id, {:ok, "spare"})
    assert settle(healer, ctx, "app-unit-f") == "moved"
    refute_received {:move, _, "app-unit-f", _, _}
    refute_received {:held, "app-unit-f", _, _}

    assert step(ctx, "app-unit-g") == "prompt"
    assert limit(ctx, "app-unit-g")["why"] =~ "finished"
    refute_received {:move, _, "app-unit-g", _, _}
  end

  # NeverMovesMain (F-191): a main far from its reset is never moved on the framework's own; its
  # `limit` prompt offers the move beside the wait, once per limit, and a person's answer moves
  # it, a claim of its own with the person named.
  test "a main far from its reset is asked, and moved only by a person's answer", ctx do
    far = 1_000_000 + 3 * 3600
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1", until: far)
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "spare"}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "prompt"
    assert Sessions.Limit.options(limit(ctx, "app-epic")) == ~w(go_on move leave)
    refute_received {:move, _, _, _, _}

    # "Go on" before the reset waits: no second prompt for this limit.
    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "go_on", "sam")
    assert settle(healer, ctx, "app-epic") == "idle"

    # A later look at the same limit asks no more; a person's "move" from a prompt moves it.
    Sessions.put_limit(
      ctx.sessions,
      "app-epic",
      Map.put(limit(ctx, "app-epic"), "step", "prompt"),
      from: "idle"
    )

    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "move", "sam")
    assert settle(healer, ctx, "app-epic") == "move"
    key = "limit:app-epic:#{far}"
    assert_received {:word, "app-epic", _, ^key}
    assert_received {:move, "sam", "app-epic", "spare", id}
    assert {:ok, %{act: "move", detail: detail}} = Acts.get(ctx.acts, id)
    assert detail =~ "sam"
  end

  # Limit.tla's Foreign and ForeignCleared (F-498): a main limited on "work" whose screen the
  # reading cannot place sits at `look`. It is started again under a new session id on "spare",
  # whose transcript has no limit line, so no turn follows the record. The limit clears, the
  # symptom passes, and past `look_after` no `limit` prompt opens.
  test "a main limited on one account, started as a new session on another, is not limited",
       ctx do
    far = 1_000_000 + 3 * 3600
    id = agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1", until: far)
    screen!(ctx, {:ok, %{state: :running}})
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "look"
    assert %{"session" => "sid-app-epic", "read_on" => "work"} = limit(ctx, "app-epic")

    Sessions.Table.update(ctx.table, id, session_id: "sid-new", account: "spare")
    fresh = %{session_id: "sid-new", limit: nil, ends_with_reply: false}
    Agent.update(ctx.world, &Map.put(&1, :transcripts, [fresh]))

    # Mailbox reads it as not limited at once, before the healer clears the field.
    row = Agents.get(ctx.agents, "app-epic")
    assert Agents.limit(Agents.unheld(row, far - 1)) == nil

    assert {:ok, _} = Limits.check(healer)
    assert Sessions.Limit.of(Agents.get(ctx.agents, "app-epic")) == nil
    assert {:ok, [%{status: "passed"}]} = Watch.read(ctx.watch, kind: "limited")

    :counters.add(ctx.time, 1, 10 * 60_000)
    assert {:ok, _} = Limits.check(healer)
    assert Sessions.Limit.of(Agents.get(ctx.agents, "app-epic")) == nil
    assert {:ok, nil} = Limits.next_check(healer)
  end

  # Limit.tla's Foreign (F-498): a new session on the same account is another conversation too.
  # An account's mark (F-416b) names its account alone, so a delegate started again there stays
  # marked until the reset.
  test "a new session on the same account clears its own limit, not the account's mark", ctx do
    main = agent!(ctx, "app-epic")
    unit = agent!(ctx, "app-unit-m", kind: "delegate")
    hit!(ctx, "app-epic", "a1")
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    usage!(ctx, @until)
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "idle"
    assert settle(healer, ctx, "app-unit-m") == "idle"
    assert %{"account" => true, "read_on" => "work"} = limit(ctx, "app-unit-m")

    Sessions.Table.update(ctx.table, main, session_id: "sid-epic-2")
    Sessions.Table.update(ctx.table, unit, session_id: "sid-unit-2")
    assert {:ok, _} = Limits.check(healer)
    assert limit(ctx, "app-epic") == nil
    assert %{"account" => true, "step" => "idle"} = limit(ctx, "app-unit-m")
  end

  # Limit.tla's MoveAct then Foreign (F-498): a main moved by a person's answer runs on the other
  # account under its session id once the Mover's resume ran. Its limit was the other
  # account's: it clears, with no prompt, whatever its copied transcript shows.
  test "a main moved to another account is no longer limited there", ctx do
    far = 1_000_000 + 3 * 3600
    id = agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1", until: far)
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "spare"}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "prompt"
    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "move", "sam")
    assert settle(healer, ctx, "app-epic") == "move"
    assert_received {:move, "sam", "app-epic", "spare", act}

    # The resume wrote the row on "spare", then the Mover settled its act.
    Sessions.Table.update(ctx.table, id, account: "spare")
    assert {:ok, _} = Acts.acted(ctx.acts, act)
    assert {:ok, :verified} = Acts.answered(ctx.acts, act, {:ok, "spare"})
    assert {:ok, _} = Limits.check(healer)
    assert Sessions.Limit.of(Agents.get(ctx.agents, "app-epic")) == nil
    assert {:ok, nil} = Limits.next_check(healer)
  end

  # F-932: a move whose target account could not be checked moved nothing. The Mover settles
  # its act failed with that unknown, and the prompt says so, not an outcome to guess at.
  test "a move whose account could not be checked asks a person to try again", ctx do
    far = 1_000_000 + 3 * 3600
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1", until: far)
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "spare"}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "prompt"
    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "move", "sam")
    assert settle(healer, ctx, "app-epic") == "move"
    assert_received {:move, "sam", "app-epic", "spare", act}

    unchecked = {:refused, {:unknown, {:usable, :store_busy}}}
    assert {:ok, :failed} = Acts.answered(ctx.acts, act, unchecked)
    assert {:ok, _} = Limits.check(healer)
    assert step(ctx, "app-epic") == "prompt"

    assert limit(ctx, "app-epic")["why"] ==
             "app-epic was not moved: its account could not be checked. Try again."
  end

  # NeverMovesMain and AccountMoveOnce (F-416c, Limit.tla's Away and AnswerAccount): two mains
  # far from their reset, another account with room, are asked in their account's one prompt
  # (`pool`), and nothing moves until it is answered. The answer moves the one ticked, once; the
  # other waits, and neither is asked again for this limit.
  test "the mains of a far-limited account are asked in one prompt, and move by its answer",
       ctx do
    far = 1_000_000 + 3 * 3600
    for name <- ~w(app-epic app-saga), do: agent!(ctx, name)
    hit!(ctx, "app-epic", "a1", until: far)
    hit!(ctx, "app-saga", "b1", until: far)
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "spare"}))
    healer = healer!(ctx)

    for name <- ~w(app-epic app-saga) do
      assert settle(healer, ctx, name) == "prompt"
      assert %{"pool" => pool, "move_to" => "spare", "away" => ^far} = limit(ctx, name)
      assert pool == "work:#{far}"
    end

    refute_received {:move, _, _, _, _}

    # The answer that ticked app-epic alone, as Prompts hands it to each main's row.
    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "move", "sam")
    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-saga", "limit", "go_on", "sam")
    assert settle(healer, ctx, "app-epic") == "move"
    assert_received {:move, "sam", "app-epic", "spare", _}
    assert settle(healer, ctx, "app-saga") == "idle"
    refute Map.has_key?(limit(ctx, "app-saga"), "pool")

    for _ <- 1..3, do: assert({:ok, _} = Limits.check(healer))
    refute_received {:move, _, _, _, _}
    assert step(ctx, "app-saga") == "idle"
  end

  # LookEnds (F-416a, Limit.tla's LookBound): a main whose screen reads "running" throughout
  # stays at `look`, read again by a timer; past `look_after` its `limit` prompt opens from the
  # record alone, offering the move where the reset is far and another account has room. Nothing
  # moves without a person's answer.
  test "a main whose screen never places is asked after the bound, the move offered", ctx do
    far = 1_000_000 + 3 * 3600
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1", until: far)
    screen!(ctx, {:ok, %{state: :running}})
    Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "spare"}))
    healer = healer!(ctx, look_after: 300_000)

    assert settle(healer, ctx, "app-epic") == "look"
    assert %{"look_at" => 1_000_000_000} = limit(ctx, "app-epic")
    assert {:ok, left} = Limits.next_check(healer)
    assert is_integer(left)
    assert left > 290_000 and left <= 300_000

    :counters.put(ctx.time, 1, 1_000_000_000 + 299_999)
    assert settle(healer, ctx, "app-epic") == "look"

    :counters.put(ctx.time, 1, 1_000_000_000 + 300_000)
    assert settle(healer, ctx, "app-epic") == "prompt"
    l = limit(ctx, "app-epic")
    assert %{"move_to" => "spare", "away" => ^far} = l
    assert l["why"] =~ "its screen read as running for 5 min"
    # Folded into its account's one prompt (F-416c), not a prompt of its own.
    assert l["pool"] == "work:#{far}"
    refute Map.has_key?(l, "look_at")
    assert Sessions.Limit.options(l) == ~w(go_on move leave)
    assert settle(healer, ctx, "app-epic") == "prompt"
    refute_received {:move, _, _, _, _}

    # "Go on" reads the screen again, bounded afresh from this read; the move is not offered twice.
    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "go_on", "sam")
    assert settle(healer, ctx, "app-epic") == "look"
    assert limit(ctx, "app-epic")["look_at"] == 1_000_300_000
  end

  # A read that fails, the reset near and no account with room: past the bound the prompt
  # opens all the same, and offers no move.
  test "a screen that cannot be read is asked after the bound, near its reset", ctx do
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1")
    screen!(ctx, {:unknown, {:unrecognized, "2.1.999"}})
    Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "spare"}))
    healer = healer!(ctx, look_after: 60_000)

    assert settle(healer, ctx, "app-epic") == "look"
    :counters.put(ctx.time, 1, 1_000_000_000 + 60_000)
    assert settle(healer, ctx, "app-epic") == "prompt"
    l = limit(ctx, "app-epic")
    assert l["why"] =~ "as nothing it could place for 1 min"
    refute Map.has_key?(l, "move_to")
    assert Sessions.Limit.options(l) == ~w(go_on leave)
    refute_received {:pressed, _, _}
  end

  # SweptMoved and MoveOnce (F-416b, Limit.tla's Mark and Away): the account's record far from
  # its reset, another account with room, every delegate on it moves once. The idle ones move
  # on the record alone, with no word; the running one once its turn ended, here at the limit,
  # its own record's word held first. A main is not marked or moved.
  test "every delegate on a far-limited account moves once; a main stays", ctx do
    far = 1_000_000 + 3 * 3600
    [d1, _, _] = for name <- ~w(app-d1 app-d2 app-d3), do: agent!(ctx, name, kind: "delegate")
    agent!(ctx, "app-epic")
    turn!(ctx, "app-d1", true)
    turn!(ctx, "app-d2", true)
    turn!(ctx, "app-d3", false)
    turn!(ctx, "app-epic", true)
    usage!(ctx, far)
    Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "spare"}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-d1") == "move"
    assert settle(healer, ctx, "app-d2") == "move"
    assert_received {:move, "framework", "app-d1", "spare", id1}
    assert_received {:move, "framework", "app-d2", "spare", _}
    assert %{"account" => true, "line" => nil, "until" => ^far} = limit(ctx, "app-d1")
    assert {:ok, %{state: state}} = Acts.get(ctx.acts, id1)
    assert state =~ "limit_far:app-d1:#{far}"
    refute_received {:held, _, _, _}
    refute_received {:word, _, _, _}

    # The running one waits for its turn's end; the main is not touched.
    assert settle(healer, ctx, "app-d3") == "idle"
    refute_received {:move, _, "app-d3", _, _}
    assert limit(ctx, "app-epic") == nil

    # The Mover settles a move, the row now on the other account: the mark clears, and nothing
    # marks or moves it again.
    assert {:ok, _} = Acts.acted(ctx.acts, id1)
    assert {:ok, :verified} = Acts.answered(ctx.acts, id1, {:ok, "spare"})
    Sessions.Table.update(ctx.table, d1, account: "spare")
    assert settle(healer, ctx, "app-d1") == nil
    assert limit(ctx, "app-d1") == nil

    # The running one's turn ends at the limit: its own record, its word held, one move.
    hit!(ctx, "app-d3", "d3", until: far)
    assert settle(healer, ctx, "app-d3") == "move"
    key = "limit:app-d3:#{far}"
    assert_received {:held, "app-d3", _, ^key}
    assert_received {:move, "framework", "app-d3", "spare", _}
    refute Map.has_key?(limit(ctx, "app-d3"), "account")

    for _ <- 1..3, do: assert({:ok, _} = Limits.check(healer))
    refute_received {:move, _, _, _, _}
  end

  # AccountLimit.tla's MarkOwnModel and Limit.tla's OwnModelOnly (F-564): an Opus weekly limit
  # marks the Opus delegate only; the Sonnet one on the same account goes on. An account window
  # then holds both, and the Opus mark clears once Usage no longer holds that model's limit.
  test "a model's limit holds the delegates on that model only; an account's holds both", ctx do
    far = 1_000_000 + 4 * 86_400
    agent!(ctx, "app-d1", kind: "delegate", model: "opus")
    agent!(ctx, "app-d2", kind: "delegate", model: "sonnet")
    turn!(ctx, "app-d1", true)
    turn!(ctx, "app-d2", true)
    opus = %{"opus" => %{"until" => far, "window" => "seven_day_opus", "can_spend" => false}}
    reading = %{limited_until: nil, limit_window: nil, can_spend: false, model_limits: opus}
    Agent.update(ctx.world, &Map.put(&1, :usage, {:ok, %{readings: %{"work" => reading}}}))
    Agent.update(ctx.world, &Map.put(&1, :room, {:refused, {:allowance, 1_000_500_000}}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-d1") == "idle"
    assert %{"account" => true, "model" => "opus", "until" => ^far} = limit(ctx, "app-d1")
    assert limit(ctx, "app-d2") == nil

    five = %{reading | limited_until: 1_000_000 + 600, limit_window: "five_hour"}
    Agent.update(ctx.world, &Map.put(&1, :usage, {:ok, %{readings: %{"work" => five}}}))
    assert settle(healer, ctx, "app-d2") == "idle"
    assert %{"account" => true, "model" => nil, "window" => "five_hour"} = limit(ctx, "app-d2")
    assert %{"model" => "opus"} = limit(ctx, "app-d1")

    Agent.update(
      ctx.world,
      &Map.put(&1, :usage, {:ok, %{readings: %{"work" => %{five | model_limits: %{}}}}})
    )

    assert {:ok, _} = Limits.check(healer)
    assert limit(ctx, "app-d1") == nil or limit(ctx, "app-d1")["model"] == nil
    assert %{"window" => "five_hour"} = limit(ctx, "app-d2")
    refute_received {:move, _, _, _, _}
  end

  # A record near its reset marks the delegates, so rows to them wait for it, and moves none and
  # asks no one; at the reset plus the margin the mark clears with no word.
  test "a limit near its reset moves nothing and clears at the reset", ctx do
    agent!(ctx, "app-d1", kind: "delegate")
    turn!(ctx, "app-d1", true)
    usage!(ctx, @until)
    Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "spare"}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-d1") == "idle"
    assert %{"account" => true} = limit(ctx, "app-d1")
    refute_received {:move, _, _, _, _}

    past_reset!(ctx)
    assert settle(healer, ctx, "app-d1") == nil
    assert limit(ctx, "app-d1") == nil
    refute_received {:go_on, _, _, _}
    refute_received {:word, _, _, _}
  end

  # With no account that has room nothing moves, and the delegate's row says why.
  test "no account with room moves nothing, and says why", ctx do
    far = 1_000_000 + 3 * 3600
    agent!(ctx, "app-d1", kind: "delegate")
    turn!(ctx, "app-d1", true)
    usage!(ctx, far)
    Agent.update(ctx.world, &Map.put(&1, :room, {:refused, {:allowance, 1_000_500_000}}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-d1") == "idle"
    assert limit(ctx, "app-d1")["why"] =~ "no account to move to: {:allowance"
    refute_received {:move, _, _, _, _}
  end

  # F-1074: the accounts with room are the mains' own.
  test "a delegate with only the mains' accounts to move to stays, and says why in words", ctx do
    agent!(ctx, "app-d1", kind: "delegate")
    turn!(ctx, "app-d1", true)
    usage!(ctx, 1_000_000 + 3 * 3600)
    Agent.update(ctx.world, &Map.put(&1, :room, {:refused, {:kept_for_mains, nil}}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-d1") == "idle"
    assert limit(ctx, "app-d1")["why"] =~ "no account to move to: the main sessions' accounts are"
  end

  # AccountLimit.tla's Unmark (F-498c): an idle delegate draws no reading of its own, so its
  # account's mark follows the account's record. It stays while `Usage` is unread or holds that
  # limit, and clears with no word once `Usage` holds it no longer, the reset days away. A mark
  # written before F-498 (no `read_on`), answered leave, clears the same way.
  test "an account's mark clears once the account's record no longer holds its limit", ctx do
    far = 1_000_000 + 3 * 3600
    agent!(ctx, "app-d1", kind: "delegate")
    agent!(ctx, "app-d2", kind: "delegate")
    turn!(ctx, "app-d1", true)
    usage!(ctx, far)
    Agent.update(ctx.world, &Map.put(&1, :room, {:refused, {:allowance, 1_000_500_000}}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-d1") == "idle"
    assert %{"account" => true, "until" => ^far} = limit(ctx, "app-d1")

    old = %{"until" => far, "window" => "seven_day", "line" => nil, "account" => true}
    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "app-d2", Map.put(old, "step", "left"))

    Agent.update(ctx.world, &Map.put(&1, :usage, :unread))
    assert {:ok, _} = Limits.check(healer)
    assert %{"account" => true} = limit(ctx, "app-d1")
    assert %{"step" => "left"} = limit(ctx, "app-d2")

    under = %{limited_until: nil, limit_window: nil, can_spend: false}
    Agent.update(ctx.world, &Map.put(&1, :usage, {:ok, %{readings: %{"work" => under}}}))
    assert settle(healer, ctx, "app-d1") == nil
    assert limit(ctx, "app-d1") == nil
    assert limit(ctx, "app-d2") == nil
    refute_received {:word, _, _, _}
    refute_received {:go_on, _, _, _}
    refute_received {:move, _, _, _, _}
  end

  # The one shape: a kind off the list is asked in the Watch, and nothing acts.
  test "a press off the list is asked, never made", ctx do
    {:ok, _} = Watch.remedies(ctx.watch, {:revoke, "limit_menu", "sam"})
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1")
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "press"
    refute_received {:pressed, _, _}

    assert {:ok, [%{kind: "limit_menu", reason: "not_on_list"}]} =
             Watch.read(ctx.watch, status: "asked")
  end

  # Heal.tla's AnswerAct (F-192's new-2): a press asked for its cap that a person answered `act`
  # is pressed under their claim, its `by` theirs, not the framework's; and the claim keeps its
  # symptom's key (F-193), so the answered prompt is read with the act's row.
  test "a person's act on a press asked for its cap is theirs, its claim keyed by the symptom",
       ctx do
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1")
    state = "limit_menu:app-epic:#{@until}"
    sym = %{kind: "limit_menu", target: "app-epic", state: state, source: "limits:test", since: 0}
    {:ok, %{id: id}} = Watch.record(ctx.watch, sym)
    {:ok, ^id} = Watch.ask(ctx.watch, sym, {:cap, 20, 3_600_000})
    {:ok, :answered} = Watch.answer(ctx.watch, id, "act", "sam")
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "idle"
    assert_received {:pressed, "app-epic", @stop}

    assert {:ok, [%{actor: "sam", outcome: "recovered", detail: detail}]} =
             Acts.rows(ctx.acts, act: "press_stop")

    assert %{"by" => "sam", "symptom" => ^state} = JSON.decode!(detail)
  end

  # F-441: a `limit` prompt no one answers has a deadline, the reset plus the margin, at which it
  # goes on by itself (Limit.tla's AccountDeadline and PromptDeadline). A main far from its reset
  # is asked in its account's prompt. The healer is given `main_move_after:`, as an app that set
  # it still does: it does nothing (F-1089).
  defp far_main!(ctx, extra \\ []) do
    far = 1_000_000 + 3 * 3600
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1", until: far)
    screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "spare"}))
    healer = healer!(ctx, Keyword.merge([main_move_after: 600_000], extra))

    assert settle(healer, ctx, "app-epic") == "prompt"
    assert %{"pool" => _, "move_to" => "spare"} = limit(ctx, "app-epic")
    {healer, far}
  end

  # NeverMovesMain (F-1089): a main moves by an answer alone. Unanswered, with an account that has
  # room all the while, it waits, a restart included, and goes on at the reset where it is.
  test "a main far from its reset that no one answers stays, and goes on at the reset", ctx do
    {healer, far} = far_main!(ctx)

    :counters.put(ctx.time, 1, 1_000_600_000)
    assert settle(healer, ctx, "app-epic") == "prompt"

    :ok = GenServer.stop(healer)
    healer = healer!(ctx, main_move_after: 600_000)
    :counters.put(ctx.time, 1, far * 1000 + @margin - 1)
    assert settle(healer, ctx, "app-epic") == "prompt"
    assert is_binary(limit(ctx, "app-epic")["pool"])

    :counters.put(ctx.time, 1, far * 1000 + @margin)
    assert settle(healer, ctx, "app-epic") == "word"
    key = "limit:app-epic:#{far}"
    assert_received {:word, "app-epic", _, ^key}
    refute_received {:move, _, _, _, _}
    assert {:ok, []} = Acts.rows(ctx.acts, act: "move")
  end

  # F-1089: a prompt an earlier build opened holds the deadline at which it moved the main. This
  # one moves nothing at it, keeps the main in its account's prompt, and names the reset's.
  test "an open prompt stored with the old deadline moves no main", ctx do
    {healer, far} = far_main!(ctx)
    :ok = GenServer.stop(healer)
    old = Map.put(limit(ctx, "app-epic"), "deadline", 1_000_600_000)
    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "app-epic", old, from: "prompt")

    :counters.put(ctx.time, 1, 1_000_600_000)
    healer = healer!(ctx)
    assert settle(healer, ctx, "app-epic") == "prompt"
    refute_received {:move, _, _, _, _}
    pool = "work:#{far}"
    deadline = far * 1000 + @margin
    assert %{"pool" => ^pool, "deadline" => ^deadline} = limit(ctx, "app-epic")
  end

  # NoAgentLeftLimited (F-441): with no account that has room at the deadline the main waits,
  # and at the reset plus the margin it goes on by itself, one word, with no answer.
  test "a main with no account to move to goes on at the reset with no answer", ctx do
    {healer, far} = far_main!(ctx)
    Agent.update(ctx.world, &Map.put(&1, :room, {:refused, {:none_usable, []}}))

    :counters.put(ctx.time, 1, 1_000_600_000)
    assert settle(healer, ctx, "app-epic") == "prompt"
    refute_received {:move, _, _, _, _}

    :counters.put(ctx.time, 1, far * 1000 + @margin)
    assert settle(healer, ctx, "app-epic") == "word"
    key = "limit:app-epic:#{far}"
    assert_received {:word, "app-epic", _, ^key}
    refute_received {:word, _, _, _}
    refute_received {:move, _, _, _, _}
  end

  # An answer before the deadline wins: "leave" keeps the limit a person's past both deadlines.
  test "a person's answer before the deadline wins over it", ctx do
    {healer, far} = far_main!(ctx)
    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "leave", "sam")

    for at <- [1_000_600_000, far * 1000 + @margin] do
      :counters.put(ctx.time, 1, at)
      assert settle(healer, ctx, "app-epic") == "left"
    end

    refute_received {:move, _, _, _, _}
    refute_received {:word, _, _, _}
  end

  # The case F-441 met, under option B (F-441c, Limit.tla's PersonsOnly): a main whose screen
  # never places (its footer says a turn runs) is asked past `look_after`. Its prompt shows the
  # reset's deadline, but the framework does not go on there: the transcript's witness says no
  # turn ran yet, never that none will. The prompt reads the screen again every `look_after`, a
  # failed read too, and once it reads an ended turn it goes on.
  test "a main asked from an unplaced screen stays a person's prompt past the reset", ctx do
    healer = unplaced!(ctx)
    assert limit(ctx, "app-epic")["deadline"] == @until * 1000 + @margin

    past_reset!(ctx)

    for screen <- [{:ok, %{state: :running}}, {:refused, :no_pane}] do
      screen!(ctx, screen)
      for _ <- 1..3, do: assert({:ok, _} = Limits.check(healer))
      assert step(ctx, "app-epic") == "prompt"
      refute_received {:word, _, _, _}
      assert {:ok, left} = Limits.next_check(healer)
      assert is_integer(left)
      assert left > 0 and left <= 60_000
    end

    refute limit(ctx, "app-epic")["deadline_went"]
    assert {:ok, []} = Acts.rows(ctx.acts, act: "go_on")

    screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    :counters.put(ctx.time, 1, @until * 1000 + @margin + 60_000)
    assert settle(healer, ctx, "app-epic") == "word"
    key = "limit:app-epic:#{@until}"
    assert_received {:word, "app-epic", _, ^key}
    refute_received {:word, _, _, _}
  end

  # A prompt only a person may end has no deadline: the menu still shown after a press whose
  # outcome is unknown is never typed into, at the reset or after it (MenuPressedOnce).
  test "the menu after an unknown press stays a person's prompt past the reset", ctx do
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1")
    Agent.update(ctx.world, &Map.put(&1, :press, {:unknown, {:not_selected, :menu}}))
    healer = healer!(ctx)

    assert settle(healer, ctx, "app-epic") == "prompt"
    assert limit(ctx, "app-epic")["deadline"] == nil

    past_reset!(ctx)
    assert settle(healer, ctx, "app-epic") == "prompt"
    refute_received {:word, _, _, _}
  end

  defp unplaced!(ctx) do
    agent!(ctx, "app-epic")
    hit!(ctx, "app-epic", "a1")
    screen!(ctx, {:ok, %{state: :running}})
    healer = healer!(ctx, look_after: 60_000)
    assert settle(healer, ctx, "app-epic") == "look"
    :counters.put(ctx.time, 1, 1_000_000_000 + 60_000)
    assert settle(healer, ctx, "app-epic") == "prompt"
    healer
  end

  # A word refused at the reset (F-441's review, Bound 2): the prompt's deadline is the next
  # `look_after`, where the word goes again as one more go-on, under a new claim. Refused again,
  # past the bound, it is a person's with no deadline, and `stuck_limit` shows it.
  test "a refused word goes again at the prompt's deadline, then past the bound is stuck", ctx do
    fields = [kind: "delegate", role: "delegate", status: "stopped", reason: "exited"]
    agent!(ctx, "app-unit-b", fields)
    record = %{"status" => "rejected", "resetsAt" => @until, "rateLimitType" => "five_hour"}
    limit = %{api_error: "usage_limit_reached", user_message_uuids: ["b-1"]}
    fold = %{session: "sid-app-unit-b", idle: true, last_result: limit, rate_limit: record}

    Agent.update(ctx.world, fn w ->
      w |> Map.put(:folds, [fold]) |> Map.put({:go_on, "app-unit-b"}, {:refused, :busy})
    end)

    healer = healer!(ctx, bound: 2, look_after: 60_000)
    assert settle(healer, ctx, "app-unit-b") == "idle"
    past_reset!(ctx)
    assert settle(healer, ctx, "app-unit-b") == "prompt"
    assert_received {:go_on, "app-unit-b", _, _}
    first = @until * 1000 + @margin
    assert %{"goes" => 1, "deadline" => deadline} = limit(ctx, "app-unit-b")
    assert deadline == first + 60_000

    :counters.put(ctx.time, 1, deadline - 1)
    assert settle(healer, ctx, "app-unit-b") == "prompt"
    refute_received {:go_on, _, _, _}

    :counters.put(ctx.time, 1, deadline)
    assert settle(healer, ctx, "app-unit-b") == "prompt"
    assert_received {:go_on, "app-unit-b", _, _}
    refute_received {:go_on, _, _, _}
    assert %{"goes" => 2, "deadline" => nil, "deadline_went" => nil} = limit(ctx, "app-unit-b")

    assert {:ok, [%{status: "open", state: state}]} = Watch.read(ctx.watch, kind: "stuck_limit")
    assert state == "stuck_limit:app-unit-b:#{@until}"

    assert {:ok, claims} = Acts.rows(ctx.acts, act: "go_on")
    assert length(claims) == 2

    :counters.put(ctx.time, 1, deadline + 600_000)
    for _ <- 1..3, do: assert({:ok, _} = Limits.check(healer))
    refute_received {:go_on, _, _, _}
  end

  # Claim 3 (F-441's review): the account's prompt answered "wait" (the main's own answer
  # `go_on`) waits for the reset past the deadline; answered "move", the person's move is the one.
  test "the account's prompt answered wait is not moved at the deadline", ctx do
    {healer, far} = far_main!(ctx)
    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "go_on", "sam")

    :counters.put(ctx.time, 1, 1_000_600_000)
    assert settle(healer, ctx, "app-epic") == "idle"
    refute_received {:move, _, _, _, _}

    :counters.put(ctx.time, 1, far * 1000 + @margin)
    assert settle(healer, ctx, "app-epic") == "word"
    refute_received {:move, _, _, _, _}
  end

  test "the account's prompt answered move moves once, as the person's", ctx do
    {healer, _far} = far_main!(ctx)
    assert {:ok, _} = Sessions.answer_limit(ctx.sessions, "app-epic", "limit", "move", "sam")

    :counters.put(ctx.time, 1, 1_000_600_000)
    assert settle(healer, ctx, "app-epic") == "move"
    assert_received {:move, "sam", "app-epic", "spare", _}
    refute_received {:move, _, _, _, _}
  end

  # An answer that lands while the deadline's check runs wins: the healer's write is from the
  # step it read, which the answer moved.
  test "an answer landing while the deadline's check runs wins", ctx do
    {sessions, time} = {ctx.sessions, ctx.time}
    due = (1_000_000 + 3 * 3600) * 1000 + @margin

    look = fn _row ->
      if :counters.get(time, 1) >= due,
        do: Sessions.answer_limit(sessions, "app-epic", "limit", "leave", "sam")

      {:ok, %{state: :idle, box: :empty}}
    end

    {healer, _far} = far_main!(ctx, look: look)
    :counters.put(time, 1, due)
    assert settle(healer, ctx, "app-epic") == "left"
    refute_received {:word, _, _, _}
  end

  # A prompt written before prompts had deadlines gets one, once (F-441's review), and stays in
  # its account's prompt.
  test "a prompt with no deadline gets the reset's", ctx do
    {healer, far} = far_main!(ctx)
    l = Map.delete(limit(ctx, "app-epic"), "deadline")
    assert {:ok, _} = Sessions.put_limit(ctx.sessions, "app-epic", l, from: "prompt")
    refute Map.has_key?(limit(ctx, "app-epic"), "deadline")

    assert {:ok, _} = Limits.check(healer)
    assert limit(ctx, "app-epic")["deadline"] == far * 1000 + @margin
    assert is_binary(limit(ctx, "app-epic")["pool"])
  end

  describe "the move at a share of the weekly allowance (F-686, Share.tla)" do
    @week_end 1_000_000 + 3 * 86_400

    # `Usage`'s weekly readings: "work" at `used` percent, "spare" at `spare`.
    defp shares!(ctx, used, spare, opts \\ []) do
      work = %{used: used, resets_at: Keyword.get(opts, :resets_at, @week_end)}

      readings = %{
        "work" => work,
        "spare" =>
          Map.merge(%{used: spare, resets_at: @week_end}, Map.new(Keyword.get(opts, :spare, [])))
      }

      Agent.update(
        ctx.world,
        &Map.merge(&1, %{usage: {:ok, %{readings: readings}}, room: {:ok, "spare"}})
      )

      screen!(ctx, {:ok, %{state: :idle, box: :empty}})
    end

    # A healer whose first check, at its start, has run before the test sets the readings.
    defp started!(ctx, extra \\ []) do
      healer = healer!(ctx, extra)
      assert {:ok, _} = Limits.check(healer)
      healer
    end

    defp state(name, resets_at \\ @week_end), do: "share_move:#{name}:work:#{resets_at}"

    test "an account at the share moves each delegate on it once, by the framework", ctx do
      agent!(ctx, "app-a", kind: "delegate")
      agent!(ctx, "app-d", kind: "delegate")
      healer = started!(ctx)
      shares!(ctx, 91.0, 20.0)

      assert {:ok, %{acted: [_, _]}} = Limits.check(healer)
      assert_received {:move, "framework", "app-a", "spare", a}
      assert_received {:move, "framework", "app-d", "spare", _}
      a_state = state("app-a")

      assert {:ok, %{act: "move", actor: "limits:test", state: ^a_state}} = Acts.get(ctx.acts, a)

      # Refused or failed, the crossing is claimed: no second move from the same window.
      assert {:ok, _} = Acts.settle(ctx.acts, a, :failed, reason: :test)
      assert {:ok, %{acted: []}} = Limits.check(healer)
      refute_received {:move, _, _, _, _}
    end

    test "below the share, or with no account that has more room, nothing moves", ctx do
      agent!(ctx, "app-a", kind: "delegate")
      healer = started!(ctx)

      shares!(ctx, 89.0, 0.0)
      assert {:ok, %{acted: []}} = Limits.check(healer)

      # Both accounts over the share: no ping-pong between them.
      shares!(ctx, 95.0, 92.0)
      assert {:ok, %{acted: []}} = Limits.check(healer)

      # Below the share by its weekly window, but its five-hour window has less room.
      shares!(ctx, 92.0, 10.0, spare: [five_used: 95.0, five_resets_at: 1_000_000 + 3_600])
      assert {:ok, %{acted: []}} = Limits.check(healer)

      # The pick names the agent's own account.
      shares!(ctx, 92.0, 10.0)
      Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "work"}))
      assert {:ok, %{acted: []}} = Limits.check(healer)
      refute_received {:move, _, _, _, _}
    end

    test "a dialog on the screen, an unread screen or a move under way leaves the agent alone",
         ctx do
      agent!(ctx, "app-a", kind: "delegate")
      healer = started!(ctx)
      shares!(ctx, 93.0, 10.0)

      screen!(ctx, {:ok, %{state: :dialog, kind: :permission}})
      assert {:ok, %{acted: []}} = Limits.check(healer)
      screen!(ctx, {:unknown, :timeout})
      assert {:ok, %{acted: []}} = Limits.check(healer)

      Sessions.Table.update(ctx.table, Agents.get(ctx.agents, "app-a").id, move: "draining")
      screen!(ctx, {:ok, %{state: :idle, box: :empty}})
      assert {:ok, %{acted: []}} = Limits.check(healer)
      refute_received {:move, _, _, _, _}

      Sessions.Table.update(ctx.table, Agents.get(ctx.agents, "app-a").id, move: nil)
      assert {:ok, %{acted: [_]}} = Limits.check(healer)
      assert_received {:move, "framework", "app-a", "spare", _}
    end

    test "share_cap bounds the moves open at once", ctx do
      agent!(ctx, "app-a", kind: "delegate")
      agent!(ctx, "app-b", kind: "delegate")
      healer = started!(ctx, share_cap: 1)
      shares!(ctx, 90.0, 10.0)

      assert {:ok, %{acted: [first]}} = Limits.check(healer)
      assert_received {:move, "framework", moved, "spare", ^first}
      assert {:ok, %{acted: []}} = Limits.check(healer)

      # Its move ended: the other moves.
      assert {:ok, _} = Acts.acted(ctx.acts, first)
      assert {:ok, :verified} = Acts.answered(ctx.acts, first, {:ok, "spare"})
      assert {:ok, %{acted: [_]}} = Limits.check(healer)
      assert_received {:move, "framework", other, "spare", _}
      assert Enum.sort([moved, other]) == ["app-a", "app-b"]
    end

    test "a new weekly window is a new crossing; the share is an option", ctx do
      agent!(ctx, "app-a", kind: "delegate")
      healer = started!(ctx, share: 0.75)
      shares!(ctx, 80.0, 10.0)

      assert {:ok, %{acted: [a]}} = Limits.check(healer)
      assert {:ok, _} = Acts.settle(ctx.acts, a, :failed, reason: :test)
      assert_received {:move, _, "app-a", _, _}

      later = @week_end + 7 * 86_400
      shares!(ctx, 80.0, 10.0, resets_at: later)
      assert {:ok, %{acted: [b]}} = Limits.check(healer)
      later_state = state("app-a", later)
      assert {:ok, %{state: ^later_state}} = Acts.get(ctx.acts, b)
    end

    test "a limited agent is the limit's remedies', not the share's", ctx do
      agent!(ctx, "app-a", kind: "delegate")
      hit!(ctx, "app-a", "a1")
      shares!(ctx, 100.0, 10.0)
      healer = healer!(ctx)

      assert {:ok, _} = Limits.check(healer)
      refute_received {:move, _, "app-a", _, _}
    end
  end

  describe "a main at the share is asked first (F-1089, Share.tla)" do
    # A main on "work" at 91 % with "spare" at 20 %, and its prompt open.
    defp asked!(ctx, extra \\ []) do
      agent!(ctx, "app-a")
      healer = started!(ctx, extra)
      shares!(ctx, 91.0, 20.0)
      assert {:ok, %{acted: []}} = Limits.check(healer)
      refute_received {:move, _, _, _, _}

      assert %{"until" => @week_end, "to" => "spare", "used" => 91.0, "step" => "ask"} =
               Share.shown(Agents.get(ctx.agents, "app-a"))

      healer
    end

    defp entry(ctx), do: Share.entry(Agents.get(ctx.agents, "app-a"))
    defp shown(ctx), do: Share.shown(Agents.get(ctx.agents, "app-a"))

    defp say(ctx, choice, until \\ @week_end),
      do: Sessions.answer_share(ctx.sessions, "app-a", {"work", until}, choice, "sam")

    defp restart!(ctx, healer) do
      :ok = GenServer.stop(healer)
      healer!(ctx)
    end

    # MainsMoveOnYes, and AskedOnce over a restart.
    test "with no answer it stays, for the whole window and over a restart", ctx do
      healer = asked!(ctx)
      open = shown(ctx)
      healer = restart!(ctx, healer)

      for at <- [1_000_600_000, @week_end * 1000 - 1] do
        :counters.put(ctx.time, 1, at)
        assert {:ok, %{acted: []}} = Limits.check(healer)
      end

      assert shown(ctx) == open
      refute_received {:move, _, _, _, _}
      assert {:ok, []} = Acts.rows(ctx.acts, act: "move")
    end

    test "its yes moves it once, as the person's, under the crossing's claim", ctx do
      healer = asked!(ctx)
      assert {:refused, {:bad, :choice}} = say(ctx, "spare")
      assert {:ok, _} = say(ctx, "move")
      assert {:refused, :settled} = say(ctx, "stay")

      assert {:ok, %{acted: [id]}} = Limits.check(healer)
      assert_received {:move, "sam", "app-a", "spare", ^id}
      state = state("app-a")
      assert {:ok, %{act: "move", state: ^state, detail: detail}} = Acts.get(ctx.acts, id)
      assert %{"by" => "sam", "to" => "spare"} = JSON.decode!(detail)

      # The move failed on its way: the crossing is claimed, so it neither moves nor asks again.
      assert {:ok, _} = Acts.settle(ctx.acts, id, :failed, reason: :test)
      assert {:ok, %{acted: []}} = Limits.check(restart!(ctx, healer))
      refute_received {:move, _, _, _, _}
      assert %{"step" => "done"} = entry(ctx)
    end

    test "a stay holds for the window, its reset rounded another way too; the next asks", ctx do
      healer = asked!(ctx)
      assert {:ok, _} = say(ctx, "stay")
      shares!(ctx, 97.0, 10.0, resets_at: @week_end + 60)
      assert {:ok, %{acted: []}} = Limits.check(healer)
      assert {:ok, %{acted: []}} = Limits.check(restart!(ctx, healer))
      assert %{"step" => "stay"} = entry(ctx)

      later = @week_end + 7 * 86_400
      shares!(ctx, 92.0, 10.0, resets_at: later)
      healer = healer!(ctx)
      assert {:ok, %{acted: []}} = Limits.check(healer)
      assert %{"until" => ^later} = shown(ctx)
      refute_received {:move, _, _, _, _}
    end

    # MovesAsSaid: another account with room is not the one agreed to.
    test "with no room left at the yes it stays, and the symptom says why", ctx do
      healer = asked!(ctx)
      assert {:ok, _} = say(ctx, "move")
      shares!(ctx, 91.0, 95.0)
      Agent.update(ctx.world, &Map.put(&1, :room, {:ok, "third"}))

      assert {:ok, %{acted: [id]}} = Limits.check(healer)
      refute_received {:move, _, _, _, _}
      assert {:ok, %{status: "settled", outcome: "failed"} = act} = Acts.get(ctx.acts, id)
      assert act.reason =~ "no_room"

      assert {:ok, %{acted: []}} = Limits.check(healer)
      assert %{"step" => "stays"} = entry(ctx)

      assert {:ok, [%{status: "open", target: "app-a"}]} =
               Watch.read(ctx.watch, kind: "share_stays")
    end

    test "a yes the Mover refuses leaves it, and the symptom says why", ctx do
      healer = asked!(ctx)
      refused = {:refused, {:none_usable, :logged_out}}
      Agent.update(ctx.world, &Map.put(&1, {:move, "app-a"}, refused))
      assert {:ok, _} = say(ctx, "move")
      assert {:ok, %{acted: [_]}} = Limits.check(healer)
      assert_received {:move, "sam", "app-a", "spare", _}
      assert {:ok, %{acted: []}} = Limits.check(healer)
      assert %{"step" => "stays", "why" => "{:none_usable, :logged_out}"} = entry(ctx)
      assert {:ok, [%{status: "open"}]} = Watch.read(ctx.watch, kind: "share_stays")
    end

    test "the window's reset closes the prompt, and takes back a yes not begun", ctx do
      healer = asked!(ctx)
      :counters.put(ctx.time, 1, @week_end * 1000)
      assert {:ok, %{acted: []}} = Limits.check(healer)
      assert entry(ctx) == nil
      assert {:refused, :settled} = say(ctx, "move")

      # A reset the account was given early reads as another window.
      later = @week_end + 7 * 86_400
      shares!(ctx, 91.0, 20.0, resets_at: later)
      assert {:ok, %{acted: []}} = Limits.check(healer)
      assert {:ok, _} = say(ctx, "move", later)
      shares!(ctx, 1.0, 20.0, resets_at: later + 86_400)
      assert {:ok, %{acted: []}} = Limits.check(healer)
      assert entry(ctx) == nil
      refute_received {:move, _, _, _, _}
    end

    test "a main that ended or is on another account shows no prompt", ctx do
      healer = asked!(ctx)
      id = Agents.get(ctx.agents, "app-a").id
      assert {:ok, _} = say(ctx, "move")
      Sessions.Table.update(ctx.table, id, account: "spare")
      assert {:ok, %{acted: []}} = Limits.check(healer)
      refute_received {:move, _, _, _, _}
      assert shown(ctx) == nil

      # Back on the account in the same window, the yes it did not use is a question again.
      Sessions.Table.update(ctx.table, id, account: "work")
      assert {:ok, %{acted: []}} = Limits.check(healer)
      assert %{"step" => "ask"} = shown(ctx)
      Sessions.Table.update(ctx.table, id, status: "ended")
      assert shown(ctx) == nil
      assert {:refused, :settled} = say(ctx, "move")
      refute_received {:move, _, _, _, _}
    end

    # OnePrompt: the limit's prompt may offer a move, so the share's is not shown beside it, and a
    # yes the limit overtook moves nothing.
    test "a limit that takes hold hides the prompt, and takes back a yes not begun", ctx do
      healer = asked!(ctx)
      assert {:ok, _} = say(ctx, "move")
      hit!(ctx, "app-a", "a1", until: 1_000_000 + 3 * 3600)
      assert settle(healer, ctx, "app-a") == "prompt"
      assert %{"pool" => _, "move_to" => "spare"} = limit(ctx, "app-a")
      assert shown(ctx) == nil
      assert %{"step" => "ask"} = entry(ctx)
      refute_received {:move, _, _, _, _}

      hit!(ctx, "app-a", "a1", until: 1_000_000 + 3 * 3600, followed: true)
      assert {:ok, %{acted: []}} = Limits.check(healer)
      assert %{"step" => "ask"} = shown(ctx)
      refute_received {:move, _, _, _, _}
    end

    test "a yes waits for a dialog on the screen and for share_cap", ctx do
      healer = asked!(ctx, share_cap: 1)
      agent!(ctx, "app-d", kind: "delegate")
      assert {:ok, %{acted: [first]}} = Limits.check(healer)
      assert_received {:move, "framework", "app-d", "spare", ^first}
      assert {:ok, _} = say(ctx, "move")
      assert {:ok, %{acted: []}} = Limits.check(healer)

      assert {:ok, _} = Acts.settle(ctx.acts, first, :failed, reason: :test)
      screen!(ctx, {:ok, %{state: :dialog, kind: :permission}})
      assert {:ok, %{acted: []}} = Limits.check(healer)
      refute_received {:move, _, _, _, _}

      screen!(ctx, {:ok, %{state: :idle, box: :empty}})
      assert {:ok, %{acted: [_]}} = Limits.check(healer)
      assert_received {:move, "sam", "app-a", "spare", _}
    end
  end

  # F-1093: at its reset a gone main's word is stored once, and its resume is the real `Mains`
  # here: its own account is refused and another has room, so a person is asked, and the word
  # waits with the main.
  test "a gone main's resume at its reset asks before it leaves its account", ctx do
    db = Path.join(ctx.dir, "caf.db")
    mains = AskingMains.start!(ctx.dir, db)
    agent!(ctx, "app-api", status: "stopped", reason: "exited", project: "app")
    hit!(ctx, "app-api", "b1")
    healer = healer!(ctx, resume: fn row -> Mains.resume_main(mains, row.name) end)
    assert settle(healer, ctx, "app-api") == "idle"
    past_reset!(ctx)
    assert settle(healer, ctx, "app-api") == "word"
    assert_received {:word, "app-api", _, _}

    {:ok, starts} = Starts.open(db)
    assert [%{status: "waiting", account: ""} = row] = Starts.rows(starts, "test")
    assert %{"own" => "work", "to" => "spare"} = Question.of(row)
    assert %{account: "work", status: "stopped"} = Agents.get(ctx.agents, "app-api")

    assert settle(healer, ctx, "app-api") == "word"
    refute_received {:word, "app-api", _, _}
    assert [_] = Starts.rows(starts, "test")
  end
end
