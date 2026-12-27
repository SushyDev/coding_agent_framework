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

    assert found("assert_receive :done", "assert_receive_timeout: 5_000") == [
             {1, :assert_receive}
           ]

    assert found("assert_receive :done", "trace: true") == [{1, :assert_receive}]
  end
end
