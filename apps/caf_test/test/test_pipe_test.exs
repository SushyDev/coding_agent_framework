defmodule CodingAgentFramework.TestPipeTest do
  # F-1041: a write to a pipe never blocks the VM, ends with a reader and fails without one.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  # The bound of the call that nobody answers: the test is about it.
  @subject_nobody 300

  setup do
    fifo = Path.join(test_dir(), "pipe")
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])
    %{fifo: fifo}
  end

  # A reader in a program of its own: opening the pipe from the VM would block the VM as well.
  defp read_from(fifo) do
    Port.open({:spawn_executable, program!(:cat)}, [:binary, :exit_status, args: [fifo]])
  end

  defp received(port, acc \\ "") do
    receive do
      {^port, {:data, data}} -> received(port, acc <> data)
      {^port, {:exit_status, 0}} -> acc
    after
      scaled(5_000) -> flunk("the reader did not end")
    end
  end

  # The programs whose command line names the pipe.
  defp holders(fifo) do
    for dir <- Path.wildcard("/proc/[0-9]*"),
        {:ok, line} <- [File.read(Path.join(dir, "cmdline"))],
        String.contains?(line, fifo),
        do: Path.basename(dir)
  end

  defp blocked(fifo) do
    case holders(fifo) do
      [] -> {:not_yet, nil}
      pids -> {:ok, pids}
    end
  end

  @tag :linux_proc
  test "a reader that is there takes what is written", %{fifo: fifo} do
    reader = read_from(fifo)
    assert :ok = write_pipe!(fifo, "go\n")
    assert received(reader) == "go\n"
  end

  @tag :linux_proc
  test "a reader that comes late still takes it", %{fifo: fifo} do
    writing = Task.async(fn -> write_pipe!(fifo, "late\n") end)
    assert {:ok, _} = await(fn -> blocked(fifo) end)
    reader = read_from(fifo)
    assert Task.await(writing, scaled(5_000)) == :ok
    assert received(reader) == "late\n"
  end

  @tag :linux_proc
  test "no reader: it raises, and no program stays", %{fifo: fifo} do
    error =
      assert_raise RuntimeError, fn ->
        CodingAgentFramework.TestPipe.write!(fifo, "x", scaled(@subject_nobody))
      end

    assert error.message == "nobody reads #{fifo}"
    assert holders(fifo) == []
  end

  @tag :linux_proc
  test "a caller that is killed leaves no program", %{fifo: fifo} do
    caller = spawn(fn -> write_pipe!(fifo, "x") end)
    assert {:ok, _} = await(fn -> blocked(fifo) end)
    Process.exit(caller, :kill)

    assert {:ok, _} =
             await(fn -> if holders(fifo) == [], do: {:ok, :gone}, else: {:not_yet, nil} end)
  end
end
