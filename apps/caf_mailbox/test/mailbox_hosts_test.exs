defmodule CodingAgentFramework.MailboxHostsTest do
  @moduledoc """
  A message to an agent on another host (F-929, `HostMail.tla`): the mark, the order that carries
  it, and what the row and the sender get for each word of the link. Then its answer (F-931,
  `HostReply.tla`): the turn that names it, or what the sender is told when none came. The orders and the facts are
  written by `Sessions.Hosts` in the instance's own store, as a link does. The test plays the host.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [scaled: 1]
  @subject_deliver_bound 500
  @subject_held_bound 300
  alias CodingAgentFramework.{Grants, Mailbox, SessionsSetup, Store}
  alias CodingAgentFramework.Link.Wire
  alias CodingAgentFramework.Mailbox.{Table, Transport}
  alias CodingAgentFramework.Sessions.{Facts, Hosts}

  doctest Transport.Host

  setup {SessionsSetup, :sessions}

  setup ctx do
    db = Path.join(ctx.dir, "caf.db")
    {:ok, hosts} = Hosts.open(db)
    {:ok, table} = Table.open(db)
    {:ok, world} = Agent.start_link(fn -> %{home: {:host, "box", 1}, link: :up} end)
    ctx = Map.merge(ctx, %{db: db, hosts: hosts, table: table, world: world})
    runs(ctx, "s:1:1")
    Map.put(ctx, :mailbox, start(ctx))
  end

  defp start(ctx, more \\ []) do
    test = self()

    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"},
      %{name: "d2", project: "app", parent: "main"}
    ]

    opts = [
      db: ctx.db,
      sessions_db: ctx.db,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      host: "test",
      notify: &send(test, {:cue, &1}),
      hosts: %{home: &home(ctx, &1), order: &order(ctx, test, &1, &2)}
    ]

    opts = Keyword.merge(opts, more)
    start_supervised!(Supervisor.child_spec({Mailbox, opts}, id: :mailbox, restart: :temporary))
  end

  test "nothing is stored for an agent on a host that the mail does not reach yet", ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main", on_host: "box"}
    ]

    :ok = stop_supervised(:mailbox)
    hosts = %{home: fn _ -> :here end, order: &order(ctx, self(), &1, &2)}
    refused = {:refused, {:on_host, "box"}}

    for more <- [[hosts: nil], [hosts: hosts]] do
      mailbox = start(ctx, [grants: Grants.new(fn -> tree end)] ++ more)
      assert Mailbox.message(mailbox, "main", "d1", "hello") == refused
      assert Mailbox.notify(mailbox, "d1", "a late end", mode: :next_turn) == refused
      assert Mailbox.message(mailbox, "main", "d2", "x") == {:refused, {:unknown_agent, "d2"}}
      {:ok, db} = Store.open(ctx.db, "")
      assert Store.query(db, "SELECT count(*) FROM messages", []) == [[0]]
      # What the agent writes to its parent is as ever.
      assert {:ok, {:queued, id}} = Mailbox.message(mailbox, "d1", "main", "done")
      Store.query(db, "DELETE FROM messages WHERE id = ?1", [id])
      :ok = stop_supervised(:mailbox)
    end

    mailbox = start(ctx, grants: Grants.new(fn -> tree end))
    assert {:ok, {:queued, _}} = Mailbox.message(mailbox, "main", "d1", "hello")
    assert_receive {:asked, _order, {:ok, _}}, scaled(5_000)
  end

  # `d1` runs on the other host, `main` and `d2` here.
  defp home(ctx, "d1"), do: world(ctx).home
  defp home(_ctx, _name), do: :here

  defp world(ctx), do: Agent.get(ctx.world, & &1)
  defp set(ctx, more), do: Agent.update(ctx.world, &Map.merge(&1, more))

  # The link: up; `:down`, which writes nothing; `:removed`, which refuses; or `:mute`, which writes and gives no answer.
  defp order(ctx, test, host, order) do
    link = world(ctx).link

    answer =
      case link do
        :down -> {:unknown, :timeout}
        :removed -> {:refused, :removed}
        _ -> written(ctx, host, order)
      end

    send(test, {:asked, order, answer})
    if link == :mute, do: {:unknown, :timeout}, else: answer
  end

  defp written(ctx, host, order) do
    {:ok, db} = Hosts.open(ctx.db)

    Store.transaction(db, fn ->
      stored = Hosts.orders(db, host, [order])
      # As `Link.write/2` measures each order in its commit.
      for o <- stored, {:refused, _} = no <- [Wire.fits(1, o)], do: throw(no)
      {:ok, stored}
    end)
  catch
    :throw, refused -> refused
  end

  # The next call that the link wrote, as the order it stores.
  defp ordered(state \\ :ok) do
    assert_receive {:asked, asked, {^state, stored}}, scaled(10_000)
    if state == :ok, do: Map.merge(asked, %{stored: hd(stored)}), else: asked
  end

  defp uuids(order), do: [order.body["uuid"] | Enum.map(order.rides, &elem(&1, 0))]

  defp fact(ctx, kind, body, more \\ []) do
    fact = %{n: 1, agent: "d1", kind: kind, fence: 1, body: body, order: nil}
    {:ok, [], [cue]} = Hosts.apply_fact(ctx.hosts, "test", "box", Map.merge(fact, Map.new(more)))
    if ctx[:mailbox], do: Mailbox.cue(ctx.mailbox, cue)
  end

  defp said(ctx, order, word, reason \\ nil),
    do: fact(ctx, word, %{"reason" => reason}, order: Map.put(order.stored, :n, 1))

  # A refusal's reason as the node's fact has it.
  defp refusal(order, reason),
    do: Facts.outcome(Map.put(order, :n, 1), :refused, reason).body["reason"]

  # A run of the agent under `fence`, as its start and its node's fact leave it.
  defp runs(ctx, run, fence \\ 1) do
    start = %{agent: "d1", kind: "start", fence: fence, body: %{}}
    Store.transaction(ctx.hosts, fn -> Hosts.orders(ctx.hosts, "box", [start]) end)
    fact(ctx, "agent", %{"status" => "running", "run" => run}, fence: fence)
  end

  defp send_to(ctx, text, opts \\ []) do
    {:ok, queued} = Mailbox.message(ctx.mailbox, "main", "d1", text, opts)
    Table.get(ctx.table, elem(queued, 1))
  end

  # The row once `is?` holds of it. Each write of the mail is announced.
  defp until(ctx, id, is?) do
    row = Table.get(ctx.table, id)

    if is?.(row) do
      row
    else
      assert_receive {:cue, %{topic: "mailbox"}}, scaled(10_000), "still #{inspect(row)}"
      until(ctx, id, is?)
    end
  end

  defp becomes(ctx, m, status), do: until(ctx, m.id, &(&1.status == status))

  # Returns once a whole pass ran after this call. A pass takes the agents in turn, so it had read
  # `d1`'s rows when it wrote that nothing reaches `d2`.
  defp passed(ctx) do
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d2", "a pass")
    until(ctx, id, &(&1.attempt == "no_delivery"))
  end

  defp notices(ctx) do
    for %{from_agent: "framework", to_agent: "main"} = m <- Table.rows(ctx.table), do: m.text
  end

  defp noticed(ctx, count), do: counted(ctx, count, &notices/1)

  defp counted(ctx, count, read) do
    case read.(ctx) do
      rows when length(rows) >= count ->
        rows

      rows ->
        assert_receive {:cue, %{topic: "mailbox"}}, scaled(10_000), "only #{inspect(rows)}"
        counted(ctx, count, read)
    end
  end

  # A turn of the agent's that ended, with the messages its node names.
  defp turn(ctx, n, messages, more \\ []) do
    {body, more} = Keyword.pop(more, :body, %{})
    told = %{"turn" => n, "id" => "t#{n}", "messages" => messages, "report" => "r#{n}"}
    told = Map.merge(told, %{"is_error" => false, "offset" => n})
    fact(ctx, "turn", Map.merge(told, body), more)
  end

  defp replies(ctx) do
    for %{kind: "reply", from_agent: "d1", to_agent: "main"} = m <- Table.rows(ctx.table),
        do: {m.reply_to, m.text}
  end

  defp replied(ctx, count), do: counted(ctx, count, &replies/1)

  # A message that its host said went in.
  defp went_in(ctx, text, opts \\ []) do
    m = send_to(ctx, text, opts)
    said(ctx, ordered(), "done")
    becomes(ctx, m, "delivered")
  end

  defp give_up(ctx) do
    Hosts.fence(ctx.hosts, "box", "d1", 2)
    Mailbox.cue(ctx.mailbox, %{topic: "host_agents:box", ids: ["d1"]})
  end

  # The mail logs each streak of skipped ticks, in its own process: the test gets `:skipped` then.
  defp skips(ctx) do
    config = %{test: self(), mailbox: ctx.mailbox}
    :ok = :logger.add_handler(ctx.test, __MODULE__, %{config: config})
    on_exit(fn -> :logger.remove_handler(ctx.test) end)
  end

  @doc false
  # The handler of `:logger` for the tests of a busy store.
  def log(%{level: :warning, meta: %{pid: pid}}, %{config: %{mailbox: pid, test: test}}),
    do: send(test, :skipped)

  def log(_event, _config), do: :ok

  defp cursor(ctx), do: Table.cursor(ctx.table, "host_turns")
  defp last_turn(ctx), do: List.last(Hosts.turns_after(ctx.hosts, 0, 1_000)).id

  test "a message goes as an order and is delivered once its host says so", ctx do
    opts = [key: "k", mode: :next_turn]
    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "Rebase.", opts)
    assert {:ok, {:queued, ^id}} = Mailbox.message(ctx.mailbox, "main", "d1", "Rebase.", opts)

    assert %{kind: "message", hand: 1, fence: 1, body: %{"uuid" => uuid, "text" => text}} =
             order = ordered()

    assert text == "From main (message): Rebase."
    refute Map.has_key?(order.stored, :hand) or Map.has_key?(order.stored, :rides)

    assert %{status: "sending", via: "host", host: "box", fence: 1, hand: 1, mode: "next_turn"} =
             row = Table.get(ctx.table, id)

    assert row.uuid == uuid
    assert {:ok, [%{via: "host", sent_at: nil}]} = Mailbox.pending(ctx.mailbox, "d1")

    said(ctx, order, "done")
    assert %{via: "host", delivered_at: at} = until(ctx, id, &(&1.status == "delivered"))
    assert is_integer(at)
    assert notices(ctx) == []
    refute_received {:asked, _, _}
  end

  # `HostLanes.tla`.
  describe "a message" do
    # A row with no other in its order. The reasons are as a node writes them: an older one can't
    # write such a line, a newer one could not write the file.
    for reason <- [:too_long, {:due_file, :enospc}] do
      @tag reason: reason
      test "too long for a line, on a host that can't give it: #{inspect(reason)}", ctx do
        quiet = send_to(ctx, "a ride", wake: false)
        # Its JSON is longer than a line takes, and leaves room for the ride.
        m = send_to(ctx, String.duplicate(~s("), 200_000), mode: :next_turn)
        first = ordered()
        assert uuids(first) == [m.uuid, quiet.uuid]
        behind = send_to(ctx, "behind", mode: :next_turn)
        said(ctx, first, "refused", refusal(first, ctx.reason))

        becomes(ctx, m, "undelivered")
        assert [text] = notices(ctx)
        assert text =~ "not delivered: message #{m.id} to d1 is longer than a line to it takes"
        assert text =~ "Send a shorter one."
        # The same run gets the others.
        assert uuids(ordered()) == [behind.uuid, quiet.uuid]
      end
    end

    test "too long only with the others in its order goes again alone, once", ctx do
      quiet = send_to(ctx, "a ride", wake: false)
      m = send_to(ctx, "short", mode: :next_turn)
      first = ordered()
      assert uuids(first) == [m.uuid, quiet.uuid]
      behind = send_to(ctx, "behind", mode: :next_turn)
      said(ctx, first, "refused", refusal(first, :too_long))

      assert %{hand: 2} = second = ordered()
      assert uuids(second) == [m.uuid]
      said(ctx, second, "done")
      becomes(ctx, m, "delivered")
      assert uuids(ordered()) == [behind.uuid, quiet.uuid]
      assert notices(ctx) == []
    end

    test "too long for the link, 1,048,576 bytes of JSON, is told before an order is stored",
         ctx do
      m = send_to(ctx, String.duplicate(~s("), 600_000), mode: :next_turn)
      becomes(ctx, m, "undelivered")
      assert [text] = notices(ctx)
      assert text =~ "bytes on the link to host box, which takes 1048576. Send a shorter one."
      assert Hosts.words(ctx.hosts, m.uuid) == []
      behind = send_to(ctx, "behind", mode: :next_turn)
      assert uuids(ordered()) == [behind.uuid]
    end

    test "too long for the link only with the others in its order goes again alone", ctx do
      quiet = send_to(ctx, String.duplicate("r", 60_000), wake: false)
      # Six bytes of JSON each: 1,020,000, which the link takes, but not with the ride.
      m = send_to(ctx, String.duplicate(<<1>>, 170_000), mode: :next_turn)
      assert_receive {:asked, asked, {:refused, {:too_large, _, _}}}, scaled(10_000)
      assert uuids(asked) == [m.uuid, quiet.uuid]
      assert %{hand: 2} = second = ordered()
      assert uuids(second) == [m.uuid]
      said(ctx, second, "done")
      becomes(ctx, m, "delivered")
      assert notices(ctx) == []
    end
  end

  describe "a now message" do
    test "waits for no next_turn one, and goes after the now one before it", ctx do
      turn = send_to(ctx, "at the end", mode: :next_turn)
      assert %{kind: "message"} = at_end = ordered()
      one = send_to(ctx, "one")
      assert %{kind: "now", hand: 1} = first = ordered()
      assert uuids(first) == [one.uuid]

      two = send_to(ctx, "two")
      later = send_to(ctx, "later", mode: :next_turn)
      passed(ctx)
      refute_received {:asked, _, _}

      said(ctx, first, "done")
      assert %{kind: "now"} = second = ordered()
      assert uuids(second) == [two.uuid]
      assert %{status: "sending"} = Table.get(ctx.table, turn.id)
      said(ctx, at_end, "done")
      assert %{kind: "message"} = last = ordered()
      assert uuids(last) == [later.uuid]
    end

    test "has only now rows in its text, as many as a hook's answer takes", ctx do
      set(ctx, %{home: {:unknown, :store_busy}})
      turn = send_to(ctx, "at the end", mode: :next_turn)
      aside = send_to(ctx, "by the way", mode: :next_turn, wake: false)
      now = send_to(ctx, "one")
      quiet = send_to(ctx, "a ride", wake: false)
      long = send_to(ctx, String.duplicate("3", 9_990))
      set(ctx, %{home: {:host, "box", 1}})
      fact(ctx, "agent", %{"status" => "running", "run" => "s:1:1"})

      # One pass marks both, and each goes in a task of its own: either may be written first.
      orders = [ordered(), ordered()]

      assert [%{kind: "message"} = at_end, %{kind: "now"} = first] =
               Enum.sort_by(orders, & &1.kind)

      assert uuids(first) == [now.uuid, quiet.uuid]
      assert uuids(at_end) == [turn.uuid, aside.uuid]
      said(ctx, first, "done")
      assert uuids(ordered()) == [long.uuid]
    end

    test "that is quiet rides with a next_turn one and holds up no now one", ctx do
      quiet = send_to(ctx, "a ride", wake: false)
      turn = send_to(ctx, "at the end", mode: :next_turn)
      assert uuids(ordered()) == [turn.uuid, quiet.uuid]
      now = send_to(ctx, "one")
      assert %{kind: "now"} = order = ordered()
      assert uuids(order) == [now.uuid]
    end

    test "that an older host refuses goes to the same run at the turn's end, once", ctx do
      m = send_to(ctx, "one")
      quiet = send_to(ctx, "a ride", wake: false)
      assert %{kind: "now", hand: 1} = first = ordered()
      set(ctx, %{link: :down})
      # As a node from before the order writes it: `Orders.read/1` had no clause for the kind.
      asked = Map.put(first, :n, 1)
      %{body: %{"reason" => why}} = Facts.outcome(asked, :refused, {:unknown_kind, "now"})
      said(ctx, first, "refused", why)

      # The refusal is still the word in the table, and counts no more.
      assert %{kind: "message", hand: 2} = ordered(:unknown)
      passed(ctx)
      assert %{status: "sending", mode: "next_turn", hand: 2} = Table.get(ctx.table, m.id)

      set(ctx, %{link: :up})
      fact(ctx, "agent", %{"status" => "running", "run" => "s:1:1"})
      assert %{kind: "message", hand: 2} = second = ordered()
      assert uuids(second) == [m.uuid, quiet.uuid]
      said(ctx, second, "done")
      becomes(ctx, m, "delivered")
      passed(ctx)
      refute_received {:asked, _, {:ok, _}}
      assert notices(ctx) == []
    end

    test "whose hook had no known end is told as perhaps read and acted on", ctx do
      m = send_to(ctx, "one")
      said(ctx, ordered(), "unknown", "tool_call")
      becomes(ctx, m, "unknown")
      assert [text] = notices(ctx)
      assert text =~ "It may have been read, and d1 may have acted on it. It is not sent again."
      assert text =~ "If you send it again, it can arrive twice."
      passed(ctx)
      refute_received {:asked, _, _}
    end
  end

  test "refused messages go again in their order, only to another run, and none overtakes", ctx do
    set(ctx, %{home: {:unknown, :store_busy}})
    first = send_to(ctx, "one")
    middle = send_to(ctx, "two")
    # Too long to go with another one.
    last = send_to(ctx, String.duplicate("3", 270_000))
    set(ctx, %{home: {:host, "box", 1}})
    fact(ctx, "agent", %{"status" => "running", "run" => "s:1:1"})

    order = ordered()
    assert uuids(order) == [first.uuid, middle.uuid]

    assert order.body["text"] ==
             "From main (message): one\n\nFrom main (message): two\n\n[delivery #{middle.uuid}]"

    said(ctx, order, "refused", "no_process")
    becomes(ctx, first, "queued")
    assert %{again: 1, attempt: ~s(["refused","no_process"])} = becomes(ctx, middle, "queued")
    later = send_to(ctx, "four")

    # The same run takes none of them.
    passed(ctx)
    rows = for m <- [first, middle, last, later], do: Table.get(ctx.table, m.id)

    assert Enum.map(rows, &{&1.status, &1.hand}) ==
             for(hand <- [1, 1, 0, 0], do: {"queued", hand})

    assert {:ok, %{"d1" => %{why: "its last try was refused: " <> _}}} = Mailbox.held(ctx.mailbox)
    refute_received {:asked, _, _}

    # Until the new order is written, the table has the word of the hand before.
    set(ctx, %{link: :down})
    runs(ctx, "s:2:1")
    assert %{hand: 2} = ordered(:unknown)
    set(ctx, %{link: :up})
    fact(ctx, "agent", %{"status" => "running", "run" => "s:2:1"})
    again = ordered()
    assert %{hand: 2, rides: [{_, 2}]} = again
    assert uuids(again) == uuids(order)
    said(ctx, again, "done")

    third = ordered()
    assert uuids(third) == [last.uuid]
    said(ctx, third, "done")
    assert uuids(ordered()) == [later.uuid]
    assert notices(ctx) == []
  end

  # `HostMail.tla`'s Withdraws (F-1099): no act takes an order back from a host, so one that is
  # there is refused, also while nothing is heard of the host.
  test "a message is withdrawn once its host refused it, and not before", ctx do
    m = send_to(ctx, "Taken back.")
    order = ordered()
    back = fn -> Mailbox.withdraw_message(ctx.mailbox, "main", m.id) end
    assert back.() == {:refused, {:already_sent, "sending"}}

    said(ctx, order, "refused", "no_process")
    becomes(ctx, m, "queued")
    assert back.() == {:ok, %{id: m.id, to: "d1", text: "Taken back."}}

    # Another run takes what waits, without it.
    runs(ctx, "s:2:1")
    next = send_to(ctx, "Kept.")
    assert uuids(ordered()) == [next.uuid]
    assert back.() == {:ok, %{id: m.id, to: "d1", text: "Taken back."}}
    assert notices(ctx) == []
  end

  # The mail has not read the word yet: no cue came with it.
  test "a waiting message whose host says it went in is not withdrawn", ctx do
    m = send_to(ctx, "In after all.")
    said(ctx, ordered(), "refused", "no_process")
    becomes(ctx, m, "queued")
    passed(ctx)
    sql = "UPDATE host_messages SET word = 'late' WHERE message = ?1"
    Store.query(ctx.hosts, sql, [m.uuid])

    assert Mailbox.withdraw_message(ctx.mailbox, "main", m.id) ==
             {:refused, {:already_sent, "delivered"}}
  end

  test "a refused message whose agent ended is told as not delivered", ctx do
    m = send_to(ctx, "hi")
    said(ctx, ordered(), "refused", "ended")
    becomes(ctx, m, "queued")
    fact(ctx, "agent", %{"status" => "ended", "run" => "s:1:1", "reason" => "exit 0"})
    becomes(ctx, m, "ended")
    assert [text] = notices(ctx)
    assert text =~ "not delivered: message #{m.id} to d1: its session ended (exit 0)"
  end

  # An end that went out before the message came to the node.
  test "a person reads by their message's id that its agent ended without it", ctx do
    ctx = %{mailbox: mailbox} = with_person(ctx)
    %{id: id} = asks(ctx, "hi")
    said(ctx, ordered(), "refused", "ended")
    becomes(ctx, %{id: id}, "queued")
    assert Mailbox.reply(mailbox, id) == {:refused, :no_answer}
    fact(ctx, "agent", %{"status" => "ended", "run" => "s:1:1", "reason" => "exit 0"})
    becomes(ctx, %{id: id}, "ended")

    assert {:ok, %{kind: "notice", to: "operator", status: "kept", text: text}} =
             Mailbox.reply(mailbox, id)

    assert text =~ "not delivered: message #{id} to d1: its session ended (exit 0)"

    # One that was read after all waits for its reply.
    Table.update(ctx.table, id, status: "delivered")
    assert Mailbox.reply(mailbox, id) == {:refused, :no_answer}
  end

  test "a person reads by their message's id what became of it on the host, by what it is now",
       ctx do
    ctx = with_person(ctx)
    m = %{id: id, uuid: uuid} = asks(ctx, "one")
    order = ordered()
    assert Mailbox.reply(ctx.mailbox, id) == {:refused, :no_answer}
    said(ctx, order, "unknown", "power_lost")
    becomes(ctx, m, "unknown")
    assert told(ctx, id) =~ "not known whether message #{id} to d1 was read"

    fact(ctx, "late", %{"message" => uuid})
    becomes(ctx, m, "delivered")
    assert Mailbox.reply(ctx.mailbox, id) == {:refused, :no_answer}

    # Its run is over with no answer told.
    fact(ctx, "gone", %{"exited" => []})
    until(ctx, id, &(&1.owed == nil))
    assert told(ctx, id) =~ "no reply came to message #{id}: d1 read it"

    # A reply that comes after all is the answer.
    turn(ctx, 1, [uuid])
    assert_reply(ctx, id, "r1")
  end

  test "a person reads that the host did not give their message to its agent", ctx do
    ctx = with_person(ctx)
    m = asks(ctx, "one")
    order = ordered()
    said(ctx, order, "unknown", "no_replay")
    becomes(ctx, m, "unknown")
    said(ctx, order, "refused", "no_process")
    becomes(ctx, m, "undelivered")
    assert told(ctx, m.id) =~ "message #{m.id} to d1 was not read. Send it again"
  end

  test "a person reads for each of their messages that the deliver bound gave up on it", ctx do
    ctx = with_person(ctx, deliver_bound: @subject_deliver_bound)
    one = asks(ctx, "one")
    order = ordered()
    two = asks(ctx, "two")
    said(ctx, order, "refused", "a_reason_of_a_later_node")
    said(ctx, ordered(), "refused", "a_reason_of_a_later_node")

    for m <- [one, two] do
      becomes(ctx, m, "undelivered")
      assert told(ctx, m.id) == "undelivered after 0 s: message #{m.id} to d1"
    end
  end

  # No agent reads a person's mail: the app does, by the message's id.
  defp with_person(ctx, more \\ []) do
    :ok = stop_supervised(:mailbox)

    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    grants = Grants.new(fn -> tree end, operator: "operator")
    Map.put(ctx, :mailbox, start(ctx, [grants: grants] ++ more))
  end

  defp asks(ctx, text) do
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "operator", "d1", text)
    Table.get(ctx.table, id)
  end

  # A notice is stored a step before or after its row, so the pass is over once the mailbox answers.
  defp told(ctx, id) do
    assert {:ok, %{kind: "notice", to: "operator", status: "kept", text: text}} =
             Mailbox.reply(ctx.mailbox, id)

    text
  end

  defp assert_reply(ctx, id, text) do
    case Mailbox.reply(ctx.mailbox, id) do
      {:ok, %{kind: "reply"} = reply} ->
        assert %{from: "d1", text: ^text} = reply

      other ->
        assert_receive {:cue, %{topic: "mailbox"}}, scaled(10_000), "only #{inspect(other)}"
        assert_reply(ctx, id, text)
    end
  end

  test "a refusal of a run that lives on has the deliver bound", ctx do
    stop_supervised!(:mailbox)
    ctx = %{ctx | mailbox: start(ctx, deliver_bound: @subject_deliver_bound)}
    quiet = send_to(ctx, "by the way", wake: false)
    m = send_to(ctx, "hi")
    order = ordered()
    assert uuids(order) == [m.uuid, quiet.uuid]
    said(ctx, order, "refused", "a_reason_of_a_later_node")
    becomes(ctx, m, "undelivered")
    assert ["undelivered after 0 s: message " <> _] = noticed(ctx, 1)

    # The quiet one has no bound. It goes to no run that refused it, in no other text either.
    next = send_to(ctx, "next")
    assert uuids(ordered()) == [next.uuid]
    assert %{status: "queued", hand: 1} = Table.get(ctx.table, quiet.id)
    refute_received {:asked, _, _}
  end

  test "an outcome that is not known is told and never sent again, and what follows too", ctx do
    m = send_to(ctx, "one")
    first = ordered()
    # Sent once the first order is written, so it rides with the next one.
    quiet = send_to(ctx, "a ride", wake: false)
    assert uuids(first) == [m.uuid]
    said(ctx, first, "unknown", "power_lost")
    assert %{attempt: "power_lost"} = becomes(ctx, m, "unknown")
    assert [text] = notices(ctx)

    assert text =~
             "not known whether message #{m.id} to d1 was read: host box could not tell (pow"

    fact(ctx, "late", %{"message" => m.uuid})
    becomes(ctx, m, "delivered")
    assert [_, "message " <> late] = notices(ctx)
    assert late =~ "was read after all. If you sent it again, it was read twice."

    # The refusal after `unknown` is the other end of it.
    other = send_to(ctx, "two")
    second = ordered()
    assert uuids(second) == [other.uuid, quiet.uuid]
    said(ctx, second, "unknown", "no_replay")
    becomes(ctx, other, "unknown")
    becomes(ctx, quiet, "unknown")
    said(ctx, second, "refused", "no_process")
    becomes(ctx, other, "undelivered")
    becomes(ctx, quiet, "undelivered")
    out = Enum.filter(notices(ctx), &(&1 =~ "was not read. Send it again"))
    assert length(out) == 2
    passed(ctx)
    refute_received {:asked, _, _}
  end

  # `HostMail.tla`, rules 10 to 12.
  describe "a word on a settled row" do
    test "is found by its number, and at a start whatever number it has", ctx do
      {m, _} = unknown(ctx, "one")
      # The pass that wrote the row may still look at the word it wrote it for.
      passed(ctx)

      # As a build from before the numbers writes it, after a step back: the row's number is gone.
      Store.query(
        ctx.hosts,
        "INSERT OR REPLACE INTO host_messages (message, host, agent, word, at, hand) " <>
          "VALUES (?1, 'box', 'd1', 'late', 1, 1)",
        [m.uuid]
      )

      # A pass reads no word of a row that is settled, unless the word is new.
      passed(ctx)
      assert %{status: "unknown"} = Table.get(ctx.table, m.id)
      ctx = restarted(ctx)
      becomes(ctx, m, "delivered")
      assert [_unknown, late] = notices(ctx)
      assert late =~ "was read after all"

      # The highest number is gone too, and the next word is new all the same.
      {next, _} = unknown(ctx, "two")
      fact(ctx, "late", %{"message" => next.uuid})
      becomes(ctx, next, "delivered")
      ctx = restarted(ctx)
      passed(ctx)
      assert length(notices(ctx)) == 4
    end

    test "that is undelivered is told once, and so is one that came while the mail was down",
         ctx do
      {m, order} = unknown(ctx, "one")
      said(ctx, order, "refused", "no_process")
      becomes(ctx, m, "undelivered")
      fact(ctx, "late", %{"message" => m.uuid})
      becomes(ctx, m, "delivered")
      assert length(notices(ctx)) == 3

      {next, _} = unknown(ctx, "two")
      stop_supervised!(:mailbox)
      fact(%{ctx | mailbox: nil}, "late", %{"message" => next.uuid})
      ctx = %{ctx | mailbox: start(ctx)}
      becomes(ctx, next, "delivered")
      passed(ctx)
      assert length(notices(ctx)) == 5
    end

    test "comes behind more words than a pass takes, on messages that are not here", ctx do
      {m, _} = unknown(ctx, "one")
      away = %{ctx | mailbox: nil}
      for n <- 1..250, do: fact(away, "late", %{"message" => "other-#{n}"})
      fact(ctx, "late", %{"message" => m.uuid})
      becomes(ctx, m, "delivered")
    end

    test "is not passed while the store is busy", ctx do
      [{one, _}, {two, _}, {three, _}] = for text <- ~w(one two three), do: unknown(ctx, text)
      # The pass that made the third row unknown may still go on, and would read its next word.
      passed(ctx)

      Store.query(
        ctx.table,
        "CREATE TRIGGER cut BEFORE UPDATE ON messages WHEN NEW.id = #{two.id} " <>
          "BEGIN SELECT RAISE(ABORT, 'database is locked'); END",
        []
      )

      skips(ctx)
      away = %{ctx | mailbox: nil}
      for m <- [one, two], do: fact(away, "late", %{"message" => m.uuid})
      fact(ctx, "late", %{"message" => three.uuid})
      assert_receive :skipped, scaled(10_000)
      statuses = for m <- [one, two, three], do: Table.get(ctx.table, m.id).status
      assert statuses == ["delivered", "unknown", "unknown"]

      Store.query(ctx.table, "DROP TRIGGER cut", [])
      Mailbox.cue(ctx.mailbox, %{topic: "host_agents:box", ids: ["d1"]})
      for m <- [two, three], do: becomes(ctx, m, "delivered")
      assert length(notices(ctx)) == 6
    end

    test "that comes while a start looks at the rows is not lost", ctx do
      {first, _} = unknown(ctx, "one")
      {second, _} = unknown(ctx, "two")
      stop_supervised!(:mailbox)
      away = %{ctx | mailbox: nil}
      fact(away, "late", %{"message" => second.uuid})

      # The mail announces its write of the second row in its own process, so the word on the first
      # comes after the look at the first and before the end of the start.
      test = self()

      notify = fn cue ->
        if Table.get(ctx.table, second.id).status == "delivered" and Process.put(:once, 1) == nil,
          do: fact(away, "late", %{"message" => first.uuid})

        send(test, {:cue, cue})
      end

      ctx = %{ctx | mailbox: start(ctx, notify: notify)}
      becomes(ctx, second, "delivered")
      becomes(ctx, first, "delivered")
    end

    # A message whose host could not tell, with its order.
    defp unknown(ctx, text) do
      m = send_to(ctx, text)
      order = ordered()
      said(ctx, order, "unknown", "power_lost")
      {becomes(ctx, m, "unknown"), order}
    end

    defp restarted(ctx) do
      stop_supervised!(:mailbox)
      %{ctx | mailbox: start(ctx)}
    end
  end

  test "a give-up makes a written order unknown, and one never written due again", ctx do
    m = send_to(ctx, "one")
    ordered()
    Hosts.fence(ctx.hosts, "box", "d1", 2)
    set(ctx, %{home: {:host, "box", 2}, link: :down})
    runs(ctx, "s:2:2", 2)
    assert %{attempt: "given_up"} = becomes(ctx, m, "unknown")
    assert [text] = notices(ctx)
    assert text =~ "d1 was given up on box before it answered"

    other = send_to(ctx, "two")
    assert %{hand: 1, fence: 2} = ordered(:unknown)
    Hosts.fence(ctx.hosts, "box", "d1", 3)
    set(ctx, %{home: {:host, "box", 3}, link: :up})
    runs(ctx, "s:3:3", 3)
    assert %{hand: 2, fence: 3} = order = ordered()
    assert uuids(order) == [other.uuid]
    assert length(notices(ctx)) == 1
  end

  test "a call that got no answer is made again for the same hand, and written once", ctx do
    set(ctx, %{link: :down})
    m = send_to(ctx, "one")
    assert %{hand: 1} = ordered(:unknown)

    # An answer asks for no pass at once, or a link that is down would be called without end. A pass
    # that was asked for before it may still call.
    calls = for _ <- 1..5, do: receive(do: ({:asked, _, _} -> :called), after: (500 -> :quiet))
    assert :quiet in calls

    # A restart keeps nothing but the row.
    stop_supervised!(:mailbox)
    set(ctx, %{link: :mute})
    ctx = %{ctx | mailbox: start(ctx)}
    assert %{hand: 1} = order = ordered()
    assert uuids(order) == [m.uuid]
    assert %{hand: 1, status: "sending"} = until(ctx, m.id, &(&1.attempt == "timeout"))

    # The hand is in the table, so no pass asks again. If one did, the link would not write it.
    passed(ctx)
    asked = Map.drop(order, [:stored])
    assert {:refused, {:hand_taken, _, 1}} = written(ctx, "box", asked)
    said(ctx, order, "done")
    becomes(ctx, m, "delivered")
    refute_received {:asked, _, _}
  end

  test "with its host not known, a row stays due with no mark", ctx do
    set(ctx, %{home: {:unknown, :store_busy}})
    m = send_to(ctx, "one")
    passed(ctx)

    assert {:ok, %{"d1" => %{why: "its host is not known: store_busy"}}} =
             Mailbox.held(ctx.mailbox)

    set(ctx, %{home: {:unknown, :starting}})
    assert {:ok, %{"d1" => %{why: why}}} = Mailbox.held(ctx.mailbox)
    assert why == "it has not started on its host yet"
    assert %{status: "queued", hand: 0, host: nil, attempt: nil} = Table.get(ctx.table, m.id)
    refute_received {:asked, _, _}
  end

  test "a host that does not answer is told once, and never as not sent", ctx do
    stop_supervised!(:mailbox)
    ctx = %{ctx | mailbox: start(ctx, held_bound: @subject_held_bound)}
    m = send_to(ctx, "one")
    ordered()
    assert [text] = noticed(ctx, 1)
    assert text =~ "message #{m.id} to d1 is on its way to host box, which has not answered for"
    assert text =~ "It may still be read, or be read already. If you send it again, it can arrive"
    assert {:ok, %{"d1" => %{why: "message " <> why}}} = Mailbox.held(ctx.mailbox)
    assert why =~ "is on its way to host box"

    # The one behind it waits for it, and its sender hears that.
    behind = send_to(ctx, "two")
    assert [_, held] = noticed(ctx, 2)
    assert held =~ "held: message #{behind.id} to d1 has waited"
    assert held =~ "message #{m.id} is on its way to host box"
    assert [2, 2] = for(%{to_agent: "main"} = told <- Table.rows(ctx.table), do: told.wake)
    assert %{status: "sending"} = Table.get(ctx.table, m.id)
  end

  test "a message too long for the link is told, and what went with it goes alone", ctx do
    set(ctx, %{home: {:unknown, :store_busy}})
    long = send_to(ctx, "long")
    short = send_to(ctx, "short")
    stop_supervised!(:mailbox)
    set(ctx, %{home: {:host, "box", 1}})
    test = self()

    refuses = fn host, order ->
      if order.body["uuid"] == long.uuid,
        do: {:refused, {:too_large, 9, 8}},
        else: order(ctx, test, host, order)
    end

    hosts = %{home: &home(ctx, &1), order: refuses}
    ctx = %{ctx | mailbox: start(ctx, hosts: hosts)}
    becomes(ctx, long, "undelivered")
    assert [text] = notices(ctx)
    assert text =~ "message #{long.id} to d1 takes 9 bytes on the link to host box, which takes 8"
    # The pass timer's, or this cue's.
    fact(ctx, "agent", %{"status" => "running", "run" => "s:1:1"})
    assert uuids(ordered()) == [short.uuid]
  end

  # F-965, `Carried.tla`: the agent on the other host is the one that a report is for.
  describe "the row that carries a report" do
    # `Break_Carried_FreeUnknown`, `Break_Carried_NoRetake`.
    test "keeps it while unknown, leaves it due once refused, and has it again once read", ctx do
      m = send_to(ctx, "Built.")
      order = ordered()
      report = report(ctx, "Built.")
      assert %{status: "carried", replaced_by: said} = Table.get(ctx.table, report)
      assert said == m.id
      said(ctx, order, "unknown", "power_lost")
      becomes(ctx, m, "unknown")
      passed(ctx)
      assert %{status: "carried"} = Table.get(ctx.table, report)
      refute_received {:asked, _, _}

      # Nothing is marked for the agent now, so the report is still due when the late word comes.
      set(ctx, %{home: {:unknown, :store_busy}})
      said(ctx, order, "refused", "no_process")
      becomes(ctx, m, "undelivered")
      assert %{status: "queued"} = Table.get(ctx.table, report)
      fact(ctx, "late", %{"message" => m.uuid})
      becomes(ctx, m, "delivered")
      assert %{status: "carried", replaced_by: ^said} = Table.get(ctx.table, report)

      set(ctx, %{home: {:host, "box", 1}})
      passed(ctx)
      refute_received {:asked, _, _}
      assert {:ok, %{id: ^said, status: "delivered"}} = Mailbox.answer_to(ctx.mailbox, "b1")
    end

    test "was refused, and the report goes in its place", ctx do
      m = send_to(ctx, "Built.")
      order = ordered()
      report = report(ctx, "Built.")
      said(ctx, order, "unknown", "no_replay")
      becomes(ctx, m, "unknown")
      said(ctx, order, "refused", "no_process")
      next = ordered()
      assert uuids(next) == [Table.get(ctx.table, report).uuid]
      said(ctx, next, "done")
      becomes(ctx, %{id: report}, "delivered")
    end

    test "is too long for the link, and so is the report: each is refused once", ctx do
      set(ctx, %{home: {:unknown, :store_busy}})
      m = send_to(ctx, "Built.")
      report = report(ctx, "Built.")
      stop_supervised!(:mailbox)
      set(ctx, %{home: {:host, "box", 1}})
      test = self()

      refuses = fn _host, order ->
        send(test, {:refused, order.body["uuid"]})
        {:refused, {:too_large, 9, 8}}
      end

      ctx = %{ctx | mailbox: start(ctx, hosts: %{home: &home(ctx, &1), order: refuses})}
      becomes(ctx, m, "undelivered")
      fact(ctx, "agent", %{"status" => "running", "run" => "s:1:1"})
      becomes(ctx, %{id: report}, "undelivered")
      passed(ctx)

      for id <- [m.id, report] do
        assert %{attempt: ~s(["refused",["too_large",9,8]]), uuid: uuid} =
                 Table.get(ctx.table, id)

        assert_received {:refused, ^uuid}
      end

      refute_received {:refused, _}
      assert [_] = notices(ctx)
    end

    test "ends with its agent, and the report too", ctx do
      set(ctx, %{home: {:unknown, :store_busy}})
      m = send_to(ctx, "Built.")
      report = report(ctx, "Built.")
      # The end is stored before a pass can read where the agent lives, so no order goes.
      fact(ctx, "agent", %{"status" => "ended", "run" => "s:1:1", "reason" => "exit 0"})
      set(ctx, %{home: {:host, "box", 1}})
      passed(ctx)
      becomes(ctx, m, "ended")
      becomes(ctx, %{id: report}, "ended")
      assert [_] = notices(ctx)
    end

    defp report(ctx, text) do
      {:ok, {:queued, id}} =
        Mailbox.report(ctx.mailbox, "main", "d1", "b1", {:reply, text, %{}})

      id
    end
  end

  test "nothing goes past a brief, which goes with its start's order", ctx do
    brief = %{from: "main", to: "d1", text: "Build it.", uuid: "b1", kind: "brief"}
    brief = Table.store(ctx.table, brief)
    m = send_to(ctx, "one")
    passed(ctx)
    for id <- [brief, m.id], do: assert(%{status: "queued", hand: 0} = Table.get(ctx.table, id))
    refute_received {:asked, _, _}
  end

  describe "the answer" do
    test "is the turn that names the message, for each one in its text but a quiet one", ctx do
      set(ctx, %{home: {:unknown, :store_busy}})
      one = send_to(ctx, "one")
      quiet = send_to(ctx, "by the way", wake: false)
      two = send_to(ctx, "two")
      set(ctx, %{home: {:host, "box", 1}})
      fact(ctx, "agent", %{"status" => "running", "run" => "s:1:1"})
      order = ordered()
      assert Enum.sort(uuids(order)) == Enum.sort([one.uuid, quiet.uuid, two.uuid])
      said(ctx, order, "done")
      rows = for m <- [one, quiet, two], do: becomes(ctx, m, "delivered")
      assert for(m <- rows, do: m.owed) == [1, nil, 1]

      turn(ctx, 1, [order.body["uuid"]], body: %{"subtype" => "success"})
      assert Enum.sort(replied(ctx, 2)) == Enum.sort([{one.uuid, "r1"}, {two.uuid, "r1"}])
      assert %{subtype: "success", head: nil} = Table.answer(ctx.table, one.uuid)
      assert Table.owed_rows(ctx.table) == []

      # Its run's end says nothing more of it.
      fact(ctx, "gone", %{"exited" => []})
      assert length(replies(ctx)) == 2
      passed(ctx)
      assert notices(ctx) == []
    end

    test "goes once to one agent, when the turn is the delegate's report too", ctx do
      m = went_in(ctx, "go on")
      turn(ctx, 1, [m.uuid])
      assert replied(ctx, 1) == [{m.uuid, "r1"}]
      answer = Table.answer(ctx.table, m.uuid)
      result = %{host_turn: last_turn(ctx), turn: [m.uuid]}
      report = &Mailbox.report(ctx.mailbox, "d1", "main", &1, {:reply, &2, &3}, since: 0)
      {:ok, {:queued, _}} = report.("brief", "r1", result)
      assert %{status: "carried", replaced_by: id} = Table.answer(ctx.table, "brief")
      assert id == answer.id
      # One that says more is given whole.
      {:ok, {:queued, _}} = report.("brief-2", "r1\n\nStill open: mix test.", result)
      assert %{status: "queued"} = Table.answer(ctx.table, "brief-2")
    end

    test "is carried by the report that came first, and by that of no other turn", ctx do
      # `Mailbox` reads no turn before the report of it is stored.
      [one, two] = for text <- ["one", "two"], do: went_in(ctx, text)
      result = %{host_turn: 1, turn: [one.uuid]}
      text = "r1\n\nStill open when this was told: mix test."

      {:ok, {:queued, id}} =
        Mailbox.report(ctx.mailbox, "d1", "main", "brief", {:reply, text, result})

      turn(ctx, 1, [one.uuid])
      turn(ctx, 2, [two.uuid], body: %{"report" => "r1"})
      assert length(replied(ctx, 3)) == 3
      assert last_turn(ctx) == 2
      assert %{status: "carried", replaced_by: ^id} = Table.answer(ctx.table, one.uuid)
      assert %{status: "queued"} = Table.answer(ctx.table, two.uuid)
    end

    test "is not held up by a turn that answers nothing here", ctx do
      quiet = send_to(ctx, "by the way", wake: false)

      # From the framework, and with no brief there is nobody who it answers. The quiet one rides.
      row = %{from: "framework", to: "d1", text: "Go on.", uuid: "f1", kind: "msg"}
      Table.store(ctx.table, row)
      fact(ctx, "agent", %{"status" => "running", "run" => "s:1:1"})
      order = ordered()
      assert uuids(order) == ["f1", quiet.uuid]
      said(ctx, order, "done")
      becomes(ctx, quiet, "delivered")
      m = went_in(ctx, "one")

      for {messages, n} <- Enum.with_index([[], ["no such"], [quiet.uuid], ["f1"], [m.uuid]], 1),
          do: turn(ctx, n, messages)

      assert replied(ctx, 1) == [{m.uuid, "r5"}]
      assert cursor(ctx) == last_turn(ctx)
      assert notices(ctx) == []
    end

    test "delivers a message whose word was unknown", ctx do
      m = send_to(ctx, "one")
      said(ctx, ordered(), "unknown", "power_lost")
      becomes(ctx, m, "unknown")
      turn(ctx, 1, [m.uuid])
      assert replied(ctx, 1) == [{m.uuid, "r1"}]
      assert %{owed: nil} = becomes(ctx, m, "delivered")
      assert [_unknown, late] = noticed(ctx, 2)
      assert late =~ "was read after all"
    end

    test "of a run that was given up says so, and puts aside no report of the next one", ctx do
      m = went_in(ctx, "one")
      give_up(ctx)
      assert [text] = noticed(ctx, 1)
      assert text =~ "no reply came to message #{m.id}: d1 read it, and was given up on host box"

      set(ctx, %{home: {:host, "box", 2}})
      runs(ctx, "s:2:2", 2)
      report = {:reply, "Green.", %{}}
      {:ok, _} = Mailbox.report(ctx.mailbox, "d1", "main", "new-run", report, head: "9f3c2a1b")
      turn(ctx, 1, [m.uuid])

      assert [{"new-run", "Green."}, {uuid, old}] = replied(ctx, 2)
      assert uuid == m.uuid
      assert old == "[From a run of d1 that was given up on host box.]\n\nr1"
      assert %{status: "queued", replaced_by: nil} = Table.answer(ctx.table, "new-run")
      assert %{status: "queued", head: nil} = Table.answer(ctx.table, m.uuid)
    end

    test "of a turn that lost its login is what that turn said", ctx do
      m = went_in(ctx, "one more")

      body = %{
        "error" => "authentication_failed",
        "is_error" => true,
        "report" => "Not logged in"
      }

      turn(ctx, 1, [m.uuid], body: body)
      assert replied(ctx, 1) == [{m.uuid, "Not logged in"}]
    end

    test "that its node cut says how long the whole is", ctx do
      m = went_in(ctx, "one")
      turn(ctx, 1, [m.uuid], body: %{"cut" => true, "size" => 200_000})
      assert [{_, text}] = replied(ctx, 1)
      assert text == "r1\n\n[Cut here. The whole report has 200000 bytes, and is on host box.]"
    end

    test "and the cursor are one commit, which a busy store puts off", ctx do
      m = went_in(ctx, "one")

      Store.query(
        ctx.table,
        "CREATE TRIGGER cut BEFORE INSERT ON messages_cursor " <>
          "BEGIN SELECT RAISE(ABORT, 'database is locked'); END",
        []
      )

      skips(ctx)
      turn(ctx, 1, [m.uuid])
      assert_receive :skipped, scaled(10_000)
      assert {replies(ctx), cursor(ctx)} == {[], 0}
      assert [%{owed: 1}] = Table.owed_rows(ctx.table)

      stop_supervised!(:mailbox)
      Store.query(ctx.table, "DROP TRIGGER cut", [])
      ctx = %{ctx | mailbox: start(ctx)}
      assert replied(ctx, 1) == [{m.uuid, "r1"}]
      assert cursor(ctx) == last_turn(ctx)
    end

    test "is stored once, though its turn is read again after a restart", ctx do
      m = went_in(ctx, "one")
      turn(ctx, 1, [m.uuid])
      replied(ctx, 1)
      stop_supervised!(:mailbox)
      Table.cursor(ctx.table, "host_turns", 0)
      ctx = %{ctx | mailbox: start(ctx)}
      next = went_in(ctx, "two")
      turn(ctx, 2, [next.uuid])
      assert replied(ctx, 2) == [{m.uuid, "r1"}, {next.uuid, "r2"}]
    end

    test "comes behind more turns than a pass takes, and no notice goes before it", ctx do
      m = went_in(ctx, "one")
      stop_supervised!(:mailbox)
      away = %{ctx | mailbox: nil}
      for n <- 1..45, do: turn(away, n, [])
      turn(away, 46, [m.uuid])
      fact(away, "gone", %{"exited" => []})
      ctx = %{ctx | mailbox: start(ctx)}
      assert replied(ctx, 1) == [{m.uuid, "r46"}]
      passed(ctx)
      assert notices(ctx) == []
    end
  end

  describe "with no answer the sender is told" do
    test "that none will come, when the process ended in the middle of the turn", ctx do
      m = went_in(ctx, "one")
      # An owed row is read again at a start.
      stop_supervised!(:mailbox)
      fact(%{ctx | mailbox: nil}, "gone", %{"exited" => [m.uuid]})
      ctx = %{ctx | mailbox: start(ctx)}
      assert [text] = noticed(ctx, 1)
      assert text =~ "its process ended before it answered: no reply will come"
      assert %{kind: "notice"} = Table.answer(ctx.table, m.uuid)
      assert until(ctx, m.id, &(&1.owed == nil))
    end

    # What ends the wait, and what the sender reads.
    for {name, text} <- [
          gone: "its run on host box is over with no answer told",
          store_lost: "host box lost what it knew of that run",
          removed: "host box was removed, and may still run it",
          passed: "a person passed over what host box told of that run"
        ] do
      test "once, and a reply that comes later still lands: #{name}", ctx do
        m = went_in(ctx, "one")
        ends(ctx, unquote(name))
        Mailbox.cue(ctx.mailbox, %{topic: "host_agents:box", ids: ["d1"]})
        assert [text] = noticed(ctx, 1)
        assert text =~ "no reply came to message #{m.id}: d1 read it, and #{unquote(text)}. "
        assert text =~ "A reply that still comes is given to you."
        until(ctx, m.id, &(&1.owed == nil))

        turn(ctx, 1, [m.uuid])
        assert replied(ctx, 1) == [{m.uuid, "r1"}]
        passed(ctx)
        assert length(notices(ctx)) == 1
      end
    end

    defp ends(ctx, :gone), do: fact(ctx, "gone", %{"exited" => []})
    defp ends(ctx, :store_lost), do: Hosts.lost(ctx.hosts, "box", [])
    defp ends(ctx, :removed), do: Hosts.removed(ctx.hosts, "box", [])

    defp ends(ctx, :passed) do
      fact = %{n: 9, agent: "d1", kind: "turn", fence: 1, body: %{}, order: nil}
      {:ok, [], [_], _} = Hosts.passed(ctx.hosts, "box", fact)
    end
  end

  # What a start and a pass cost with many rows that are settled (F-972).
  @measured 10_000
  for {status, word} <- [{"undelivered", "refused"}, {"unknown", "unknown"}] do
    @tag :measure
    @tag timeout: 1_800_000
    test("a start and a pass with many #{status} rows", ctx,
      do: measured(ctx, unquote(status), unquote(word))
    )
  end

  defp measured(ctx, status, word) do
    # A start or a pass, to the end of the first whole pass after it.
    timed = fn work -> elem(:timer.tc(work, :millisecond), 0) end

    starts = fn ->
      for _ <- 1..5 do
        stop_supervised!(:mailbox)
        timed.(fn -> passed(%{ctx | mailbox: start(ctx)}) end)
      end
    end

    none = starts.()
    stop_supervised!(:mailbox)

    for n <- 1..@measured do
      row = %{from: "main", to: "d1", text: "m#{n}", uuid: "m#{n}", kind: "msg"}
      id = Table.store(ctx.table, Map.put(row, :status, status))
      Table.update(ctx.table, id, via: "host", host: "box", fence: 1, hand: 1)
      said = [message: "m#{n}", host: "box", agent: "d1", word: word, at: 1, hand: 1, n: n]
      Store.insert(ctx.hosts, "host_messages", said)
    end

    assert length(Table.host_rows(ctx.table)) == @measured
    start(ctx)
    many = starts.()
    stop_supervised!(:mailbox)
    ctx = %{ctx | mailbox: start(ctx)}
    passed(ctx)
    now = for _ <- 1..5, do: timed.(fn -> passed(ctx) end)

    # As before F-972: each pass looks at every row.
    before =
      for _ <- 1..5 do
        :sys.replace_state(ctx.mailbox, &%{&1 | host_word: nil}, scaled(60_000))
        timed.(fn -> passed(ctx) end)
      end

    %{load: load, cores: cores} = CodingAgentFramework.TestHost.read_load!()
    times = [start_with_none: none, start: many, pass: now, pass_that_reads_all: before]

    IO.puts(
      "F-972 measure at load #{load} on #{cores} cores, ms with #{@measured} #{status} rows: " <>
        inspect(times, charlists: :as_lists)
    )
  end

  # The mark was written and the order was not, since the host was removed between the two.
  test "a marked message that the link of a removed host refuses was not sent", ctx do
    set(ctx, %{link: :down})
    quiet = send_to(ctx, "two", wake: false)
    m = send_to(ctx, "one")
    assert %{rides: [_]} = ordered(:unknown)
    set(ctx, %{link: :removed, home: {:unknown, {:removed, "box"}}})
    Mailbox.cue(ctx.mailbox, %{topic: "host_agents:box", ids: ["d1"]})
    for %{id: id} <- [m, quiet], do: assert(%{status: "ended"} = becomes(ctx, %{id: id}, "ended"))
    passed(ctx)
    assert [text] = Enum.filter(notices(ctx), &(&1 =~ "message #{m.id} to d1"))
    assert text =~ "not sent: message #{m.id} to d1: host box was removed."
  end

  # What a build does that has no `host` transport, after a step back: `settle/2`'s last clause.
  test "a build that does not know `host` leaves the row as it is", ctx do
    m = send_to(ctx, "one")
    ordered()
    row = Table.get(ctx.table, m.id)
    now = %{fold: nil, now: System.os_time(:millisecond)}
    assert Transport.settle(row, now) == :keep
    assert Transport.settle(%{row | sent_at: nil}, now) == :again
  end
end
