defmodule CodingAgentFramework.SlowStartTest do
  @moduledoc """
  The tree's line for a slow part start (F-856): a part whose build and `start_link` took
  longer than the config's `slow_start` ms together is logged with its key and both times; a
  faster one is not. The tree here runs no agent, the smallest tree a lease needs. Its parts
  start in the tree's supervisor, so only that pid's lines are read: the log is captured for
  every process of the VM.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.Config

  defp lines(slow_start) do
    dir = test_dir()
    instance = "slow-#{slow_start}"

    {:ok, c} =
      Config.new(
        home: Path.join(dir, instance),
        instance: instance,
        programs: Map.drop(programs().paths, [:gh, :ssh, :ssh_keygen]),
        env: %{path: "/nonexistent"},
        user: user(),
        agents: false,
        pressure: calm_pressure(dir),
        slow_start: slow_start
      )

    me = self()

    log =
      capture_log([level: :warning, format: "$metadata$message\n", metadata: [:pid]], fn ->
        send(me, {:tree, start_supervised!({CodingAgentFramework, c})})
      end)

    assert_received {:tree, sup}

    {sup,
     log
     |> String.split("\n")
     |> Enum.filter(&String.contains?(&1, "pid=#{:erlang.pid_to_list(sup)} "))}
  end

  test "each part past the limit is one line with its key, its build and its start_link" do
    {sup, lines} = lines(0)
    parts = CodingAgentFramework.parts(sup)

    # Every part the tree built past the home's holder and keeper, which it adopts.
    built = parts |> Map.keys() |> Enum.reject(&(&1 in [:home_keeper, :home]))
    assert length(lines) == length(built)

    for key <- [:cues, :acts, :tracker, :scheduler] do
      assert key in built

      pattern =
        ~r/caf: part #{inspect(key)} took \d+ ms to start: build \d+ ms, start_link \d+ ms/

      assert Enum.count(lines, &(&1 =~ pattern)) == 1, inspect(key)
    end
  end

  test "parts under the limit log nothing" do
    assert {_sup, []} = lines(600_000)
  end
end
