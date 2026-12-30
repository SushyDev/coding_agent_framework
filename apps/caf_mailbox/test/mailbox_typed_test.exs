defmodule CodingAgentFramework.MailboxTypedTest do
  @moduledoc """
  The `typed` transport over a real `Sessions`, `Registry`, `Transcripts` and `Inlet`, real
  dtach and tmux in this test's own directory, and `ScreenStandIn` in place of Claude Code: it
  draws 2.1.322's captured screens and takes a line at Enter. No `Intake` runs, so the session
  never has a waiter. The test writes the transcript's user line as Claude Code would. Each test
  names the `Delivery.tla` property it checks.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.TestHost
  @subject_take_bound 1_000
  @subject_deliver_bound 3_000

  alias CodingAgentFramework.{Accounts, Grants, Inlet, Mailbox, ScreenStandIn, Sessions}
  alias CodingAgentFramework.{Registry, SessionsSetup, Transcripts}
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Mailbox.{Table, Transport}

  doctest Transport.Typed

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"},
      %{name: "operator", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      # Longer on a loaded host. A test whose text never shows has a short one by its tag: it waits
      # the whole of it, more than once.
      inlet: start_supervised!({Inlet, tmux: ctx.server, see: ctx[:see] || scaled(2_000)}),
      registry: ctx.registry,
      transcripts: transcripts,
      accounts: accounts,
      # The default, longer on a loaded host. A test writes a typed row's user line only after the
      # stand-in's turn for it, and past this bound the row is typed again (F-397). One store open took
      # 2 to 9 s under load. A test that needs the bound to pass has a short one by its tag.
      take_bound: scaled(ctx[:take_bound] || 10_000),
      home: ctx.dir
    ]

    {:ok, mtable} = Table.open(db)
    {:ok, mailbox: start_supervised!({Mailbox, mopts}), mtable: mtable, mopts: mopts}
  end

  # OnlyIntoEndedTurn, InOrder, SettleSeen: a row is typed on one line with its uuid, one line
  # at a time, into an ended turn with an empty box, and is delivered by its user line once the
  # turn it started has ended. The start recorded the release the screen is read by.
  # AllInOneTurn (F-638): the rows stored while a line is in flight go in the next line
  # together, each with its own mark, so they cost one turn, not one each.
  test "typed one line at a time into an ended turn, settled by the transcript's user line",
       ctx do
    main = main(ctx)
    assert %{release: "2.1.322"} = Sessions.Table.get(ctx.table, "test", "main")
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "one")

    %{uuid: u1} = Table.get(ctx.mtable, one)
    line1 = "From d1 (message): one [delivery #{u1}]"
    assert {:ok, [^line1]} = submitted(ctx, 1)
    assert %{status: "sending", via: "typed", at: pid} = Table.get(ctx.mtable, one)
    assert pid == main.pid

    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d1", "main", "two")
    {:ok, {:queued, three}} = Mailbox.notify(ctx.mailbox, "main", "three", mode: :next_turn)
    cue(ctx)
    assert %{status: "queued"} = Table.get(ctx.mtable, two)
    assert %{status: "queued"} = Table.get(ctx.mtable, three)

    user_line(main, line1)
    assert {:ok, %{status: "delivered"}} = until(ctx, one, &(&1.status == "delivered"))

    [u2, u3] = Enum.map([two, three], &Table.get(ctx.mtable, &1).uuid)

    line2 =
      "From d1 (message): two\n\nFrom framework (message): three\n\n[delivery #{u3}] " <>
        "[delivery #{u2}]"

    assert {:ok, [^line1, typed]} = submitted(ctx, 2)
    assert typed == String.replace(line2, "\n", "\\n")
    assert %{status: "sending", via: "ride", at: ^two} = Table.get(ctx.mtable, three)
    user_line(main, line2)
    assert {:ok, %{via: "typed", again: 0}} = until(ctx, two, &(&1.status == "delivered"))
    assert {:ok, %{via: "ride", at: ^two}} = until(ctx, three, &(&1.status == "delivered"))
  end

  # F-858: a mark the row's text quotes is typed quoted, so the line's marks are the
  # transport's, and the row settles once by its own. The bound is checked on the quoted text:
  # a row that fit as written and not quoted goes by its file, with its own mark whole.
  test "a quoted mark is typed quoted, and a row it takes past the bound goes by its file",
       ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "It said [delivery x-1].")
    %{uuid: u1} = Table.get(ctx.mtable, one)
    line1 = "From d1 (message): It said [quoted delivery x-1]. [delivery #{u1}]"
    assert {:ok, [^line1]} = submitted(ctx, 1)
    assert Transport.Waiter.marks(line1) == [u1]
    user_line(main, line1)
    assert {:ok, %{status: "delivered"}} = until(ctx, one, &(&1.status == "delivered"))

    # As written, its pasted line is the bound's length; quoted, 7 bytes longer.
    frame = "From d1 (message): "
    quote = " [delivery x-2]"
    own = byte_size(Transport.Typed.text("", CodingAgentFramework.Stream.uuid()))
    filler = String.duplicate("x", Transport.Typed.bound() - byte_size(frame <> quote) - own)
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d1", "main", filler <> quote)
    %{uuid: u2} = Table.get(ctx.mtable, two)

    assert byte_size(Transport.Typed.text(frame <> filler <> quote, u2)) ==
             Transport.Typed.bound()

    file = Path.join(Sessions.due_dir(ctx.dir, "main"), "#{two}.md")
    line2 = "From d1 (message): a message for you is in `#{file}`; read it. [delivery #{u2}]"
    assert {:ok, [^line1, ^line2]} = submitted(ctx, 2)
    assert File.read!(file) == frame <> filler <> " [quoted delivery x-2]"
    user_line(main, line2)
    assert {:ok, %{status: "delivered"}} = until(ctx, two, &(&1.status == "delivered"))
  end

  # Delivery.tla's QuietNeverWakes, QuietByNextTurn and QuietOnce by the typed transport
  # (F-488): a quiet row is never typed alone; the next waking row's line carries it ahead of
  # its own text, and that row's user line settles both.
  test "a quiet row is never typed alone, and goes in ahead of the next waking row", ctx do
    main = main(ctx)
    {:ok, {:queued, q}} = Mailbox.message(ctx.mailbox, "d1", "main", "fyi", wake: false)
    cue(ctx)
    assert %{status: "queued", via: nil} = Table.get(ctx.mtable, q)

    {:ok, {:queued, go}} = Mailbox.message(ctx.mailbox, "d1", "main", "go")
    [uq, ugo] = Enum.map([q, go], &Table.get(ctx.mtable, &1).uuid)
    line = "From d1 (message): fyi\n\n[delivery #{uq}]\n\nFrom d1 (message): go [delivery #{ugo}]"
    assert {:ok, [typed]} = submitted(ctx, 1)
    assert typed == String.replace(line, "\n", "\\n")
    assert %{status: "sending", via: "ride", at: ^go} = Table.get(ctx.mtable, q)

    user_line(main, line)

    for id <- [go, q] do
      assert {:ok, %{status: "delivered"}} = until(ctx, id, &(&1.status == "delivered"))
    end
  end

  # F-1033: news rides as a quiet row does, with its full text, and is typed by itself once its
  # bound has passed (`Delivery.tla`'s NewsDue).
  test "news goes in ahead of the next waking row, or by itself past its bound", ctx do
    main = main(ctx)
    [first, late] = for text <- ["It runs.", "It runs on."], do: news(ctx, text)
    :ok = Table.update(ctx.mtable, late, status: "kept")
    cue(ctx)
    assert %{status: "queued", via: nil} = Table.get(ctx.mtable, first)

    {:ok, {:queued, go}} = Mailbox.message(ctx.mailbox, "d1", "main", "go")
    line = "#{line(ctx, first, "It runs.")}\n\nFrom d1 (message): go [delivery #{uuid(ctx, go)}]"
    assert {:ok, [typed]} = submitted(ctx, 1)
    assert typed == String.replace(line, "\n", "\\n")
    user_line(main, line)
    for id <- [go, first], do: assert({:ok, _} = until(ctx, id, &(&1.status == "delivered")))

    :ok = Table.update(ctx.mtable, late, status: "queued", created_at: 0)
    cue(ctx)
    assert {:ok, [_, alone]} = submitted(ctx, 2)
    assert alone =~ "It runs on. [delivery #{uuid(ctx, late)}]"
  end

  defp news(ctx, text) do
    row = %{
      from: "d1",
      to: "main",
      text: text,
      uuid: CodingAgentFramework.Stream.uuid(),
      kind: "msg",
      wake: :news
    }

    Table.store(ctx.mtable, row)
  end

  defp uuid(ctx, id), do: Table.get(ctx.mtable, id).uuid
  defp line(ctx, id, text), do: "From d1 (message): #{text}\n\n[delivery #{uuid(ctx, id)}]"

  # F-188's new-3: the framework's own frame names the sender's account, read from the sender's
  # agent row, so an app passes no frame of its own for it.
  test "the frame names the sender's account from its agent row", ctx do
    main(ctx)
    d1 = %{host: "test", name: "d1", socket: "d1", account: "other", cwd: ctx.dir}
    Sessions.Table.starting(ctx.table, Map.merge(d1, %{role: "delegate", resume: nil}))
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "one")

    # Typed whole or by its pointer line, the frame is the same.
    %{uuid: u1} = Table.get(ctx.mtable, one)
    assert {:ok, ["From d1 on other (message): " <> rest]} = submitted(ctx, 1)
    assert String.ends_with?(rest, "[delivery #{u1}]")
  end

  # NoLongTyped, Arrives (F-142, F-279): a row past the paste's bound is written whole to the
  # session's due directory, which its start may read by `--add-dir`, and the line pasted names
  # that file; its user line settles it. Rows keep their order. AllInOneTurn (F-638): the rows
  # due when the turn ends go in the one file, in order, and the line names each row's mark.
  test "a row past the paste's bound is written to a file the pasted line names", ctx do
    main = main(ctx)
    {args, 0} = System.cmd(program!(:ps), ["-ww", "-o", "args=", "-p", "#{main.pid}"])
    due = Sessions.due_dir(ctx.dir, "main")
    assert args =~ "--add-dir #{due}"

    # Both are stored while a turn runs, so both are due when it ends.
    since(ctx, main)
    set_turn(ctx, main, "busy")
    long = String.duplicate("x", Transport.Typed.bound())
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", long)
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d1", "main", "#{long}\nline two")
    assert {:ok, _} = until(ctx, one, &(&1.attempt == "running"))
    set_turn(ctx, main, "idle")
    cue(ctx)

    file = Path.join(due, "#{one}.md")
    [u1, u2] = Enum.map([one, two], &Table.get(ctx.mtable, &1).uuid)

    line1 =
      "From d1 (message): a message for you is in `#{file}`; read it. [delivery #{u2}] " <>
        "[delivery #{u1}]"

    assert {:ok, [^line1]} = submitted(ctx, 1)

    text =
      "From d1 (message): #{long}\n\nFrom d1 (message):\n\n#{long}\nline two\n\n" <>
        "[delivery #{u2}]"

    assert File.read!(file) == text
    assert %{status: "sending", via: "typed"} = Table.get(ctx.mtable, one)
    assert %{status: "sending", via: "ride", at: ^one} = Table.get(ctx.mtable, two)

    user_line(main, line1)
    assert {:ok, %{status: "delivered"}} = until(ctx, one, &(&1.status == "delivered"))
    assert {:ok, %{status: "delivered"}} = until(ctx, two, &(&1.status == "delivered"))
    # The file stays after delivery: the agent reads it in the turn the line starts.
    assert File.read!(file) == text
    refute File.exists?(Path.join(due, "#{two}.md"))
  end

  # Delivery.tla's CallerEnds, seen from the turn (F-798): a call whose client gave up waits on
  # in the process that serves it. A turn that runs may hold the call, so its wait stays; once
  # the turn ended no call of it is left, and a look for a move drops the wait.
  test "a wait stays while its turn runs, and is dropped once the turn ended", ctx do
    main = main(ctx)
    since(ctx, main)
    set_turn(ctx, main, "busy")
    key = CodingAgentFramework.Stream.uuid()
    wait = Task.async(fn -> Mailbox.await(ctx.mailbox, "main", key, 60_000) end)

    held = fn ->
      if Mailbox.awaited(ctx.mailbox, "main") == {:ok, [key]}, do: {:ok, :held}
    end

    assert {:ok, _} = await(held, scaled(10_000))
    # Read again: the wait is still there, so the look above dropped nothing.
    assert {:ok, [^key]} = Mailbox.awaited(ctx.mailbox, "main")

    set_turn(ctx, main, "idle")
    assert {:ok, []} = Mailbox.awaited(ctx.mailbox, "main")
    assert {:unknown, :turn_ended} = Task.await(wait, scaled(5_000))

    # The report it waited for goes in as any row does.
    {:ok, {:queued, id}} = Mailbox.report(ctx.mailbox, "d1", "main", key, {:reply, "Done.", %{}})
    assert {:ok, %{via: "typed"}} = until(ctx, id, &(&1.status == "sending"))
  end

  # With no framework home there is nowhere to write the file: the row is not typed, and waits
  # for a waiter, which the wake line, typed once in its place, may bring (F-240).
  test "a row too long to type, with no home, waits", ctx do
    main(ctx)
    stop_supervised!(Mailbox)
    spec = Supervisor.child_spec({Mailbox, Keyword.delete(ctx.mopts, :home)}, id: :no_home)
    mailbox = start_supervised!(spec)
    text = String.duplicate("x", Transport.Typed.bound())
    {:ok, {:queued, long}} = Mailbox.message(mailbox, "d1", "main", text)

    # A pass while main's start still reads running writes `running` as the attempt, and only a
    # later pass types: each look cues the Mailbox, as the app's session reader would, and only
    # the attempt that types ends the wait (F-666).
    assert {:ok, %{status: "queued"}} =
             await(
               fn ->
                 cued(ctx, mailbox, %{topic: "sessions:test:work", ids: []})
                 row = Table.get(ctx.mtable, long)

                 if row.attempt == ~s(["too_long","no_home"]),
                   do: {:ok, row},
                   else: {:not_yet, row}
               end,
               scaled(5_000)
             )

    %{uuid: uuid} = Table.get(ctx.mtable, long)
    assert {:ok, [wake]} = submitted(ctx, 1)
    assert wake == Transport.Typed.wake(uuid)
    assert %{status: "queued"} = Table.get(ctx.mtable, long)
  end

  # F-548 (`Inlet.tla`'s SecondRead, GoesOn): the pane reads garbled, the 2.1.322 capture, while
  # its session file reads idle. The write sends one Ctrl-L, the pane is drawn again with its box
  # empty, and the row is pasted and delivered as any. No one is told.
  test "a garbled pane mended by its one redraw takes the row", ctx do
    d1 = session(ctx, "d1", garbled: :mends)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "main", "d1", "one")

    %{uuid: u1} = Table.get(ctx.mtable, one)
    line1 = "From main (message): one [delivery #{u1}]"
    assert {:ok, [^line1]} = submitted(ctx, 1)
    assert ScreenStandIn.redraws(ctx.dir) == 1

    user_line(d1, line1)
    assert {:ok, %{status: "delivered"}} = until(ctx, one, &(&1.status == "delivered"))
    assert Agents.unreadable(Sessions.Table.get(ctx.table, "test", "d1")) == nil
  end

  # F-548 (OneKeyPerSpell, OneNoticePerSpell, ScreenUnknown then ScreenRefused): a pane still
  # garbled after its one Ctrl-L. The write is unknown and its unreadable prompt opens, once
  # (F-503c, `Inlet.tla`'s Open). The row is due again past the take bound, and the spell
  # refuses it with no key; the wake line and the row behind it are refused the same way. Each
  # ends undelivered at the wait bound.
  @tag take_bound: @subject_take_bound, see: 2_000
  test "a pane still unrecognized after one redraw: unknown, one prompt, no second key", ctx do
    blind(ctx, garbled: true)
  end

  # F-548: a dialog with no hook event that Screen does not know reads as a garbled pane does.
  # It gets exactly one key, which leaves it, and no more.
  @tag take_bound: @subject_take_bound, see: 2_000
  test "an unknown dialog with no hook gets exactly one key", ctx do
    blind(ctx, unknown_dialog: true)
  end

  defp blind(ctx, stand_in) do
    session(ctx, "d1", stand_in)
    stop_supervised!(Mailbox)
    opts = Keyword.merge(ctx.mopts, wait_bound: scaled(1_000), sessions: ctx.sessions)
    mailbox = start_supervised!(Supervisor.child_spec({Mailbox, opts}, id: :blind))
    {:ok, {:queued, one}} = Mailbox.message(mailbox, "main", "d1", "one")
    {:ok, {:queued, two}} = Mailbox.message(mailbox, "main", "d1", "two")

    assert {:ok, %{"at" => at}} =
             await(
               fn ->
                 cued(ctx, mailbox, %{topic: "sessions:test:work", ids: []})
                 field = Agents.unreadable(Sessions.Table.get(ctx.table, "test", "d1"))
                 if field, do: {:ok, field}, else: :none
               end,
               scaled(5_000)
             )

    for id <- [one, two] do
      assert {:ok, %{status: "undelivered"}} = settled(ctx, mailbox, id)
    end

    # One prompt: the field the first unknown answer wrote. The only notices are each row's
    # `undelivered`, which answers its row.
    assert %{"at" => ^at} = Agents.unreadable(Sessions.Table.get(ctx.table, "test", "d1"))
    assert for(%{kind: "notice", reply_to: nil} = r <- Table.rows(ctx.mtable), do: r) == []
    assert ScreenStandIn.redraws(ctx.dir) == 1
    assert ScreenStandIn.submitted(ctx.dir) == []
  end

  # BlindSettles (Break_Delivery_ScreenAgain, F-540): a session whose pane the Inlet cannot read
  # while its session file reads idle. The first typed write sends the one redraw key and is
  # unknown (F-548); a main session has no parent to tell. Past the take bound the row is due
  # again, refused on the screen with no key, and never marked again: one wake line, which the
  # screen refuses too, then undelivered at the wait bound, its sender told, and the row behind
  # it goes the same way. Before F-540, each pass marked and refused the row again, for hours,
  # and the row behind it waited.
  @tag take_bound: @subject_take_bound, see: 2_000
  test "a row the screen refuses is not typed again, and the wait bound settles it", ctx do
    main(ctx, garbled: true)
    stop_supervised!(Mailbox)
    opts = Keyword.put(ctx.mopts, :wait_bound, scaled(1_000))
    mailbox = start_supervised!(Supervisor.child_spec({Mailbox, opts}, id: :blind))
    {:ok, {:queued, one}} = Mailbox.message(mailbox, "d1", "main", "one")
    {:ok, {:queued, two}} = Mailbox.message(mailbox, "d1", "main", "two")
    # F-965: carried by `one`, due in its place once the bound gave up on that one, and refused
    # the same way.
    reply = {:reply, "one", %{}}
    {:ok, {:queued, report}} = Mailbox.report(mailbox, "d1", "main", "b1", reply)
    assert %{status: "carried", replaced_by: ^one} = Table.get(ctx.mtable, report)

    for id <- [one, two, report] do
      assert {:ok, row} = settled(ctx, mailbox, id)

      assert %{status: "undelivered", attempt: attempt, woke_at: woke_at} = row
      assert attempt == ~s(["wait_bound",["screen","unrecognized"]])
      assert is_integer(woke_at)

      assert [%{from_agent: "framework", to_agent: "d1", text: text}] =
               for(r <- Table.rows(ctx.mtable), r.kind == "notice", r.reply_to == row.uuid, do: r)

      assert text == "undelivered: message #{id} to main, after #{div(scaled(1_000), 1000)} s"
    end

    assert ScreenStandIn.submitted(ctx.dir) == []
    assert {:ok, []} = Mailbox.open_to(mailbox, "main")
  end

  # Break_Delivery_SettleEarly's guard (the take bound): with no user line past it, the row is
  # due again, first, under its same uuid, and typed again. The row stored behind it waits only
  # that long, and goes with the retry (F-277, F-638).
  @tag take_bound: @subject_take_bound, see: 2_000
  test "a typed row with no user line past the take bound is due again", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "lost one")
    %{uuid: u1} = Table.get(ctx.mtable, one)
    assert {:ok, ["From d1 (message): lost one [delivery " <> _]} = submitted(ctx, 1)
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d1", "main", "two")
    assert {:ok, %{uuid: ^u1, again: 1}} = until(ctx, one, &(&1.again == 1))

    %{uuid: u2} = Table.get(ctx.mtable, two)
    line = "From d1 (message): lost one\\n\\nFrom d1 (message): two\\n\\n[delivery #{u2}] "
    assert {:ok, [_, line2]} = submitted(ctx, 2)
    assert line2 == line <> "[delivery #{u1}]"
    user_line(main, String.replace(line2, "\\n", "\n"))
    assert {:ok, %{status: "delivered"}} = until(ctx, one, &(&1.status == "delivered"))

    assert {:ok, %{status: "delivered", via: "ride"}} =
             until(ctx, two, &(&1.status == "delivered"))
  end

  # F-277, F-279: a short text goes whole, with its 25 characters of frame and 48 of mark.
  test "a 4-character message is pasted whole and settles by its line", ctx do
    main = main(ctx)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "operator", "main", "test")
    %{uuid: u1} = Table.get(ctx.mtable, one)
    line1 = "From operator (message): test [delivery #{u1}]"
    assert String.length(line1) > 76
    assert {:ok, [^line1]} = submitted(ctx, 1)

    user_line(main, line1)
    assert {:ok, %{status: "delivered"}} = until(ctx, one, &(&1.status == "delivered"))
    refute File.exists?(Path.join(Sessions.due_dir(ctx.dir, "main"), "#{one}.md"))
  end

  # F-279: a row of any length within the bound, and of any number of lines, is pasted whole
  # into the default 200-column pane, not as a file. Its user line carries the whole text and
  # its mark, and settles it. F-287: this stand-in asks for bracketed paste only at its start,
  # before its pane attaches under dtach, so the pane never sees it; the paste's own markers
  # keep its newlines from submitting.
  test "a 300-character and a 5-line message each go pasted and settle by their line", ctx do
    main = main(ctx, paste_mode: :once)
    wide = String.duplicate("y", 300)
    lines = Enum.map_join(1..5, "\n", &"line #{&1}")
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "operator", "main", wide)

    %{uuid: u1} = Table.get(ctx.mtable, one)
    text1 = "From operator (message): #{wide} [delivery #{u1}]"
    assert {:ok, [^text1]} = submitted(ctx, 1)
    # Its line comes before anything else: past the take bound with none, it is typed again.
    user_line(main, text1)
    assert {:ok, %{status: "delivered"}} = until(ctx, one, &(&1.status == "delivered"))
    # A screen no read recognizes within the paste's bound gets the wake line in its place.
    look = fn -> Inlet.look(ctx.mopts[:inlet], "main", "2.1.322") end
    assert {:ok, _} = await(look, &match?(%{state: :idle}, &1), scaled(10_000))
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "operator", "main", lines)

    %{uuid: u2} = Table.get(ctx.mtable, two)
    text2 = "From operator (message):\n\n#{lines} [delivery #{u2}]"
    assert {:ok, [^text1, line2]} = submitted(ctx, 2)
    assert line2 == String.replace(text2, "\n", "\\n"), inspect(Table.get(ctx.mtable, two))
    user_line(main, text2)
    assert {:ok, %{status: "delivered"}} = until(ctx, two, &(&1.status == "delivered"))

    due = Sessions.due_dir(ctx.dir, "main")
    refute File.exists?(Path.join(due, "#{one}.md")) or File.exists?(Path.join(due, "#{two}.md"))
  end

  # SettleSeen, Break_Delivery_SettleAtIdle (F-277): a typed row's line delivers it while the
  # turn it started still runs. The app may answer each turn's end itself, so no settle reads an
  # ended turn; a row waiting for one stayed sending, and every row behind it waited. Here the
  # pointer's line is in the transcript, the session file reads busy, and the row is delivered;
  # the row behind it goes once the turn ends.
  test "a typed pointer's line delivers its row while the turn runs", ctx do
    main = main(ctx)
    since = since(ctx, main)
    long = String.duplicate("x", Transport.Typed.bound())
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", long)

    %{uuid: u1} = Table.get(ctx.mtable, one)
    assert {:ok, [line1]} = submitted(ctx, 1)
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d1", "main", "two")
    assert line1 =~ "a message for you is in `" and line1 =~ "[delivery #{u1}]"
    running(ctx, main, since)

    # Typed once, within its take bound.
    user_line(main, line1)
    assert {:ok, %{again: 0}} = until(ctx, one, &(&1.status == "delivered"))
    # A pass that read the turn before it ran may have marked the row: the Inlet reads the turn
    # again before it types, refuses, and the row is queued again.
    assert {:ok, _} = until(ctx, two, &(&1.status == "queued"))
    assert [^line1] = ScreenStandIn.submitted(ctx.dir)

    set_turn(ctx, main, "idle")
    assert {:ok, [^line1, "From d1 (message): two [delivery " <> _ = line2]} = submitted(ctx, 2)
    user_line(main, line2)
    assert {:ok, %{status: "delivered"}} = until(ctx, two, &(&1.status == "delivered"))
  end

  # RedeliverAfterRestart's guard (F-277): a row a restart left sending is settled by the same
  # evidence, its turn running or not, never typed again; the row behind it then goes.
  test "a typed row left sending by a restart is settled by its line", ctx do
    main = main(ctx)
    since = since(ctx, main)
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "one")
    assert {:ok, [line1]} = submitted(ctx, 1)
    {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "d1", "main", "two")
    running(ctx, main, since)

    # The Inlet's answer is in (its own time replaces the mark's later one), so no hand-on runs.
    assert {:ok, _} = until(ctx, one, &(&1.sent_at <= System.os_time(:millisecond)))
    stop_supervised!(Mailbox)

    ctx = %{
      ctx
      | mailbox: start_supervised!(Supervisor.child_spec({Mailbox, ctx.mopts}, id: :again))
    }

    assert %{status: "sending", via: "typed"} = Table.get(ctx.mtable, one)

    user_line(main, line1)
    assert {:ok, %{again: 0}} = until(ctx, one, &(&1.status == "delivered"))
    assert ScreenStandIn.submitted(ctx.dir) == [line1]

    set_turn(ctx, main, "idle")
    assert {:ok, [^line1, "From d1 (message): two [delivery " <> _]} = submitted(ctx, 2)
    assert %{status: "sending"} = Table.get(ctx.mtable, two)
  end

  # IntoShell, Break_Delivery_ShellRunning (F-406): a turn that ended with a background command
  # still running reads `shell`, and takes a typed line as `idle` does. A row held `running`
  # while the turn ran is typed at the next pass, once, and delivered while `shell` holds; the
  # command runs on. The stop's and the move's readings still wait for `idle` (F-142).
  test "a turn ended with a background command still running takes a typed row", ctx do
    main = main(ctx)
    since(ctx, main)
    set_turn(ctx, main, "busy")
    {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "d1", "main", "one")
    assert {:ok, %{status: "queued"}} = until(ctx, one, &(&1.attempt == "running"))
    assert ScreenStandIn.submitted(ctx.dir) == []

    # The turn ends; a command it started in the background, a bare `cat` on stdin, runs on.
    command = Port.open({:spawn_executable, program!(:cat)}, [:binary])
    {:os_pid, command_pid} = Port.info(command, :os_pid)
    shell_at = set_turn(ctx, main, "shell")

    %{uuid: u1} = Table.get(ctx.mtable, one)
    line1 = "From d1 (message): one [delivery #{u1}]"
    cue(ctx)
    assert {:ok, [^line1]} = submitted(ctx, 1)

    # The stand-in ran the line's turn and said idle; the command still runs, so `shell` again.
    turn_done(ctx, main, shell_at)
    set_turn(ctx, main, "shell")
    user_line(main, line1)
    assert {:ok, %{via: "typed", again: 0}} = until(ctx, one, &(&1.status == "delivered"))
    assert ScreenStandIn.submitted(ctx.dir) == [line1]
    assert %{"status" => "shell"} = session_file(ctx, main)

    # F-142 unchanged: a stop and a move's stop are refused while the command runs.
    assert {:refused, {:not_idle, "shell"}} = Sessions.stop(ctx.sessions, "main", press: @press)

    assert {:refused, {:not_idle, "shell"}} =
             Sessions.stop(ctx.sessions, "main", press: @press, for: :move)

    assert alive?(main.pid) and alive?(command_pid)
    Port.close(command)
  end

  # F-233: the operator's reload goes in as a typed row does, its turn read in the write's step;
  # a headless delegate, or a name with no row, takes nothing.
  test "reloads an idle main session's plugins, and refuses a headless delegate", ctx do
    main(ctx)
    assert {:ok, :reloaded} = Mailbox.reload_plugins(ctx.mailbox, "main")
    assert ScreenStandIn.submitted(ctx.dir) == ["/reload-plugins"]

    d1 = %{host: "test", name: "d1", socket: "d1", account: "work", cwd: ctx.dir}
    Sessions.Table.starting(ctx.table, Map.merge(d1, %{role: "delegate", resume: nil}))
    assert {:refused, :headless} = Mailbox.reload_plugins(ctx.mailbox, "d1")
    assert {:refused, {:no_agent, "d9"}} = Mailbox.reload_plugins(ctx.mailbox, "d9")
    assert ScreenStandIn.submitted(ctx.dir) == ["/reload-plugins"]
  end

  # F-440, `Delivery.tla`'s `Expire`: a row to a session whose turn runs past the deliver bound
  # is never typed into it, and is undelivered at the bound, its sender told with a notice of
  # its own. The turn's end then types nothing.
  # F-458: a turn that works past the deliver bound keeps its rows (`AliveNeverExpires`); a
  # `next_turn` row goes in at its end.
  test "a row held by a running turn past the deliver bound goes in at its end", ctx do
    main = main(ctx)
    # The start prompt's turn ends first; then the turn reads running.
    _ = since(ctx, main)
    set_turn(ctx, main, "busy")
    stop_supervised!(Mailbox)

    spec =
      Supervisor.child_spec({Mailbox, ctx.mopts ++ [deliver_bound: @subject_deliver_bound]},
        id: :bound
      )

    mailbox = start_supervised!(spec)

    {:ok, {:queued, one}} = Mailbox.message(mailbox, "d1", "main", "one", mode: :next_turn)

    assert {:ok, %{status: "queued"}} =
             await(
               fn ->
                 cued(ctx, mailbox, %{topic: "sessions:test:work", ids: []})
                 row = Table.get(ctx.mtable, one)
                 past? = System.os_time(:millisecond) > row.created_at + 4_000
                 if past?, do: {:ok, row}, else: row
               end,
               scaled(15_000)
             )

    assert Enum.filter(Enum.map(1..10, &Table.get(ctx.mtable, &1)), &(&1 && &1.kind == "notice")) ==
             []

    set_turn(ctx, main, "idle")
    cued(ctx, mailbox, %{topic: "sessions:test:work", ids: []})
    assert {:ok, [line]} = submitted(ctx, 1)
    assert line =~ "one"
    assert %{via: "typed"} = Table.get(ctx.mtable, one)
  end

  defp main(ctx, stand_in \\ []), do: session(ctx, "main", stand_in)

  defp session(ctx, name, stand_in) do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), stand_in)
    launch = Keyword.put(SessionsSetup.launch(ctx, :at_start), :claude, claude)

    {:ok, %{pid: pid, session_id: sid}} =
      Sessions.start(ctx.sessions, name, ctx.account, launch)

    SessionsSetup.stored_idle(ctx, pid)
    {:ok, transcript} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    %{pid: pid, transcript: transcript}
  end

  # Once the stand-in has run the typed line's turn, the turn reads running, as when an app's
  # answer to the Stop hook goes on with it. The stand-in's last write for the Enter is its
  # session file saying idle, newer than `since`. Its screen is no sign: it draws once a burst
  # of keys is in, so the empty box from before the line can still show.
  defp running(ctx, main, since) do
    turn_done(ctx, main, since)
    set_turn(ctx, main, "busy")
  end

  defp turn_done(ctx, main, since) do
    assert {:ok, _} =
             await(
               fn ->
                 case session_file(ctx, main) do
                   %{"status" => "idle", "updatedAt" => at} = file when at > since -> {:ok, file}
                   other -> other
                 end
               end,
               scaled(5_000)
             )
  end

  # The time of the session file's last write before any line is typed: the end of the start
  # prompt's turn. `Sessions.start/4` may answer before that turn ends, and its `idle` is newer
  # than the one before it, so `running/3` would take it for the typed line's (F-397). The
  # stand-in announces that turn's end, with its `idle`'s time (`ScreenStandIn.settled/2`).
  defp since(ctx, main) do
    assert {:ok, at} =
             await(fn -> ScreenStandIn.settled(ctx.dir, main.pid) end, scaled(10_000))

    at
  end

  defp session_file(ctx, main) do
    path = Path.join([ctx.account.config_dir, "sessions", "#{main.pid}.json"])
    {:ok, json} = path |> File.read!() |> JSON.decode()
    json
  end

  defp set_turn(ctx, main, status) do
    path = Path.join([ctx.account.config_dir, "sessions", "#{main.pid}.json"])
    json = session_file(ctx, main)
    at = System.os_time(:millisecond)
    json = %{json | "status" => status, "updatedAt" => at}
    File.write!(path <> ".tmp", JSON.encode!(json))
    File.rename!(path <> ".tmp", path)
    at
  end

  # The user line Claude Code writes for a prompt typed into an ended turn.
  defp user_line(main, text) do
    File.mkdir_p!(Path.dirname(main.transcript))
    line = JSON.encode!(%{type: "user", message: %{role: "user", content: text}})
    File.write!(main.transcript, line <> "\n", [:append])
  end

  # Each look cues a pass: one that met a busy store is not made again by itself.
  defp submitted(ctx, n) do
    await(
      fn ->
        cue(ctx)
        lines = ScreenStandIn.submitted(ctx.dir)
        if length(lines) >= n, do: {:ok, lines}, else: lines
      end,
      scaled(10_000)
    )
  end

  # Cues Mailbox as the app would on a reader's cue; a call after the cast answers once it is
  # handled.
  defp cue(ctx) do
    cued(ctx, ctx.mailbox, %{topic: "sessions:test:work", ids: []})
  end

  defp until(ctx, id, ready?) do
    await(
      fn ->
        cue(ctx)
        row = Table.get(ctx.mtable, id)
        if ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end

  # Waits for row `id` to leave the open rows, cueing `mailbox` at each look: the wait bound's
  # own timer settles it, and a cue reads the session again.
  defp settled(ctx, mailbox, id) do
    await(
      fn ->
        cued(ctx, mailbox, %{topic: "sessions:test:work", ids: []})
        row = Table.get(ctx.mtable, id)
        if row.status in ["queued", "sending"], do: row, else: {:ok, row}
      end,
      scaled(20_000)
    )
  end

  # A cue's pass reads in a task and applies its answer after later calls have answered
  # (F-289), so no call after the cue shows its effect. The cue is handled once the Mailbox
  # runs no pass: a cue that came during one starts the next before this one ends.
  defp cued(ctx, mailbox, cue) do
    # The app's Registry reads on its interval and stores what it read before it cues; this
    # one reads only when asked (F-835).
    {:ok, _} = Registry.read(ctx.registry)
    Mailbox.cue(mailbox, cue)
    {:ok, _} = await(fn -> if passed?(mailbox), do: {:ok, :passed} end, scaled(10_000))
  end

  # A Mailbox the test stopped or restarted runs no pass of this cue: its successor settles on
  # its own start.
  defp passed?(mailbox) do
    state_of(mailbox).pass == nil
  catch
    :exit, {:noproc, _} -> true
  end
end
