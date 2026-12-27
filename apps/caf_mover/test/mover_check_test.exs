defmodule CodingAgentFramework.MoverCheckTest do
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Mover.Check

  import CodingAgentFramework.TestHost, only: [scaled: 1]
  alias CodingAgentFramework.Mover.Check

  # F-849: whatever the check does, the caller reads one refusal with its own reason, within
  # the bound, and is never ended by it.
  test "a check that exits or throws refuses, each with its own reason" do
    assert Check.ask(fn _ -> exit(:gone) end, %{}, 1_000) == {:refused, {:exit, :gone}}
    assert Check.ask(fn _ -> throw(:odd) end, %{}, 1_000) == {:refused, {:raised, "throw: :odd"}}
  end

  test "a check past its bound is killed and refuses as a timeout" do
    test = self()

    check = fn _ ->
      send(test, {:checking, self()})
      Process.sleep(60_000)
    end

    assert Check.ask(check, %{}, 50) == {:refused, {:timeout, 50}}
    assert_received {:checking, pid}
    refute Process.alive?(pid)
    refute_received {_ref, _late}
  end

  test "a check whose process is killed from outside refuses, and the caller lives" do
    test = self()

    check = fn _ ->
      send(test, {:checking, self()})
      Process.sleep(60_000)
    end

    asker = Task.async(fn -> Check.ask(check, %{}, 30_000) end)
    assert_receive {:checking, pid}, scaled(5_000)
    Process.exit(pid, :kill)
    assert Task.await(asker, scaled(5_000)) == {:refused, {:exit, :killed}}
  end

  test "the check is given the request as it is" do
    request = %{account: "work", config_dir: "/a", agent: "main", act: :refresh, program: %{}}
    test = self()

    check = fn r ->
      send(test, {:asked, r})
      :ok
    end

    assert Check.ask(check, request, 1_000) == :ok
    assert_received {:asked, ^request}
  end
end
