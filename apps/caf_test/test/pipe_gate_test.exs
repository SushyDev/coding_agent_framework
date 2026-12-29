defmodule CodingAgentFramework.PipeGateTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.PipeGate

  doctest CodingAgentFramework.PipeGate

  defp found(source) do
    for {:pipe_write, "a_test.exs", line, call} <-
          PipeGate.check([{"a_test.exs", Code.string_to_quoted!(source)}]),
        do: {line, call}
  end

  @made "System.cmd(program!(:mkfifo), [fifo])"

  test "a write of the path mkfifo made, in the same body, is found" do
    assert found("test \"a\" do\n#{@made}\nFile.write!(fifo, \"go\")\nend") == [{3, :write!}]
    assert found("setup do\n#{@made}\nFile.write(fifo, \"go\")\nend") == [{3, :write}]

    assert found(
             "defp go(dir) do\nfifo = Path.join(dir, \"go\")\n#{@made}\nFile.open!(fifo, [:write])\nend"
           ) == [{4, :open!}]
  end

  test "a piped write, a path built in the call and another program's form are found" do
    assert found("test \"a\" do\n#{@made}\nfifo |> File.write!(\"go\")\nend") == [{3, :write!}]

    source =
      "test \"a\" do\nShell.run(host(), TestHost.program!(:mkfifo), [Path.join(dir, \"go\")], [])\nFile.write!(Path.join(dir, \"go\"), \"\")\nend"

    assert found(source) == [{3, :write!}]

    assert found("test \"a\" do\nSystem.cmd(\"mkfifo\", [gate])\nFile.write!(gate, \"\")\nend") ==
             [{3, :write!}]
  end

  test "a regular file, a read, a read-write open and another body pass" do
    assert found("test \"a\" do\n#{@made}\nFile.write!(other, \"x\")\nend") == []

    assert found(
             "test \"a\" do\n#{@made}\nFile.open!(fifo, [:read, :write, :raw])\nFile.read(fifo)\nend"
           ) == []

    assert found("test \"a\" do\n#{@made}\nend\ntest \"b\" do\nFile.write!(fifo, \"x\")\nend") ==
             []

    assert found("test \"a\" do\n#{@made}\nwrite_pipe!(fifo, \"go\")\nend") == []
  end
end
