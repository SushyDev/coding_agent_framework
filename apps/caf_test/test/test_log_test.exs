defmodule CodingAgentFramework.TestLogTest do
  # Not async: the tests count the capture handlers of the VM, which no other test may hold open.
  use ExUnit.Case, async: false

  require Logger

  import CodingAgentFramework.TestHost, only: [scaled: 1]
  import CodingAgentFramework.TestLog

  doctest CodingAgentFramework.TestLog

  # The wait ExUnit's capture gives a line's formatting; a formatter that takes longer breaks it.
  @subject_slow 6_000

  defmodule SlowFormatter do
    @moduledoc false
    # Formats a line whose message says `slow` only after `ms`, as a loaded host does.
    def format(event, {ms, bin}) do
      {:string, message} = event.msg
      if IO.chardata_to_string(message) =~ "slow", do: Process.sleep(ms)
      bin
    end
  end

  # Those with a config: a removal beside another can put a removed id back in the list, which then
  # names no handler.
  defp captures do
    for %{id: id} <- :logger.get_handler_config(),
        String.starts_with?("#{id}", "caf_test_log_"),
        do: id
  end

  test "a capture stays whole while another capture's line is slow to format" do
    slow = {SlowFormatter, {@subject_slow, "slow\n"}}

    log =
      capture_log([format: "$message\n"], fn ->
        task =
          Task.async(fn ->
            capture_log([formatter: slow], fn -> Logger.error("slow line") end)
          end)

        Logger.error("before slow")
        assert "slow\n" = Task.await(task, scaled(@subject_slow * 3))
        Logger.error("after slow")
      end)

    assert log =~ "before slow\n"
    assert log =~ "slow line\n"
    assert log =~ "after slow\n"
  end

  test "two captures at once each hear the lines of the whole VM" do
    test = self()

    other =
      Task.async(fn ->
        capture_log([format: "$message\n"], fn ->
          send(test, :other_open)
          assert_receive :mine_open, scaled(5_000)
          Logger.error("line of other")
          send(test, :other_logged)
          assert_receive :mine_logged, scaled(5_000)
        end)
      end)

    mine =
      capture_log([format: "$message\n"], fn ->
        assert_receive :other_open, scaled(5_000)
        send(other.pid, :mine_open)
        assert_receive :other_logged, scaled(5_000)
        Logger.error("line of mine")
        send(other.pid, :mine_logged)
      end)

    theirs = Task.await(other, scaled(5_000))
    assert mine =~ "line of other\n" and mine =~ "line of mine\n"
    assert theirs =~ "line of other\n" and theirs =~ "line of mine\n"
    assert captures() == []
  end

  # `:logger` writes the list of handlers back as it was when a removal was asked for, so a handler
  # added meanwhile leaves the list. Many captures that open and close at once meet that.
  test "a capture hears its line while many others open and close" do
    heard = fn n ->
      for i <- 1..40, line = "line #{n}-#{i}.", reduce: 0 do
        lost ->
          # The capture inside gives the others' removals time to be written.
          late = fn -> {capture_log(fn -> :ok end), Logger.error(line)} end
          log = capture_log([format: "$message\n"], late)
          if log =~ line, do: lost, else: lost + 1
      end
    end

    lost = 1..16 |> Task.async_stream(heard, max_concurrency: 16, timeout: scaled(60_000))
    assert lost |> Enum.map(fn {:ok, lost} -> lost end) |> Enum.sum() == 0
    assert captures() == []
  end

  test "a line logged by another process before fun returns is in the text" do
    log =
      capture_log([format: "$message\n"], fn ->
        {pid, ref} = spawn_monitor(fn -> Logger.error("from another process") end)
        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, scaled(5_000)
      end)

    assert log =~ "from another process\n"
  end

  test "a line logged after fun returned is not in the text" do
    log = capture_log([format: "$message\n"], fn -> Logger.error("inside") end)
    Logger.error("outside")
    assert log == "inside\n"
  end

  test "with_log answers the result of fun and the text" do
    assert {:done, log} =
             with_log([format: "$message\n"], fn ->
               Logger.error("a line")
               :done
             end)

    assert log =~ "a line\n"
  end

  test "the handler is removed when fun raises, and the error goes on" do
    assert_raise RuntimeError, "boom", fn -> capture_log(fn -> raise "boom" end) end
    assert catch_throw(capture_log(fn -> throw(:thrown) end)) == :thrown
    assert captures() == []
  end

  test "the handler and the collector go when the caller is killed" do
    test = self()

    {pid, ref} =
      spawn_monitor(fn ->
        capture_log(fn ->
          [id] = captures()
          {:ok, %{config: %{collector: collector}}} = :logger.get_handler_config(id)
          send(test, {:open, collector})
          Process.sleep(scaled(@subject_slow * 10))
        end)
      end)

    assert_receive {:open, collector}, scaled(5_000)
    collector_ref = Process.monitor(collector)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, scaled(5_000)
    assert_receive {:DOWN, ^collector_ref, :process, ^collector, _}, scaled(5_000)
    assert captures() == []
  end

  test "level keeps the lines at that level or above" do
    log =
      capture_log([level: :error, format: "$message\n"], fn ->
        Logger.warning("a warning")
        Logger.error("an error")
      end)

    assert log =~ "an error\n"
    refute log =~ "a warning"
  end

  test "format and metadata shape each line" do
    log =
      capture_log([format: "[$level] $metadata$message\n", metadata: [:marker]], fn ->
        Logger.metadata(marker: "m1")
        Logger.error("shaped")
      end)

    assert log =~ "[error] marker=m1 shaped\n"
  end

  test "the default format has the time and the level, as ExUnit's has" do
    log = capture_log(fn -> Logger.error("plain") end)
    assert log =~ ~r/\d\d:\d\d:\d\d\.\d+ \[error\] plain\n/
  end
end
