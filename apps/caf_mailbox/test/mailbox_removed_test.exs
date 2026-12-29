defmodule CodingAgentFramework.MailboxRemovedTest do
  # A message to an agent whose host a person removed (`HostSeat.tla`, rule 9). Where the agent is comes
  # from `HostSeats.home/2`, and the orders go to a real link, whose host is never heard.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [scaled: 1]
  alias CodingAgentFramework.{Grants, HostSeats, Link, Mailbox, SessionsSetup, Store}
  alias CodingAgentFramework.HostSeats.Removals
  alias CodingAgentFramework.Mailbox.Table
  alias CodingAgentFramework.Sessions.Hosts

  setup {SessionsSetup, :sessions}

  setup ctx do
    path = Path.join(ctx.dir, "caf.db")
    {:ok, db} = HostSeats.open(path)
    {:ok, table} = Table.open(path)
    test = self()
    none = fn _, _ -> {:ok, [], []} end
    calls = [apply: none, lost: none, passed: none]
    given = [host: "box", path: path, commit: "c1"] ++ calls
    link = start_supervised!(%{id: Link, start: {Link, :start_link, [given]}})

    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    order = fn "box", order ->
      answer = Link.write(link, &Hosts.orders(&1, "box", [order]))
      send(test, {:ordered, answer})
      answer
    end

    opts = [
      db: path,
      sessions_db: path,
      grants: Grants.new(fn -> tree end, operator: "operator"),
      stream: ctx.stream,
      host: "test",
      notify: &send(test, {:cue, &1}),
      hosts: %{home: &HostSeats.home(db, &1), order: order}
    ]

    mailbox = start_supervised!({Mailbox, opts})
    Map.merge(ctx, %{db: db, table: table, link: link, mailbox: mailbox})
  end

  defp asked(ctx) do
    work = %{
      "account" => "work",
      "model" => "opus",
      "permission_mode" => "auto",
      "viewer" => [200, 50],
      "first" => %{"uuid" => "m-d1", "text" => "The brief."}
    }

    ask = %{project: "app", agent: "d1", branch: "fix/d1", host: "box", parent: "main"}
    ask = Map.merge(ask, %{base: String.duplicate("a", 40), work: work})
    opts = [cap: 9, taken: fn _, _ -> false end, holding: fn _, _ -> [] end]
    {:ok, row} = HostSeats.ask(ctx.db, ask, opts)
    row.id
  end

  defp ordered(ctx) do
    id = asked(ctx)
    at = %{cap: 9, node: "c1", commit: "c1"}
    {:ok, [_]} = Link.write(ctx.link, &HostSeats.order(&1, id, at))
  end

  defp runs(ctx) do
    ordered(ctx)
    body = %{"status" => "running", "run" => "s:1:1"}
    fact = %{n: 1, agent: "d1", kind: "agent", fence: 1, body: body, order: nil}
    apply_fact = fn -> HostSeats.apply_fact(ctx.db, "test", "box", fact) end
    {:ok, [], _} = Store.transaction(ctx.db, apply_fact)
  end

  defp remove(ctx) do
    {:ok, closes} = Removals.shown(ctx.db, ctx.link, "box")
    counts = Map.new(closes, fn {kind, items} -> {kind, length(items)} end)

    {:ok, _} =
      Removals.remove(ctx.link, "box", counts: counts, who: "sam", calls: fn _, _ -> [] end)

    # As the app's tree hands on the link's cue.
    Mailbox.cue(ctx.mailbox, %{topic: "host_agents:box", ids: ["d1"]})
  end

  defp send_to(ctx, text) do
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", text)
    id
  end

  defp becomes(ctx, id, status) do
    row = Table.get(ctx.table, id)

    if row.status == status do
      row
    else
      assert_receive {:cue, %{topic: "mailbox"}}, scaled(10_000), "still #{inspect(row)}"
      becomes(ctx, id, status)
    end
  end

  defp notices(ctx) do
    for %{from_agent: "framework", to_agent: "main"} = m <- Table.rows(ctx.table), do: m.text
  end

  defp not_sent(id),
    do:
      "not sent: message #{id} to d1: host box was removed. Start d1 again, then send the message again."

  test "one that waits for a start with no word from its host ends with the removal", ctx do
    ordered(ctx)
    assert HostSeats.home(ctx.db, "d1") == {:host, "box", 1}
    id = send_to(ctx, "one")
    remove(ctx)
    assert %{via: nil} = becomes(ctx, id, "ended")
    assert notices(ctx) == [not_sent(id)]
  end

  test "one that waits for a start that has no order yet ends with the removal", ctx do
    asked(ctx)
    assert HostSeats.home(ctx.db, "d1") == {:unknown, :starting}
    id = send_to(ctx, "one")
    remove(ctx)
    becomes(ctx, id, "ended")
    assert notices(ctx) == [not_sent(id)]
  end

  test "one that is sent after the removal is not sent, and each is told once", ctx do
    runs(ctx)
    remove(ctx)
    assert HostSeats.home(ctx.db, "d1") == {:unknown, {:removed, "box"}}
    one = send_to(ctx, "one")
    becomes(ctx, one, "ended")
    two = send_to(ctx, "two")
    becomes(ctx, two, "ended")
    assert notices(ctx) == [not_sent(one), not_sent(two)]
    assert Link.open_orders(ctx.link) == {:ok, []}
  end

  test "one that the link had is unknown, and is never told as not sent", ctx do
    runs(ctx)
    id = send_to(ctx, "one")
    assert_receive {:ordered, {:ok, _}}, scaled(10_000)
    assert %{status: "sending"} = Table.get(ctx.table, id)
    remove(ctx)
    becomes(ctx, id, "unknown")
    later = send_to(ctx, "two")
    becomes(ctx, later, "ended")
    assert [unknown, last] = notices(ctx)
    assert unknown =~ "not known whether message #{id} to d1 was read: host box was removed"
    assert last == not_sent(later)
  end

  test "a person reads by their message's id that it was not sent to a removed host", ctx do
    ordered(ctx)
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "operator", "d1", "one")
    remove(ctx)
    becomes(ctx, id, "ended")
    assert {:ok, %{kind: "notice", text: text}} = Mailbox.reply(ctx.mailbox, id)
    assert text == not_sent(id)
  end
end
