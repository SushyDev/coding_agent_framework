defmodule CodingAgentFramework.SessionsFitTest do
  @moduledoc """
  F-1014: which calls a menu taller than its pane may be of (`Menu.tla` with Tall).
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Intake.MenuEnd
  alias CodingAgentFramework.Sessions.Fit

  doctest CodingAgentFramework.Sessions.Fit

  @proceed "Do you want to proceed?"

  @long String.duplicate("a", 90)

  test "one of two files is told by the question alone" do
    {a, b} = {write("/w/a.txt", "x"), write("/w/b.txt", "x")}
    menu = %{rows: ["  1 x"], question: "Do you want to create a.txt?"}
    assert {:ok, %{id: 3}} = one(menu, [call(1, a), call(2, b)], [request(3, a)])
  end

  test "an end that the pane does not show rules nothing out" do
    {a, b} = {bash("echo " <> @long), bash("ls b")}
    calls = [call(1, a), call(2, b)]
    assert {:ok, _} = one(command(@long), calls, [request(3, a)])
    assert one(command("aaa"), calls, [request(3, a)]) == :several
  end

  test "a call with no end is never ruled out" do
    a = bash("echo " <> @long)
    calls = [call(1, a), %{call(2, bash("ls b")) | end: nil}]
    assert one(command(@long), calls, [request(3, a)]) == :several
    other = %{"tool_name" => "mcp__a__b", "tool_input" => %{"x" => 1}}
    assert one(command(@long), [call(1, a), call(2, other)], [request(3, a)]) == :several
  end

  test "when not all was read, no request is surely the menu's, and no end is trusted" do
    a = bash("echo " <> @long)

    {menu, calls, requests} =
      {command(@long), [call(1, a), call(2, bash("ls b"))], [request(3, a)]}

    assert %{requests: [%{id: 3}], unsure: []} = Fit.of(menu, calls, requests)
    unread = Fit.of(menu, calls, requests, false)
    assert %{requests: [%{id: 3}], unsure: unsure} = unread
    assert 2 in unsure and :not_read in unsure
    assert Fit.one(unread) == :several
  end

  # `Menu.tla`'s OldEnd: call 2 draws "echo a…", as the first does, and was posted with another
  # text. A request that has no call's input says that a hook unseen corrects inputs.
  test "once a hook unseen corrected an input, that agent's ends rule nothing out" do
    a = bash("echo " <> @long)
    calls = [call(1, a), call(2, bash("ls b")), call(4, bash("pwd"), true)]
    strange = request(5, bash("nice pwd"))
    assert {:ok, _} = one(command(@long), calls, [request(3, a)])
    assert one(command(@long), calls, [request(3, a), strange]) == :several

    sub = &Map.put(&1, :agent, "sub")
    theirs = [sub.(call(4, bash("pwd"), true)), call(1, a), call(2, bash("ls b"))]
    assert {:ok, _} = one(command(@long), theirs, [request(3, a), sub.(strange)])
  end

  test "a question that no recorded menu asks, or that may be any tool's, rules no file's call out" do
    {a, b} = {bash("echo " <> @long), write("/w/b.txt", "x")}
    calls = [call(1, a), call(2, b)]
    assert one(command(@long), calls, [request(3, a)]) == :several
    assert one(command(@long), calls, [request(3, a), request(4, b)]) == :several

    over = %{rows: ["  1 x"], question: "Do you want to overwrite b.txt?"}
    assert one(over, calls, [request(3, a), request(4, b)]) == :none
  end

  # The row of an older build has no end. Its request may be the strange one, so nothing tells.
  test "a call with no end, though it has ended, keeps its agent's ends from ruling" do
    a = bash("echo " <> @long)
    old = %{call(4, bash("pwd"), true) | end: nil}
    calls = [call(1, a), call(2, bash("ls b")), old]
    assert one(command(@long), calls, [request(3, a)]) == :several
    assert one(command(@long), [%{old | end: "0:a:b:c"} | calls], [request(3, a)]) == :several

    assert {:ok, _} =
             one(command(@long), [%{old | agent: "sub"} | Enum.take(calls, 2)], [request(3, a)])
  end

  # `Menu.tla`'s DropUnmatched: the text of the strange request is shown too.
  test "a request that has no call's input stays, though every call before it has ended" do
    {a, b} = {bash("echo " <> @long), bash("nice echo " <> @long)}
    calls = [call(1, bash("pwd"), true), call(3, a)]
    assert {:ok, _} = one(command(@long), calls, [request(4, a)])
    assert one(command(@long), calls, [request(2, b), request(4, a)]) == :several
  end

  # `Menu.tla`'s PairLive.
  test "a request of one of two equal calls is given to neither, though one has ended" do
    a = bash("echo " <> @long)
    calls = [call(1, a, true), call(2, a)]
    assert one(command(@long), calls, [request(3, a)]) == :several
  end

  test "an equal call made again has its own request" do
    a = bash("echo " <> @long)
    calls = [call(1, a, true), call(3, a)]
    assert {:ok, %{id: 4}} = one(command(@long), calls, [request(2, a), request(4, a)])
  end

  test "a request is gone once every call it may be of has ended" do
    fetch = %{"tool_name" => "mcp__a__b", "tool_input" => %{"x" => 1}}
    a = bash("echo " <> @long)
    calls = [call(1, fetch, true), call(2, fetch, true), call(5, a)]
    requests = [request(3, fetch), request(4, fetch), request(6, a)]
    assert {:ok, %{id: 6}} = one(command(@long), calls, requests)
    assert one(command(@long), [%{hd(calls) | ended: false} | tl(calls)], requests) == :several
  end

  defp command(text), do: %{rows: [" │ " <> text], question: @proceed}
  defp one(menu, calls, requests), do: Fit.one(Fit.of(menu, calls, requests))

  defp bash(text), do: %{"tool_name" => "Bash", "tool_input" => %{"command" => text}}

  defp write(path, text),
    do: %{"tool_name" => "Write", "tool_input" => %{"file_path" => path, "content" => text}}

  defp call(id, body, ended \\ false),
    do: %{id: id, agent: nil, tool: body["tool_name"], end: MenuEnd.of(body), ended: ended}

  defp request(id, body),
    do: %{id: id, agent: nil, tool: body["tool_name"], input: body["tool_input"]}
end
