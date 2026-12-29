defmodule CodingAgentFramework.Runs.RunLogTest do
  # The rules are those of `HostLog.tla`'s header. The agent's host is this machine, with its real programs.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Runs.RunLog

  @subject_most 1_048_576
  # Shorter than the lock is held, which is until the test ends it.
  @subject_wait 50

  @run "toolu_1"
  @job "run-toolu_1-1"

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    logs = Path.join(dir, "run-logs")
    :ok = RunLog.make(logs, @run, @job)

    %{
      dir: dir,
      logs: logs,
      at: %{dir: logs, programs: programs(), here: programs(), out: Path.join(dir, "out")},
      opts: [timeout: scaled(10_000)],
      log: Path.join([logs, @run, @job <> ".log"])
    }
  end

  defp append(c, offset, text), do: RunLog.append(c.at, @run, @job, offset, text, c.opts)
  # `at` with a stand-in for the `head` of the agent's host.
  defp head(c, script) do
    path = Path.join(c.dir, "head")
    File.write!(path, "#!#{program!(:sh)}\n#{script}\n")
    File.chmod!(path, 0o755)
    put_in(c.at.programs.paths[:head], path).at
  end

  defp size(c), do: RunLog.length(c.at, @run, @job, c.opts)

  test "the length is the offset of the next append, whatever the bytes are", c do
    assert {:ok, 0} = size(c)

    # Cut in a character of two bytes, in a line that is written over, and with what a shell reads.
    parts = ["one\nca\xC3", "\xA9\n10%\r2", "0%\r\0$(x)'\"\\\n", "no newline"]

    for part <- parts, reduce: 0 do
      at ->
        next = at + byte_size(part)
        assert {:ok, ^next} = append(c, at, part)
        assert {:ok, ^next} = size(c)
        next
    end

    assert File.read!(c.log) == Enum.join(parts)
  end

  test "an append at another offset changes nothing, also one that comes again", c do
    assert {:ok, 4} = append(c, 0, "one\n")
    assert {:refused, {:length, 4}} = append(c, 0, "one\n")
    assert {:refused, {:length, 4}} = append(c, 9, "two\n")
    assert File.read!(c.log) == "one\n"
  end

  test "the largest append goes whole, and one above it or an empty one is refused", c do
    text = :crypto.strong_rand_bytes(@subject_most)
    assert {:ok, @subject_most} = append(c, 0, text)
    assert File.read!(c.log) == text
    assert {:refused, {:bad, :text}} = append(c, @subject_most, text <> "x")
    assert {:refused, {:bad, :text}} = append(c, @subject_most, "")
    # Nothing of it is left on either side.
    assert Enum.sort(File.ls!(Path.dirname(c.log))) == ["lock", @job <> ".log"]
    assert File.ls!(c.at.out) == []
  end

  test "a large append that is cut in its middle goes on from the length", c do
    text = :crypto.strong_rand_bytes(@subject_most)
    half = div(@subject_most, 2) + 1
    at = head(c, "exec #{program!(:head)} -c #{half}")

    assert {:ok, ^half} = RunLog.append(at, @run, @job, 0, text, c.opts)
    assert {:ok, ^half} = size(c)
    rest = binary_part(text, half, @subject_most - half)
    assert {:ok, @subject_most} = append(c, half, rest)
    assert File.read!(c.log) == text
  end

  # As on a host whose link went: its `head` waits for the rest until the connection is given up.
  test "an append that hangs holds up no other, and changes nothing when it ends late", c do
    fifo = Path.join(c.dir, "go")
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])
    at = head(c, "#{program!(:head)} -c 4; echo on > '#{c.dir}/on'; read -r _ < '#{fifo}'")
    late = Task.async(fn -> RunLog.append(at, @run, @job, 0, "one\ntwo\n", c.opts) end)

    {:ok, _} =
      await(fn -> if File.exists?("#{c.dir}/on"), do: {:ok, :on}, else: :not_yet end)

    assert {:ok, 8} = append(c, 0, "one\ntwo\n")
    write_pipe!(fifo, "go\n")
    assert {:refused, {:length, 8}} = Task.await(late, scaled(10_000))
    assert File.read!(c.log) == "one\ntwo\n"
  end

  test "an append whose connection is cut leaves a part, and the length says how far", c do
    # Its stand-in for `head` reads three bytes, as if the rest never came.
    at = head(c, "exec #{program!(:head)} -c 3")

    assert {:ok, 3} = RunLog.append(at, @run, @job, 0, "one\ntwo\n", c.opts)
    assert {:ok, 8} = append(c, 3, "\ntwo\n")
    assert File.read!(c.log) == "one\ntwo\n"
  end

  test "a write that fails is refused with what the system said", c do
    at = head(c, "echo 'No space left on device' >&2; exit 1")

    assert {:refused, {:append, "No space left on device"}} =
             RunLog.append(at, @run, @job, 0, "one\n", c.opts)

    assert {:ok, 0} = size(c)
  end

  test "an append waits for the one before it no longer than its bound", c do
    fifo = Path.join(c.dir, "go")
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])
    lock = Path.join([c.logs, @run, "lock"])
    script = ~s(echo held; read -r _ < "$0")
    args = [lock, program!(:sh), "-c", script, fifo]
    port = Port.open({:spawn_executable, program!(:flock)}, [:binary, :exit_status, args: args])
    assert_receive {^port, {:data, "held\n"}}, scaled(5_000)

    opts = [lock_wait: @subject_wait] ++ c.opts
    assert {:refused, :busy} = RunLog.append(c.at, @run, @job, 0, "one\n", opts)
    write_pipe!(fifo, "go\n")
    assert_receive {^port, {:exit_status, 0}}, scaled(5_000)
    assert {:ok, 4} = append(c, 0, "one\n")
  end

  test "each job has its own file, and making one again keeps it", c do
    assert {:ok, 4} = append(c, 0, "one\n")
    :ok = RunLog.make(c.logs, @run, @job)
    :ok = RunLog.make(c.logs, @run, "run-toolu_1-2")
    assert {:ok, 4} = size(c)
    assert {:ok, 0} = RunLog.length(c.at, @run, "run-toolu_1-2", c.opts)
  end

  test "an append after the removal finds nothing, and makes nothing", c do
    assert {:ok, 4} = append(c, 0, "one\n")
    :ok = RunLog.remove(c.logs, @run)
    assert {:refused, :gone} = append(c, 4, "two\n")
    assert {:refused, :gone} = append(c, 0, "one\n")
    assert {:refused, :gone} = size(c)
    assert {:refused, :gone} = RunLog.read(c.logs, @run, @job, 0, 10)
    refute File.exists?(Path.join(c.logs, @run))
    assert :ok = RunLog.remove(c.logs, @run)
  end

  test "a file that is lost in a folder that is there is not made again", c do
    File.rm!(c.log)
    assert {:refused, :gone} = append(c, 0, "one\n")
    refute File.exists?(c.log)
  end

  test "the node reads from an offset, and learns the length", c do
    assert {:ok, 8} = append(c, 0, "one\ntwo\n")
    assert {:ok, %{text: "e\nt", size: 8}} = RunLog.read(c.logs, @run, @job, 2, 3)
    assert {:ok, %{text: "", size: 8}} = RunLog.read(c.logs, @run, @job, 8, 3)
  end

  test "the sweep takes old logs that no row knows, and what a removal left", c do
    for run <- ~w(known fresh), do: :ok = RunLog.make(c.logs, run, @job)
    old = System.os_time(:second) - 100

    for run <- [@run, "known"],
        name <- ["", @job <> ".log"],
        do: File.touch!(Path.join([c.logs, run, name]), old)

    File.mkdir_p!(Path.join([c.logs, ".removed", "toolu_0"]))
    assert {:ok, %{left: []}} = RunLog.sweep(c.logs, ["known"], 50_000)
    assert Enum.sort(File.ls!(c.logs)) == [".removed", "fresh", "known"]
    assert File.ls!(Path.join(c.logs, ".removed")) == []
    assert {:ok, %{left: []}} = RunLog.sweep(Path.join(c.dir, "none"), [], 0)
  end

  test "a name that is no run's or job's is refused before anything is touched", c do
    for bad <- ["../x", "", ".removed", "a/b", "a\n"] do
      assert {:refused, {:bad, :run}} = RunLog.make(c.logs, bad, @job)
      assert {:refused, {:bad, :run}} = RunLog.remove(c.logs, bad)
      assert {:refused, {:bad, :run}} = RunLog.length(c.at, bad, @job, c.opts)
      assert {:refused, {:bad, :job}} = RunLog.read(c.logs, @run, bad, 0, 1)
    end
  end
end
