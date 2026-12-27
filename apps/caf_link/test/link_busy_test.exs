defmodule CodingAgentFramework.LinkBusyTest do
  # What a store that another connection holds does to the instance's side: never a crash.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair

  alias CodingAgentFramework.{Link, Store, TestHost}

  @busy {:refused, {:sqlite, :busy}}

  # The pair's Link, stopped, and the lock on its file held. The lock is taken first: the last
  # connection of a file takes it as it closes, and `hold/1` tries once.
  defp held(pair) do
    {:ok, held} = TestHost.await(fn -> Store.hold(pair.opts.link[:path]) end)
    :ok = stop_supervised!(:link)
    held
  end

  test "a lock taken between the open and the host's row leaves the Link closed, not half open" do
    pair = start()
    # The file has its tables, so the open itself needs no lock: only the row's transaction does.
    held = held(pair)
    pair = run(pair, :link)
    assert %{side: nil} = TestHost.state_of(pair.link)
    assert Link.write(pair.link, [row("start")]) == @busy
    assert Link.status(pair.link) == @busy
    assert Link.connect(pair.link, self()) == @busy
    assert %{side: nil, carrier: nil} = TestHost.state_of(pair.link)

    :ok = Store.let_go(held)
    assert {:ok, [1]} = Link.write(pair.link, [row("start")])
    assert read(pair, :link, "SELECT host, written FROM link_nodes") == [["mac", 1]]
    connect(pair) |> carry_all()
    assert_received {:node, {:took, 1}}
  end

  test "a lock taken before the open leaves it closed too, and the first request opens it" do
    path = Path.join(TestHost.test_dir(), "new.db")
    {:ok, held} = TestHost.await(fn -> Store.hold(path) end)
    given = [host: "mac", path: path, commit: "c1"]
    none = fn _, _ -> {:ok, [], []} end
    passed = fn _, _ -> {:ok, [], [], %{}} end
    given = given ++ [apply: none, lost: none, passed: passed]
    link = start_supervised!(%{id: :link, start: {Link, :start_link, [given]}})
    assert %{side: nil} = TestHost.state_of(link)
    :ok = Store.let_go(held)
    assert {:ok, %{state: :down, written: 0}} = Link.status(link)
  end

  test "one attempt answers all who wait for it, so a connect behind them gets its refusal" do
    pair = start()
    held = held(pair)
    %{link: link} = run(pair, :link)

    # The Link sleeps until all have asked. An attempt takes 2 s and a call 5 s: with one for each,
    # the last would time out.
    :ok = :sys.suspend(link)
    writes = for _ <- 1..5, do: Task.async(fn -> Link.write(link, [row("msg")]) end)
    asked(link, 5)
    connect = Task.async(fn -> Link.connect(link, self()) end)
    asked(link, 6)
    :ok = :sys.resume(link)

    assert Task.await_many(writes ++ [connect], TestHost.scaled(30_000)) ==
             List.duplicate(@busy, 6)

    :ok = Store.let_go(held)
  end

  test "a store that is no database ends the start" do
    path = Path.join(TestHost.test_dir(), "text.db")
    File.write!(path, String.duplicate("no database ", 100))
    Process.flag(:trap_exit, true)
    given = [host: "mac", path: path, commit: "c1", apply: nil, lost: nil, passed: nil]
    assert {:error, {:sqlite, reason}} = Link.start_link(given)
    assert is_binary(reason)
  end

  test "a running Link is cut, not ended, and the fact comes with the next connection" do
    pair = start() |> connect() |> carry_all()
    {:ok, [1]} = Link.Node.write(pair.node, [row("call")])
    {:ok, held} = TestHost.await(fn -> Store.hold(pair.opts.link[:path]) end)
    carry(pair)
    # The status comes behind the line, so the take has ended.
    assert state(pair, :link) == :down
    assert_received {:link, {:cut, :store_busy}}
    assert Link.write(pair.link, [row("msg")]) == @busy

    :ok = Store.let_go(held)
    connect(pair) |> carry_all()
    assert_received {:link, {:cue, {:called, 1}}}
    assert read(pair, :link, "SELECT n FROM seen") == [[1]]
  end

  # Waits until `n` calls are in the process's queue, each a message that is there or not.
  defp asked(pid, n) do
    TestHost.await(fn ->
      {:message_queue_len, now} = Process.info(pid, :message_queue_len)
      if now >= n, do: {:ok, now}, else: :not_yet
    end)
  end
end
