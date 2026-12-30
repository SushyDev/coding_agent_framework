defmodule CodingAgentFramework.SurfaceConversationTest do
  # `CodingAgentFramework.conversation/3` on a whole tree (F-260): a main session an import
  # wrote, stopped, so no part acts on it, whose transcript the test writes where Claude Code
  # keeps it, and a message queued for it.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Config, HeadlessStandIn, Mailbox, Stream, Tmux, Transcripts}
  alias CodingAgentFramework.Sessions.Table

  setup do
    dir = test_dir()
    instance = "conv-#{System.unique_integer([:positive])}"
    home = Path.join(dir, instance)

    {:ok, c} =
      Config.new(
        home: home,
        instance: instance,
        programs: programs().paths,
        accounts: ["work"],
        ports: %{intake: free_port(), mcp: free_port()},
        claude: HeadlessStandIn.write!(dir, :on_message),
        env: %{home: dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"},
        user: user(),
        interval: 200,
        undeclared_cues: :raise,
        pressure: calm_pressure(dir)
      )

    File.mkdir_p!(home)
    {:ok, server} = CodingAgentFramework.server(c)
    on_exit(fn -> Tmux.kill_server(server) end)
    %{dir: dir, config: c, home: home}
  end

  defp line(map), do: JSON.encode!(map) <> "\n"

  # F-884. No process of these rows runs, so the tree may settle one between the write and the
  # read: each try writes it again.
  test "a session's compaction while it runs, an interactive one's and a headless one's", ctx do
    start_supervised!({CodingAgentFramework, ctx.config})
    path = Path.join(ctx.home, "caf.db")
    {:ok, db} = Table.open(path)
    {:ok, stream} = Stream.Table.open(path)
    read = &CodingAgentFramework.conversation(ctx.config.instance, &1, &2)

    for {name, session} <- [{"app-main", "s-1"}, {"app-unit", "s-2"}] do
      fields = %{account: "work", session_id: session, cwd: ctx.dir, project: nil, meta: nil}
      Table.imported(db, "ws", name, fields)
      assert {:ok, %{compaction: nil}} = read.(name, [])
    end

    shows = fn name, fields, expected ->
      %{id: id} = Table.get(db, "ws", name)

      assert {:ok, older} =
               await(fn ->
                 :ok = Table.update(db, id, [status: "running", started_at: 7] ++ fields)

                 with {:ok, %{compaction: ^expected, next: next}} <- read.(name, []),
                      do: {:ok, next}
               end)

      older
    end

    field = JSON.encode!(%{state: "running", since: 5, why: nil, start: 7})
    running = %{state: :running, since: 5, trigger: nil, why: nil}
    shows.("app-main", [compacting: field], running)

    fold = %{Stream.Fold.new() | compacting: %{state: :unknown, since: 9, why: "unread"}}
    delegate = %{socket: "/none", transcript: "/none", fold: fold}
    Stream.Table.write(stream, "ws", [{"s-2", delegate}], 1)
    unknown = %{state: :unknown, since: 9, trigger: nil, why: "unread"}
    shows.("app-unit", [role: "delegate"], unknown)
  end

  test "a session's entries by cursor, a delivered message's id, and the rows queued for it",
       ctx do
    start_supervised!({CodingAgentFramework, ctx.config})
    instance = ctx.config.instance
    cwd = Path.join(ctx.dir, "work")
    db_path = Path.join(ctx.home, "caf.db")

    assert {:refused, :unknown_agent} = CodingAgentFramework.conversation(instance, "app-main")
    assert {:refused, :no_instance} = CodingAgentFramework.conversation("nope", "app-main")

    {:ok, sessions} = Table.open(db_path)
    fields = %{account: "work", session_id: "s-1", cwd: cwd, project: nil, meta: nil}
    Table.imported(sessions, "ws", "app-main", fields)

    config_dir = Path.join([ctx.home, "accounts", "work", "claude"])
    {:ok, path} = Transcripts.path(config_dir, cwd, "s-1")

    assert {:ok, %{entries: [], file: false}} =
             CodingAgentFramework.conversation(instance, "app-main")

    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      line(%{type: "user", uuid: "u1", message: %{content: "Look.\n\n[delivery row-1]"}}) <>
        line(%{
          type: "assistant",
          uuid: "a1",
          message: %{id: "m1", content: [%{type: "text", text: "Looked."}]}
        })
    )

    {:ok, mailbox} = Mailbox.Table.open(db_path)
    text = "From app-unit (msg): next"

    Mailbox.Table.store(mailbox, %{
      from: "app-unit",
      to: "app-main",
      text: text,
      uuid: "row-2",
      kind: "msg"
    })

    # A quiet row (F-488) shows as one, pending for the next row that wakes the agent.
    Mailbox.Table.store(mailbox, %{
      from: "app-unit",
      to: "app-main",
      text: "fyi",
      uuid: "row-3",
      kind: "msg",
      wake: false
    })

    # The newest entry first, then the one before it by the older cursor, with no queue.
    assert {:ok, %{entries: [reply], next: next, older: older, queued: queued, reset: nil}} =
             CodingAgentFramework.conversation(instance, "app-main", limit: 1)

    assert %{kind: "assistant", uuid: "a1", text: "Looked."} = reply

    assert [
             %{source: :framework, uuid: "row-2", status: "queued", text: ^text, wake: true},
             %{source: :framework, uuid: "row-3", status: "queued", wake: false}
           ] = queued

    assert {:ok, %{entries: [prompt], older: nil, queued: nil, compaction: nil}} =
             CodingAgentFramework.conversation(instance, "app-main", before: older)

    assert %{kind: "prompt", uuid: "u1", message: "row-1"} = prompt

    # Claude Code queued the row's text while a turn ran: both queues show it, by source.
    File.write!(
      path,
      line(%{
        type: "queue-operation",
        operation: "enqueue",
        content: text <> "\n\n[delivery row-2]"
      }),
      [:append]
    )

    assert {:ok, %{entries: [], queued: [%{source: :framework}, %{wake: false}, claude]}} =
             CodingAgentFramework.conversation(instance, "app-main", from: next)

    assert %{source: :claude_code, message: "row-2"} = claude

    assert {:refused, {:bad, :limit}} =
             CodingAgentFramework.conversation(instance, "app-main", limit: -1)
  end

  # An app shows its pending send beside the queued rows and matches the two by the send's key,
  # since a transcript shows an image send or a slash command in other words than its text.
  test "each queued row carries the key its send was given, or nil", ctx do
    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, ctx.config}))
    instance = ctx.config.instance
    cwd = Path.join(ctx.dir, "work")
    db_path = Path.join(ctx.home, "caf.db")

    {:ok, sessions} = Table.open(db_path)
    fields = %{account: "work", session_id: "s-1", cwd: cwd, project: nil, meta: nil}
    Table.imported(sessions, "ws", "app-main", fields)

    config_dir = Path.join([ctx.home, "accounts", "work", "claude"])
    {:ok, path} = Transcripts.path(config_dir, cwd, "s-1")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, line(%{type: "user", uuid: "u1", message: %{content: "Look."}}))

    sends = [
      {"Fix the parser.", "send-text"},
      {"[Image #1] What is wrong here?", "send-image"},
      {"/compact", "send-slash"}
    ]

    for {text, key} <- sends,
        do:
          {:ok, {:queued, _}} =
            Mailbox.message(parts.mailbox, "operator", "app-main", text, key: key)

    {:ok, {:queued, _}} = Mailbox.message(parts.mailbox, "operator", "app-main", "No key.")

    {:ok, {:queued, _}} =
      Mailbox.notify(parts.mailbox, "app-main", "Job ended.", key: "job:7", mode: :next_turn)

    assert {:ok, %{queued: queued}} = CodingAgentFramework.conversation(instance, "app-main")

    assert [
             %{source: :framework, text: "Fix the parser.", key: "send-text"},
             %{text: "[Image #1] What is wrong here?", key: "send-image"},
             %{text: "/compact", key: "send-slash"},
             %{text: "No key.", key: nil},
             %{text: "Job ended.", key: "job:7"}
           ] = queued

    refute Enum.any?(queued, &Map.has_key?(&1, :reply_to))
  end

  # F-683: an app shows every row to the agent that is not delivered, with why it waits, and
  # never reads caf's database.
  test "queued holds every undelivered row with its reason, not delivered or replaced ones",
       ctx do
    start_supervised!({CodingAgentFramework, ctx.config})
    instance = ctx.config.instance
    cwd = Path.join(ctx.dir, "work")
    db_path = Path.join(ctx.home, "caf.db")

    {:ok, sessions} = Table.open(db_path)
    fields = %{account: "work", session_id: "s-1", cwd: cwd, project: nil, meta: nil}
    Table.imported(sessions, "ws", "app-main", fields)

    config_dir = Path.join([ctx.home, "accounts", "work", "claude"])
    {:ok, path} = Transcripts.path(config_dir, cwd, "s-1")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, line(%{type: "user", uuid: "u1", message: %{content: "Look."}}))

    {:ok, mailbox} = Mailbox.Table.open(db_path)

    store = fn uuid, fields ->
      id =
        Mailbox.Table.store(
          mailbox,
          %{from: "app-unit", to: "app-main", text: "text #{uuid}", uuid: uuid, kind: "msg"}
        )

      if fields != [], do: Mailbox.Table.update(mailbox, id, fields)
      id
    end

    store.("r-queued", [])
    store.("r-held", status: "undelivered", attempt: {:wait_bound, %{refused: "screen"}})
    store.("r-delivered", status: "delivered")
    store.("r-replaced", status: "undelivered", attempt: {:replaced, "progress"})
    store.("r-superseded", status: "superseded")
    store.("r-no-waiter", attempt: :no_waiter)

    assert {:ok, %{queued: queued}} = CodingAgentFramework.conversation(instance, "app-main")

    assert [
             %{uuid: "r-queued", status: "queued", reason: nil, text: "text r-queued"} = first,
             %{uuid: "r-held", status: "undelivered", reason: "wait_bound"},
             %{uuid: "r-no-waiter", status: "queued", reason: "no_waiter"}
           ] = queued

    assert %{id: id, from: "app-unit", kind: "msg", at: at} = first
    assert is_integer(id) and is_integer(at)
  end

  # F-479: an app posts a widget for an event outside the transcript, and the conversation shows
  # it among the agent's entries by time, with nothing delivered to the agent or written into
  # its transcript.
  test "an app widget shows in the conversation and reaches no agent", ctx do
    start_supervised!({CodingAgentFramework, ctx.config})
    instance = ctx.config.instance
    cwd = Path.join(ctx.dir, "work")
    db_path = Path.join(ctx.home, "caf.db")
    widget = %{at: 1_795_597_201_500, kind: "show.run_ended", data: %{run: 7}, ref: "run-7"}

    assert {:refused, :unknown_agent} =
             CodingAgentFramework.post_widget(instance, "app-main", widget)

    assert {:refused, :no_instance} = CodingAgentFramework.post_widget("nope", "app-main", widget)

    {:ok, sessions} = Table.open(db_path)
    fields = %{account: "work", session_id: "s-1", cwd: cwd, project: nil, meta: nil}
    Table.imported(sessions, "ws", "app-main", fields)

    config_dir = Path.join([ctx.home, "accounts", "work", "claude"])
    {:ok, path} = Transcripts.path(config_dir, cwd, "s-1")
    File.mkdir_p!(Path.dirname(path))

    bytes =
      line(%{
        type: "user",
        uuid: "u1",
        timestamp: "2026-11-25T09:00:01.000Z",
        message: %{content: "Go."}
      }) <>
        line(%{
          type: "assistant",
          uuid: "a1",
          timestamp: "2026-11-25T09:00:02.000Z",
          message: %{id: "m1", content: [%{type: "text", text: "Gone."}]}
        })

    File.write!(path, bytes)

    assert {:ok, :posted} = CodingAgentFramework.post_widget(instance, "app-main", widget)
    assert {:ok, :already} = CodingAgentFramework.post_widget(instance, "app-main", widget)

    assert {:refused, {:bad, :kind}} =
             CodingAgentFramework.post_widget(instance, "app-main", %{
               widget
               | kind: "delivery.msg"
             })

    assert {:ok, %{entries: [prompt, shown, reply], queued: []}} =
             CodingAgentFramework.conversation(instance, "app-main")

    assert {%{uuid: "u1"}, %{uuid: "a1"}} = {prompt, reply}

    assert %{kind: "widget", widget: %{kind: "show.run_ended", ref: "run-7", source: "app"}} =
             shown

    # Nothing reached the agent: no row to it, and its transcript is as it was.
    {:ok, mailbox} = Mailbox.Table.open(db_path)
    assert [] = Mailbox.Table.rows(mailbox)
    assert File.read!(path) == bytes
  end

  # F-861: Claude Code writes the transcript with its first line, so a page that opens before it
  # must still show what a person just sent.
  describe "with no transcript file yet" do
    setup ctx do
      start_supervised!({CodingAgentFramework, ctx.config})
      db_path = Path.join(ctx.home, "caf.db")
      cwd = Path.join(ctx.dir, "work")
      {:ok, sessions} = Table.open(db_path)
      {:ok, mailbox} = Mailbox.Table.open(db_path)
      fields = %{account: "work", session_id: "s-1", cwd: cwd, project: nil, meta: nil}
      row = Table.imported(sessions, "ws", "app-main", fields)

      {:ok, path} =
        Transcripts.path(Path.join([ctx.home, "accounts", "work", "claude"]), cwd, "s-1")

      File.mkdir_p!(Path.dirname(path))
      %{sessions: sessions, row: row, mailbox: mailbox, path: path}
    end

    defp read(ctx, opts \\ []),
      do: CodingAgentFramework.conversation(ctx.config.instance, "app-main", opts)

    defp send_row(ctx, uuid) do
      row = %{from: "operator", to: "app-main", text: "Go.", uuid: uuid, kind: "msg"}
      Mailbox.Table.store(ctx.mailbox, row)
    end

    defp prompt(uuid, text), do: line(%{type: "user", uuid: uuid, message: %{content: text}})

    defp post(ctx, ref) do
      widget = %{at: 1_795_597_201_500, kind: "show.run_ended", data: %{}, ref: ref}
      {:ok, :posted} = CodingAgentFramework.post_widget(ctx.config.instance, "app-main", widget)
    end

    test "a waiting row shows, and once delivered it is one entry and waits no more", ctx do
      id = send_row(ctx, "row-1")

      assert {:ok, %{queued: [%{uuid: "row-1", status: "queued"}], next: next} = first} =
               read(ctx)

      assert %{entries: [], older: nil, reset: nil, file: false} = first

      assert {:ok, %{queued: [%{uuid: "row-1"}], entries: [], reset: nil, file: false} = again} =
               read(ctx, from: next)

      File.write!(ctx.path, prompt("u1", "Go.\n\n[delivery row-1]"))
      Mailbox.Table.update(ctx.mailbox, id, status: "delivered")

      assert {:ok, %{entries: [%{kind: "prompt", message: "row-1"}], queued: []} = read} =
               read(ctx, from: again.next)

      assert %{reset: nil, file: true} = read
      assert {:ok, %{entries: [], queued: [], file: true}} = read(ctx, from: read.next)
    end

    test "the first read's cursor reads every line and widget once, from the file's start", ctx do
      post(ctx, "before")
      assert {:ok, %{entries: [%{widget: %{ref: "before"}}], next: next}} = read(ctx)

      post(ctx, "after")
      File.write!(ctx.path, for(n <- 1..5, do: prompt("u#{n}", "Line #{n}.")))

      {entries, _next} =
        Enum.flat_map_reduce(1..4, next, fn _, from ->
          assert {:ok, %{entries: entries, next: next, reset: nil}} =
                   read(ctx, from: from, limit: 2)

          {entries, next}
        end)

      assert ~w(u1 u2 u3 u4 u5) = for(%{kind: "prompt", uuid: uuid} <- entries, do: uuid)
      assert ["after"] = for(%{kind: "widget", widget: w} <- entries, do: w.ref)
    end

    test "more widgets than a page are read back with no file", ctx do
      for ref <- ~w(w1 w2 w3), do: post(ctx, ref)

      assert {:ok, %{entries: newest, older: older, file: false}} = read(ctx, limit: 2)
      assert {:ok, %{entries: oldest, older: nil} = back} = read(ctx, before: older, limit: 2)
      assert %{next: nil, queued: nil, file: nil} = back
      assert ~w(w1 w2 w3) = for(%{widget: w} <- oldest ++ newest, do: w.ref)
    end

    test "a file removed after it was read is refused to the cursors that read it", ctx do
      File.write!(ctx.path, [prompt("u1", "One."), prompt("u2", "Two.")])
      assert {:ok, %{next: next, older: older, file: true}} = read(ctx, limit: 1)
      File.rm!(ctx.path)

      assert {:refused, :no_file} = read(ctx, from: next)
      assert {:refused, :no_file} = read(ctx, before: older)
      assert {:ok, %{entries: [], file: false}} = read(ctx)
    end

    test "every other refusal and unknown stays one", ctx do
      send_row(ctx, "row-1")

      assert {:refused, :unknown_agent} =
               CodingAgentFramework.conversation(ctx.config.instance, "app-nobody")

      assert {:refused, {:bad, :from}} = read(ctx, from: "nope")
      assert {:refused, {:bad, :before}} = read(ctx, before: "nope")
      assert {:refused, {:bad, :limit}} = read(ctx, limit: 0)
      assert {:unknown, {:timeout, 0}} = read(ctx, timeout: 0)

      # The host's shell fails on a file it cannot read.
      File.write!(ctx.path, prompt("u1", "One."))
      File.chmod!(ctx.path, 0o000)
      assert {:unknown, {:host, {:sh, 1, _}}} = read(ctx)
    end

    test "a session not known yet is read the same, and its cursor goes on in its file", ctx do
      send_row(ctx, "row-1")
      Table.update(ctx.sessions, ctx.row, session_id: nil)
      File.write!(ctx.path, for(n <- 1..3, do: prompt("u#{n}", "Line #{n}.")))

      assert {:ok, %{entries: [], queued: [%{uuid: "row-1"}], file: false, next: next}} =
               read(ctx)

      Table.update(ctx.sessions, ctx.row, session_id: "s-1")

      assert {:ok, %{entries: entries, reset: nil, file: true}} = read(ctx, from: next)
      assert ~w(u1 u2 u3) = Enum.map(entries, & &1.uuid)
    end

    test "a resume whose session is not named yet reads the one it resumes", ctx do
      File.write!(ctx.path, prompt("u1", "One."))
      assert {:ok, %{next: next}} = read(ctx)
      Table.update(ctx.sessions, ctx.row, session_id: nil, resume: "s-1")

      assert {:ok, %{entries: [], reset: nil, file: true}} = read(ctx, from: next)
    end

    test "a cursor of the session before begins again in the new one, once", ctx do
      File.write!(ctx.path, prompt("u1", "One."))
      assert {:ok, %{next: next}} = read(ctx)
      Table.update(ctx.sessions, ctx.row, session_id: "s-2")

      assert {:ok, %{entries: [], reset: :new_file, file: false, next: next}} =
               read(ctx, from: next)

      File.write!(Path.join(Path.dirname(ctx.path), "s-2.jsonl"), prompt("u2", "Two."))
      assert {:ok, %{entries: [%{uuid: "u2"}], reset: nil}} = read(ctx, from: next)
    end
  end
end
