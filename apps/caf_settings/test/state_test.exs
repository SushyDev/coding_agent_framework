defmodule CodingAgentFramework.SettingsStateTest do
  # F-895: the state an app shows is the stored answers, joined to the launch and the declarations.
  use ExUnit.Case, async: true
  doctest CodingAgentFramework.Settings.State

  import CodingAgentFramework.TestHost, only: [test_dir: 0]

  alias CodingAgentFramework.Accounts.Declared
  alias CodingAgentFramework.Sessions
  alias CodingAgentFramework.Settings.{State, Table}

  @window "autoCompactWindow"
  @agent %{account: "work", started_at: 10, kind: "main"}

  defp declared(rev, at, settings, by_kind),
    do: %{rev: rev, declared_at: at, settings: settings, by_kind: by_kind, by: "op"}

  defp row(answers, more \\ %{}),
    do: Map.merge(%{answers: answers, rev: 4, started_at: 10, judged_at: 99}, more)

  defp record(values), do: {:ok, %{values: values, own: [], covers: :all}}

  @history [
    %{rev: 4, declared_at: 400, settings: %{"autoCompactWindow" => 5}, by_kind: %{}, by: "op"},
    %{rev: 3, declared_at: 300, settings: %{"autoCompactWindow" => 5}, by_kind: %{}, by: "op"},
    %{rev: 2, declared_at: 200, settings: %{"autoCompactWindow" => 7}, by_kind: %{}, by: "op"},
    %{rev: 1, declared_at: 100, settings: %{"autoCompactWindow" => 5}, by_kind: %{}, by: "op"}
  ]

  test "an old key says what runs, what is declared, and since when without a break" do
    waits = row([{:waits_for_start, [{@window, :not_recorded}]}])
    state = State.agent(@agent, record(%{@window => 7}), waits, @history)
    assert %{state: :old, judged_at: 99, account: "work", started_at: 10} = state
    old = %{key: @window, runs: {:value, 7}, declared: {:value, 5}, why: :not_recorded}
    assert state.old == [Map.put(old, :since, 300)]

    # Not in its launch file, and one key declared no more.
    assert [%{runs: :unset}] = State.agent(@agent, record(%{}), waits, @history).old
    gone = row([{:waits_for_start, [{"theme", :not_declared}]}])
    state = State.agent(@agent, record(%{"theme" => "dark"}), gone, @history)
    assert [%{runs: {:value, "dark"}, declared: :unset, since: 100}] = state.old
  end

  test "the kind's own settings are what is declared for an agent of that kind" do
    history = [declared(4, 400, %{@window => 5}, %{"delegate" => %{@window => 9}}) | tl(@history)]
    waits = row([{:waits_for_start, [{@window, :not_recorded}]}])

    for {kind, value, since} <- [{"main", 5, 300}, {"delegate", 9, 400}] do
      state = State.agent(%{@agent | kind: kind}, record(%{}), waits, history)
      assert [%{declared: {:value, ^value}, since: ^since}] = state.old
    end
  end

  test "one word: old, then unknown, then overridden, then current" do
    applied = {:applied, [@window], {:post, 7, 450}}
    over = {:overridden, [{"theme", "/w/s.json", :project}]}
    unknown = {:unknown, :no_read_back}
    waits = {:waits_for_start, [{@window, :not_recorded}]}
    word = &State.agent(@agent, record(%{}), row(&1), @history).state

    assert word.([applied, waits, over, unknown]) == :old
    assert word.([applied, over, unknown]) == :unknown
    assert word.([applied, over]) == :overridden
    assert word.([applied]) == :current
    assert word.([]) == :current

    state = State.agent(@agent, record(%{}), row([applied, over, unknown]), @history)
    assert state.applied == [%{key: @window, value: 5, at: 450, by: 7}]
    assert state.overridden == [%{key: "theme", path: "/w/s.json", by: :project}]
    assert state.unknown == [:no_read_back]

    launch = row([{:applied, [@window], {:launch, 10}}])
    assert [%{at: 10, by: :launch}] = State.agent(@agent, record(%{}), launch, @history).applied
  end

  # Else the first start on a new build would restart every main an older one started.
  test "a session an older build started is unknown, never old, whatever its keys" do
    waits = {:waits_for_start, [{@window, :in_launch_file}]}
    answers = row([waits, {:unknown, :not_recorded_at_start}])

    for launched <- [
          {:unknown, :not_recorded_at_start},
          {:ok, %{values: %{@window => 7}, own: [], covers: :live}}
        ],
        do: assert(State.agent(@agent, launched, answers, @history).state == :unknown)
  end

  test "no answer, or one to another declaration or start, is judging" do
    for row <- [nil, row(:judging), row([], %{rev: 3}), row([], %{started_at: 9})] do
      state = State.agent(@agent, {:unknown, :not_recorded_at_start}, row, @history)
      assert %{state: :judging, judged_at: nil, old: [], unknown: [], applied: []} = state
    end
  end

  test "the stored rows: running agents of this host alone, and no store is no declaration" do
    at = %{
      db: Path.join(test_dir(), "state-#{System.unique_integer([:positive])}.db"),
      host: "ws"
    }

    {:ok, agents} = Sessions.Table.open(at.db)
    assert State.read(at) == {:ok, %{declared: nil, agents: %{}}}

    {:ok, _} = Declared.start(at, %{@window => 7}, %{}, 100)
    {:ok, 2} = Declared.act(at, %{@window => 5}, "operator", 200)

    for {name, host, status} <- [
          {"m1", "ws", "running"},
          {"m2", "ws", "running"},
          {"m3", "ws", "ended"},
          {"far", "other", "running"}
        ] do
      record = ~s({"form":2,"declared":{"autoCompactWindow":7},"own":["model"]})
      fields = %{host: host, name: name, socket: name, account: "work", session_id: "s-" <> name}

      id =
        Sessions.Table.starting(agents, Map.merge(fields, %{launch_settings: record, cwd: "/w"}))

      Sessions.Table.update(agents, id, status: status, started_at: 10)
    end

    waits = [{:waits_for_start, [{@window, :not_recorded}]}]
    row = %{account: "work", started_at: 10, rev: 2, answers: waits, live: %{}, judged_at: 250}
    {:ok, ["m1"]} = Table.put(at, 2, ["m1", "m2"], %{"m1" => row})

    assert {:ok, %{declared: declared, agents: states}} = State.read(at)
    assert declared == %{rev: 2, at: 200, by: "operator"}
    assert Enum.sort(Map.keys(states)) == ["m1", "m2"]
    old = %{key: @window, runs: {:value, 7}, declared: {:value, 5}, since: 200}
    assert %{state: :old, judged_at: 250, old: [found]} = states["m1"]
    assert found == Map.put(old, :why, :not_recorded)
    assert states["m2"].state == :judging
  end
end
