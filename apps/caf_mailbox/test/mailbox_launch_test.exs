defmodule CodingAgentFramework.MailboxLaunchTest.NoWaiter do
  @moduledoc false
  # Plays `Intake` with no waiter held: a launch needs none.
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_call({:waiter?, _account, _session}, _from, s), do: {:reply, {:ok, false}, s}
end

defmodule CodingAgentFramework.MailboxLaunchTest do
  @moduledoc """
  The `launch` transport (F-137) over a real `Sessions`, `Transcripts`, real dtach and tmux in
  this test's own directory, and the screen stand-in for Claude Code: the first row to an
  interactive session is marked before its start, carried as the start's prompt through a file,
  and settled by the transcript's user line. Each test names the `Delivery.tla` step it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Grants, Inlet, Mailbox, Registry, ScreenStandIn, Sessions}
  alias CodingAgentFramework.{SessionsSetup, Transcripts}
  alias CodingAgentFramework.Mailbox.{Table, Transport}
  alias CodingAgentFramework.MailboxLaunchTest.NoWaiter
  alias CodingAgentFramework.Sessions.Agents

  # The press bound a press's caller holds (F-828); the tree gives each caller the Inlet's.
  @press 60_000

  @trust "Yes, I trust this folder"

  doctest Transport.Launch

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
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
      intake: start_supervised!(NoWaiter),
      transcripts: transcripts,
      accounts: accounts,
      take_bound: scaled(1_000)
    ]

    {:ok, mtable} = Table.open(db)
    {:ok, mopts: mopts, mtable: mtable, mailbox: restart(mopts)}
  end

  # Launch, then the start (the hand-on is the start itself): the row's text goes in as the
  # prompt argument, by a file, and the transcript's user line with its mark delivers it. The
  # row due behind it rides the same prompt with its own mark (F-638), and settles with it.
  test "the first row goes in as the start's prompt, and its user line settles it", ctx do
    m = mailbox(ctx)
    {:ok, {:queued, one}} = Mailbox.message(m, "d1", "main", "Review it.\nTwo lines.")
    {:ok, {:queued, two}} = Mailbox.message(m, "d1", "main", "after it")
    deadline = System.os_time(:millisecond) + 30_000

    assert {:ok, %{id: ^one, uuid: uuid, text: text}} = Mailbox.launch(m, "main", deadline)
    %{uuid: u2} = Table.get(ctx.mtable, two)

    assert text ==
             "From d1 (message):\n\nReview it.\nTwo lines.\n\nFrom d1 (message): after it\n\n" <>
               "[delivery #{u2}]\n\n[delivery #{uuid}]"

    assert %{status: "sending", via: "ride", at: ^one} = Table.get(ctx.mtable, two)
    assert %{status: "sending", via: "launch", at: nil} = Table.get(ctx.mtable, one)
    # One hand-on in flight per addressee.
    assert {:refused, {:sending, [^one, ^two]}} = Mailbox.launch(m, "main", deadline)

    launch = SessionsSetup.launch(ctx, :at_start)
    launch = Keyword.merge(launch, claude: ScreenStandIn.write!(ctx.dir), prompt: text)

    assert {:ok, %{pid: pid, session_id: sid} = started} =
             Sessions.start(ctx.sessions, "main", ctx.account, launch)

    # The prompt went in whole, as one argument, and its file is gone.
    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    refute File.exists?(Path.join([ctx.dir, "d", "main.prompt"]))

    assert {:ok, "sending"} = Mailbox.launched(m, one, {:ok, started})
    assert %{status: "sending", at: ^pid, session_id: ^sid} = Table.get(ctx.mtable, one)

    # Claude Code writes the prompt as the first turn's user line.
    {:ok, path} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    user(path, text)
    assert {:ok, %{status: "delivered"}} = until(ctx, one, &(&1.status == "delivered"))
    assert {:ok, %{status: "delivered"}} = until(ctx, two, &(&1.status == "delivered"))
  end

  # Delivery.tla's QuietNeverWakes and QuietByNextTurn by a launch (F-488): a quiet row alone
  # marks no start; the first waking row's prompt carries it ahead of its own text.
  test "a quiet row alone marks no start, and rides the first waking row's prompt", ctx do
    m = mailbox(ctx)
    deadline = System.os_time(:millisecond) + 30_000
    {:ok, {:queued, q}} = Mailbox.message(m, "d1", "main", "fyi", wake: false)
    assert {:ok, :none} = Mailbox.launch(m, "main", deadline)
    assert %{status: "queued", via: nil} = Table.get(ctx.mtable, q)

    {:ok, {:queued, go}} = Mailbox.message(m, "d1", "main", "go")
    assert {:ok, %{id: ^go, uuid: ugo, text: text}} = Mailbox.launch(m, "main", deadline)
    %{uuid: uq} = Table.get(ctx.mtable, q)

    assert text ==
             "From d1 (message): fyi\n\n[delivery #{uq}]\n\nFrom d1 (message): go\n\n[delivery #{ugo}]"

    assert %{status: "sending", via: "ride", at: ^go} = Table.get(ctx.mtable, q)

    # A start refused makes the carrier due again, and its ride with it, never dropped, in its
    # place ahead of the carrier (F-638): neither was due again before.
    assert {:ok, "queued"} = Mailbox.launched(m, go, {:refused, :setup})
    assert {:ok, %{again: 0}} = until(ctx, q, &(&1.status == "queued"))
    assert %{status: "queued"} = Table.get(ctx.mtable, go)
  end

  # Refused undoes the mark: a start refused makes the row due again, under its same uuid.
  # After a restart that lost the start's answer, with no agent row, the row waits for the
  # start's deadline, since the start may still write one (F-284); then no process of the start
  # and no line, a message is due again, for the next start.
  test "a refused start, or one a restart cut, makes the row due again", ctx do
    m = mailbox(ctx)
    {:ok, {:queued, one}} = Mailbox.message(m, "d1", "main", "Review it.")
    deadline = System.os_time(:millisecond) + 30_000

    {:ok, %{uuid: uuid}} = Mailbox.launch(m, "main", deadline)
    assert {:ok, "queued"} = Mailbox.launched(m, one, {:refused, :setup})
    assert %{status: "queued", uuid: ^uuid, via: nil} = Table.get(ctx.mtable, one)

    soon = System.os_time(:millisecond) + 4_000
    {:ok, %{uuid: ^uuid}} = Mailbox.launch(m, "main", soon)
    GenServer.stop(m)
    Process.put(:mailbox, restart(ctx.mopts))
    cued(mailbox(ctx), %{topic: "sessions", ids: []})
    row = Table.get(ctx.mtable, one)
    # A loaded host may have passed the deadline already; before it, the row waits.
    assert row.status == "sending" or System.os_time(:millisecond) >= soon
    assert {:ok, %{status: "queued", uuid: ^uuid}} = until(ctx, one, &(&1.status == "queued"))
  end

  # F-284, Delivery.tla's MarkLost: the caller of a start's mark gave up on its answer and
  # starts nothing. Its next call undoes the mark of that start (its addressee and deadline),
  # as a refused start's, and only that one.
  test "a mark whose answer its caller lost is undone by its next call", ctx do
    m = mailbox(ctx)
    {:ok, {:queued, one}} = Mailbox.message(m, "d1", "main", "Review it.")
    deadline = System.os_time(:millisecond) + 30_000

    {:ok, %{id: ^one, uuid: uuid}} = Mailbox.launch(m, "main", deadline)
    assert {:ok, []} = Mailbox.launch_lost(m, "main", deadline + 1)
    assert %{status: "sending"} = Table.get(ctx.mtable, one)
    assert {:ok, [^one]} = Mailbox.launch_lost(m, "main", deadline)
    assert %{status: "queued", uuid: ^uuid, via: nil} = row = Table.get(ctx.mtable, one)
    assert row.attempt == "launch_lost"
    assert {:ok, %{id: ^one}} = Mailbox.launch(m, "main", deadline)
  end

  # F-593, Delivery.tla's NoStart: a start a restart of the whole tree cut leaves a mark this
  # process never held. Its caller's word that no start comes undoes it; a started mark stays.
  test "a mark an earlier process made is undone by the word that no start comes", ctx do
    {:ok, {:queued, one}} = Mailbox.message(mailbox(ctx), "d1", "main", "Review it.")
    deadline = System.os_time(:millisecond) + 30_000
    {:ok, %{id: ^one}} = Mailbox.launch(mailbox(ctx), "main", deadline)
    GenServer.stop(mailbox(ctx))
    Process.put(:mailbox, restart(ctx.mopts))

    assert {:ok, [^one]} = Mailbox.launch_lost(mailbox(ctx), "main", deadline)
    assert %{status: "queued", via: nil, attempt: "launch_lost"} = Table.get(ctx.mtable, one)

    {:ok, %{id: ^one}} = Mailbox.launch(mailbox(ctx), "main", deadline + 1)
    {:ok, "sending"} = Mailbox.launched(mailbox(ctx), one, {:ok, %{session_id: "s1", pid: 7}})
    assert {:ok, []} = Mailbox.launch_lost(mailbox(ctx), "main", deadline + 1)
    assert %{status: "sending"} = Table.get(ctx.mtable, one)
  end

  # F-284, Delivery.tla's NoStart: a brief marked for a start whose answer never came, while
  # no agent row of it is written, ends at the start's deadline: nothing of it went in, and a
  # later start stores a brief of its own. The deadline's own timer reads it, with no cue.
  test "a brief marked for a start that never answered ends at the start's deadline", ctx do
    m = mailbox(ctx)
    uuid = CodingAgentFramework.Stream.uuid()
    {:ok, {:queued, id}} = Mailbox.brief(m, "main", "d1", "Review it.", uuid)
    soon = System.os_time(:millisecond) + 1_000

    {:ok, %{id: ^id}} = Mailbox.launch(m, "d1", soon)

    assert {:ok, %{status: "ended", attempt: "no_start"}} =
             await(fn ->
               Mailbox.status(m, 0)
               row = Table.get(ctx.mtable, id)
               if row.status == "ended", do: {:ok, row}, else: row
             end)
  end

  # F-858: a brief is the start's prompt as written, but for a mark it quotes, which goes
  # quoted, so the prompt's only mark is the launch's.
  test "a brief's quoted mark goes quoted in the start's prompt", ctx do
    m = mailbox(ctx)
    uuid = CodingAgentFramework.Stream.uuid()
    brief = "Answer this:\n\nIs it done?\n\n[delivery q-1]"
    {:ok, {:queued, id}} = Mailbox.brief(m, "main", "d1", brief, uuid)
    deadline = System.os_time(:millisecond) + 30_000

    assert {:ok, %{id: ^id, uuid: ^uuid, text: text}} = Mailbox.launch(m, "d1", deadline)
    assert text == "Answer this:\n\nIs it done?\n\n[quoted delivery q-1]\n\n[delivery #{uuid}]"
    assert Transport.Waiter.marks(text) == [uuid]
    assert %{text: ^brief} = Table.get(ctx.mtable, id)
  end

  # F-153's new-1 (`Delivery.tla`'s SettleSeen, `Break_Delivery_LaunchBound`): the trust
  # dialog holds the first turn for as long as a person takes, here past the take bound, and
  # the row stays `sending` by launch, handed to no other transport, until the transcript's
  # first user line, drawn by the stand-in as 2.1.322 writes it, settles it delivered by
  # launch. The start's deadline bounds only a mark with no agent row behind it (F-284): a mark
  # already past it reads as a start that will never come.
  test "a first turn a startup dialog holds is the launch's, however late", ctx do
    m = mailbox(ctx)
    {:ok, {:queued, one}} = Mailbox.message(m, "d1", "main", "Review it.\nTwo lines.")
    deadline = System.os_time(:millisecond) + 120_000

    assert {:ok, %{id: ^one, uuid: uuid, text: text}} = Mailbox.launch(m, "main", deadline)

    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    spec = {Sessions, ctx.opts ++ [inlet: inlet]}
    sessions = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))

    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), trust: true, transcript: true)

    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.merge(claude: claude, prompt: text)

    # Past a bound with no answer, the still clock moves past the start's deadline, so a start
    # that never read its dialog answers with its row's release and viewer (F-404's new-2).
    answer = SessionsSetup.start_on_dialog(ctx, sessions, "main", launch)
    assert {:unknown, {:dialog, :trust}} = answer
    assert {:ok, "sending"} = Mailbox.launched(m, one, answer)

    # Past the deadline and the bound, with no line: read at a transcripts cue and at the bound.
    send(m, :bound)
    {:ok, row} = until(ctx, one, &(&1.status != "queued"))
    assert %{status: "sending", via: "launch", uuid: ^uuid} = row
    assert ScreenStandIn.prompts(ctx.dir) == []

    assert {:ok, :sent} = Sessions.answer_dialog(sessions, "main", :trust, @trust, press: @press)
    {:ok, agents} = Agents.open(Path.join(ctx.dir, "caf.db"), "test")

    # Past the dialog the session file names the process, and Sessions' row runs.
    {:ok, %{session_id: sid}} =
      await(fn ->
        {:ok, _} = Registry.read(ctx.registry)
        Sessions.cue(sessions, %{topic: "registry:test:work", ids: []})
        with %{status: "running"} = row <- Agents.get(agents, "main"), do: {:ok, row}
      end)

    assert {:ok, %{status: "delivered", via: "launch"}} =
             until(ctx, one, &(&1.status == "delivered"))

    # The first turn's user line is the one line with the mark: it went in once.
    {:ok, path} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    lines = path |> File.read!() |> String.split("\n", trim: true)
    assert [user] = Enum.filter(lines, &String.contains?(&1, "[delivery #{uuid}]"))
    assert %{"type" => "user", "promptSource" => "typed"} = JSON.decode!(user)
  end

  # F-155: Linux refuses one argument over 131 072 bytes, so on Linux a first row over its cap
  # goes as a pointer: its text in the agent's due directory, the prompt one line naming it with
  # the row's uuid, settled by that line as any launch. With no home it is refused unmarked.
  # The home has a space, as macOS's `Application Support` has: the pointer names the path in
  # backticks, with the row's sender (F-172).
  test "a first row longer than the host's argument carries goes as a pointer", ctx do
    home = Path.join(ctx.dir, "the home")
    m = restart(ctx.mopts ++ [home: home, os: :linux])
    {:ok, max} = CodingAgentFramework.ClaudeCLI.prompt_max(:linux)
    long = String.duplicate("brief ", div(max, 6) + 1)
    {:ok, {:queued, one}} = Mailbox.message(m, "d1", "main", long)
    deadline = System.os_time(:millisecond) + 30_000

    assert {:ok, %{id: ^one, uuid: uuid, text: text}} = Mailbox.launch(m, "main", deadline)
    file = Path.join([home, "due", "main", "#{one}.md"])

    assert text ==
             "From d1 (message): a message for you is in `#{file}`; read it.\n\n[delivery #{uuid}]"

    assert File.read!(file) == "From d1 (message): " <> long

    launch = SessionsSetup.launch(ctx, :at_start)
    launch = Keyword.merge(launch, claude: ScreenStandIn.write!(ctx.dir), prompt: text)

    assert {:ok, %{session_id: sid} = started} =
             Sessions.start(ctx.sessions, "main", ctx.account, launch)

    assert {:ok, [^text]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
    assert {:ok, "sending"} = Mailbox.launched(m, one, {:ok, started})

    {:ok, path} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    user(path, text)
    Process.put(:mailbox, m)
    assert {:ok, %{status: "delivered"}} = until(ctx, one, &(&1.status == "delivered"))

    # The same row with no home to write it to: refused, and nothing marked.
    {:ok, {:queued, two}} = Mailbox.message(m, "d1", "main", long)
    GenServer.stop(m)
    bare = restart(ctx.mopts ++ [os: :linux])
    assert {:refused, {:too_long, :no_home}} = Mailbox.launch(bare, "main", deadline)
    assert %{status: "queued"} = Table.get(ctx.mtable, two)
  end

  # F-282: a new start of an agent whose row names an earlier session. The mark reads the offset
  # of that session's transcript, long by then; the start makes a new session, whose transcript
  # holds the launch's line from its first byte. The row settles by that line, whether the start's
  # answer is told or a restart of the tree cut it before it was.
  for cut <- [:told, :restart] do
    test "a new session's launch row settles by its line, its answer #{cut}", ctx do
      m = mailbox(ctx)
      {sid1, path1} = delivered(ctx, m, "The first.")
      pad = %{"type" => "summary", "summary" => String.duplicate("x", 4_000)}
      File.write!(path1, List.duplicate([JSON.encode!(pad), "\n"], 50), [:append])
      assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "main", press: @press)

      # The mark is how far the reader has read, so it reads the long file first.
      reader = ctx.mopts[:transcripts]
      read = Transcripts.read(reader, [{"work", sid1, path1}], timeout: scaled(30_000))
      assert {:ok, %{failed: []}} = read

      {:ok, {:queued, two}} = Mailbox.message(m, "d1", "main", "The second.")
      deadline = System.os_time(:millisecond) + 30_000
      assert {:ok, %{id: ^two, text: text}} = Mailbox.launch(m, "main", deadline)
      assert %{session_id: ^sid1, from_byte: from} = Table.get(ctx.mtable, two)
      assert from > 200_000

      {:ok, %{session_id: sid2} = started} = start(ctx, text)
      assert sid2 != sid1

      if unquote(cut) == :told do
        assert {:ok, "sending"} = Mailbox.launched(m, two, {:ok, started})
        assert %{session_id: ^sid2, from_byte: 0} = Table.get(ctx.mtable, two)
      else
        GenServer.stop(m)
        Process.put(:mailbox, restart(ctx.mopts))
      end

      {:ok, path2} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid2)
      user(path2, text)
      assert {:ok, %{status: "delivered"}} = until(ctx, two, &(&1.status == "delivered"))
    end
  end

  # F-440, `Delivery.tla`'s `ToldOnlyIfNotIn`: a brief's launch row while its start's process
  # lives is never given up on, however long its turn runs past the deliver bound and whatever
  # its window shows. Its report settles it delivered and lands as the brief's reply.
  test "a brief's launch row waits past the bound while its process lives", ctx do
    bound = 2_000
    m = restart(ctx.mopts ++ [deliver_bound: bound])
    Process.put(:mailbox, m)
    uuid = CodingAgentFramework.Stream.uuid()
    {:ok, {:queued, id}} = Mailbox.brief(m, "main", "d1", "Review it.", uuid)
    deadline = System.os_time(:millisecond) + 30_000
    {:ok, %{id: ^id, text: text}} = Mailbox.launch(m, "d1", deadline)

    launch = SessionsSetup.launch(ctx, :at_start)
    launch = Keyword.merge(launch, claude: ScreenStandIn.write!(ctx.dir), prompt: text)
    {:ok, started} = Sessions.start(ctx.sessions, "d1", ctx.account, launch)
    {:ok, "sending"} = Mailbox.launched(m, id, {:ok, started})
    # The held offset past the transcript's end, as the live store showed.
    :ok = Table.update(ctx.mtable, id, from_byte: 1_000_000_000)
    %{created_at: at} = Table.get(ctx.mtable, id)

    {:ok, row} = until(ctx, id, fn _ -> System.os_time(:millisecond) > at + bound end)
    assert %{status: "sending", via: "launch"} = row
    {:ok, row} = until(ctx, id, & &1)
    assert row.status == "sending"

    {:ok, _} = Mailbox.report(m, "d1", "main", uuid, {:reply, "Done.", %{}})
    assert {:ok, %{via: "launch"}} = until(ctx, id, &(&1.status == "delivered"))
    assert %{kind: "reply", text: "Done."} = Table.answer(ctx.mtable, uuid)
  end

  # A first session's launch, delivered and its turn over, so a stop is not refused: its session and
  # transcript.
  defp delivered(ctx, m, text) do
    {:ok, {:queued, id}} = Mailbox.message(m, "d1", "main", text)
    deadline = System.os_time(:millisecond) + 30_000
    {:ok, %{text: prompt}} = Mailbox.launch(m, "main", deadline)
    {:ok, %{session_id: sid} = started} = start(ctx, prompt)
    {:ok, "sending"} = Mailbox.launched(m, id, {:ok, started})
    {:ok, path} = Transcripts.path(ctx.account.config_dir, ctx.dir, sid)
    user(path, prompt)
    {:ok, %{status: "delivered"}} = until(ctx, id, &(&1.status == "delivered"))
    SessionsSetup.stored_idle(ctx, started.pid)
    {sid, path}
  end

  defp start(ctx, prompt) do
    launch = SessionsSetup.launch(ctx, :at_start)
    launch = Keyword.merge(launch, claude: ScreenStandIn.write!(ctx.dir), prompt: prompt)
    Sessions.start(ctx.sessions, "main", ctx.account, launch)
  end

  defp user(path, text) do
    File.mkdir_p!(Path.dirname(path))
    line = %{"type" => "user", "uuid" => "u-1", "message" => %{"content" => text}}
    File.write!(path, [JSON.encode!(line), "\n"], [:append])
  end

  defp nonempty([]), do: :empty
  defp nonempty(list), do: {:ok, list}

  defp restart(mopts) do
    spec = Supervisor.child_spec({Mailbox, mopts}, id: make_ref(), restart: :temporary)
    start_supervised!(spec)
  end

  defp mailbox(ctx), do: Process.get(:mailbox, ctx.mailbox)

  defp until(ctx, id, ready?) do
    await(
      fn ->
        cued(mailbox(ctx), %{topic: "transcripts:test:work", ids: []})
        row = Table.get(ctx.mtable, id)
        if ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end

  # A cue's pass reads in a task and applies its answer after later calls have answered
  # (F-289), so no call after the cue shows its effect. The cue is handled once the Mailbox
  # runs no pass: a cue that came during one starts the next before this one ends.
  defp cued(mailbox, cue) do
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
