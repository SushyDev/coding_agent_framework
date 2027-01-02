defmodule CodingAgentFramework.MailboxTest do
  @moduledoc """
  `Mailbox` over a real `Sessions` and `Stream`, real dtach and tmux in this test's own
  directory, and the headless stand-in for Claude Code. Each test starts a delegate's session
  through `Sessions` as `Delegates` would, stores its brief, cues as the embedding app would,
  and names the `Delivery.tla` property it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  @subject_bound 200

  alias CodingAgentFramework.{Accounts, Grants, HeadlessStandIn, Intake, Mailbox, Sessions}
  alias CodingAgentFramework.{SessionsSetup, Store, Stream, Transcripts}
  alias CodingAgentFramework.Mailbox.{Table, Transport}

  doctest Transport
  doctest Transport.Stream
  doctest Transport.Call

  defmodule StreamBetween do
    @moduledoc """
    A `Stream` whose answers a test decides. `answer` is called with each request and a function
    that asks the real one.
    """
    use GenServer

    def start_link({stream, answer}), do: GenServer.start_link(__MODULE__, {stream, answer})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(request, _from, {stream, answer} = s),
      do: {:reply, answer.(request, fn -> GenServer.call(stream, request, 30_000) end), s}
  end

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"},
      %{name: "d2", project: "app", parent: "main"}
    ]

    grants = Grants.new(fn -> tree end)
    db = Path.join(ctx.dir, "caf.db")
    mopts = [db: db, grants: grants, stream: ctx.stream, sessions_db: db, host: "test"]
    {:ok, mtable} = Table.open(db)
    {:ok, mopts: mopts, mtable: mtable, mailbox: restart(mopts)}
  end

  test "only along an edge: a message off one is refused, and no row is stored", ctx do
    m = ctx.mailbox
    assert {:refused, {:unknown_agent, "nobody"}} = Mailbox.message(m, "main", "nobody", "hi")
    assert {:refused, :along_edges} = Mailbox.message(m, "d1", "d1", "hi")
    assert {:refused, {:bad, :message}} = Mailbox.message(m, "main", "d1", "")
    assert Table.open_rows(ctx.mtable) == []
    assert {:refused, :no_message} = Mailbox.status(m, 1)

    # With no `intake:` a main session has no transport: the row stays queued, with why.
    assert {:ok, {:queued, id}} = Mailbox.message(m, "d1", "main", "report")
    assert {:ok, %{status: "queued", attempt: "no_delivery"}} = until(ctx, id, & &1.attempt)
  end

  describe "a busy store (F-469)" do
    # Another connection holds the file's write lock past `Store.busy_bound/0`: a send answers
    # `{:unknown, :store_busy}`, a cue's pass lives on, and once the lock is free the row settles.
    test "a send answers store_busy, a cue lives on, and the next pass settles", ctx do
      alias CodingAgentFramework.Store
      m = ctx.mailbox
      assert {:ok, {:queued, id}} = Mailbox.message(m, "d1", "main", "report")
      {:ok, held} = await(fn -> Store.hold(Path.join(ctx.dir, "caf.db")) end)

      assert Mailbox.message(m, "d1", "main", "again", timeout: scaled(10_000)) ==
               {:unknown, :store_busy}

      log =
        CodingAgentFramework.TestLog.capture_log(fn ->
          :ok = Mailbox.cue(m, %{topic: "stream:test", ids: []})
          :sys.get_state(m, scaled(10_000))
          :ok = Mailbox.cue(m, %{topic: "stream:test", ids: []})
          :sys.get_state(m, scaled(10_000))
        end)

      assert Process.alive?(m), log
      :ok = Store.let_go(held)
      assert {:ok, %{status: "queued", attempt: "no_delivery"}} = until(ctx, id, & &1.attempt)
      assert Process.alive?(m)
    end

    # The first recipient's mark commits and its hand-on starts; the lock is taken before the
    # second's mark. The pass stops there and keeps the first hand: its task's answer is taken,
    # its message goes in once, and the second is delivered by a later pass.
    test "a busy mark stops the pass and keeps the hand-ons before it", ctx do
      alias CodingAgentFramework.Store
      {sid1, _} = started(ctx, "d1")
      {sid2, _} = started(ctx, "d2")
      {:ok, _} = await(fn -> if fold(ctx, sid1).idle and fold(ctx, sid2).idle, do: {:ok, 1} end)

      test = self()
      {:ok, arm} = Agent.start_link(fn -> :off end)

      # Called in the Mailbox after each write: the first mark takes the lock.
      notify = fn %{ids: [id]} ->
        if match?(%{status: "sending", kind: "msg"}, Table.get(ctx.mtable, id)) and
             Agent.get_and_update(arm, &{&1, :done}) == :armed do
          {:ok, held} = await(fn -> Store.hold(Path.join(ctx.dir, "caf.db")) end)
          send(test, {:held, id, held})
        end
      end

      # Both rows are stored with no Mailbox running, so the first pass of the one started
      # after them marks both.
      :ok = GenServer.stop(ctx.mailbox)
      row = &%{from: "main", to: &1, text: &2, uuid: Stream.uuid(), kind: "msg"}
      one = Table.store(ctx.mtable, row.("d1", "first"))
      two = Table.store(ctx.mtable, row.("d2", "second"))
      Agent.update(arm, fn _ -> :armed end)

      CodingAgentFramework.TestLog.capture_log(fn ->
        m = restart(Keyword.put(ctx.mopts, :notify, notify))
        Process.put(:mailbox, m)
        assert_receive {:held, first, held}, scaled(10_000)
        second = if first == one, do: two, else: one
        # The hand-on's answer is taken: no hand is left, and the Mailbox lives on. Its write
        # (the answer's attempt: `Stream` could not mark under the lock either) is skipped too,
        # as is any pass that answer asks for, and the row stays `sending` for its transport.
        {:ok, state} =
          await(
            fn ->
              with %{pass: nil, hands: h} = s when h == %{} <- state_of(m), do: {:ok, s}
            end,
            scaled(10_000)
          )

        assert %{busy: %{skipped: skipped}} = state
        assert skipped >= 2
        assert %{status: "sending"} = Table.get(ctx.mtable, first)
        assert %{status: "queued"} = Table.get(ctx.mtable, second)
        send(test, {:taken, m, held})
      end)

      assert_received {:taken, m, held}
      Process.put(:mailbox, m)
      :ok = Store.let_go(held)
      assert {:ok, _} = until(ctx, one, &(&1.status == "delivered"))
      assert {:ok, _} = until(ctx, two, &(&1.status == "delivered"))

      taken = HeadlessStandIn.taken(ctx.dir)

      for id <- [one, two] do
        %{uuid: uuid} = Table.get(ctx.mtable, id)
        assert Enum.count(taken, &(&1 == "message #{uuid}")) == 1
      end
    end

    # F-810: a pass the busy store skipped is owed. As above, the lock is taken after the first
    # mark, and the pass stops with the second row queued. Once the lock is gone, the `:pass`
    # timer makes the pass again and the second message is typed, with no cue sent.
    test "a pass a busy store skipped runs again after the lock goes, with no cue", ctx do
      alias CodingAgentFramework.Store
      {sid1, _} = started(ctx, "d1")
      {sid2, _} = started(ctx, "d2")
      {:ok, _} = await(fn -> if fold(ctx, sid1).idle and fold(ctx, sid2).idle, do: {:ok, 1} end)
      test = self()
      {:ok, arm} = Agent.start_link(fn -> :off end)

      notify = fn %{ids: [id]} ->
        if match?(%{status: "sending", kind: "msg"}, Table.get(ctx.mtable, id)) and
             Agent.get_and_update(arm, &{&1, :done}) == :armed do
          {:ok, held} = await(fn -> Store.hold(Path.join(ctx.dir, "caf.db")) end)
          send(test, {:held, id, held})
        end
      end

      :ok = GenServer.stop(ctx.mailbox)
      row = &%{from: "main", to: &1, text: &2, uuid: Stream.uuid(), kind: "msg"}
      one = Table.store(ctx.mtable, row.("d1", "first"))
      two = Table.store(ctx.mtable, row.("d2", "second"))
      Agent.update(arm, fn _ -> :armed end)

      {{m, second, held}, _log} =
        CodingAgentFramework.TestLog.with_log(fn ->
          m = restart(Keyword.put(ctx.mopts, :notify, notify))
          assert_receive {:held, first, held}, scaled(10_000)
          second = if first == one, do: two, else: one

          idle = fn ->
            with %{pass: nil, pass_timer: t} = s when t != nil <- state_of(m), do: {:ok, s}
          end

          {:ok, _} = await(idle, scaled(10_000))
          assert %{status: "queued"} = Table.get(ctx.mtable, second)
          {m, second, held}
        end)

      :ok = Store.let_go(held)

      typed = fn ->
        with %{status: s} = r when s != "queued" <- Table.get(ctx.mtable, second), do: {:ok, r}
      end

      assert {:ok, _} = await(typed, scaled(20_000))
      assert Process.alive?(m)
    end
  end

  test "a message sent again under its key stores no second row and answers the first id", ctx do
    m = ctx.mailbox
    assert {:ok, {:queued, id}} = Mailbox.message(m, "d1", "main", "report", key: "done")
    assert {:ok, {:queued, ^id}} = Mailbox.message(m, "d1", "main", "report", key: "done")
    assert [%{id: ^id}] = Enum.filter(Table.open_rows(ctx.mtable), &(&1.text == "report"))

    # A send with no key is always stored.
    assert {:ok, {:queued, plain}} = Mailbox.message(m, "d1", "main", "report")
    assert {:ok, {:queued, again}} = Mailbox.message(m, "d1", "main", "report")
    assert length(Enum.uniq([id, plain, again])) == 3
    assert {:refused, {:bad, :message}} = Mailbox.message(m, "d1", "main", "x", key: 5)
  end

  # F-654: `Delegates`' seat pass keeps the last id it read and asks only what is above it.
  test "stored_after names the addressees of the rows above an id, each once", ctx do
    m = ctx.mailbox
    assert {:ok, %{last: 0, to: []}} = Mailbox.stored_after(m, 0)
    assert {:ok, {:queued, one}} = Mailbox.message(m, "d1", "main", "first")
    assert {:ok, {:queued, two}} = Mailbox.message(m, "d2", "main", "second")
    assert {:ok, {:queued, three}} = Mailbox.message(m, "main", "d1", "third")

    assert {:ok, %{last: ^three, to: to}} = Mailbox.stored_after(m, 0)
    assert Enum.sort(to) == ["d1", "main"]
    assert {:ok, %{last: ^three, to: ["d1"]}} = Mailbox.stored_after(m, two)
    assert {:ok, %{last: ^three, to: []}} = Mailbox.stored_after(m, three)
    # With no mark, only the last id: the reader reads every name itself.
    assert {:ok, %{last: ^three, to: :all}} = Mailbox.stored_after(m, nil)
    assert one < two
  end

  # F-927: a settle's one read for all its rows says of each what the reads of one row say.
  test "due answers open_to of each name and answer_to of each key in one call", ctx do
    m = ctx.mailbox
    assert {:ok, %{open: open, answers: answers}} = Mailbox.due(m, [], ["none"])
    assert {open, answers} == {%{}, %{}}
    assert {:ok, {:queued, _}} = Mailbox.message(m, "main", "d1", "first")
    assert {:ok, {:queued, _}} = Mailbox.message(m, "main", "d1", "second")
    # A quiet row still queued holds nothing (F-488), and a row to another name is not told.
    assert {:ok, {:queued, _}} = Mailbox.message(m, "main", "d2", "quiet", wake: false)
    assert {:ok, {:queued, _}} = Mailbox.notify(m, "main", "Done.", key: "k", mode: :next_turn)

    assert {:ok, %{open: open, answers: answers}} =
             Mailbox.due(m, ["d1", "d2"], ["key:k", "none"])

    assert Map.keys(open) == ["d1", "d2"]
    assert length(open["d1"]) == 2 and open["d2"] == []
    for name <- ["d1", "d2"], do: assert(Mailbox.open_to(m, name) == {:ok, open[name]})
    # A tick between the two reads may note why the row did not go out yet.
    assert {:ok, answer} = Mailbox.answer_to(m, "key:k")
    assert Map.delete(answers["key:k"], :attempt) == Map.delete(answer, :attempt)
    assert Map.keys(answers) == ["key:k"]
  end

  # F-960: what `Delegates` reads to see whether an end is in a turn yet.
  test "notices answers the notices to a name stored after a row, and which are later", ctx do
    m = ctx.mailbox

    {:ok, {:queued, _}} =
      Mailbox.notify(m, "d1", "Before.", key: "run:a:ended", wake: false, mode: :next_turn)

    {:ok, {:queued, brief}} = Mailbox.message(m, "main", "d1", "Go.")
    %{uuid: uuid} = Table.get(ctx.mtable, brief)
    assert Mailbox.notices(m, "d1", uuid) == {:ok, []}

    {:ok, {:queued, one}} =
      Mailbox.notify(m, "d1", "One.", key: "run:b:ended", wake: false, mode: :next_turn)

    {:ok, {:queued, _}} =
      Mailbox.notify(m, "d2", "Other.", key: "run:c:ended", wake: false, mode: :next_turn)

    {:ok, {:queued, _}} =
      Mailbox.notify(m, "d1", "Two.", key: "run:d:ended", kind: :notice, mode: :next_turn)

    %{uuid: first} = Table.get(ctx.mtable, one)

    assert {:ok, [%{key: "run:b:ended", later: true}, %{key: "run:d:ended", later: true}]} =
             Mailbox.notices(m, "d1", uuid)

    assert {:ok, [%{key: "run:b:ended", later: false, marks: marks}, %{later: true}]} =
             Mailbox.notices(m, "d1", uuid, after: first)

    assert first in marks
    assert Mailbox.notices(m, "d1", "no-such-row") == {:ok, []}

    # From a time on, for one whose brief is no row here (F-891).
    %{created_at: at} = Table.get(ctx.mtable, one)

    assert {:ok, [_, %{key: "run:d:ended", later: true}]} =
             Mailbox.notices(m, "d1", nil, since: at)

    assert Mailbox.notices(m, "d1", nil, since: at + 3_600_000) == {:ok, []}
  end

  # F-305: the key is per sender and recipient. One key from two senders to one recipient is
  # two messages.
  test "the same key from two senders to one recipient stores two rows", ctx do
    m = ctx.mailbox
    assert {:ok, {:queued, one}} = Mailbox.message(m, "d1", "main", "from d1", key: "done")
    assert {:ok, {:queued, two}} = Mailbox.message(m, "d2", "main", "from d2", key: "done")
    assert one != two
    assert [%{from_agent: "d1"}, %{from_agent: "d2"}] = open_to(ctx, "main")
  end

  # F-305: one key to two recipients is two messages, and each is delivered.
  test "the same key to two recipients stores two rows and delivers both", ctx do
    started(ctx, "d1")
    started(ctx, "d2")
    m = mailbox(ctx)
    assert {:ok, {:queued, one}} = Mailbox.message(m, "main", "d1", "go", key: "k")
    assert {:ok, {:queued, two}} = Mailbox.message(m, "main", "d2", "go", key: "k")
    assert one != two
    assert {:ok, {:queued, ^two}} = Mailbox.message(m, "main", "d2", "go", key: "k")

    assert {:ok, %{to_agent: "d1"}} = until(ctx, one, &(&1.status == "delivered"))
    assert {:ok, %{to_agent: "d2"}} = until(ctx, two, &(&1.status == "delivered"))
    assert [_, _] = Enum.filter(all(ctx), &(&1.kind == "msg" and &1.text == "go"))
  end

  # A message's key is `msg:`-led and spelled from its sender and recipient, so it never meets
  # a notice keyed alike.
  test "an agent's key and a framework notice's key of like spelling each store a row", ctx do
    m = ctx.mailbox

    assert {:ok, {:queued, notice}} =
             Mailbox.notify(m, "main", "Job ended.", key: "job:x", mode: :next_turn)

    assert {:ok, {:queued, sent}} = Mailbox.message(m, "d1", "main", "hi", key: "job:x")
    assert notice != sent

    assert {:ok, :stored_before} =
             Mailbox.notify(m, "main", "Job ended.", key: "job:x", mode: :next_turn)
  end

  # OnlyIntoEndedTurn, InOrder, AtMostOnce: the brief first, then the messages once its turn
  # ended, in the order stored. AllInOneTurn (F-638): the rows due go in one line, so one
  # turn, and that turn's result answers each waking message, though it names only the first.
  test "stored before delivered, only into an ended turn, once, in order, in one turn", ctx do
    hold = Path.join(ctx.dir, "hold")
    File.write!(hold, "")
    {sid, brief} = started(ctx, "d1")
    {:ok, _} = await(fn -> fold(ctx, sid).requests |> Map.fetch("req-#{brief}") end)

    assert {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "main", "d1", "first")
    assert {:ok, {:queued, two}} = Mailbox.message(ctx.mailbox, "main", "d1", "second")
    {:ok, {:queued, q}} = Mailbox.message(ctx.mailbox, "main", "d1", "fyi", wake: false)
    cue(ctx)
    assert [%{status: "queued"}, %{status: "queued"}, %{status: "queued"}] = open_to(ctx, "d1")

    File.rm!(hold)
    {:ok, _} = Stream.write(ctx.stream, sid, {:answer, "req-#{brief}", :allow})
    assert {:ok, %{uuid: u1, via: "stream"}} = until(ctx, one, &(&1.status == "delivered"))

    assert {:ok, %{uuid: u2, via: "ride", at: ^one}} =
             until(ctx, two, &(&1.status == "delivered"))

    assert {:ok, %{uuid: uq, via: "ride", at: ^one}} = until(ctx, q, &(&1.status == "delivered"))
    assert {:ok, %{status: "delivered", kind: "msg"}} = Mailbox.status(mailbox(ctx), two)
    until_taken(ctx, ["message #{brief}", "answer req-#{brief}", "message #{u1}"])

    {:ok, _} =
      await(
        fn ->
          cue(ctx)
          match?([_], answers(ctx, u2)) && {:ok, 1}
        end,
        scaled(10_000)
      )

    # The turn's one result, to each waking message's sender; a quiet row asks for none.
    assert [%{text: "done " <> ^u1, kind: "reply", to_agent: "main"}] = answers(ctx, u1)
    assert [%{text: "done " <> ^u1, kind: "reply", to_agent: "main"}] = answers(ctx, u2)
    assert answers(ctx, uq) == []
  end

  # What the test is about: the tries to write a due file in this time, 5 s apart.
  @subject_tries 12_000

  # Before F-1026 Stream refused such a line, and it and each row behind it waited for ever.
  describe "a text longer than a line takes, to a headless delegate" do
    setup ctx do
      home(ctx, home: ctx.dir)
      {sid, brief} = started(ctx, "d1")
      {:ok, _} = await(fn -> if fold(ctx, sid).idle, do: {:ok, 1} end)
      {:ok, sid: sid, brief: brief}
    end

    test "it goes in as a line that names its file, and the rows behind it go after it", ctx do
      long = String.duplicate("x", 300_000)
      {:ok, {:queued, one}} = Mailbox.message(mailbox(ctx), "main", "d1", long)
      {:ok, _} = until(ctx, one, &(&1.status != "queued"))
      {:ok, {:queued, two}} = Mailbox.message(mailbox(ctx), "main", "d1", "second")
      {:ok, {:queued, three}} = Mailbox.message(mailbox(ctx), "main", "d1", "third")
      [one, two, three] = for id <- [one, two, three], do: delivered(ctx, id)

      assert File.read!(due(ctx, one)) == "From main (message): " <> long
      # No permission was asked, since the start may read the due directory.
      assert fold(ctx, ctx.sid).requests == %{}

      taken = HeadlessStandIn.taken(ctx.dir)
      at = fn uuid -> Enum.find_index(taken, &(&1 == "message #{uuid}")) end
      assert at.(ctx.brief) < at.(one.uuid) and at.(one.uuid) < at.(two.uuid)
      assert at.(three.uuid) == nil or at.(two.uuid) < at.(three.uuid)
      assert taken == Enum.uniq(taken)
    end

    # JSON writes a newline as two bytes, so the text fits and its line does not.
    test "the line is measured, not the text", ctx do
      {:ok, {:queued, id}} =
        Mailbox.message(mailbox(ctx), "main", "d1", String.duplicate("\n", 200_000) <> "x")

      assert File.exists?(due(ctx, delivered(ctx, id)))
    end

    # Neither is too long alone: rows due together go in as one text.
    test "two messages due together go in as one line", ctx do
      [one, two] = halves(ctx, home: ctx.dir)
      [one, two] = for id <- [one, two], do: delivered(ctx, id)
      text = File.read!(due(ctx, one))
      assert text =~ one.text and text =~ two.text and text =~ two.uuid
      taken = HeadlessStandIn.taken(ctx.dir)
      assert taken == ["message #{ctx.brief}", "message #{one.uuid}"]
    end

    test "a start's first line names its file", ctx do
      long = "Review it. " <> String.duplicate("z", 300_000)
      {sid, brief} = started(ctx, "d2", long)
      row = delivered(ctx, Table.by_uuid(ctx.mtable, brief).id)
      assert File.read!(due(ctx, row)) == long
      assert Sessions.due_dir(ctx.dir, "d2") in HeadlessStandIn.argv(ctx.dir, sid)
      assert fold(ctx, sid).requests == %{}
      assert Enum.count(HeadlessStandIn.taken(ctx.dir), &(&1 == "message #{brief}")) == 1
    end

    # As a full disk: no cue says that it has room again.
    test "while its file can't be written only the timer tries, and then it goes in", ctx do
      test = self()

      frame = fn row ->
        if String.starts_with?(row.text, "long"), do: send(test, :tried)
        Mailbox.frame(row)
      end

      home(ctx, home: ctx.dir, frame: frame)
      dir = Sessions.due_dir(ctx.dir, "d1")
      File.chmod!(dir, 0o500)
      on_exit(fn -> File.chmod(dir, 0o700) end)
      text = "long" <> String.duplicate("x", 300_000)
      {:ok, {:queued, id}} = Mailbox.message(mailbox(ctx), "main", "d1", text)
      cues = cues(ctx, System.monotonic_time(:millisecond) + @subject_tries, 0)
      tries = tries(0)

      assert %{status: "queued", attempt: attempt} = Table.get(ctx.mtable, id)
      assert JSON.decode!(attempt) == ["due_file", "eacces"]
      # Were each cue a try, the two would be equal. How many cues fit is the host's speed.
      assert tries in 2..4 and cues > 2 * tries, "#{tries} tries in #{cues} cues"

      File.chmod!(dir, 0o700)
      %{uuid: uuid} = delivered(ctx, id)
      assert Enum.count(HeadlessStandIn.taken(ctx.dir), &(&1 == "message #{uuid}")) == 1
    end

    # A home the session's start knew nothing of: a delegate started by the build before.
    test "a delegate whose start had no due directory asks to read the file", ctx do
      home(ctx, home: Path.join(ctx.dir, "other"))
      long = String.duplicate("x", 300_000)
      {:ok, {:queued, id}} = Mailbox.message(mailbox(ctx), "main", "d1", long)
      %{uuid: uuid} = delivered(ctx, id)
      req = "req-" <> uuid
      ask = fn -> with %{requests: %{^req => r}} <- fold(ctx, ctx.sid), do: {:ok, r} end
      {:ok, request} = await(ask, scaled(10_000))
      path = Path.join(Sessions.due_dir(Path.join(ctx.dir, "other"), "d1"), "#{id}.md")
      assert %{state: :held, tool_name: "Read", input: %{"file_path" => ^path}} = request

      {:ok, _} = Stream.write(ctx.stream, ctx.sid, {:answer, req, :allow})
      {:ok, _} = await(fn -> if fold(ctx, ctx.sid).idle, do: {:ok, 1} end, scaled(10_000))
    end

    test "with no home it is undelivered, its sender is told, and the next row goes in", ctx do
      home(ctx, [])
      long = String.duplicate("x", 300_000)
      {:ok, {:queued, one}} = Mailbox.message(mailbox(ctx), "main", "d1", long)
      {:ok, {:queued, two}} = Mailbox.message(mailbox(ctx), "main", "d1", "second")
      delivered(ctx, two)

      assert %{status: "undelivered", attempt: attempt, uuid: uuid} = Table.get(ctx.mtable, one)
      assert JSON.decode!(attempt) == ["too_long", "no_home"]
      assert [%{kind: "notice", to_agent: "main", text: text}] = answers(ctx, uuid)

      assert text ==
               "undelivered: message #{one} to d1, its text has 300000 bytes, and a line takes " <>
                 "262144 with its JSON. Send a shorter one."

      refute "message #{uuid}" in HeadlessStandIn.taken(ctx.dir)
    end

    test "with no home two messages due together go in one after the other", ctx do
      ids = halves(ctx, [])
      [one, two] = for id <- ids, do: delivered(ctx, id)
      taken = HeadlessStandIn.taken(ctx.dir)
      assert taken == for(uuid <- [ctx.brief, one.uuid, two.uuid], do: "message #{uuid}")
    end
  end

  # A Mailbox with these options in place of the one that runs.
  defp home(ctx, opts) do
    :ok = GenServer.stop(mailbox(ctx))
    Process.put(:mailbox, restart(ctx.mopts ++ opts))
  end

  # Two rows of 150,000 bytes stored with no Mailbox running, so its first pass finds both due.
  defp halves(ctx, opts) do
    :ok = GenServer.stop(mailbox(ctx))
    ids = for c <- ["y", "z"], do: row(ctx, String.duplicate(c, 150_000))
    Process.put(:mailbox, restart(ctx.mopts ++ opts))
    ids
  end

  defp delivered(ctx, id) do
    assert {:ok, %{status: "delivered"} = row} = until(ctx, id, &(&1.status == "delivered"))
    row
  end

  defp due(ctx, row), do: Path.join(Sessions.due_dir(ctx.dir, row.to_agent), "#{row.id}.md")

  # Cues until `at`; answers how many.
  defp cues(ctx, at, n) do
    if System.monotonic_time(:millisecond) >= at do
      n
    else
      cue(ctx)
      cues(ctx, at, n + 1)
    end
  end

  defp tries(n) do
    receive do
      :tried -> tries(n + 1)
    after
      0 -> n
    end
  end

  # EndedFirst, EndedNotDelivered: a session that ended for good, or a start that was refused.
  # F-1102: a parent's end settles its own queued rows by their ids, and its answer names them.
  test "a queued row is settled by its id with no notice, and one being sent is not", ctx do
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "One more thing.")
    %{uuid: uuid} = Table.get(ctx.mtable, id)
    # As a start marks its first row: until `sent_at` a settle pass leaves it being sent.
    ahead = System.os_time(:millisecond) + 600_000
    Table.update(ctx.mtable, id, status: "sending", via: "stream", sent_at: ahead)
    cue(ctx)
    assert {:refused, {:not_queued, "sending"}} = Mailbox.settle_row(ctx.mailbox, id)

    Table.update(ctx.mtable, id, status: "queued", via: nil, sent_at: nil)
    assert {:ok, :ended} = Mailbox.settle_row(ctx.mailbox, id)
    assert {:ok, "ended"} = Mailbox.settle_row(ctx.mailbox, id)
    assert Table.answer(ctx.mtable, "key:ended:" <> uuid) == nil
    assert {:refused, :no_message} = Mailbox.settle_row(ctx.mailbox, id + 1000)
  end

  test "a delegate that ended takes nothing: its queued rows are settled ended", ctx do
    {sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    {:ok, _} = Stream.end_session(ctx.stream, sid)
    {:ok, _} = await(fn -> if fold(ctx, sid).gone, do: {:ok, 1} end)

    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "late")
    {:ok, %{uuid: late}} = until(ctx, id, &(&1.status == "ended"))
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{brief}", "end"]

    # F-556 (`Delegate.tla`'s NeverJustEnded): its sender is told it was not delivered, and why.
    assert %{from_agent: "framework", to_agent: "main", kind: "notice", text: text} =
             Table.answer(ctx.mtable, "key:ended:" <> late)

    assert text =~ "not delivered: message #{id} to d1: its session #{sid} ended"
    assert text =~ "Start d1 again"

    # A start that was refused: Delegates says so, and its brief never goes.
    {:ok, {:queued, b}} = Mailbox.brief(mailbox(ctx), "main", "d2", "Go.", Stream.uuid())
    assert {:ok, [^b]} = Mailbox.ended(mailbox(ctx), "d2")
    assert %{status: "ended"} = Table.get(ctx.mtable, b)

    # An agent row `ended` (Delegates asked Sessions): a message is refused at send, and stores
    # nothing (F-556). A later start's brief, stored before that start's row, waits for it,
    # and so does a message sent after it.
    {:ok, _} =
      await(fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        ok_ended(Sessions.ended(ctx.sessions, "d1"))
      end)

    open = length(Table.open_rows(ctx.mtable))

    assert {:refused, {:ended, %{status: "ended", report: nil, session: "ended", next: next}}} =
             Mailbox.message(ctx.mailbox, "main", "d1", "later")

    assert next =~ "start d1 again"

    assert length(Table.open_rows(ctx.mtable)) == open
    {:ok, {:queued, next}} = Mailbox.brief(mailbox(ctx), "main", "d1", "Again.", Stream.uuid())
    assert {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", "d1", "later")
    cue(ctx)
    assert %{status: "queued"} = Table.get(ctx.mtable, next)
    assert %{status: "queued"} = Table.get(ctx.mtable, m)
  end

  # Boxes.tla's NoRowIntoLimit (F-185): an agent `limited` takes no row before its limit's
  # reset, since a row would start a turn into the limit; once the reset passed its ended turn
  # takes the rows held, while the row still says limited.
  test "a limited agent's rows wait for its reset, then go into its ended turn", ctx do
    {sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    now = System.os_time(:second)
    limit = %{"until" => now + 3600, "window" => "five_hour", "step" => "idle"}
    {:ok, _} = Sessions.put_limit(ctx.sessions, "d1", limit)

    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "go on")
    cue(ctx)
    cue(ctx)
    assert %{status: "queued"} = Table.get(ctx.mtable, id)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{brief}"]

    {:ok, _} = Sessions.put_limit(ctx.sessions, "d1", %{limit | "until" => now - 1})
    assert {:ok, %{uuid: u, via: "stream"}} = until(ctx, id, &(&1.status == "delivered"))
    until_taken(ctx, ["message #{brief}", "message #{u}"])
    assert {:refused, {:bad, :limit}} = Sessions.put_limit(ctx.sessions, "d1", %{"step" => "x"})
    _ = sid
  end

  # F-498: a limit belongs to the session and account it was read from. The agent's limit read
  # on its account holds its rows; once it runs on another account (a resume or a move there),
  # its rows go in before the reset.
  test "a limited agent's rows go in once it runs where its limit does not apply", ctx do
    {sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    %{id: row, account: account} = Sessions.Table.get(ctx.table, "test", "d1")
    now = System.os_time(:second)

    limit = %{
      "until" => now + 3600,
      "window" => "seven_day",
      "step" => "look",
      "session" => sid,
      "read_on" => account
    }

    {:ok, _} = Sessions.put_limit(ctx.sessions, "d1", limit)
    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "go on")
    cue(ctx)
    cue(ctx)
    assert %{status: "queued"} = Table.get(ctx.mtable, id)

    Sessions.Table.update(ctx.table, row, account: account <> "-spare")
    assert {:ok, %{uuid: u, via: "stream"}} = until(ctx, id, &(&1.status == "delivered"))
    until_taken(ctx, ["message #{brief}", "message #{u}"])
  end

  # F-165: "since the end" is read from the agent row's end time, never its last write. A brief
  # stored in the end's own millisecond, and a write to the row after both (as the migration's
  # hand-over writes a parent to a row that ended), leave a later start's brief queued.
  test "a brief stored since the end waits, whatever writes the agent row after it", ctx do
    {sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    {:ok, _} = Stream.end_session(ctx.stream, sid)

    {:ok, _} =
      await(fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        ok_ended(Sessions.ended(ctx.sessions, "d1"))
      end)

    %{id: row, ended_at: at} = Sessions.Table.get(ctx.table, "test", "d1")
    {:ok, {:queued, next}} = Mailbox.brief(mailbox(ctx), "main", "d1", "Again.", Stream.uuid())
    Table.update(ctx.mtable, next, created_at: at)
    Sessions.Table.update(ctx.table, row, parent: "main", project: "app")
    assert %{ended_at: ^at, updated_at: later} = Sessions.Table.get(ctx.table, "test", "d1")
    assert later >= at

    # A message sent behind that brief is the later start's too: it waits with it (F-556).
    assert {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", "d1", "later")
    cue(ctx)
    assert %{status: "queued"} = Table.get(ctx.mtable, m)
    assert %{status: "queued"} = Table.get(ctx.mtable, next)

    # A brief stored before the end is the ended start's: ended, and no one is told.
    old = %{from: "main", to: "d1", text: "Old.", uuid: Stream.uuid(), kind: "brief"}
    early = Table.store(ctx.mtable, old)
    Table.update(ctx.mtable, early, created_at: at - 1)
    {:ok, _} = until(ctx, early, &(&1.status == "ended"))
    assert Table.answer(ctx.mtable, "key:ended:" <> old.uuid) == nil

    # F-556, `Delegate.tla`'s RowsEnded: a message stored before the end that it never took (as
    # one stored between an own end's read of `Mailbox` and its stop) is ended, and its sender
    # told under a key of the row's own.
    stranded = %{from: "main", to: "d1", text: "Rebase.", uuid: Stream.uuid(), kind: "msg"}
    lost = Table.store(ctx.mtable, stranded)
    Table.update(ctx.mtable, lost, created_at: at - 1)
    {:ok, _} = until(ctx, lost, &(&1.status == "ended"))

    assert %{to_agent: "main", kind: "notice", text: text} =
             Table.answer(ctx.mtable, "key:ended:" <> stranded.uuid)

    # F-591: it names the session that ended and when, so a later start of d1 reads apart.
    ended = at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    assert text =~ "not delivered: message #{lost} to d1: its session #{sid} ended at #{ended}"
  end

  # Sessions settles the stopped row at a cue; until then the end is refused.
  # Delivery.tla's QuietNeverWakes, QuietOnce, QuietByNextTurn and QuietKept (F-488): a quiet
  # row starts no turn and holds no end; it rides the next waking row, delivered with it, once,
  # in the order sent, across a restart.
  test "a quiet row wakes no one and rides the next waking row once, through a restart", ctx do
    {_sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])

    assert {:refused, {:bad, :wake}} =
             Mailbox.message(ctx.mailbox, "main", "d1", "fyi", wake: "no")

    {:ok, {:queued, q1}} = Mailbox.message(ctx.mailbox, "main", "d1", "fyi one", wake: false)

    {:ok, {:queued, q2}} =
      Mailbox.notify(ctx.mailbox, "d1", "fyi two", wake: false, mode: :next_turn)

    cue(ctx)

    # Nothing goes: no turn starts, and neither row holds the agent's end.
    assert %{status: "queued", via: nil} = Table.get(ctx.mtable, q1)
    assert %{status: "queued", via: nil} = Table.get(ctx.mtable, q2)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{brief}"]
    assert {:ok, []} = Mailbox.open_to(ctx.mailbox, "d1")

    assert {:ok, [%{id: ^q1, wake: false, status: "queued"}, %{id: ^q2, wake: false}]} =
             Mailbox.pending(ctx.mailbox, "d1")

    # A quiet row asks for no answer: its turn's result is never stored as a reply.
    %{uuid: u1} = Table.get(ctx.mtable, q1)
    assert {:refused, :not_a_message} = Mailbox.answered(ctx.mailbox, "d1", u1, "ok")

    # A restart keeps them due, in their order.
    GenServer.stop(ctx.mailbox)
    Process.put(:mailbox, restart(ctx.mopts))
    cue(ctx)
    assert %{status: "queued"} = Table.get(ctx.mtable, q1)

    # The next waking row carries both, ahead of it: one line, one turn, each delivered once.
    {:ok, {:queued, go}} = Mailbox.message(mailbox(ctx), "main", "d1", "go")
    assert {:ok, %{uuid: ugo}} = until(ctx, go, &(&1.status == "delivered"))

    for q <- [q1, q2] do
      assert {:ok, %{via: "ride", at: ^go}} = until(ctx, q, &(&1.status == "delivered"))
    end

    until_taken(ctx, ["message #{brief}", "message #{ugo}"])
    assert {:ok, []} = Mailbox.pending(mailbox(ctx), "d1")

    # Settled once: a later pass and restart send none of them again.
    GenServer.stop(mailbox(ctx))
    Process.put(:mailbox, restart(ctx.mopts))
    cue(ctx)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{brief}", "message #{ugo}"]
    assert Enum.map([q1, q2], &Table.get(ctx.mtable, &1).status) == ~w(delivered delivered)
  end

  defp ok_ended({:ok, :ended} = ok), do: ok
  defp ok_ended(_), do: nil

  # SettleReplay, and a row marked whose line Stream never marked: due again, then once.
  test "a restart settles a marked row: from the replay, or due again under its uuid", ctx do
    {sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    GenServer.stop(ctx.mailbox)

    # One the restart cut off after the write: the replay settles it delivered, not resent.
    {:ok, %{uuid: went}} = Stream.write(ctx.stream, sid, {:message, Stream.uuid(), "went"})
    {:ok, _} = await(fn -> if fold(ctx, sid).idle, do: {:ok, 1} end)
    a = Table.store(ctx.mtable, %{from: "main", to: "d1", text: "went", uuid: went, kind: "msg"})
    Table.update(ctx.mtable, a, status: "sending", via: "stream", session_id: sid, at: 0)

    # One cut off between its mark and the write: due again, first, then written once, the
    # row behind it riding the same write (F-638).
    b = row(ctx, "cut")
    c = row(ctx, "after")
    Table.update(ctx.mtable, b, status: "sending", via: "stream", session_id: sid, at: 0)

    Process.put(:mailbox, restart(ctx.mopts))
    assert {:ok, _} = until(ctx, a, &(&1.status == "delivered"))
    assert {:ok, %{uuid: cut, again: 1}} = until(ctx, b, &(&1.status == "delivered"))
    assert {:ok, %{via: "ride", at: ^b}} = until(ctx, c, &(&1.status == "delivered"))
    assert HeadlessStandIn.taken(ctx.dir) == Enum.map([brief, went, cut], &"message #{&1}")
  end

  # F-978: a fold that can't be read says nothing of the row. Read as a new one it had no trace
  # of it, and the row was due again, though its line may have gone in.
  test "a row under way to a session whose fold can't be read stays, and is not sent again",
       ctx do
    {sid, brief} = started(ctx, "d1")
    {_sid, other} = started(ctx, "d2")
    until_taken(ctx, Enum.map([brief, other], &"message #{&1}"))
    {:ok, _} = await(fn -> if fold(ctx, sid).idle, do: {:ok, 1} end)
    GenServer.stop(ctx.mailbox)

    text = %{from: "main", to: "d1", text: "went", uuid: Stream.uuid(), kind: "msg"}
    a = Table.store(ctx.mtable, text)
    Table.update(ctx.mtable, a, status: "sending", via: "stream", session_id: sid, at: 0)
    b = Table.store(ctx.mtable, %{text | text: "behind", uuid: Stream.uuid()})
    row = Table.get(ctx.mtable, a)

    # The second time `Stream` starts on the row as the first one left it.
    for unreadable <- [sid, nil], reduce: ctx do
      ctx ->
        ctx = SessionsSetup.unreadable(ctx, unreadable)
        if Process.alive?(mailbox(ctx)), do: GenServer.stop(mailbox(ctx))
        Process.put(:mailbox, restart(Keyword.put(ctx.mopts, :stream, ctx.stream)))

        # Another delegate's row goes in, so the passes that met this one ran to their end.
        c = Table.store(ctx.mtable, %{text | to: "d2", uuid: Stream.uuid()})
        assert {:ok, _} = until(ctx, c, &(&1.status == "delivered"))
        assert Table.get(ctx.mtable, a) == row
        assert %{status: "queued"} = Table.get(ctx.mtable, b)
        ctx
    end

    refute "message #{row.uuid}" in HeadlessStandIn.taken(ctx.dir)
  end

  # SettleExit: undelivered is final; due again first, under its same uuid, to the resumed
  # process only, before a row stored later; a resumed delegate's word to go on goes first too.
  test "a line its process never read is undelivered, and goes first, same uuid, to the next",
       ctx do
    {sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    {:ok, _} = await(fn -> if fold(ctx, sid).idle, do: {:ok, 1} end)

    # The process stops reading: the line is claimed into its FIFO and never taken.
    [pid] = File.ls!(Path.join(ctx.dir, "pids"))
    signal("STOP", pid)
    assert {:ok, {:queued, one}} = Mailbox.message(ctx.mailbox, "main", "d1", "first")
    assert {:ok, %{uuid: u1}} = until(ctx, one, &(&1.status == "sending"))
    {:ok, _} = await(fn -> if fold(ctx, sid).lines == %{}, do: {:ok, 1} end)
    signal("KILL", pid)

    assert {:ok, %{uuid: ^u1, again: 1, via: nil}} =
             until(ctx, one, &(&1.status == "queued" and &1.again == 1))

    assert {:ok, {:queued, two}} = Mailbox.message(mailbox(ctx), "main", "d1", "second")
    go = Stream.uuid()
    {:ok, {:queued, _}} = Mailbox.go_on(mailbox(ctx), "d1", "Go on.", go)
    resume(ctx, "d1", sid)

    assert {:ok, %{uuid: ^u1}} = until(ctx, one, &(&1.status == "delivered"))
    assert {:ok, %{uuid: u2}} = until(ctx, two, &(&1.status == "delivered"))

    assert HeadlessStandIn.taken(ctx.dir) ==
             ["message #{brief}", "message #{u1}", "message #{go}", "message #{u2}"]
  end

  # ReplyOnce, ReplyNamesItsRow: a delivered message's result, once, to its sender.
  test "a reply: a delivered message's result is stored once, to its sender, naming it", ctx do
    {_sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "why?")
    assert {:ok, %{uuid: u}} = until(ctx, id, &(&1.status == "delivered"))

    {:ok, _} =
      await(
        fn ->
          cue(ctx)
          match?([_], answers(ctx, u)) && {:ok, 1}
        end,
        scaled(10_000)
      )

    [r] = answers(ctx, u)
    assert %{from_agent: "d1", to_agent: "main", text: "done " <> ^u, kind: "reply"} = r
    assert {:ok, %{subtype: "success", is_error: false}} = Mailbox.status(mailbox(ctx), r.id)

    # Once: repeated cues and a restart, which reads each log again, store no second one.
    GenServer.stop(mailbox(ctx))
    Process.put(:mailbox, restart(ctx.mopts))
    cue(ctx)
    cue(ctx)
    assert [%{id: same}] = answers(ctx, u)
    assert same == r.id
    # The brief's answer is Delegates': Mailbox stores none of its own.
    assert answers(ctx, brief) == []

    # The app's word is answered to the delegate's parent, the sender of its brief.
    {:ok, {:queued, w}} = Mailbox.notify(mailbox(ctx), "d1", "A job ended.", mode: :next_turn)
    assert {:ok, %{uuid: wu}} = until(ctx, w, &(&1.status == "delivered"))

    {:ok, _} =
      await(
        fn ->
          cue(ctx)
          match?([_], answers(ctx, wu)) && {:ok, 1}
        end,
        scaled(10_000)
      )

    assert [%{from_agent: "d1", to_agent: "main"}] = answers(ctx, wu)
  end

  # ReplyOrNotice, AnswerComes: the process ends in the message's turn.
  test "the notice: a turn the process's end cut gets one notice, never a reply", ctx do
    {sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "ask it")
    assert {:ok, %{uuid: u}} = until(ctx, id, &(&1.status == "delivered"))
    {:ok, _} = await(fn -> fold(ctx, sid).requests |> Map.fetch("req-#{u}") end)

    HeadlessStandIn.kill_all(ctx.dir)

    {:ok, _} =
      await(
        fn ->
          cue(ctx)
          match?([_], answers(ctx, u)) && {:ok, 1}
        end,
        scaled(10_000)
      )

    [n] = answers(ctx, u)
    assert %{from_agent: "framework", to_agent: "main", kind: "notice"} = n
    assert n.text =~ "ended before it answered"

    GenServer.stop(mailbox(ctx))
    Process.put(:mailbox, restart(ctx.mopts))
    cue(ctx)
    assert [%{id: same, from_agent: "framework"}] = answers(ctx, u)
    assert same == n.id
  end

  # ReplyNamesItsRow: the fold keeps the message's result, so the turn the delegate starts
  # right after it neither replaces the reply nor becomes one.
  test "a self-started turn's result is never taken as a reply", ctx do
    {sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "self go")
    %{uuid: u} = Table.get(ctx.mtable, id)

    {:ok, _} =
      await(fn ->
        f = fold(ctx, sid)
        unless f.messages[u], do: cue(ctx)
        if f.messages[u] && f.last_result.user_message_uuids == [], do: {:ok, f}
      end)

    {:ok, _} =
      await(
        fn ->
          cue(ctx)
          match?([_], answers(ctx, u)) && {:ok, 1}
        end,
        scaled(10_000)
      )

    assert [%{from_agent: "d1", text: "done " <> ^u}] = answers(ctx, u)
  end

  test "a reply's subtype is kept: an interrupted turn's reply says error_during_execution",
       ctx do
    {sid, brief} = started(ctx, "d1")
    until_taken(ctx, ["message #{brief}"])
    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "ask it")
    assert {:ok, %{uuid: u}} = until(ctx, id, &(&1.status == "delivered"))
    {:ok, _} = await(fn -> fold(ctx, sid).requests |> Map.fetch("req-#{u}") end)
    {:ok, _} = Stream.interrupt(ctx.stream, sid)

    {:ok, _} =
      await(
        fn ->
          cue(ctx)
          match?([_], answers(ctx, u)) && {:ok, 1}
        end,
        scaled(10_000)
      )

    [r] = answers(ctx, u)

    assert {:ok, %{reply_to: ^u, subtype: "error_during_execution"}} =
             Mailbox.status(mailbox(ctx), r.id)
  end

  # The call transport: Told, DeliveredWasTaken; AnsweredOnFailure; TakeAfterDeadline.
  test "a waiting call takes the report when it comes, and the caller's word settles it", ctx do
    m = ctx.mailbox
    key = Stream.uuid()
    wait = caller(m, key, 10_000)

    # Under load the caller may reach Mailbox late: the wait is as long as the caller's.
    {:ok, _} =
      await(
        fn -> if Mailbox.await(m, "main", key, 0) == {:refused, :awaited}, do: {:ok, 1} end,
        scaled(10_000)
      )

    {:ok, {:queued, id}} = Mailbox.report(m, "d1", "main", key, {:reply, "Done.", %{}})
    assert_receive {:took, {:ok, %{id: ^id, kind: "reply", text: "Done."}}}, scaled(5_000)
    assert %{status: "sending", via: "call"} = Table.get(ctx.mtable, id)
    assert {:refused, {:status, "sending"}} = Mailbox.await(m, "main", key, 1)
    assert {:ok, :delivered} = settle(wait, :written)
    assert {:ok, %{status: "delivered", reply_to: ^key}} = Mailbox.answer_to(m, key)
    assert {:refused, {:not_taken, "delivered"}} = Mailbox.told(m, id, :written)
    # One answer per key: a second report under the same key is not stored.
    assert {:ok, :stored_before} = Mailbox.report(m, "d1", "main", key, {:notice, "again"})

    # A write that failed: due again, first.
    key = Stream.uuid()
    {:ok, {:queued, id}} = Mailbox.report(m, "d1", "main", key, {:notice, "Killed twice."})
    wait = caller(m, key, 10_000)

    assert_receive {:took, {:ok, %{id: ^id, kind: "notice", text: "Killed twice."}}},
                   scaled(5_000)

    assert {:ok, :queued} = settle(wait, :failed)
    assert %{status: "queued", again: 1, via: nil} = Table.get(ctx.mtable, id)

    # Past its deadline, a call takes nothing: the row stays due for another transport.
    key = Stream.uuid()
    assert {:unknown, :timeout} = Mailbox.await(m, "main", key, 50)
    {:ok, {:queued, id}} = Mailbox.report(m, "d1", "main", key, {:reply, "Late.", %{}})
    cue(ctx)
    assert %{status: "queued"} = Table.get(ctx.mtable, id)
  end

  # CallerSeen and SettleCut: the process that waits ends, or a restart ends the call.
  test "a row a call took is due again when the caller ends, and after a restart", ctx do
    m = ctx.mailbox
    key = Stream.uuid()
    {:ok, {:queued, id}} = Mailbox.report(m, "d1", "main", key, {:reply, "Done.", %{}})
    wait = caller(m, key, 10_000)
    assert_receive {:took, {:ok, %{id: ^id}}}, scaled(5_000)
    assert :ended = settle(wait, nil)
    {:ok, _} = until(ctx, id, &(&1.status == "queued" and &1.again == 1))

    wait = caller(m, key, 10_000)
    assert_receive {:took, {:ok, %{id: ^id}}}, scaled(5_000)
    GenServer.stop(m)
    Process.put(:mailbox, restart(ctx.mopts))
    assert {:ok, %{again: 1}} = until(ctx, id, &(&1.status == "queued"))
    assert {:refused, :no_mailbox} = settle(wait, :written)
  end

  # F-798: the process that waits ends before its row comes: its wait goes with it, so nothing
  # holds a move of `main`, and the report is due for another transport.
  test "a wait ends with the process that waits", ctx do
    m = ctx.mailbox
    key = Stream.uuid()
    pid = spawn(fn -> Mailbox.await(m, "main", key, 60_000) end)

    waits = fn keys ->
      await(
        fn -> if Mailbox.awaited(m, "main") == {:ok, keys}, do: {:ok, keys} end,
        scaled(10_000)
      )
    end

    assert {:ok, _} = waits.([key])
    Process.exit(pid, :kill)
    assert {:ok, _} = waits.([])

    {:ok, {:queued, id}} = Mailbox.report(m, "d1", "main", key, {:reply, "Done.", %{}})

    assert {:ok, [%{id: ^id, status: "queued", via: nil, sent_at: nil} = row]} =
             Mailbox.pending(m, "main")

    refute Map.has_key?(row, :text)
  end

  # F-810: another connection holds the store when the caller says its write went in. The told
  # answers `store_busy` and keeps the row `sending` with its caller's monitor live, so the
  # caller's end still counts: its DOWN meets the held lock too and is owed (`Skip.owe/4`). Once
  # the lock is gone, the DOWN runs again at `@repay`, and the row is due again, once.
  test "a told and the caller's end that meet a busy store leave the row due again after",
       ctx do
    m = ctx.mailbox
    key = Stream.uuid()
    {:ok, {:queued, id}} = Mailbox.report(m, "d1", "main", key, {:reply, "Done.", %{}})
    wait = caller(m, key, 10_000)
    assert_receive {:took, {:ok, %{id: ^id}}}, scaled(5_000)
    {:ok, lock} = await(fn -> CodingAgentFramework.Store.hold(ctx.mopts[:db]) end, scaled(10_000))

    send(wait.pid, {:settle, :written})
    assert {:unknown, :store_busy} = Task.await(wait, scaled(10_000))
    assert {:ok, [{:DOWN, _, :process, _, _}]} = await(fn -> owed(m) end, scaled(10_000))
    assert %{status: "sending", via: "call"} = Table.get(ctx.mtable, id)

    :ok = CodingAgentFramework.Store.let_go(lock)

    # No cue: the `:repay` timer alone sends the DOWN again.
    queued = fn -> with %{status: "queued"} = row <- Table.get(ctx.mtable, id), do: {:ok, row} end
    # The next pass finds no way to deliver it here, and may write so before this reads (F-822).
    assert {:ok, %{again: 1, attempt: attempt}} = await(queued, scaled(20_000))
    assert attempt in ["gone", "no_delivery"]

    assert [] = CodingAgentFramework.Store.Skip.owed(state_of(m))
  end

  # F-810: the lock is held through a restart. `Mailbox` starts, as its start no longer writes.
  # A row to the operator an earlier build stored `queued` stays so while the lock is held; once
  # it is gone, the first pass keeps it.
  test "a start under a held lock starts, and keeps an earlier build's row to the operator after",
       ctx do
    :ok = GenServer.stop(ctx.mailbox)
    row = %{from: "d1", to: "operator", text: "report", uuid: Stream.uuid(), kind: "msg"}
    id = Table.store(ctx.mtable, row)
    grants = Grants.new(ctx.mopts[:grants].tree, operator: "operator")
    {:ok, lock} = await(fn -> CodingAgentFramework.Store.hold(ctx.mopts[:db]) end, scaled(10_000))

    {m, log} =
      CodingAgentFramework.TestLog.with_log(fn ->
        m = restart(Keyword.put(ctx.mopts, :grants, grants))
        assert %{operators: true} = :sys.get_state(m, scaled(30_000))
        m
      end)

    assert log =~ "Mailbox skipped a tick"
    assert %{to_agent: "operator", status: "queued"} = Table.get(ctx.mtable, id)
    :ok = CodingAgentFramework.Store.let_go(lock)
    Process.put(:mailbox, m)
    assert {:ok, %{attempt: nil}} = until(ctx, id, &(&1.status == "kept"))
    assert %{operators: false} = state_of(m)
  end

  defp owed(mailbox) do
    case CodingAgentFramework.Store.Skip.owed(:sys.get_state(mailbox, scaled(10_000))) do
      [] -> nil
      owed -> {:ok, owed}
    end
  end

  describe "a headless delegate's own message (F-1072)" do
    # The turn of the parent's message is held at its tool call until `finish/1`.
    setup ctx do
      {sid, brief} = started(ctx, "d1")
      {:ok, {:queued, id}} = Mailbox.message(mailbox(ctx), "main", "d1", "ask now")
      %{uuid: uuid} = Table.get(ctx.mtable, id)
      {:ok, _} = await(fn -> Map.fetch(fold(ctx, sid).requests, "req-#{uuid}") end)
      {:ok, m} = until(ctx, id, &(&1.status == "delivered"))
      {:ok, sid: sid, brief: brief, m: m, text: "done #{uuid}"}
    end

    test "carries the turn's equal reply, which is due when the message is lost", ctx do
      said = say(ctx)
      assert %{status: "carried", replaced_by: ^said} = finish(ctx)
      :ok = Table.update(ctx.mtable, said, created_at: 0)

      {:ok, _} =
        await(fn ->
          cue(ctx)
          Table.get(ctx.mtable, said).status == "undelivered" && {:ok, said}
        end)

      state_of(ctx.mailbox)
      text = ctx.text
      assert [%{status: "queued", wake: 1, text: ^text}] = answers(ctx, ctx.m.uuid)
    end

    test "from before the turn's message went in carries nothing", ctx do
      said = say(ctx)
      :ok = Table.update(ctx.mtable, said, created_at: ctx.m.delivered_at - 1)
      assert %{status: "queued", wake: 1} = finish(ctx)
    end

    test "that is quiet carries nothing before it is delivered", ctx do
      say(ctx, wake: false)
      assert %{status: "queued", wake: 1} = finish(ctx)
    end

    test "that is quiet carries once it is delivered", ctx do
      said = say(ctx, wake: false)
      :ok = Table.update(ctx.mtable, said, status: "delivered")
      assert %{status: "carried", replaced_by: ^said} = finish(ctx)
    end

    test "carries no reply of a turn that ended with an error", ctx do
      say(ctx)
      {:ok, _} = Stream.interrupt(ctx.stream, ctx.sid)
      {:ok, _} = replied(ctx, ctx.m.uuid)

      assert [%{status: "queued", wake: 1, subtype: "error_during_execution"}] =
               answers(ctx, ctx.m.uuid)
    end

    test "carries the equal report", ctx do
      said = say(ctx)
      assert %{status: "carried", replaced_by: ^said} = reported(ctx, "success", false)
    end

    for {subtype, error} <- [{"error_during_execution", false}, {"success", true}] do
      test "carries no report of an error, #{subtype} #{error}", ctx do
        say(ctx)
        assert %{status: "queued", wake: 1} = reported(ctx, unquote(subtype), unquote(error))
      end
    end

    # The delegate's `message` tool.
    defp say(ctx, opts \\ []) do
      {:ok, {:queued, id}} = Mailbox.message(mailbox(ctx), "d1", "main", ctx.text, opts)
      id
    end

    defp finish(ctx) do
      {:ok, _} = Stream.write(ctx.stream, ctx.sid, {:answer, "req-#{ctx.m.uuid}", :allow})
      {:ok, _} = replied(ctx, ctx.m.uuid)
      [reply] = answers(ctx, ctx.m.uuid)
      reply
    end

    defp reported(ctx, subtype, error) do
      answer = {:reply, ctx.text, %{subtype: subtype, is_error: error}}
      {:ok, {_, id}} = Mailbox.report(mailbox(ctx), "d1", "main", ctx.brief, answer)
      Table.get(ctx.mtable, id)
    end
  end

  describe "a hook's message into a headless turn (F-950)" do
    # The turn is the brief's, held at its tool call until `go/3`.
    setup ctx do
      hold = Path.join(ctx.dir, "hold")
      File.write!(hold, "")
      {sid, brief} = started(ctx, "d1")
      {:ok, _} = await(fn -> Map.fetch(fold(ctx, sid).requests, "req-#{brief}") end)
      {:ok, hold: hold, sid: sid, brief: brief}
    end

    test "gets that turn's reply, and a quiet one gets none", ctx do
      m = mailbox(ctx)
      {:ok, {:queued, one}} = Mailbox.message(m, "main", "d1", "now this", mode: :now)
      {:ok, {:queued, q}} = Mailbox.message(m, "main", "d1", "fyi", mode: :now, wake: false)
      assert {:ok, %{ids: [^one, ^q]} = took} = take(ctx)
      refute Map.has_key?(took, :fold)
      assert {:ok, [^one, ^q]} = Mailbox.settle_tool_context(m, [one, q], :delivered)
      [one, q] = for id <- [one, q], do: Table.get(ctx.mtable, id).uuid
      {:ok, {:queued, two}} = Mailbox.message(m, "main", "d1", "the next turn")
      go(ctx)
      {:ok, %{uuid: two}} = until(ctx, two, &(&1.status == "delivered"))
      {:ok, _} = replied(ctx, two)
      # The next turn's reply is here, so the first turn's would be too. The turn was the brief's,
      # whose answer is the report that Delegates makes, so none is stored here.
      text = "done #{ctx.brief}"
      assert [%{kind: "reply", text: ^text, to_agent: "main"}] = answers(ctx, one)
      assert answers(ctx, ctx.brief) == []
      assert answers(ctx, q) == []
    end

    # One answer carried both, so a settle that is cut at the second row moves neither.
    @tag :capture_log
    test "is settled with the other rows of its answer, or none is", ctx do
      m = mailbox(ctx)
      {:ok, {:queued, one}} = Mailbox.message(m, "main", "d1", "one", mode: :now)
      {:ok, {:queued, two}} = Mailbox.message(m, "main", "d1", "two", mode: :now)
      assert {:ok, %{ids: [^one, ^two]}} = take(ctx)

      Store.query(
        ctx.mtable,
        "CREATE TRIGGER cut BEFORE UPDATE ON messages WHEN NEW.id = #{two} " <>
          "BEGIN SELECT RAISE(ABORT, 'cut'); END",
        []
      )

      assert {:unknown, {:exit, _}} = Mailbox.settle_tool_context(m, [one, two], :delivered)
      assert %{status: "sending"} = Table.get(ctx.mtable, one)
      assert %{status: "sending"} = Table.get(ctx.mtable, two)
    end

    # `Reply.tla`'s OneCopy: the report is stored first here, and the reply with its text is not
    # sent again. In `Delegates`' tests the reply comes first.
    test "is answered by the report, when that was stored first", ctx do
      m = mailbox(ctx)
      {:ok, {:queued, one}} = Mailbox.message(m, "main", "d1", "now this", mode: :now)
      assert {:ok, %{ids: [^one]}} = take(ctx)
      assert {:ok, [^one]} = Mailbox.settle_tool_context(m, [one], :delivered)
      text = "done #{ctx.brief}"
      result = %{subtype: "success", is_error: false}

      assert {:ok, {:queued, report}} =
               Mailbox.report(m, "d1", "main", ctx.brief, {:reply, text, result})

      go(ctx)
      %{uuid: uuid} = Table.get(ctx.mtable, one)
      {:ok, _} = replied(ctx, uuid)
      assert [%{status: "carried", replaced_by: ^report, text: ^text}] = answers(ctx, uuid)
    end

    # F-983: a word from the framework, such as a held wait's end, has a turn of its own after the
    # brief's. Its reply goes to the parent, and so does the report that waited for it.
    test "of the framework's is answered by the report that waited for it", ctx do
      {:ok, {:queued, e}} =
        Mailbox.notify(mailbox(ctx), "d1", "Wait 7 on main landed", mode: :next_turn)

      %{uuid: uuid} = Table.get(ctx.mtable, e)
      report = report(ctx, "done #{uuid}")
      go(ctx)
      {:ok, _} = replied(ctx, uuid)
      assert [%{status: "carried", replaced_by: ^report}] = answers(ctx, uuid)
    end

    # That report is an earlier turn's, so the reply is news though its words are the same.
    test "of the framework's is told beside a report that was stored before it", ctx do
      report = report(ctx, "Done.")

      {:ok, {:queued, e}} =
        Mailbox.notify(mailbox(ctx), "d1", "Wait 7 on main landed", mode: :next_turn)

      %{uuid: uuid} = Table.get(ctx.mtable, e)
      :ok = Table.update(ctx.mtable, report, text: "done #{uuid}")
      go(ctx)
      {:ok, _} = replied(ctx, uuid)
      assert [%{kind: "reply", to_agent: "main", replaced_by: nil} = reply] = answers(ctx, uuid)
      assert reply.status != "carried"
    end

    defp report(ctx, text) do
      answer = {:reply, text, %{subtype: "success", is_error: false}}
      {:ok, {:queued, id}} = Mailbox.report(mailbox(ctx), "d1", "main", ctx.brief, answer)
      id
    end

    # Most tool calls have no message waiting. They never wait for the log to be read.
    test "costs a tool call with no message nothing of Stream's", ctx do
      test = self()

      m =
        between(ctx, fn request, ask ->
          if is_tuple(request), do: send(test, {:asked, elem(request, 0)})
          ask.()
        end)

      assert take(ctx) == {:ok, :none}
      refute_received {:asked, :hook}
      {:ok, {:queued, id}} = Mailbox.message(m, "main", "d1", "now this", mode: :now)
      assert {:ok, %{ids: [^id]}} = take(ctx)
      assert_received {:asked, :hook}
    end

    test "does not go when the fold refuses it, and goes in later as a line", ctx do
      refuse = fn
        {:hook, _, _, _}, _ask -> {:refused, :late}
        _request, ask -> ask.()
      end

      m = between(ctx, refuse)
      {:ok, {:queued, id}} = Mailbox.message(m, "main", "d1", "now this", mode: :now)
      assert take(ctx) == {:refused, :late}
      assert %{status: "queued", via: nil} = Table.get(ctx.mtable, id)
      goes_once(ctx, id)
    end

    # The call may have put it in, so it stays `sending` until the bound, and is out of the fold
    # before it is due again.
    test "whose way into the fold is unknown is taken out at the bound", ctx do
      lose = fn
        {:hook, _, _, _}, ask -> {:unknown, {:lost, ask.()}}
        _request, ask -> ask.()
      end

      m = between(ctx, lose, bounds(ctx))
      {:ok, {:queued, id}} = Mailbox.message(m, "main", "d1", "now this", mode: :now)
      assert take(ctx) == {:unknown, {:lost, {:ok, :in}}}
      %{uuid: uuid} = Table.get(ctx.mtable, id)
      assert {:ok, _} = until(ctx, id, &(&1.status == "queued"))
      refute Map.has_key?(fold(ctx, ctx.sid).messages, uuid)
      goes_once(ctx, id)
    end

    test "stays as it is while the fold keeps it, and the pass after a restart takes it out",
         ctx do
      keep = fn
        {:unhook, _, _}, _ask -> {:unknown, :no_answer}
        _request, ask -> ask.()
      end

      bounds = bounds(ctx)
      m = between(ctx, keep, bounds)
      {:ok, {:queued, id}} = Mailbox.message(m, "main", "d1", "now this", mode: :now)
      assert {:ok, %{ids: [^id]}} = take(ctx)
      %{uuid: uuid} = Table.get(ctx.mtable, id)
      assert Mailbox.settle_tool_context(m, [id], :put_back) == {:unknown, :no_answer}
      assert {:ok, _} = until(ctx, id, &(&1.status == "unknown"))

      # Past the bound and the grace, each pass still asks, and leaves the row.
      state = state_of(m)
      past = Table.get(ctx.mtable, id).sent_at + state.tool_context_bound + state.waiter.bound
      {:ok, _} = await(fn -> if System.os_time(:millisecond) > past, do: {:ok, 1} end)
      cue(ctx)
      assert %{status: "unknown"} = Table.get(ctx.mtable, id)
      assert %{hook: true} = fold(ctx, ctx.sid).messages[uuid]

      :ok = GenServer.stop(m)
      Process.put(:mailbox, restart(ctx.mopts ++ bounds))
      assert {:ok, _} = until(ctx, id, &(&1.status == "queued"))
      refute Map.has_key?(fold(ctx, ctx.sid).messages, uuid)
      goes_once(ctx, id)
    end
  end

  defp take(ctx) do
    until = System.os_time(:millisecond) + scaled(5_000)
    Mailbox.tool_context(mailbox(ctx), "d1", ctx.sid, 10_000, until)
  end

  # A Mailbox in place of the test's, which asks `Stream` through `answer`.
  defp between(ctx, answer, more \\ []) do
    :ok = GenServer.stop(mailbox(ctx))
    stream = start_supervised!({StreamBetween, {ctx.stream, answer}})
    m = restart(ctx.mopts |> Keyword.put(:stream, stream) |> Keyword.merge(more))
    Process.put(:mailbox, m)
    m
  end

  # Short bounds, and the transcripts that an `unknown` row is looked up in: there are none. A
  # Mailbox reads transcripts only beside an Intake, whose hooks take the rows.
  defp bounds(ctx) do
    db = ctx.mopts[:db]
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    intake = start_supervised!({Intake, db: db, host: "test"})

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: ["work"], db: db})

    parts = [intake: intake, transcripts: transcripts, accounts: accounts]
    parts ++ [take_bound: @subject_bound, tool_context_bound: @subject_bound]
  end

  defp go(ctx) do
    File.rm!(ctx.hold)
    {:ok, _} = Stream.write(ctx.stream, ctx.sid, {:answer, "req-#{ctx.brief}", :allow})
  end

  defp replied(ctx, uuid) do
    check = fn ->
      cue(ctx)
      match?([_], answers(ctx, uuid)) && {:ok, 1}
    end

    await(check, scaled(10_000))
  end

  # The row goes in once as a line, after the brief's turn, and its own turn's reply is its one.
  defp goes_once(ctx, id) do
    go(ctx)
    {:ok, %{uuid: uuid}} = until(ctx, id, &(&1.status == "delivered"))
    {:ok, _} = replied(ctx, uuid)
    assert Enum.count(HeadlessStandIn.taken(ctx.dir), &(&1 == "message #{uuid}")) == 1
    text = "done #{uuid}"
    assert [%{kind: "reply", text: ^text}] = answers(ctx, uuid)
  end

  defp answers(ctx, uuid),
    do: Enum.filter(all(ctx), &(&1.reply_to == uuid))

  defp all(ctx), do: Enum.map(1..200, &Table.get(ctx.mtable, &1)) |> Enum.reject(&is_nil/1)

  defp open_to(ctx, to), do: Enum.filter(Table.open_rows(ctx.mtable), &(&1.to_agent == to))

  defp row(ctx, text),
    do:
      Table.store(ctx.mtable, %{
        from: "main",
        to: "d1",
        text: text,
        uuid: Stream.uuid(),
        kind: "msg"
      })

  # A caller as MCP's: one process waits on the row, sends what it took, then says how its
  # write went and ends.
  defp caller(mailbox, key, timeout) do
    test = self()

    Task.async(fn ->
      took = Mailbox.await(mailbox, "main", key, timeout)
      send(test, {:took, took})

      receive do
        {:settle, nil} -> :ended
        {:settle, said} -> Mailbox.told(mailbox, elem(took, 1).id, said)
      end
    end)
  end

  defp settle(wait, said) do
    send(wait.pid, {:settle, said})
    Task.await(wait, scaled(5_000))
  end

  defp restart(mopts) do
    spec = Supervisor.child_spec({Mailbox, mopts}, id: make_ref(), restart: :temporary)
    start_supervised!(spec)
  end

  defp mailbox(ctx), do: Process.get(:mailbox, ctx.mailbox)

  # A delegate's session, started as Delegates starts one, and its brief stored first.
  defp started(ctx, name, text \\ "Review it.") do
    brief = Stream.uuid()
    {:ok, {:queued, _}} = Mailbox.brief(mailbox(ctx), "main", name, text, brief)
    start = &Sessions.start(ctx.sessions, name, ctx.account, &1)
    {:ok, %{session_id: sid}} = with_first(ctx, name, start)
    {sid, brief}
  end

  # As Delegates does (F-152): the first row due is marked by stream for the start, which writes
  # it right after its hold, and the start's answer is told. The mark waits for a row still in
  # flight to settle, as Delegates' next cue would.
  defp with_first(ctx, name, call) do
    deadline = System.os_time(:millisecond) + 60_000

    {:ok, first} =
      await(
        fn ->
          cue(ctx)
          Mailbox.launch(mailbox(ctx), name, deadline, via: :stream)
        end,
        # `{:ok, :none}` while no row is due yet is not the mark.
        &match?(%{id: _}, &1)
      )

    launch = SessionsSetup.headless(ctx, :on_message)
    answer = call.(Keyword.put(launch, :first, Map.take(first, [:uuid, :text])))
    {:ok, _} = Mailbox.launched(mailbox(ctx), first.id, answer)
    answer
  end

  # Resumes `name` once Sessions has settled its killed process's row, as Delegates does.
  defp resume(ctx, name, sid) do
    {:ok, _} =
      await(
        fn ->
          Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
          Sessions.viewer_argv(ctx.sessions, name)
          row = Sessions.Table.get(ctx.table, "test", name)
          if row.status == "stopped", do: {:ok, row}, else: row
        end,
        scaled(10_000)
      )

    {:ok, _} = with_first(ctx, name, &Sessions.resume(ctx.sessions, name, ctx.account, sid, &1))
  end

  defp signal(sig, pid), do: {_, 0} = System.cmd(program!(:kill), ["-" <> sig, pid])

  # Until the stand-in has taken these lines and the turn they started has ended: its result is
  # read, so every followed session is idle.
  defp until_taken(ctx, taken) do
    idle? = fn ->
      {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
      Enum.all?(rows, & &1.idle)
    end

    {:ok, _} =
      await(
        fn ->
          cue(ctx)
          HeadlessStandIn.taken(ctx.dir) == taken && idle?.() && {:ok, 1}
        end,
        scaled(10_000)
      )
  end

  # Reads Stream, then cues Mailbox as the embedding app's wiring would; a call after the cast
  # answers once it is handled.
  defp cue(ctx) do
    {:ok, _} = Stream.read(ctx.stream)
    cued(mailbox(ctx), %{topic: "stream:test", ids: []})
  end

  defp until(ctx, id, ready?) do
    check = fn row -> if ready?.(row), do: {:ok, row}, else: row end

    await(
      fn ->
        cue(ctx)
        check.(Table.get(ctx.mtable, id))
      end,
      scaled(10_000)
    )
  end

  # Cues as `cue/1` does, so a row due goes in while the test waits on the fold.
  defp fold(ctx, sid) do
    cue(ctx)
    {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
    Enum.find(rows, &(&1.session == sid))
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
