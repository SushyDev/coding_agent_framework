defmodule CodingAgentFramework.MCP.LaterTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.MCP.Later

  doctest Later

  @ended %{claim: 4, settled: {:ok, :verified}}

  defp ended(done), do: {:ok, Map.put(@ended, :done, done)}

  test "a good end that leaves nothing to read is news" do
    hosts =
      for how <- [:ordered, :on_its_way, :over], do: %{end: how, earlier: nil, host: "mac"}

    for done <- [:stopped, :already_stopped, :ending, {:stopped, :unreported}] ++ hosts do
      assert Later.wake("end", ended(done)) == :news, inspect(done)
    end
  end

  test "an end wakes when it holds something unread, failed, or has a shape not known" do
    unread =
      for said <- [:report_taken, :last_reply, :reply_unread, :log_lines_lost, :row_unreadable],
          do: ended({:stopped, said})

    host = %{end: :ordered, earlier: ["refused", "busy"], host: "mac"}
    {:ok, good} = ended(:stopped)

    others = [
      ended(host),
      ended(:something_new),
      {:ok, Map.put(good, :report, "Done.")},
      {:ok, %{good | settled: {:ok, :not_verified}}},
      {:ok, %{good | settled: {:unknown, :busy}}},
      {:ok, :already_stopped},
      {:refused, {:report, "sending"}},
      {:unknown, :cut}
    ]

    for outcome <- unread ++ others,
        do: assert(Later.wake("end", outcome) == true, inspect(outcome))
  end

  test "a start that runs, is queued or waits is news; any other start wakes" do
    for said <- [%{}, %{already: true}, %{queued: true, barred: "held"}, %{waiting: true}] do
      outcome = {:ok, Map.put(said, :delegate, "app-fix")}
      assert Later.wake("start_delegate", outcome) == :news, inspect(said)
    end

    for outcome <- [
          {:ok, %{delegate: "app-fix", report: "Done."}},
          {:refused, :no_seat},
          {:unknown, {:timeout, 1}}
        ],
        do: assert(Later.wake("start_delegate", outcome) == true, inspect(outcome))
  end

  test "records and every other tool wake, though the outcome is good" do
    for tool <- ["records", "board_land", "resume"],
        do: assert(Later.wake(tool, ended(:stopped)) == true)
  end
end
