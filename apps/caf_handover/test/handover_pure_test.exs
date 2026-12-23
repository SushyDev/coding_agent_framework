defmodule CodingAgentFramework.HandoverPureTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Handover.{Config, Facts}

  doctest Config
  doctest Facts
  doctest CodingAgentFramework.Handover, only: [key: 1, outcome: 1]

  @m %{model: "m-1"}

  defp config(first, middle, last) do
    agents = Map.new(first ++ middle ++ last, &{&1, @m})
    {:ok, config} = Config.new(%{release: "2.1.322", agents: agents, first: first, last: last})
    config
  end

  describe "Config.new/1" do
    test "takes a declaration with no lists, and keeps what it was given" do
      assert {:ok, %Config{release: "2.1.322", agents: %{"a" => @m}, first: [], last: []}} =
               Config.new(%{release: "2.1.322", agents: %{"a" => @m}})
    end

    test "takes an agent's account, when it names one" do
      agents = %{"a" => %{model: "m-1", account: "w"}, "b" => @m}

      assert {:ok, %Config{agents: ^agents}} =
               Config.new(%{release: "2.1.322", agents: agents})
    end

    test "refuses each problem by name, and fixes none" do
      ok = %{release: "2.1.322", agents: %{"a" => @m, "b" => @m}}

      for {spec, reason} <- [
            {[], {:not_a_map, []}},
            {Map.put(ok, :models, %{}), {:unknown_keys, [:models]}},
            {Map.delete(ok, :release), {:missing, :release}},
            {%{ok | release: ""}, {:release, ""}},
            {%{ok | release: :latest}, {:release, :latest}},
            {Map.delete(ok, :agents), {:missing, :agents}},
            {%{ok | agents: ["a"]}, {:agents, ["a"]}},
            {%{ok | agents: %{"a" => %{}}}, {:agent, "a", %{}}},
            {%{ok | agents: %{"a" => %{model: "m", effort: "high"}}},
             {:agent, "a", %{model: "m", effort: "high"}}},
            {%{ok | agents: %{a: @m}}, {:agent, :a, @m}},
            {%{ok | agents: %{"a" => %{model: "m", account: ""}}},
             {:agent, "a", %{model: "m", account: ""}}},
            {%{ok | agents: %{"a" => %{model: "m", account: :w}}},
             {:agent, "a", %{model: "m", account: :w}}},
            {%{ok | agents: %{"a" => %{model: "m", account: "w", effort: "high"}}},
             {:agent, "a", %{model: "m", account: "w", effort: "high"}}},
            {Map.put(ok, :first, "a"), {:list, :first, "a"}},
            {Map.put(ok, :last, [:a]), {:list, :last, [:a]}},
            {Map.put(ok, :first, ["a", "b", "a"]), {:twice, :first, "a"}},
            {Map.put(ok, :last, ["c"]), {:not_in_agents, :last, "c"}},
            {Map.merge(ok, %{first: ["a"], last: ["b", "a"]}), {:in_both, "a"}}
          ] do
        assert Config.new(spec) == {:refused, reason}
      end
    end
  end

  describe "the order, as Before(a) in Handover.tla" do
    test "first in turn, then the agents in neither list, then last in turn" do
      c = config(["f1", "f2"], ["m2", "m1"], ["l1", "l2"])

      assert Config.order(c) == ["f1", "f2", "m1", "m2", "l1", "l2"]
      assert Config.before(c, "f1") == {:ok, []}
      assert Config.before(c, "f2") == {:ok, ["f1"]}
      assert Config.before(c, "m1") == {:ok, ["f1", "f2"]}
      assert Config.before(c, "m2") == {:ok, ["f1", "f2"]}
      assert Config.before(c, "l1") == {:ok, ["f1", "f2", "m1", "m2"]}
      assert Config.before(c, "l2") == {:ok, ["f1", "f2", "m1", "m2", "l1"]}
    end

    test "an agent waits behind the first one before it that is not settled" do
      c = config(["f1"], ["m1"], ["l1"])

      assert Config.behind(c, "l1", MapSet.new()) == {:behind, "f1"}
      assert Config.behind(c, "l1", MapSet.new(["f1"])) == {:behind, "m1"}
      assert Config.behind(c, "l1", MapSet.new(["f1", "m1"])) == :free
      assert Config.behind(c, "m1", MapSet.new(["l1"])) == {:behind, "f1"}
      assert Config.behind(c, "x", MapSet.new()) == {:refused, :no_agent}
    end
  end

  describe "Facts.read/3" do
    @want %{release: "2.1.322", model: "m-1"}
    @row %{alive: :live, version: "2.1.322", line_model: "m-1", line_at: 100, account: "w"}
    @facts %{release: "2.1.322", model: "m-1", account: "w"}

    test "a process that is not live is not running" do
      for alive <- [:replaced, :gone, :unknown] do
        assert Facts.read(%{@row | alive: alive}, @want) == :not_running
      end
    end

    test "a missing fact is not read, the release first" do
      assert Facts.read(%{@row | version: nil, line_model: nil}, @want) == {:not_read, :release}
      assert Facts.read(%{@row | version: ""}, @want) == {:not_read, :release}
      assert Facts.read(%{@row | line_model: nil}, @want) == {:not_read, :model}
      assert Facts.read(Map.delete(@row, :line_model), @want) == {:not_read, :model}
    end

    test "each fact compares as exact text" do
      assert Facts.read(@row, @want) == {:current, @facts}
      assert Facts.read(@row, %{@want | model: "m-1[1m]"}) == {:old, @facts}
      assert Facts.read(@row, %{@want | release: "2.1.322 "}) == {:old, @facts}
      assert Facts.read(@row, Map.put(@want, :account, "w")) == {:current, @facts}
      assert Facts.read(@row, Map.put(@want, :account, "v")) == {:old, @facts}
    end

    test "the account is read only when the app names one" do
      assert Facts.read(Map.delete(@row, :account), @want) ==
               {:current, %{@facts | account: nil}}

      assert Facts.read(%{@row | account: nil}, Map.put(@want, :account, "w")) ==
               {:not_read, :account}
    end

    test "a status line drawn before since: is not read" do
      assert Facts.read(@row, @want, since: 100) == {:current, @facts}

      assert Facts.read(@row, @want, since: 101) == {:not_read, :model}
      assert Facts.read(%{@row | line_at: nil}, @want, since: 1) == {:not_read, :model}
    end

    # The Mover counts a report at exactly its launch time as the old process's, so a line
    # at `since` is not read and one a moment later is: none is counted twice.
    test "a refresh reads a line drawn after since, whatever it names, and not one at since" do
      assert Facts.reported(@row, 99) == {:current, @facts}
      assert Facts.reported(@row, 100) == {:not_read, :model}

      assert Facts.reported(%{@row | version: "2.1.300"}, 99) ==
               {:current, %{@facts | release: "2.1.300"}}

      assert Facts.reported(%{@row | alive: :gone}, 99) == :not_running
    end
  end
end
