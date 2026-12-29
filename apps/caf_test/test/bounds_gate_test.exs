defmodule CodingAgentFramework.BoundsGateTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.BoundsGate

  doctest CodingAgentFramework.BoundsGate

  defp found(source, bound \\ "assert_receive_timeout: scaled(5_000)") do
    helper = {"test/test_helper.exs", Code.string_to_quoted!("ExUnit.start(#{bound})")}
    file = {"test/a_test.exs", Code.string_to_quoted!(source)}

    for {:fixed_bound, "test/a_test.exs", line, call} <- BoundsGate.check([helper, file]),
        do: {line, call}
  end

  test "a wait with no bound or a bare one is named with its line" do
    source = """
    :sys.get_state(part)
    :sys.get_state(part, 10_000)
    part |> :sys.get_state()
    part |> :sys.get_state(10_000) |> Map.get(:row)
    :sys.replace_state(part, & &1)
    :sys.get_status(part)
    assert_receive {:done, _}, 5_000
    assert_receive {:done, _}, 5_000, "no end"
    assert_receive {:done, _}, @hold
    :sys.get_state(part, 2 * @hold + 1_000)
    """

    assert found(source) == [
             {1, :get_state},
             {2, :get_state},
             {3, :get_state},
             {4, :get_state},
             {5, :replace_state},
             {6, :get_status},
             {7, :assert_receive},
             {8, :assert_receive},
             {9, :assert_receive},
             {10, :get_state}
           ]
  end

  test "a scaled bound, one named as the test's subject and a refute pass" do
    source = """
    state_of(part)
    :sys.get_state(part, scaled(10_000))
    part |> :sys.get_state(TestHost.scaled(10_000))
    :sys.replace_state(part, & &1, scaled(5_000))
    assert_receive {:done, _}, scaled(5_000), "no end"
    assert_receive {:done, _}, scaled(@hold) + 1_000
    assert_receive {:done, _}, @subject_answer
    refute_receive {:done, _}, 200
    """

    assert found(source) == []
  end

  # F-987: a wait for a task, and the helper's own waits.
  test "a task's wait and a `TestHost` wait with a number are named with their line" do
    source = """
    Task.await(task)
    Task.await(task, 10_000)
    task |> Task.await()
    tasks |> Task.await_many(@hold) |> Enum.sort()
    Task.yield(task, 200)
    Enum.map(tasks, &Task.await/1)
    await(check, 5_000)
    await(check, &match?({:ok, _}, &1), 5_000)
    check |> TestHost.await_or_timeout(5_000)
    await_cued(part, cue, check, 2 * 5_000)
    read_when(path, "done\\n", 10_000)
    """

    assert found(source) == [
             {1, :await},
             {2, :await},
             {3, :await},
             {4, :await_many},
             {5, :yield},
             {6, :await},
             {7, :await},
             {8, :await},
             {9, :await_or_timeout},
             {10, :await_cued},
             {11, :read_when}
           ]
  end

  test "a look, a scaled wait, a subject's and a file's own `await` pass" do
    source = """
    Task.yield(task, 0)
    Task.await(task, scaled(10_000))
    task |> Task.await(TestHost.scaled(10_000) + 1_000)
    Task.yield(task, @subject_silent)
    await(check)
    check |> await()
    await(check, &(&1 == :done))
    await(check, @subject_passes)
    read_when(path, @text)
    Jobs.await(jobs, 5_000)
    """

    assert found(source) == []

    own = "defp await(check, tries) when tries > 0, do: check.()\nawait(check, 100)\n"
    assert found(own) == []
    assert found(own <> "TestHost.await(check, 100)") == [{3, :await}]
  end

  # F-984: what a script counts to, in one line or more, and whatever its counter's name.
  test "a script's sleeping loop that counts to a number is named with its line" do
    lines = fn bound ->
      """
      script = \"\"\"
      i=0; while [ -e "$1" ] && [ $i -lt #{bound} ]; do sleep 0.05; i=$((i+1)); done
      n=0
      while [ ! -e "$1" ] && [ $n -le #{bound} ]; do
        n=$((n + 1)); sleep 1
      done
      \"\"\"
      """
    end

    found = &BoundsGate.scripts([{"test/a_test.exs", &1}])
    assert for({:fixed_bound, _, line, :script} <- found.(lines.(600)), do: line) == [2, 4]
    assert found.(lines.("\#{stand_in_idle() * 20}")) == []

    read = &"IFS= read -r -t #{&1} l"
    assert [{:fixed_bound, _, 1, :script}] = found.(read.(120))
    assert found.(read.("\#{stand_in_idle()}") <> "\n" <> read.("0.1")) == []

    # A loop with no end but the file's coming, by either word; one with a second end passes.
    until = &(&1 <> ~s( -e "$1" ]; do "$2" 0.05; done))
    assert [{:fixed_bound, _, 1, :script}] = found.(until.("while [ !"))
    assert [{:fixed_bound, _, 1, :script}] = found.(until.("until ["))
    assert found.(until.(~s(while [ -d "$d" ] && [ !))) == []
    assert found.(until.("while [")) == []

    # A loop that counts what it writes, with a sleep after it, waits for nothing.
    assert found.("while [ $i -lt #{3} ]; do echo $i; i=$((i+1)); done; sleep 1") == []
  end

  test "a receive with no bound passes only where the suite's own bound is scaled" do
    assert found("assert_receive :done") == []

    assert found("assert_receive :done", "assert_receive_timeout: #{5_000}") == [
             {1, :assert_receive}
           ]

    assert found("assert_receive :done", "trace: true") == [{1, :assert_receive}]
  end

  # F-1051: an option of a test whose name says it bounds a wait, with a number written out.
  test "an option that bounds a wait with a number written out is named with its line" do
    source = """
    run(timeout: #{10_000})
    opts = [row_budget: #{1_000}, lock_wait: #{5_000}]
    Tracker.start(%{idle_bound: #{60_000}, restart_wait: #{100}})
    sync(timeout: #{5_000} * 2)
    """

    assert options(source) == [
             {1, :timeout},
             {2, :row_budget},
             {2, :lock_wait},
             {3, :idle_bound},
             {3, :restart_wait},
             {4, :timeout}
           ]
  end

  test "an option that is scaled, a subject, out of the range or not a bound passes" do
    source = """
    run(timeout: scaled(10_000))
    run(timeout: @subject_cut)
    run(timeout: 99)
    run(timeout: 60_001)
    run(timeout: 300 * @min)
    run(timeout: opts[:timeout])
    run(timeouts: 5_000, waiting: 5_000, count: 5_000, at: 1_000)
    send(self(), {:timeout, 500})
    """

    assert options(source) == []
  end

  defp options(source) do
    for {:fixed_option, "test/a_test.exs", line, key} <-
          BoundsGate.options([{"test/a_test.exs", source}]),
        do: {line, key}
  end
end
