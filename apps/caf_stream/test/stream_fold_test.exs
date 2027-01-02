defmodule CodingAgentFramework.StreamFoldTest do
  @moduledoc "Properties of `Stream.Line`, the one encoder, and `Stream.Fold`, the event fold."
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.Stream.{Fold, Line}

  # F-857: the turn's last assistant line's `error` is the rule, never the text. With the field,
  # any text marks, a line the table does not know as expired; without it, no text does.
  property "a lost login is read from the assistant line's error, never from the text" do
    check all(
            line <-
              member_of([
                "Login expired · Please run /login",
                "Login reached its time limit · Please run /login",
                "OAuth token revoked · Please run /login",
                "Not logged in · Please run /login"
              ]),
            other <- string(:printable),
            error <- member_of([nil, "rate_limit", "server_error", "unknown"])
          ) do
      lost = fn text -> %{is_error: true, error: "authentication_failed", text: text} end
      assert Fold.logged_out(lost.(" #{line}\n")) in [:expired, :logged_out]
      assert Fold.lost_reason(line) |> elem(0) == :known

      assert Fold.logged_out(lost.(other)) ==
               Fold.lost_reason(other) |> elem(1)

      assert Fold.logged_out(%{is_error: true, error: error, text: line}) == nil
      assert Fold.logged_out(%{is_error: true, text: line}) == nil
    end
  end

  # F-857: the field rides from the assistant line onto its turn's result, and the next turn's
  # result, with no such line, carries none.
  test "a lost login's assistant line marks its turn's result, and only that one" do
    lines = [
      ~s({"type":"assistant","error":"authentication_failed","message":{"content":[]}}),
      ~s({"type":"result","is_error":true,"result":"Login reached its time limit · ) <>
        ~s(Please run /login","user_message_uuids":["u1"]}),
      ~s({"type":"assistant","message":{"content":[]}}),
      ~s({"type":"result","is_error":false,"result":"done","user_message_uuids":["u2"]})
    ]

    [first, second] =
      for n <- [2, 4] do
        Fold.take(Fold.new(), Enum.join(Enum.take(lines, n), "\n") <> "\n").last_result
      end

    assert Fold.logged_out(first) == :expired
    assert Fold.logged_out(second) == nil

    # A subagent's lines carry their call's id: one after the turn's own failure does not clear
    # it, and a subagent's own failure does not mark the turn.
    sub = ~s("parent_tool_use_id":"toolu_1",)
    after_main = [Enum.at(lines, 0), ~s({"type":"assistant",#{sub}"message":{"content":[]}})]
    sub_failed = [~s({"type":"assistant",#{sub}"error":"authentication_failed","message":{}})]

    [cleared, marked] =
      for {above, result} <- [{after_main, Enum.at(lines, 1)}, {sub_failed, Enum.at(lines, 3)}] do
        Fold.take(Fold.new(), Enum.join(above ++ [result], "\n") <> "\n").last_result
      end

    assert Fold.logged_out(cleared) == :expired
    assert Fold.logged_out(marked) == nil
  end

  property "every message is one whole JSON line that decodes to its text" do
    check all(
            text <- one_of([string(:utf8), string(:printable), string([0..0x1F, 0x2028, 0x2029])])
          ) do
      {:ok, line} = Line.encode({:message, "u", text})
      assert one_line?(line)
      assert {:ok, %{"message" => %{"content" => ^text}, "uuid" => "u"}} = JSON.decode(line)
    end
  end

  property "an answer fits the pipe's atomic size, its message cut to fit" do
    check all(
            id <- string(:alphanumeric, max_length: 40),
            message <- string(:utf8, max_length: 700)
          ) do
      {:ok, line} = Line.encode({:answer, id, {:deny, message}})
      assert byte_size(line) <= Line.atomic() and one_line?(line)
      {:ok, %{"response" => %{"request_id" => ^id, "response" => r}}} = JSON.decode(line)
      assert String.starts_with?(message, r["message"])
    end
  end

  @empty %{text: "", subtype: nil, is_error: nil, error: nil, began: nil}

  test "a message's outcome: its result only once delivered and named by a result" do
    fold = Fold.mark(Fold.new(), {:message, "m1", "hi"}, "", 0)
    assert Fold.outcome(fold, "m2") == :none
    # A result before the replay: the message is not delivered yet, so no result is its.
    assert Fold.outcome(named(fold, ["m1"]), "m1") == :writing
    fold = Fold.event(fold, %{"type" => "user", "isReplay" => true, "uuid" => "m1"})
    assert Fold.outcome(named(fold, ["s1"]), "m1") == :delivered
    assert Fold.outcome(named(fold, ["s1", "m1"]), "m1") == {:result, @empty}
    gone = Fold.exit_seen(Fold.mark(Fold.new(), {:message, "m1", "hi"}, "", 0), fn _ -> false end)
    assert Fold.outcome(gone, "m1") == :undelivered
  end

  # Team.tla's ReplyNamesMessage: the fold keeps each result on the messages it names.
  test "a later result, a self-started turn's or the next message's, never replaces one" do
    fold =
      Fold.mark(Fold.new(), {:message, "m1", "hi"}, "", 0)
      |> Fold.event(%{"type" => "user", "isReplay" => true, "uuid" => "m1"})
      |> named(["m1"], %{"result" => "yes", "subtype" => "success", "is_error" => false})
      |> named([], %{"result" => "a turn of its own"})
      |> named(["m1"], %{"result" => "again"})
      |> Fold.mark({:message, "m2", "x"}, "", 0)
      |> Fold.event(%{"type" => "user", "isReplay" => true, "uuid" => "m2"})
      |> named(["m2"], %{"subtype" => "error_during_execution", "is_error" => true})

    assert Fold.outcome(fold, "m1") ==
             {:result,
              %{text: "yes", subtype: "success", is_error: false, error: nil, began: nil}}

    assert Fold.outcome(fold, "m2") ==
             {:result,
              %{
                text: "",
                subtype: "error_during_execution",
                is_error: true,
                error: nil,
                began: nil
              }}

    assert fold.last_result.subtype == "error_during_execution"
  end

  # Delegate.tla's OpenNow and ReportArrives (F-943): the chain of a message.
  describe "a message's chain" do
    defp starts(fold, id),
      do: Fold.event(fold, %{"type" => "system", "subtype" => "task_started", "task_id" => id})

    defp ends(fold, id),
      do:
        Fold.event(fold, %{"type" => "system", "subtype" => "task_notification", "task_id" => id})

    defp says(fold, text, uuids, more \\ %{}) do
      result = %{"type" => "result", "subtype" => "success", "result" => text}
      Fold.event(fold, Map.merge(result, Map.put(more, "user_message_uuids", uuids)))
    end

    defp progress do
      Fold.new()
      |> Fold.mark({:message, "b", "go"}, "", 0)
      |> Fold.mark({:message, "p", "and now?"}, "", 0)
      |> starts("t1")
      |> says("They run.", ["b"])
    end

    test "goes on through turns of its own until one ends with nothing open" do
      fold = progress() |> starts("t2") |> ends("t1") |> says("One left.", [], %{"uuid" => "r1"})
      assert %{closed: false, own: ["r1"], work: %{"t2" => nil}} = Fold.chain(fold, "b")

      # A turn with no text keeps the reply before it.
      fold = fold |> ends("t2") |> says("", [], %{"uuid" => "r2"})
      assert %{closed: "r2", reply: %{text: "One left."}, outside: nil} = Fold.chain(fold, "b")
      # Closed for good.
      assert Fold.chain(says(fold, "Later.", [], %{"uuid" => "r3"}), "b") == Fold.chain(fold, "b")
    end

    test "is closed by another message's turn only once its work has ended there" do
      assert %{closed: false, outside: nil} =
               progress() |> says("Still running.", ["p"]) |> Fold.chain("b")

      assert %{closed: true, reply: %{text: "They run."}, outside: %{text: "All pass."}} =
               progress() |> ends("t1") |> says("All pass.", ["p"]) |> Fold.chain("b")
    end

    test "is none for a turn whose command ended in it, and moves by no limit" do
      fold = Fold.mark(Fold.new(), {:message, "b", "go"}, "", 0)
      assert fold |> starts("t") |> ends("t") |> says("Done.", ["b"]) |> Fold.chain("b") == nil

      limit = %{"api_error" => "usage_limit_reached", "uuid" => "r1"}
      ended = ends(progress(), "t1")
      assert ended |> says("Your limit", [], limit) |> Fold.chain("b") == Fold.chain(ended, "b")
    end

    test "is closed with its last reply when no turn follows its command's end" do
      # The end comes while the turn reads ended, and no init follows within the bound.
      fold = %{progress() | session_id: "s"} |> ends("t1") |> Fold.stamp(100)
      assert %{closed: false} = Fold.chain(fold, "b")

      assert %{closed: true, reply: %{text: "They run."}} =
               fold |> Fold.unwake(1_100, 1_000) |> Fold.chain("b")
    end

    test "is none in a fold an earlier build stored with the command open" do
      old = progress() |> Map.delete(:started) |> put_in([:messages, "b"], %{state: :delivered})
      old = %{old | last_result: %{text: "They run.", user_message_uuids: ["b"]}}
      fold = old |> Fold.upgrade() |> ends("t1") |> says("They pass.", [], %{"uuid" => "r1"})
      assert Fold.chain(fold, "b") == nil
      assert {:result, %{text: "They run."}} = Fold.outcome(fold, "b")
      assert [%{uuid: "r1"}] = fold.own
    end
  end

  # Remedies.tla's BriefResult, TaskEnds, OwnInit and OwnResult, in the order measured on Claude
  # Code 2.1.322 (F-184): the result comes while the background command runs; its end starts a
  # turn of Claude Code's own with a new init, whose result is never the brief's. Between the
  # end and the init the fold is waking: nothing is written (F-204, NoMessageIntoOwnTurn).
  test "a background command's end starts a turn of its own, which is never the brief's" do
    task = %{"task_id" => "t1", "run_id" => "r1", "task_type" => "local_bash"}
    changed = &%{"type" => "system", "subtype" => "background_tasks_changed", "tasks" => &1}
    init = %{"type" => "system", "subtype" => "init", "session_id" => "s1"}

    fold =
      Fold.mark(Fold.new(), {:message, "b1", "brief"}, "", 0)
      |> Fold.event(init)
      |> Fold.event(%{"type" => "user", "isReplay" => true, "uuid" => "b1"})
      |> Fold.event(Map.merge(%{"type" => "system", "subtype" => "task_started"}, task))
      |> Fold.event(changed.([task]))
      |> named(["b1"], %{"result" => "report", "uuid" => "r-b1"})

    assert {fold.idle, Map.keys(fold.tasks), fold.background} ==
             {true, ["t1"], %{tasks: ["t1"], changes: 1}}

    ended =
      fold
      |> Fold.event(%{"type" => "system", "subtype" => "task_updated", "task_id" => "t1"})
      |> Fold.event(%{"type" => "system", "subtype" => "task_notification", "task_id" => "t1"})
      |> Fold.event(changed.([]))

    assert {ended.idle, ended.waking, ended.tasks, ended.background} ==
             {false, %{at: nil}, %{}, %{tasks: [], changes: 2}}

    assert Fold.check(ended, {:message, "m1", "hi"}) == {:refused, :turn_running}
    # The read that saw the end stamps it; a later read keeps that time.
    assert Fold.stamp(Fold.stamp(ended, 5), 9).waking == %{at: 5}

    # Its init: a turn runs, so nothing is written into it until its result.
    own = Fold.event(Fold.stamp(ended, 5), init)

    assert {own.idle, own.waking, Fold.check(own, {:message, "m1", "hi"})} ==
             {false, nil, {:refused, :turn_running}}

    # Past the bound, a fold whose init came is not changed.
    assert Fold.unwake(own, 1_000_000, 1) == own

    own = named(own, [], %{"result" => "the command ended", "uuid" => "r-own"})
    assert own.idle

    assert Fold.outcome(own, "b1") ==
             {:result, %{text: "report", subtype: nil, is_error: nil, error: nil, began: nil}}

    assert [%{uuid: "r-own", text: "the command ended"}] = own.own
  end

  # Remedies.tla's CommandEnds and Unwake (F-204): an end while a turn runs joins it; an end
  # with no init after it reads the turn ended again past the bound, counted in `unwoken`.
  test "a command's end waits for its init only while the turn reads ended, and for a bound" do
    init = %{"type" => "system", "subtype" => "init", "session_id" => "s1"}
    note = %{"type" => "system", "subtype" => "task_notification", "task_id" => "t1"}

    running =
      Fold.mark(Fold.new(), {:message, "b1", "brief"}, "", 0)
      |> Fold.event(init)
      |> Fold.event(%{"type" => "user", "isReplay" => true, "uuid" => "b1"})

    # Into a running turn: no turn of its own is coming, and its result ends the turn.
    joined = Fold.event(running, note)
    assert {joined.idle, joined.waking} == {false, nil}
    assert named(joined, ["b1"], %{"result" => "r"}).idle

    # Before any init, no process has started a turn: nothing is waking.
    assert Fold.event(Fold.new(), note).waking == nil

    waking = running |> named(["b1"], %{"result" => "r"}) |> Fold.event(note) |> Fold.stamp(100)
    assert Fold.unwake(waking, 1_099, 1_000) == waking
    unwoken = Fold.unwake(waking, 1_100, 1_000)
    assert {unwoken.idle, unwoken.waking, unwoken.unwoken} == {true, nil, 1}
    assert Fold.check(unwoken, {:message, "m1", "hi"}) == :ok

    # An exit or a follow again ends the wait.
    assert Fold.exit_seen(waking, fn _ -> false end).waking == nil
    assert Fold.again(waking).waking == nil
  end

  # Watchdog.tla's Retry and RetryEnds (F-893).
  test "a retry of the API is kept until the turn's next line of its own, its result or its exit" do
    retry = fn n, more ->
      Map.merge(
        %{
          "type" => "system",
          "subtype" => "api_retry",
          "attempt" => n,
          "max_retries" => 10,
          "retry_delay_ms" => 500,
          "error_status" => 529,
          "error" => "overloaded"
        },
        more
      )
    end

    running = Fold.mark(Fold.new(), {:message, "m1", "hi"}, "", 0)
    first = running |> Fold.event(retry.(1, %{})) |> Fold.stamp(100)
    fold = first |> Fold.event(retry.(2, %{})) |> Fold.stamp(200)

    # Since the first try, with the newest one's numbers; the turn still runs.
    assert fold.retrying ==
             %{since: 100, attempt: 2, max: 10, error: "overloaded", status: 529}

    refute fold.idle

    # A subagent's line and a replayed message are not the turn's own.
    for line <- [
          %{"type" => "assistant", "parent_tool_use_id" => "tu", "message" => %{}},
          %{"type" => "user", "parent_tool_use_id" => "tu", "message" => %{}},
          %{"type" => "user", "isReplay" => true, "uuid" => "m1"}
        ],
        do: assert(Fold.event(fold, line).retrying == fold.retrying)

    for line <- [
          %{"type" => "assistant", "message" => %{}},
          %{"type" => "user", "message" => %{}},
          %{"type" => "result", "user_message_uuids" => ["m1"]},
          %{"type" => "system", "subtype" => "init", "session_id" => "s1"}
        ],
        do: assert(Fold.event(fold, line).retrying == nil)

    assert Fold.exit_seen(fold, fn _ -> true end).retrying == nil
    assert Fold.again(fold).retrying == nil

    # No answer came: no status. A kind that is not one of their words is not kept.
    odd = retry.(1, %{"error_status" => nil, "error" => "x-api-key: abc", "attempt" => "1"})

    assert Fold.event(running, odd).retrying ==
             %{since: nil, attempt: nil, max: 10, error: "unknown", status: nil}
  end

  @compacting %{"type" => "system", "subtype" => "status", "status" => "compacting"}

  # Compaction.tla's EndSeen, NotGone and OwnStart for a headless session (F-884).
  test "a compaction runs from its first line to its end, its turn's, its exit's or a resume's" do
    line = Map.put(@compacting, "written_at", "2026-12-25T10:00:00.250Z")
    fold = Fold.event(Fold.new(), line)
    since = DateTime.to_unix(~U[2026-12-25 10:00:00.250Z], :millisecond)
    assert fold.compacting == %{state: :running, since: since, why: nil}

    # The same line every 30 s keeps the first one's time.
    again = %{line | "written_at" => "2026-12-25T10:00:30.250Z"}
    assert Fold.event(fold, again).compacting == fold.compacting

    status = &Map.merge(%{"type" => "system", "subtype" => "status", "status" => nil}, &1)

    # A mode change's line, and a subagent's own compaction, are not this one's end.
    for other <- [
          status.(%{"permissionMode" => "default"}),
          status.(%{"compact_result" => "success", "parent_tool_use_id" => "tu"}),
          %{"type" => "system", "subtype" => "compact_boundary", "parent_tool_use_id" => "tu"},
          %{"type" => "assistant", "message" => %{}}
        ],
        do: assert(Fold.event(fold, other).compacting == fold.compacting)

    for ends <- [
          status.(%{"compact_result" => "success"}),
          status.(%{"compact_result" => "failed", "compact_error" => "no"}),
          %{"type" => "system", "subtype" => "compact_boundary"},
          %{"type" => "result"},
          %{"type" => "system", "subtype" => "init", "session_id" => "s1"}
        ],
        do: assert(Fold.event(fold, ends).compacting == nil)

    assert Fold.exit_seen(fold, fn _ -> true end).compacting == nil
    assert Fold.again(fold).compacting == nil

    subagent = Map.put(@compacting, "parent_tool_use_id", "tu")
    assert Fold.event(Fold.new(), subagent).compacting == nil
  end

  test "a compaction whose line has no time starts at the read that saw it" do
    fold = Fold.new() |> Fold.event(@compacting) |> Fold.stamp(100)
    assert fold.compacting.since == 100
    assert (fold |> Fold.event(@compacting) |> Fold.stamp(200)).compacting == fold.compacting
  end

  # F-893: names and categories only. A message or a path may quote a header, a URL or a key.
  test "an init's failed servers and plugins are kept by name and reason, never by message" do
    secret = "Authorization: Bearer s3cret"

    init = fn more ->
      Map.merge(%{"type" => "system", "subtype" => "init", "session_id" => "s1"}, more)
    end

    failed =
      init.(%{
        "mcp_servers" => [
          %{"name" => "up", "status" => "connected"},
          %{"name" => "soon", "status" => "pending"},
          %{"name" => "off", "status" => "disabled"},
          %{"name" => "claude.ai Mail", "status" => "needs-auth"},
          %{"name" => "down", "status" => "failed", "error" => secret},
          %{"name" => "https://u:s3cret@host/mcp", "status" => secret}
        ],
        "mcp_server_errors" => [
          %{"name" => "tools", "type" => "url_missing_type", "message" => secret}
        ],
        "plugin_errors" => [
          %{"plugin" => "inline[0]", "type" => "x", "message" => secret, "path" => "/s3cret"},
          "not a map"
        ]
      })

    fold = Fold.event(Fold.new(), failed)

    assert fold.start_errors == [
             %{kind: "mcp", name: "tools", reason: "url_missing_type"},
             %{kind: "mcp", name: "claude.ai Mail", reason: "needs-auth"},
             %{kind: "mcp", name: "down", reason: "failed"},
             %{kind: "mcp", name: "unknown", reason: "unknown"},
             %{kind: "plugin", name: "inline[0]", reason: "x"}
           ]

    refute inspect(fold, limit: :infinity, printable_limit: :infinity) =~ "s3cret"

    # They stay through the turn and the exit, and go with a resume or an init with none.
    result = Fold.event(fold, %{"type" => "result", "user_message_uuids" => []})
    assert result.start_errors == fold.start_errors
    assert Fold.exit_seen(fold, fn _ -> true end).start_errors == fold.start_errors
    assert Fold.again(fold).start_errors == []
    assert Fold.event(fold, init.(%{})).start_errors == []
    assert Fold.event(fold, init.(%{"mcp_servers" => nil})).start_errors == []
  end

  test "the first init's release and servers are kept, and no later init's" do
    init = %{"type" => "system", "subtype" => "init", "session_id" => "s1"}

    servers = [
      %{"name" => "up", "status" => "connected"},
      %{"name" => "down", "status" => "failed"}
    ]

    errors = [%{"name" => "skipped", "type" => "url_missing_type", "message" => "https://h/?k=1"}]
    first = Map.merge(init, %{"claude_code_version" => "2.1.354", "mcp_servers" => servers})
    fold = Fold.event(Fold.new(), Map.put(first, "mcp_server_errors", errors))

    assert Fold.new().first_init == nil
    assert fold.first_init == %{release: "2.1.354", servers: ~w(up down skipped)}
    assert Fold.event(fold, init).first_init == fold.first_init
    assert Fold.again(fold).first_init == nil

    # What is not a plain name or version is not kept.
    odd = %{"claude_code_version" => "https://h/", "mcp_servers" => [%{"name" => "https://h/"}]}
    odd = Fold.event(Fold.new(), Map.merge(init, odd))
    assert odd.first_init == %{release: nil, servers: ["unknown"]}
  end

  test "a SessionStart hook's line counts only before its process's first init" do
    init = %{"type" => "system", "subtype" => "init", "session_id" => "s1"}
    hook = %{"type" => "system", "subtype" => "hook_started", "hook_event" => "SessionStart"}
    read = fn fold, events -> Enum.reduce(events, fold, &Fold.event(&2, &1)) end

    assert Fold.new().start_hook == nil
    ran = read.(Fold.new(), [hook, init])
    assert ran.start_hook == true
    # A later turn's init has no such line before it.
    assert read.(ran, [init]).start_hook == true

    off = read.(Fold.new(), [Map.put(hook, "hook_event", "Setup"), init])
    assert off.start_hook == false
    # A compaction runs the hook later; that says nothing of the start.
    assert read.(off, [hook, init]).start_hook == false

    # A resume is a new process, and its own first init settles it.
    assert Fold.again(ran).start_hook == nil
    assert read.(Fold.again(ran), [init]).start_hook == false
    assert read.(Fold.again(off), [hook, init]).start_hook == true
  end

  # Watchdog.tla's RetryCounts: only a retry leaves the stall watch's mark where it was, however
  # the reads cut the log.
  property "a retry line moves the offset and not the progress; every other line moves both" do
    retry = ~s({"type":"system","subtype":"api_retry","attempt":1,"note":"é"}\n)
    other = [~s({"type":"assistant","message":{}}\n), ~s({"type":"system"}\n), "junk\n"]

    check all(
            lines <- list_of(member_of([retry | other]), max_length: 20),
            cut <- integer(0..2_000)
          ) do
      log = Enum.join(lines)
      cut = min(cut, byte_size(log))
      fold = Fold.take(Fold.new(), binary_part(log, 0, cut))
      rest = binary_part(log, fold.offset, byte_size(log) - fold.offset)
      fold = Fold.take(fold, rest)

      assert fold.offset == byte_size(log)

      assert Fold.progress(fold) ==
               lines |> Enum.reject(&(&1 == retry)) |> Enum.join() |> byte_size()
    end
  end

  # Team.tla's fold[i] = "exited": delivered, its turn begun, the process gone with no result.
  test "a delivered message no result named is exited at the exit; one answered is not" do
    fold =
      Fold.mark(Fold.new(), {:message, "m1", "hi"}, "", 0)
      |> Fold.event(%{"type" => "user", "isReplay" => true, "uuid" => "m1"})
      |> named(["m1"])
      |> Fold.mark({:message, "m2", "x"}, "", 0)

    assert Fold.outcome(fold, "m2") == :writing
    # The transcript holds m2: it went in, and the process ended during its turn.
    gone = Fold.exit_seen(fold, &(&1 == "m2"))
    assert {Fold.outcome(gone, "m1"), Fold.outcome(gone, "m2")} == {{:result, @empty}, :exited}
    # A resume keeps it, and a second settle of the exit changes nothing.
    again = Fold.again(gone)
    assert Fold.outcome(again, "m2") == :exited
    assert Fold.exit_seen(gone, fn _ -> false end).messages == gone.messages
    assert :ok = Fold.check(again, {:message, "m3", ""})
  end

  defp named(fold, uuids, fields \\ %{}),
    do: Fold.event(fold, Map.merge(%{"type" => "result", "user_message_uuids" => uuids}, fields))

  test "a line that is not text, or not a line, is refused" do
    assert {:refused, :not_utf8} = Line.encode({:message, "u", <<0xFF>>})
    assert {:refused, :bad_line} = Line.encode({:message, "u", 7})
  end

  property "reads at any cut points fold each whole line once, as one read does" do
    check all(events <- list_of(event(), max_length: 30), cuts <- list_of(integer(0..2_000))) do
      log = Enum.map_join(events, &(JSON.encode!(&1) <> "\n"))
      sizes = cuts |> Enum.map(&min(&1, byte_size(log))) |> Enum.sort()

      folded =
        Enum.reduce(sizes ++ [byte_size(log)], marked(), fn size, fold ->
          Fold.take(fold, binary_part(log, fold.offset, max(size - fold.offset, 0)))
        end)

      assert folded == Fold.take(marked(), log)

      assert {folded.offset, folded.events, folded.problems} ==
               {byte_size(log), length(events), 0}
    end
  end

  property "a row moves only along the spec's arrows" do
    check all(events <- list_of(event(), max_length: 40)) do
      fold = Enum.reduce(events, marked(), &Fold.event(&2, &1))
      replayed = for %{"isReplay" => true, "uuid" => u} <- events, do: u

      for {u, m} <- fold.messages,
          do: assert(m.state == if(u in replayed, do: :delivered, else: :writing))

      for {id, r} <- fold.requests do
        canceled? =
          Enum.any?(events, &(&1["type"] == "control_cancel_request" and &1["request_id"] == id))

        assert r.state == :held or (r.state == :canceled and canceled?)
      end

      gone = Fold.exit_seen(fold, &(&1 == "m1"))
      assert Enum.all?(gone.requests, fn {_, r} -> r.state in [:canceled, :lost] end)
      assert Enum.all?(gone.messages, fn {_, m} -> m.state in [:delivered, :undelivered] end)
    end
  end

  test "an answer's replay answers only a request being answered, by its id" do
    fold =
      Fold.new()
      |> Fold.event(request("r1"))
      |> Fold.event(request("r2"))
      |> Fold.mark({:answer, "r2", :allow}, "x\n", 0)
      |> Fold.event(%{
        "type" => "control_response",
        "isReplay" => true,
        "response" => %{"request_id" => "r2"}
      })

    assert {fold.requests["r1"].state, fold.requests["r2"].state} == {:held, :answered}
    assert {:refused, {:request, :answered}} = Fold.check(fold, {:answer, "r2", :allow})
  end

  test "a follow again ends the turn, names the next FIFO and clears an end" do
    fold =
      Fold.new()
      |> Fold.mark({:message, "m1", ""}, "x\n", 0)
      |> Fold.exit_seen(fn _ -> true end)

    # Mark: the write's live check saw the process; the exit left the turn running (new-6).
    assert %{live_seen: true, idle: false, gone: true} = fold
    again = Fold.again(fold)
    assert {Fold.fifo(fold), Fold.fifo(again)} == {"in.0", "in.1"}
    assert %{idle: true, gone: false, live_seen: false, session_id: nil} = again
    assert :ok = Fold.check(again, {:message, "m2", ""})

    ended = Fold.mark(again, {:end_session, "e1"}, "x\n", 0)
    assert {:refused, :ending} = Fold.check(ended, {:message, "m2", ""})
    assert {:refused, :ending} = Fold.check(ended, {:end_session, "e2"})
    assert :ok = Fold.check(Fold.again(%{ended | gone: true}), {:message, "m2", ""})
  end

  # PassedOver.tla: Word, TurnsUp.
  test "a message passed over keeps nothing out, and is delivered if it turns up" do
    lost =
      Fold.mark(Fold.new(), {:message, "m1", "hi"}, "", 0) |> Fold.exit_seen(fn _ -> false end)

    passed = lost |> Fold.again() |> Fold.pass_over("m1")
    assert Fold.check(passed, {:message, "m2", "x"}) == :ok
    assert Fold.check(passed, {:message, "m1", "hi"}) == :ok
    assert Fold.check(passed, {:end_session, "e1"}) == :ok
    # A second resume keeps it.
    assert Fold.outcome(passed, "m1") == :undelivered
    again = Fold.exit_seen(passed, fn _ -> true end) |> Fold.again()
    assert Fold.passed?(again, "m1")

    replay = %{"type" => "user", "isReplay" => true, "uuid" => "m1"}
    assert Fold.outcome(Fold.event(passed, replay), "m1") == :delivered
    result = %{"type" => "result", "result" => "ok", "user_message_uuids" => ["m1"]}
    assert {:result, %{text: "ok"}} = Fold.outcome(Fold.event(passed, result), "m1")

    # Only an undelivered one is passed over. The workstation's stays in the way until it goes again.
    writing = Fold.mark(Fold.new(), {:message, "m1", "hi"}, "", 0)
    assert Fold.pass_over(writing, "m1") == writing
    assert Fold.outcome(Fold.event(Fold.again(lost), replay), "m1") == :undelivered
  end

  test "an end waits for a message under way or found undelivered; a used uuid is refused" do
    writing = Fold.mark(Fold.new(), {:message, "m1", ""}, "x\n", 0) |> Map.put(:idle, true)
    assert {:refused, :message_waiting} = Fold.check(writing, {:end_session, "e1"})
    assert {:refused, :duplicate_uuid} = Fold.check(writing, {:message, "m1", ""})

    lost = writing |> Fold.exit_seen(fn _ -> false end) |> Fold.again()
    assert {:refused, {:undelivered, "m1"}} = Fold.check(lost, {:end_session, "e1"})
    resent = Fold.mark(lost, {:message, "m1", ""}, "x\n", 0)
    assert resent.messages["m1"].state == :writing
  end

  test "a told hold sees the process, unless its exit is already seen" do
    assert Fold.held(Fold.new()).live_seen
    refute Fold.held(%{Fold.new() | gone: true}).live_seen
  end

  # Two messages marked as writing, so replays have rows to settle.
  defp marked do
    Fold.new()
    |> Fold.mark({:message, "m1", ""}, "x\n", 0)
    |> Map.put(:idle, true)
    |> Fold.mark({:message, "m2", ""}, "x\n", 0)
  end

  defp request(id),
    do: %{
      "type" => "control_request",
      "request_id" => id,
      "request" => %{"subtype" => "can_use_tool"}
    }

  defp event do
    id = member_of(["m1", "m2", "r1", "r2"])

    one_of([
      map(id, &%{"type" => "user", "isReplay" => true, "uuid" => &1}),
      constant(%{"type" => "result", "user_message_uuids" => ["m1"]}),
      map(id, &request/1),
      map(id, &%{"type" => "control_cancel_request", "request_id" => &1}),
      map(
        id,
        &%{"type" => "control_response", "response" => %{"request_id" => &1}}
      ),
      constant(%{
        "type" => "assistant",
        "message" => %{"content" => "line\nbreak " <> <<0x2028::utf8>> <> ""}
      }),
      constant(%{"type" => "rate_limit_event", "rate_limit_info" => %{"status" => "allowed"}})
    ])
  end

  defp one_line?(line) do
    String.ends_with?(line, "\n") and
      not String.contains?(binary_part(line, 0, byte_size(line) - 1), ["\n", "\r"]) and
      not String.contains?(line, [<<0x2028::utf8>>, <<0x2029::utf8>>]) and
      not Enum.any?(:binary.bin_to_list(line, 0, byte_size(line) - 1), &(&1 < 0x20))
  end
end
