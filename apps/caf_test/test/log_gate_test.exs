defmodule CodingAgentFramework.LogGateTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.LogGate

  doctest CodingAgentFramework.LogGate

  defp found(source) do
    for {:exunit_log, "a_test.exs", line} <-
          LogGate.check([{"a_test.exs", Code.string_to_quoted!(source)}]),
        do: line
  end

  test "an import, an alias and a call each name ExUnit's module" do
    assert found("import ExUnit.CaptureLog") == [1]
    assert found("x = 1\nalias ExUnit.CaptureLog") == [2]
    assert found("ExUnit.CaptureLog.capture_log(fn -> :ok end)") == [1]
  end

  test "the tag, the module's own capture and ExUnit's other modules pass" do
    assert found("@tag capture_log: true") == []
    assert found("@moduletag :capture_log") == []
    assert found("import CodingAgentFramework.TestLog") == []
    assert found("import ExUnit.CaptureIO") == []
  end
end
