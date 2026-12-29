defmodule CodingAgentFramework.MCP.Interrupted do
  @moduledoc """
  What an agent or a person reads of an interrupt of an agent on another host (F-891). `MCP.text/1` has it for
  each such answer. `CodingAgentFramework.HostSeats.Interrupts` makes the answers and names their reasons.

  A refusal says that nothing was stopped, and whether to ask again. An unknown outcome never reads as "not
  interrupted".
  """

  @lives_on "A command that runs in its background was not stopped, and its end begins a turn."
  @again "Ask again."
  @no_way "The framework has no way to stop only that. Wait until it ends and ask again. Or, once its " <>
            "report has come, end the agent with the tool `end`."
  @how_known "The tool `look` with this agent shows under `interrupt` what came of it."

  @refused %{
    "no_turn" =>
      "No turn that a message began is open there, as far as its host told. Nothing was sent. A message that " <>
        "was just sent may begin one soon.",
    "other_release" =>
      "The host runs an older release of the app, which knows no interrupts. Nothing was sent. The app on that " <>
        "host must be updated first.",
    "host_cut" =>
      "There is no connection to the host just now, and a new one is being made. Nothing was sent. #{@again}",
    "host_removed" => "The host was removed, so nothing can be sent to it.",
    "not_sent" => "It was not sent in time, and it never will be. #{@again}",
    "stale" =>
      "The connection to the host was replaced before the interrupt was made. Nothing was written to the agent. #{@again}",
    "no_process" => "The agent has no process there any more, so there was nothing to stop.",
    "ended" => "The agent is being ended, which stops its turn too.",
    "late" =>
      "The host could not make it in time, and never will. Nothing was written to the agent. #{@again}",
    "not_written" =>
      "The host could not write it to the agent, and took it back, so nothing was stopped. #{@again}",
    "turn_ended" =>
      "The turn had ended by itself, and no subagent ran in its background. Nothing was stopped.",
    "other_turn" =>
      "The turn that you asked to stop is over, and another one runs. Nothing was written to the agent. Look " <>
        "at the agent first. An interrupt that you ask for now is for the new turn.",
    "message_waiting" =>
      "A message waits there that has no turn yet, and the interrupt could stop its turn. Nothing was written " <>
        "to the agent, so it is safe to ask again.",
    "no_message" => "The agent's session there does not know the message whose turn this is.",
    "interrupt_open" => "An earlier interrupt of this agent has no outcome yet. #{@how_known}",
    "gone" => "The agent's process ended, so there was nothing to stop.",
    "not_followed" => "The host does not follow this agent's session, so it can't interrupt it."
  }

  @unknown %{
    "late" =>
      "It has no outcome yet, and a call waits 5 s at most. The interrupt may still come, or may have stopped the turn already. " <>
        "#{@how_known} To ask again is safe: while this one has no outcome, no second one is sent, and you get " <>
        "the outcome of this one.",
    "given_up" =>
      "The start of this agent was given up before the outcome came. The turn may have been stopped, and the " <>
        "interrupt may still come while the agent's process lives.",
    "store_lost" =>
      "The host lost what it had stored, and the outcome with it. The turn may have been stopped, or may " <>
        "still be.",
    "removed" =>
      "The host was removed before the outcome came. The turn may have been stopped, or may still be.",
    "passed" =>
      "A person passed over what the host said of it, since it could not be stored. The turn may have been stopped.",
    "exited" =>
      "The agent's process ended before the outcome was known. The turn may have been stopped by the interrupt, " <>
        "or by that end.",
    "row_unreadable" =>
      "The host can't read its own row of the agent's session. The turn may have been stopped."
  }

  @doc ~S"""
  The words for the JSON of an answer (`MCP.json/1`), or nil when it is not of an interrupt on another host. A
  reason with no words of its own is named as it is.

      iex> alias CodingAgentFramework.MCP.Interrupted
      iex> Interrupted.text(%{"refused" => ["interrupt", "box", "ended"]})
      "The agent on the host box was not interrupted. The agent is being ended, which stops its turn too."
      iex> Interrupted.text(%{"unknown" => ["interrupt", "box", ["other", "odd"]]})
      "Whether the agent on the host box was interrupted is not known. The host's reason was: odd."
      iex> Interrupted.text(%{"ok" => %{"done" => "sent"}})
      nil
  """
  @spec text(term) :: String.t() | nil
  def text(%{"refused" => ["interrupt", host, why]}),
    do: "The agent on the host #{host} was not interrupted. " <> refused(why)

  def text(%{"unknown" => ["interrupt", host, why]}) do
    "Whether the agent on the host #{host} was interrupted is not known. " <>
      (@unknown[why] || other(why))
  end

  def text(%{"ok" => %{"interrupted" => what, "host" => host} = said}) do
    Enum.join([stopped(what, host) | subagents(said) ++ [@lives_on]], " ")
  end

  def text(_json), do: nil

  defp stopped("turn", host), do: "The agent's turn on the host #{host} was stopped."

  defp stopped("own_turn", host) do
    "The turn that you named had ended by itself. The agent had begun another one by itself right after, on " <>
      "the host #{host}, and that one was stopped. The agent was not told why."
  end

  defp stopped("subagents", host),
    do: "No turn was stopped on the host #{host}, since it had ended by itself."

  defp subagents(%{"count" => 0}), do: []
  defp subagents(%{"count" => 1} = said), do: ["Its background subagent ended: #{names(said)}."]

  defp subagents(%{"count" => n} = said),
    do: ["#{n} background subagents of it ended: #{names(said)}."]

  defp names(%{"subagents" => names, "count" => n}), do: listed(names, n)

  defp listed(names, n) when n > length(names),
    do: "#{Enum.join(names, ", ")} and #{n - length(names)} more"

  defp listed(names, _n), do: Enum.join(names, ", ")

  defp refused(["host_off", since]) do
    "The host is not connected#{since(since)}. Nothing was sent. The agent may still be working there."
  end

  defp refused(["commands_open", _names, 0]) do
    "A command of the agent has just ended, and the turn that its end begins is still to come. Nothing was " <>
      "written to the agent. #{@again}"
  end

  defp refused(["commands_open", names, n]) do
    "The agent has something open in its background that is not of the turn's message: #{listed(names, n)}. " <>
      "The interrupt could stop the turn that its end begins, or end it. Nothing was written to the agent. " <>
      @no_way
  end

  defp refused(["bad", field]),
    do: "The host did not take the order, for its field #{field}. That is a fault of the app."

  defp refused(why), do: @refused[why] || other(why)

  defp other(["other", text]), do: "The host's reason was: #{text}."
  defp other(why), do: "The reason was: #{inspect(why)}."

  defp since(nil), do: ""

  defp since(ms) do
    at = ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M UTC")
    ", since #{at}"
  end
end
