defmodule CodingAgentFramework.TrackerLoadTest do
  @moduledoc """
  The first reads beside the `Tracker` (F-866, `TrackerCue.tla`). The source here is a table in
  an `Agent`; its read of every row takes the rows, says so to the test, and waits at a gate until
  the test lets it answer, fails it or kills its loader. So each test writes, cues and calls
  while a load is known to run on rows it already took.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [state_of: 1, await: 1, scaled: 1]
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.Tracker

  @subject_load 200

  defmodule Gated do
    @moduledoc false
    @behaviour CodingAgentFramework.Tracker.Source

    @impl true
    def open(opts), do: if(opts[:closed], do: {:refused, :closed}, else: {:ok, opts})

    @impl true
    def describe(opts), do: %{topic: opts[:topic], scope: {"h", "s"}, kind: opts[:kind]}

    @impl true
    def read(opts, ids) do
      %{rows: rows, gated: gated} = Agent.get(opts[:table], & &1)

      if ids == :all and gated, do: gate(opts, rows), else: answer(rows, ids)
    end

    defp gate(opts, rows) do
      send(opts[:test], {:reading, opts[:topic], self()})

      receive do
        :go -> answer(rows, :all)
        :fail -> raise "database is busy"
      end
    end

    defp answer(nil, _ids), do: :unread
    defp answer(rows, :all), do: {:ok, %{read_at: 1, rows: Map.values(rows)}}

    defp answer(rows, ids),
      do: {:ok, %{read_at: 1, rows: Enum.flat_map(ids, &List.wrap(rows[&1]))}}
  end

  defp row(id, status),
    do: %{
      id: id,
      host: "h",
      name: "d#{id}",
      kind: "main",
      parent: nil,
      project: "app",
      account: "a",
      session_id: nil,
      status: status
    }

  defp table(rows, gated \\ true) do
    rows = rows && Map.new(rows, &{&1.id, &1})
    start_supervised!({Agent, fn -> %{rows: rows, gated: gated} end}, id: make_ref())
  end

  defp write(table, row), do: Agent.update(table, &put_in(&1, [:rows, row.id], row))

  # One source per `{topic, kind, opts}`; every cue the `Tracker` gives comes to the test.
  defp start(sources, opts \\ []) do
    me = self()

    sources =
      for {topic, kind, more} <- sources do
        {Gated, [topic: topic, kind: kind, test: me] ++ more}
      end

    opts = [sources: sources, notify: &send(me, {:notify, &1}), timer: false] ++ opts
    start_supervised!({Tracker, opts})
  end

  defp reading(topic) do
    assert_receive {:reading, ^topic, loader}, scaled(5_000)
    loader
  end

  defp loaded(kind),
    do: assert_receive({:notify, %{topic: "tracker:loaded", part: ^kind}}, scaled(5_000))

  defp statuses(tracker) do
    {:ok, view} = Tracker.view(tracker, parts: [:agents])
    Map.new(view[{"h", "s"}].agents, &{&1.row.name, &1.row.status})
  end

  # The first change of a source's status, which the `Tracker` tells as it folds it.
  defp failed(topic),
    do: assert_receive({:notify, %{changed: [{^topic, :source}]}}, scaled(5_000))

  test "a call during the load is told so, and never answered as empty" do
    agents = table([row(1, "running")])
    leases = table([%{id: 1}], false)
    t = start([{"sessions:h", :agents, table: agents}, {"scheduler:h", :leases, table: leases}])
    loader = reading("sessions:h")

    why = {:unknown, {:loading, ["sessions:h"]}}
    assert Tracker.agents(t) == why
    assert Tracker.tool_calls(t, "d1") == why
    assert Tracker.view(t, parts: Tracker.Tree.kinds()) == why
    assert Tracker.view(t) == {:unknown, {:loading, ["scheduler:h", "sessions:h"]}}
    assert {:ok, [{"scheduler:h", :unread}, {"sessions:h", :unread}]} = Tracker.behind(t, 1_000)
    refute_received {:notify, _}

    send(loader, :go)
    loaded(:agents)
    assert {:ok, %{agents: [%{name: "d1"}]}} = Tracker.agents(t)
    loaded(:leases)
    assert {:ok, %{{"h", "s"} => %{leases: [_]}}} = Tracker.view(t)
    # Once per kind.
    refute_received {:notify, %{topic: "tracker:loaded"}}
  end

  test "a view of rows waits on the agents and the named topic, whatever its parts (F-886)" do
    agents = table([%{row(1, "running") | session_id: "s1"}])
    streams = table([%{id: 7, session: "s1"}])
    leases = table([%{id: 1}], false)

    t =
      start([
        {"sessions:h", :agents, table: agents},
        {"stream:h", :stream, table: streams},
        {"scheduler:h", :leases, table: leases}
      ])

    loader = reading("sessions:h")
    ask = &Tracker.view(t, rows: &1, parts: [:leases])
    all = ["scheduler:h", "sessions:h", "stream:h"]
    assert ask.([{"stream:h", 7}]) == {:unknown, {:loading, all}}
    assert ask.([{"scheduler:h", 1}]) == {:unknown, {:loading, all -- ["stream:h"]}}
    assert ask.([{"x:h", 1}]) == {:refused, {:unknown_topics, ["x:h"]}}

    send(loader, :go)
    loaded(:agents)

    # The streams' load fails: the row is not missing, its source is unread.
    capture_log(fn ->
      send(reading("stream:h"), :fail)
      await(fn -> if state_of(t).load == nil, do: {:ok, :ended} end)
      assert ask.([{"stream:h", 7}]) == {:unknown, {:unread, ["stream:h"]}}
      send(reading("stream:h"), :go)
      loaded(:stream)
      loaded(:leases)
    end)

    assert {:ok, %{missing: [{"stream:h", 8}], joined: joined}} =
             ask.([{"stream:h", 7}, {"stream:h", 8}])

    assert joined == %{{"stream:h", 7} => [{"sessions:h", 1}]}
  end

  test "a write cued during the load is in the view once the load is done" do
    agents = table([row(1, "starting")])
    t = start([{"sessions:h", :agents, table: agents}])
    loader = reading("sessions:h")

    # The loader took its rows before these writes.
    write(agents, row(1, "running"))
    write(agents, row(2, "starting"))
    Tracker.cue(t, %{topic: "sessions:h", ids: [1]})
    Tracker.cue(t, %{topic: "sessions:h", ids: [2]})
    Tracker.read_mark(t, %{topic: "sessions:h", read_at: System.os_time(:millisecond)})
    assert Tracker.agents(t) == {:unknown, {:loading, ["sessions:h"]}}

    send(loader, :go)
    loaded(:agents)
    assert statuses(t) == %{"d1" => "running", "d2" => "starting"}
    assert {:ok, []} = Tracker.behind(t, 600_000)
    assert {:ok, %{owing: []}} = Tracker.agents(t)
  end

  test "a loader that dies fails what it left, and the next call starts one, the culprit last" do
    [a, b] = [table([row(1, "running")]), table([])]
    # Given last, the agents are read first.
    t = start([{"stream:h", :stream, table: b}, {"sessions:h", :agents, table: a}])

    log =
      capture_log(fn ->
        Process.exit(reading("sessions:h"), :kill)
        failed("sessions:h")
        # It has not loaded again by itself: the first call names both, and starts the next one.
        both = ["sessions:h", "stream:h"]
        assert Tracker.agents(t) == {:unknown, {:unread, both}}
        loader = reading("stream:h")
        assert Tracker.agents(t) == {:unknown, {:loading, both}}
        send(loader, :go)
        loaded(:stream)
        send(reading("sessions:h"), :go)
        loaded(:agents)
      end)

    assert log =~ "tracker: a read of sessions:h failed, every row owed"
    assert statuses(t) == %{"d1" => "running"}
  end

  test "a load that fails is read again on the source's next cue" do
    agents = table([row(1, "running")])
    t = start([{"sessions:h", :agents, table: agents}])

    capture_log(fn ->
      send(reading("sessions:h"), :fail)
      failed("sessions:h")
      refute_received {:notify, %{topic: "tracker:loaded"}}
      # The outcome comes before the loader's exit, and one loader runs at most.
      await(fn -> if state_of(t).load == nil, do: {:ok, :ended} end)
      Tracker.cue(t, %{topic: "sessions:h", ids: [1]})
      send(reading("sessions:h"), :go)
    end)

    loaded(:agents)
    assert statuses(t) == %{"d1" => "running"}
  end

  test "a read past load_timeout ends its loader, and its source is read last in the next" do
    [a, b] = [table([row(1, "running")]), table([])]
    sources = [{"sessions:h", :agents, table: a}, {"stream:h", :stream, table: b}]
    t = start(sources, load_timeout: @subject_load)

    capture_log(fn ->
      reading("sessions:h")
      failed("sessions:h")
      assert {:unknown, {:unread, [_, _]}} = Tracker.view(t)
      send(reading("stream:h"), :go)
      loaded(:stream)
      send(reading("sessions:h"), :go)
      loaded(:agents)
    end)
  end

  test "a source with no table and one that cannot open hold back no answer and no cue" do
    [none, some] = [table(nil, false), table([row(1, "running")], false)]

    t =
      start([
        {"stream:h", :stream, table: none},
        {"registry:h", :sessions, table: none, closed: true},
        {"sessions:h", :agents, table: some}
      ])

    for kind <- [:agents, :stream, :sessions], do: loaded(kind)
    assert {:ok, %{agents: [%{name: "d1"}]}} = Tracker.agents(t)
    {:ok, view} = Tracker.view(t)
    assert %{status: :unread, problem: nil} = view[{"h", "s"}].sources["stream:h"]

    assert %{status: :unread, problem: {:refused, :closed}} =
             view[{"h", "s"}].sources["registry:h"]
  end

  test "the loader ends with its Tracker" do
    t = start([{"sessions:h", :agents, table: table([])}])
    ref = Process.monitor(reading("sessions:h"))
    GenServer.stop(t)
    assert_receive {:DOWN, ^ref, :process, _, _}, scaled(5_000)
  end
end
