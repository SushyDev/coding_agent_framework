defmodule CodingAgentFramework.MailboxHeldTest do
  @moduledoc """
  A held mailbox is never silent (F-503b, `Stall.tla`'s ShowHeld and NoSilentExpiry): `held/2`
  names, for each addressee whose rows wait, what holds them and since when, and each message
  held past `held_bound:` tells its sender why, once, long before the deliver bound. Over a real
  `Sessions` and `Stream`, real dtach and tmux in this test's own directory, and the headless
  stand-in for Claude Code.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Grants, HeadlessStandIn, Mailbox, Sessions, SessionsSetup, Stream}
  alias CodingAgentFramework.Mailbox.Table

  @held 1_000

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    {:ok, seat} = Agent.start_link(fn -> true end)

    mopts = [
      db: db,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      sessions_db: db,
      host: "test",
      deliver_bound: 600_000,
      held_bound: @held,
      delegate: fn _name -> %{seated: Agent.get(seat, & &1)} end
    ]

    {:ok, mtable} = Table.open(db)
    spec = Supervisor.child_spec({Mailbox, mopts}, id: make_ref(), restart: :temporary)
    {:ok, mtable: mtable, mailbox: start_supervised!(spec), seat: seat}
  end

  # Fact 2 and 7 of 8 Dec: a delegate showed idle for 50 minutes with a message waiting, and
  # its sender heard only at the deliver bound; a limit held it and nothing said whose.
  test "a held message names its cause and age, and tells its sender why once", ctx do
    # No agent row yet: the cause says so, and its sender hears it past the held bound.
    assert {:ok, {:queued, early}} = Mailbox.message(ctx.mailbox, "main", "d1", "first")

    assert {:ok, %{"d1" => %{why: "no agent row of it yet", id: ^early, from: "main"}}} =
             Mailbox.held(ctx.mailbox)

    {:ok, [told]} = held_notices_until(ctx, "main", 1)
    assert %{from_agent: "framework", kind: "notice", wake: 2} = told
    assert told.text =~ ~r/\Aheld: message #{early} to d1 has waited \d+ s: no agent row of it/

    # Started, the first rows go in: nothing is held.
    {_sid, _brief} = started(ctx, "d1")
    {:ok, _} = until(ctx, early, &(&1.status == "delivered"))
    assert {:ok, held} = Mailbox.held(ctx.mailbox)
    refute Map.has_key?(held, "d1")

    # The seat not held.
    Agent.update(ctx.seat, fn _ -> false end)
    assert {:ok, {:queued, unseated}} = Mailbox.message(ctx.mailbox, "main", "d1", "go on")
    {:ok, _} = cue(ctx)

    assert {:ok, %{"d1" => %{why: "its seat is not held: " <> _, id: ^unseated}}} =
             Mailbox.held(ctx.mailbox)

    {:ok, [_, told]} = held_notices_until(ctx, "main", 2)
    assert told.text =~ "message #{unseated} to d1"

    # The session's own usage limit, then the account's mark: each names whose, and the reset.
    # The seat comes back only once the limit holds the row: a pass between the two, such as
    # the held bound's, would otherwise deliver it (F-592).
    until = System.os_time(:second) + 3600
    iso = until |> DateTime.from_unix!() |> DateTime.to_iso8601()
    limit = %{"until" => until, "window" => "five_hour", "step" => "idle"}
    {:ok, _} = Sessions.put_limit(ctx.sessions, "d1", limit)
    Agent.update(ctx.seat, fn _ -> true end)
    {:ok, _} = cue(ctx)
    assert {:ok, %{"d1" => %{why: why}}} = Mailbox.held(ctx.mailbox)
    assert why == "its session's usage limit until #{iso}"

    mark = Map.merge(limit, %{"account" => true, "read_on" => "work"})
    {:ok, _} = Sessions.put_limit(ctx.sessions, "d1", mark, from: "idle")
    {:ok, _} = cue(ctx)
    assert {:ok, %{"d1" => %{why: why, since: since}}} = Mailbox.held(ctx.mailbox)
    assert why == "account work's usage limit until #{iso}"
    assert since == Table.get(ctx.mtable, unseated).created_at

    # Each message is told once, however many passes read it held.
    for _ <- 1..3, do: cue(ctx)
    assert length(held_notices(ctx, "main")) == 2
    assert HeadlessStandIn.taken(ctx.dir) |> length() == 2
  end

  # `Delivery.tla`'s WithdrawnStays (F-1099): the seat comes back, and the withdrawn row starts no
  # turn of the headless session, and rides with no later one.
  test "a message withdrawn while the seat is not held never goes in", ctx do
    started(ctx, "d1")
    Agent.update(ctx.seat, fn _ -> false end)
    {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "Taken back.")
    {:ok, _} = cue(ctx)
    assert {:ok, %{text: "Taken back."}} = Mailbox.withdraw_message(ctx.mailbox, "main", id)
    assert {:ok, held} = Mailbox.held(ctx.mailbox)
    refute Map.has_key?(held, "d1")

    Agent.update(ctx.seat, fn _ -> true end)
    {:ok, _} = cue(ctx)
    {:ok, {:queued, next}} = Mailbox.message(ctx.mailbox, "main", "d1", "Kept.")
    {:ok, _} = until(ctx, next, &(&1.status == "delivered"))
    # The brief's turn and the kept message's, and no third.
    assert [_, kept] = HeadlessStandIn.taken(ctx.dir)
    assert inspect(kept) =~ "Kept."
    refute inspect(kept) =~ "Taken back."
    assert %{status: "withdrawn", via: nil} = Table.get(ctx.mtable, id)
  end

  # A reply or a notice is no message its sender waits on: only `msg` rows are told.
  test "a held notice is not itself told as held", ctx do
    assert {:ok, _} = Mailbox.notify(ctx.mailbox, "d1", "a notice", key: "n1", mode: :next_turn)
    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "a message")
    {:ok, [told]} = held_notices_until(ctx, "main", 1)
    assert told.text =~ "message #{id} to d1"
    for _ <- 1..3, do: cue(ctx)
    assert held_notices(ctx, "framework") == []
    assert length(held_notices(ctx, "main")) == 1
  end

  # A quiet row waits for a carrier by design (F-488): it holds nothing, and its sender, who
  # asked for no wake, is never told it waits.
  test "a quiet message holds nothing and is never told as held", ctx do
    assert {:ok, {:queued, quiet}} =
             Mailbox.message(ctx.mailbox, "main", "d1", "still running", wake: false)

    {:ok, _} = cue(ctx)
    assert {:ok, held} = Mailbox.held(ctx.mailbox)
    refute Map.has_key?(held, "d1")

    # A waking message stored after it is held, and told: by then the quiet one is past the
    # held bound too, and still no notice names it.
    assert {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "a message")
    assert {:ok, %{"d1" => %{id: ^id}}} = Mailbox.held(ctx.mailbox)
    {:ok, [told]} = held_notices_until(ctx, "main", 1)
    assert told.text =~ "message #{id} to d1"
    for _ <- 1..3, do: cue(ctx)
    assert [_] = held_notices(ctx, "main")
    assert Table.get(ctx.mtable, quiet).status == "queued"
  end

  # The framework's notices to `to` that a message of its is held, oldest first.
  defp held_notices(ctx, to) do
    Enum.filter(all(ctx), fn row ->
      row.kind == "notice" and row.to_agent == to and
        String.starts_with?(row.reply_to || "", "key:held:")
    end)
  end

  defp held_notices_until(ctx, to, n) do
    await(
      fn ->
        cue(ctx)
        notices = held_notices(ctx, to)
        if length(notices) == n, do: {:ok, notices}, else: notices
      end,
      scaled(10_000)
    )
  end

  defp all(ctx), do: Enum.map(1..50, &Table.get(ctx.mtable, &1)) |> Enum.reject(&is_nil/1)

  # A delegate's session, started as Delegates starts one, its brief stored first and marked by
  # stream for the start (F-152).
  defp started(ctx, name) do
    brief = Stream.uuid()
    {:ok, {:queued, _}} = Mailbox.brief(ctx.mailbox, "main", name, "Review it.", brief)
    deadline = System.os_time(:millisecond) + 60_000

    {:ok, first} =
      await(
        fn ->
          cue(ctx)
          Mailbox.launch(ctx.mailbox, name, deadline, via: :stream)
        end,
        &match?(%{id: _}, &1)
      )

    launch = SessionsSetup.headless(ctx, :on_message)
    launch = Keyword.put(launch, :first, Map.take(first, [:uuid, :text]))
    {:ok, %{session_id: sid}} = answer = Sessions.start(ctx.sessions, name, ctx.account, launch)
    {:ok, _} = Mailbox.launched(ctx.mailbox, first.id, answer)
    {sid, brief}
  end

  defp cue(ctx) do
    {:ok, _} = Stream.read(ctx.stream)
    Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})
    await(fn -> if state_of(ctx.mailbox).pass == nil, do: {:ok, 1} end, scaled(10_000))
  end

  defp until(ctx, id, ready?) do
    await(
      fn ->
        cue(ctx)
        row = Table.get(ctx.mtable, id)
        if ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(30_000)
    )
  end
end
