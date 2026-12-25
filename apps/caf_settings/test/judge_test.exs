defmodule CodingAgentFramework.SettingsJudgeTest do
  # F-895, `LiveSettings.tla`'s Judge: a session is told applied only by evidence.
  use ExUnit.Case, async: true
  doctest CodingAgentFramework.Settings.Judge

  alias CodingAgentFramework.Settings.Judge

  @key "idleCompaction"
  @path "/a/settings.json"

  # Declared at 90, written at 100.
  defp account(row \\ %{}, more \\ %{}) do
    row = Map.merge(%{state: :written, value: false, rev: 2, written_at: 100}, row)
    base = %{rev: 2, declared_at: 90, declared: %{@key => false}, live: %{@key => false}}

    base
    |> Map.merge(%{rows: %{@key => row}, removed: %{}, skipped: nil, path: @path})
    |> Map.merge(more)
  end

  defp session(more \\ %{}, record \\ %{}) do
    record = Map.merge(%{values: %{}, own: [], covers: :all}, record)

    %{launched: {:ok, record}, launch_file: "/a/m1.json", started_at: 10, release: "2.1.354"}
    |> Map.merge(%{project: %{}, other_hook: false, posts: []})
    |> Map.merge(more)
  end

  defp judge(session, account, now \\ 200), do: Judge.session(session, account, now, 60)
  defp post(at), do: %{posts: [%{id: 7, at: at}]}

  test "a write alone is judged until the deadline, then unknown; a post after it is applied" do
    assert judge(session(), account(), 150) == {:judging, 160}
    assert judge(session(), account()) == {:ok, [{:unknown, :no_read_back}]}
    assert judge(session(post(101)), account()) == {:ok, [{:applied, [@key], {:post, 7, 101}}]}
    # `StalePost`: one of the write's own moment is no evidence either.
    assert judge(session(post(100)), account()) == {:ok, [{:unknown, :no_read_back}]}
  end

  test "a start counts only after the write" do
    assert judge(session(%{started_at: 101}), account()) ==
             {:ok, [{:applied, [@key], {:start, 101}}]}

    assert judge(session(%{started_at: 100}), account()) == {:ok, [{:unknown, :no_read_back}]}
  end

  test "a row of an older declaration, or one not written, is no evidence" do
    late = post(150)

    for row <- [%{rev: 1}, %{state: :writing}, %{state: :fresh, written_at: nil}, %{value: true}] do
      assert judge(session(late), account(row), 140) == {:judging, 150}
    end
  end

  test "the session's own launch file wins, with the declared value or another" do
    assert judge(session(%{}, %{values: %{@key => false}}), account(%{state: :contested})) ==
             {:ok, [{:applied, [@key], {:launch, 10}}]}

    assert judge(session(post(150), %{values: %{@key => true}}), account()) ==
             {:ok, [{:waits_for_start, [{@key, :in_launch_file}]}]}

    assert judge(session(post(150), %{own: [@key]}), account()) ==
             {:ok, [{:overridden, [{@key, "/a/m1.json", :launch_options}]}]}
  end

  test "a project's file and a contested key override; a link waits; a busy file is unknown" do
    late = post(150)
    shadow = Map.put(late, :project, %{@key => "/w/.claude/settings.json"})

    assert judge(session(shadow), account()) ==
             {:ok, [{:overridden, [{@key, "/w/.claude/settings.json", :project}]}]}

    assert judge(session(late), account(%{state: :contested})) ==
             {:ok, [{:overridden, [{@key, @path, :contested}]}]}

    assert judge(session(late), account(%{}, %{skipped: {:symlink, @path}})) ==
             {:ok, [{:waits_for_start, [{@key, {:symlink, @path}}]}]}

    assert judge(session(late), account(%{}, %{skipped: {:file_busy, @path}})) ==
             {:ok, [{:unknown, :file_busy}]}
  end

  test "a post proves nothing on a release not recorded, or beside another hook" do
    for release <- [nil, "9.9.9"] do
      assert judge(session(Map.put(post(150), :release, release)), account()) ==
               {:ok, [{:unknown, {:release, release}}]}
    end

    assert judge(session(Map.put(post(150), :other_hook, true)), account()) ==
             {:ok, [{:unknown, :other_hook}]}
  end

  test "a key no longer declared is said while the session may still run it" do
    none = %{declared: %{}, live: %{}, rows: %{}}
    gone = Map.put(none, :removed, %{@key => 100})

    # Its launch file has it, live or not: only a start takes it away.
    for key <- [@key, "autoCompactWindow"] do
      assert judge(session(post(150), %{values: %{key => 5}}), account(%{}, gone)) ==
               {:ok, [{:waits_for_start, [{key, :not_declared}]}]}
    end

    # A post or a start after the write that took it out: nothing is said.
    for more <- [post(101), %{started_at: 101}, %{project: %{@key => "/w/s.json"}}] do
      assert judge(session(more), account(%{}, gone)) == {:ok, []}
    end

    assert judge(session(post(100)), account(%{}, gone), 150) == {:judging, 160}
    unknown = {:ok, [{:unknown, {:not_declared, @key}}]}
    assert judge(session(post(100)), account(%{}, gone)) == unknown
    # Not taken out yet: the file was busy, say.
    assert judge(session(post(150)), account(%{}, Map.delete(none, :rows))) == unknown
    assert judge(session(), account(%{}, none)) == {:ok, []}
  end

  test "a record of the first form is unknown, also when only live keys are declared" do
    assert {:ok, answers} = judge(session(post(150), %{covers: :live}), account())
    assert answers == [{:applied, [@key], {:post, 7, 150}}, {:unknown, :not_recorded_at_start}]
  end

  test "a key that is not live waits, and a record of the first form says nothing of it" do
    window = %{declared: %{"autoCompactWindow" => 5}, live: %{}, rows: %{}}

    assert judge(session(), account(%{}, window)) ==
             {:ok, [{:waits_for_start, [{"autoCompactWindow", :not_recorded}]}]}

    assert judge(session(%{}, %{covers: :live}), account(%{}, window)) ==
             {:ok, [{:unknown, :not_recorded_at_start}]}

    assert judge(session(%{launched: {:unknown, :not_recorded_at_start}}), account()) ==
             {:ok, [{:unknown, :not_recorded_at_start}]}
  end
end
