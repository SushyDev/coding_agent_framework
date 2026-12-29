defmodule CodingAgentFramework.LinkPair do
  @moduledoc """
  Both sides of a link in one test VM, with the test process as their carrier: it gets every line
  and says when, whether and how often each is brought over. So no test waits: a side has handled
  what it was sent, and said what it says, once it answers `status`.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1, stop_supervised!: 1]
  import CodingAgentFramework.TestLog, only: [capture_log: 1]

  alias CodingAgentFramework.{Link, Store, TestHost}

  @doc "Starts both sides, each on a store of its own. The test process gets their events."
  def start(opts \\ []) do
    dir = TestHost.test_dir()
    none = fn _, _ -> {:ok, [], []} end
    passed = fn _, _ -> {:ok, [], [], %{}} end
    given = [host: "mac", apply: &apply_fact/2, lost: none, passed: passed]

    %{
      opts: %{
        link: side(dir, :link) |> Keyword.merge(given) |> Keyword.merge(opts),
        node: side(dir, :node)
      }
    }
    |> run(:link)
    |> run(:node)
  end

  defp side(dir, name) do
    me = self()
    [path: Path.join(dir, "#{name}.db"), commit: "c1", notify: &send(me, {name, &1})]
  end

  @doc "Starts one side."
  def run(pair, name) do
    module = %{link: Link, node: Link.Node}[name]
    child = %{id: name, start: {module, :start_link, [pair.opts[name]]}, restart: :temporary}
    Map.put(pair, name, start_supervised!(child))
  end

  @doc "Ends one side and starts it again on its store."
  def restart(pair, name) do
    :ok = stop_supervised!(name)
    run(pair, name)
  end

  @doc "What is logged while `how` crashes the process `pid`."
  def crash(pid, how) do
    monitor = Process.monitor(pid)

    log =
      capture_log(fn ->
        how.()
        assert_receive {:DOWN, ^monitor, _, _, _}, TestHost.scaled(5_000)
      end)

    assert log =~ "GenServer #{inspect(pid)} terminating"
    log
  end

  @doc "A new connection. What the one before had on the wire is lost, and no other pair's lines."
  def connect(%{link: link, node: node} = pair) do
    flush(link, node)
    :ok = Link.connect(pair.link, self())
    :ok = Link.Node.connect(pair.node, self())
    pair
  end

  defp flush(link, node) do
    receive do
      {:link_out, from, _} when from in [link, node] -> flush(link, node)
    after
      0 -> :ok
    end
  end

  @doc "Brings the oldest line over, `times` times, and answers it; `nil` when none is there."
  def carry(%{link: link, node: node} = pair, times \\ 1) do
    idle(pair)

    receive do
      {:link_out, from, line} when from in [link, node] ->
        to = if from == link, do: node, else: link
        for _ <- 1..times//1, do: send(to, {:link_in, self(), line})
        line
    after
      0 -> nil
    end
  end

  @doc "Brings lines over until none is left."
  def carry_all(pair), do: if(carry(pair), do: carry_all(pair), else: pair)

  defp idle(pair), do: {state(pair, :link), state(pair, :node)}

  @doc "What a side's `status` says."
  def status(pair, :link), do: pair.link |> Link.status() |> elem(1)
  def status(pair, :node), do: pair.node |> Link.Node.status() |> elem(1)

  def state(pair, name), do: status(pair, name).state

  @doc "An order or a fact."
  def row(kind, more \\ []),
    do: Map.merge(%{agent: "a", kind: kind, fence: 1, body: %{}}, Map.new(more))

  @doc "The rows of a query on a side's file."
  def read(pair, name, sql) do
    {:ok, rows} = Store.snapshot(pair.opts[name][:path], fn db, _ -> Store.query(db, sql, []) end)
    rows
  end

  # Writes a row for each fact it applies, before it answers, and an order for each call.
  defp apply_fact(db, fact) do
    Store.query(db, "CREATE TABLE IF NOT EXISTS seen (n INTEGER, about INTEGER)", [])
    Store.insert(db, "seen", n: fact.n, about: fact.order && fact.order.n)

    case fact.kind do
      "call" -> {:ok, [row("reply")], [{:called, fact.n}]}
      "raises" -> raise ArgumentError, "the text of a message"
      "alien" -> {:refused, :unknown_kind}
      "odd" -> :ok
      "nests" -> Store.transaction(db, fn -> {:ok, [], []} end)
      _ -> {:ok, [], []}
    end
  end
end
