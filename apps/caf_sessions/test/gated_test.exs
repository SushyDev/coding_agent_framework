defmodule CodingAgentFramework.Sessions.GatedTest do
  # F-984: `SessionsSetup.gated/2`'s program is real, and outlives a test that ends without opening its
  # gate. Such programs ran for hours, since the gate can't come once the test's directory is gone.
  use ExUnit.Case, async: true

  import CodingAgentFramework.SessionsSetup, only: [gated: 2]
  import CodingAgentFramework.TestHost

  setup do
    dir = Path.join(test_dir(), "gone")
    File.mkdir_p!(dir)
    {path, gate} = gated(%{dir: dir}, program!(:echo))
    port = Port.open({:spawn_executable, path}, [:binary, :exit_status, args: ["ran"]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    # Whatever the test finds, it leaves none.
    on_exit(fn -> kill(pid, "-KILL") end)
    %{dir: dir, gate: gate, port: port, pid: pid}
  end

  test "a program at its gate ends, and runs nothing, once its directory is gone", c do
    # It waits once a pause of its own runs.
    {:ok, _} = await(fn -> if parent?(c.pid), do: {:ok, :waits} end, scaled(5_000))
    File.rm_rf!(c.dir)
    port = c.port
    assert_receive {^port, {:exit_status, 1}}, scaled(5_000)
    refute_received {^port, {:data, _}}
    refute alive?(c.pid)
  end

  defp parent?(pid) do
    {parents, 0} = System.cmd(program!(:ps), ["-A", "-o", "ppid="])
    Integer.to_string(pid) in String.split(parents)
  end

  test "a program whose gate opens runs", c do
    File.write!(c.gate, "")
    port = c.port
    assert_receive {^port, {:data, "ran\n"}}, scaled(5_000)
    assert_receive {^port, {:exit_status, 0}}, scaled(5_000)
  end
end
