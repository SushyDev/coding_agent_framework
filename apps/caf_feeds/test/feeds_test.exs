defmodule CodingAgentFramework.FeedsTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Delegates, Feeds, Sessions, TestHost}
  alias Exqlite.Sqlite3

  doctest Feeds

  setup ctx do
    path = Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")
    {:ok, agents} = Sessions.Table.open(path)
    {:ok, delegates} = Delegates.Table.open(path)
    names = :"feeds_test_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: names})
    opts = [path: path, host: "h", registry: {names, Feeds.key(:agents)}]
    feed = start_supervised!({Feeds, opts ++ Map.get(ctx, :feed, [])})
    %{path: path, agents: agents, delegates: delegates, names: names, feed: feed}
  end

  defp agent(ctx, name, project),
    do:
      Sessions.Table.starting(ctx.agents, %{
        host: "h",
        name: name,
        socket: name,
        role: "delegate",
        project: project
      })

  defp delegate(ctx, name) do
    start = %{
      host: "h",
      name: name,
      branch: "unit/x",
      model: "opus",
      brief_uuid: "b",
      deadline: 1
    }

    Delegates.Table.starting(ctx.delegates, start)
  end

  # A write's cue, as `Cues` hands it on.
  defp wake(ctx), do: Feeds.reads().cue.(ctx.feed, %{topic: "sessions:h", ids: []})

  defp keys(list), do: Enum.map(list, &elem(&1, 0))

  # A busy store for the feed's reads. In WAL a reader waits on no writer: only a connection
  # in exclusive locking mode keeps it out, and it takes that mode only while no other
  # connection holds the file open, so the setup's two are closed first.
  defp exclusive(ctx) do
    :ok = Sqlite3.close(ctx.agents)
    :ok = Sqlite3.close(ctx.delegates)
    {:ok, lock} = Sqlite3.open(ctx.path)
    :ok = Sqlite3.execute(lock, "PRAGMA locking_mode = EXCLUSIVE")
    :ok = Sqlite3.execute(lock, "BEGIN EXCLUSIVE")
    lock
  end

  test "a snapshot is the scope's rows at the feed's version, and each write sends its net change",
       ctx do
    agent(ctx, "app-one", "app")
    agent(ctx, "web-one", "web")

    assert {:ok, %{ref: ref, feed: feed, epoch: epoch, version: 2, rows: rows}} =
             Feeds.subscribe(ctx.names, :agents, {:project, "app"}, self())

    assert feed == ctx.feed
    assert keys(rows) == [{:agent, "app-one"}]

    id = delegate(ctx, "app-one")
    agent(ctx, "web-two", "web")
    wake(ctx)

    assert_receive {:caf_feed, ^ref, {:changes, batch}}
    assert %{epoch: ^epoch, prev: 2, version: 4, deletes: []} = batch
    assert keys(batch.upserts) == [{:delegate, id}]
  end

  test "a project change leaves the old scope and enters the new, for the agent and its delegate",
       ctx do
    row = agent(ctx, "app-one", "app")
    id = delegate(ctx, "app-one")
    {:ok, %{ref: app}} = Feeds.subscribe(ctx.names, :agents, {:project, "app"}, self())
    {:ok, %{ref: web, rows: []}} = Feeds.subscribe(ctx.names, :agents, {:project, "web"}, self())

    :ok = Sessions.Table.update(ctx.agents, row, project: "web")
    wake(ctx)

    assert_receive {:caf_feed, ^app,
                    {:changes, %{prev: 2, version: 3, upserts: [], deletes: gone}}}

    assert gone == [{{:agent, "app-one"}, 3, :left_scope}, {{:delegate, id}, 3, :left_scope}]
    assert_receive {:caf_feed, ^web, {:changes, %{prev: 2, version: 3, upserts: came}}}
    assert keys(came) == [{:agent, "app-one"}, {:delegate, id}]
  end

  # Item 1 of F-755d: a new start writes its delegate row before its agent row changes.
  test "a used name's new start shows under the old project until its agent row comes", ctx do
    agent(ctx, "app-one", "app")
    old = delegate(ctx, "app-one")
    {:ok, %{ref: app}} = Feeds.subscribe(ctx.names, :agents, {:project, "app"}, self())
    {:ok, %{ref: web}} = Feeds.subscribe(ctx.names, :agents, {:project, "web"}, self())

    new = delegate(ctx, "app-one")
    wake(ctx)
    assert_receive {:caf_feed, ^app, {:changes, %{upserts: ups, deletes: dels}}}
    assert keys(ups) == [{:delegate, new}]
    assert keys(dels) == [{:delegate, old}]

    agent(ctx, "app-one", "web")
    wake(ctx)
    assert_receive {:caf_feed, ^app, {:changes, %{upserts: [], deletes: dels}}}
    assert keys(dels) == [{:agent, "app-one"}, {:delegate, new}]
    assert_receive {:caf_feed, ^web, {:changes, %{upserts: ups}}}
    assert keys(ups) == [{:agent, "app-one"}, {:delegate, new}]
  end

  test "another process's subscription to a scope is refused; the same process's replaces it",
       ctx do
    {:ok, %{ref: first}} = Feeds.subscribe(ctx.names, :agents, :all, self())
    other = spawn_link(fn -> receive(do: (:end -> :ok)) end)

    assert Feeds.subscribe(ctx.names, :agents, :all, other) == {:refused, {:subscribed, first}}
    assert {:ok, %{ref: second}} = Feeds.subscribe(ctx.names, :agents, :all, self())

    agent(ctx, "app-one", "app")
    wake(ctx)
    assert_receive {:caf_feed, ^second, {:changes, _}}
    _ = TestHost.state_of(ctx.feed)
    refute_received {:caf_feed, ^first, _}
    send(other, :end)
  end

  test "a kind, a scope or a feed it does not know is refused or unknown", ctx do
    assert Feeds.subscribe(ctx.names, :turns, :all, self()) == {:refused, {:unknown_kind, :turns}}

    assert Feeds.subscribe(ctx.names, :agents, {:project, 1}, self()) ==
             {:refused, {:bad_scope, {:project, 1}}}

    assert Feeds.subscribe(:no_such_registry, :agents, :all, self()) ==
             {:unknown, {:no_answer, :no_registry}}
  end

  @tag feed: [bound: 0]
  test "a subscriber over the mailbox bound gets one behind :too_slow and nothing more", ctx do
    {:ok, %{ref: ref, epoch: epoch}} = Feeds.subscribe(ctx.names, :agents, :all, self())
    send(self(), :unread)

    agent(ctx, "app-one", "app")
    wake(ctx)
    assert_receive {:caf_feed, ^ref, {:behind, %{epoch: ^epoch, reason: :too_slow}}}

    agent(ctx, "app-two", "app")
    wake(ctx)
    _ = TestHost.state_of(ctx.feed)
    refute_received {:caf_feed, ^ref, _}
  end

  test "a busy read says behind :store_busy once, and the next read's batch ends it", ctx do
    {:ok, %{ref: ref, version: version}} = Feeds.subscribe(ctx.names, :agents, :all, self())

    lock = exclusive(ctx)
    wake(ctx)
    wake(ctx)
    assert_receive {:caf_feed, ^ref, {:behind, %{reason: :store_busy}}}
    assert Feeds.subscribe(ctx.names, :agents, :all, self()) == {:unknown, :store_busy}
    :ok = Sqlite3.close(lock)

    assert_receive {:caf_feed, ^ref, {:changes, %{prev: ^version, upserts: [], deletes: []}}},
                   TestHost.scaled(10_000)

    _ = TestHost.state_of(ctx.feed)
    refute_received {:caf_feed, ^ref, {:behind, _}}
  end

  test "a refused subscribe after an unread write keeps its read: the write is sent once", ctx do
    {:ok, %{ref: ref}} = Feeds.subscribe(ctx.names, :agents, :all, self())
    other = spawn_link(fn -> receive(do: (:end -> :ok)) end)

    agent(ctx, "app-one", "app")
    assert {:refused, {:subscribed, ^ref}} = Feeds.subscribe(ctx.names, :agents, :all, other)
    wake(ctx)
    _ = TestHost.state_of(ctx.feed)

    assert_received {:caf_feed, ^ref, {:changes, %{prev: 0, version: 1, upserts: [_]}}}
    refute_received {:caf_feed, ^ref, _}
    send(other, :end)
  end

  # A wait longer than the test, so the one timer cannot fire while the test reads it.
  @tag feed: [busy_wait: 600_000]
  test "a store busy at a subscribe gives one behind :store_busy and one timer", ctx do
    {:ok, %{ref: ref}} = Feeds.subscribe(ctx.names, :agents, :all, self())

    lock = exclusive(ctx)

    assert Feeds.subscribe(ctx.names, :agents, {:project, "app"}, self()) ==
             {:unknown, :store_busy}

    %{busy: true, timer: timer} = TestHost.state_of(ctx.feed)
    assert is_reference(timer)

    wake(ctx)
    assert %{busy: true, timer: ^timer} = TestHost.state_of(ctx.feed)
    assert_received {:caf_feed, ^ref, {:behind, %{reason: :store_busy}}}
    refute_received {:caf_feed, ^ref, _}
    :ok = Sqlite3.close(lock)
  end

  # F-860 (`CueMerge.tla`): the wakes queued behind one are that one read, and it sends the row
  # written before the last of them. A call trace on the feed counts its reads. The trace session
  # is this test's own: a VM-wide trace also reports the functions another test traces meanwhile.
  test "a thousand queued wakes are one read, which sends the last wake's row", ctx do
    {:ok, %{ref: ref}} = Feeds.subscribe(ctx.names, :agents, :all, self())
    feed = ctx.feed
    session = :trace.session_create(:feed_reads, self(), [])
    1 = :trace.function(session, {Feeds, :read, 1}, true, [:local])
    1 = :trace.process(session, feed, true, [:call])

    :ok = :sys.suspend(feed)
    for _ <- 1..999, do: wake(ctx)
    agent(ctx, "app-one", "app")
    wake(ctx)
    :ok = :sys.resume(feed)

    assert_receive {:caf_feed, ^ref, {:changes, batch}}, TestHost.scaled(5_000)
    assert keys(batch.upserts) == [{:agent, "app-one"}]
    _ = TestHost.state_of(feed)
    traced = :trace.delivered(session, feed)
    assert_receive {:trace_delivered, ^feed, ^traced}, TestHost.scaled(5_000)
    :trace.session_destroy(session)
    assert_received {:trace, ^feed, :call, {Feeds, :read, _}}
    refute_received {:trace, ^feed, :call, _}
  end
end
