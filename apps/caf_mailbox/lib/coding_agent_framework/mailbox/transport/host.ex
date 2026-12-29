defmodule CodingAgentFramework.Mailbox.Transport.Host do
  @moduledoc """
  The `host` transport (F-929, `model/tla/HostMail.tla`): an order on the link of the agent's host.
  Its evidence is the link's word on the message (`Sessions.Hosts.words/2`) and the agent's fence
  there, both read from the store. So a restart changes nothing: the next pass reads them again.

  The mark numbers the row's *hand*, and the order carries it. A word counts for its own hand only.
  Until the hand is in the table nobody knows whether the order was written, so `Mailbox` asks the
  link again with the same hand, which the link takes once.

  A row that is `unknown` or `undelivered` still follows a word: the text may turn up on that host
  after all. It is never due again, since its sender may have sent it anew.

      iex> alias CodingAgentFramework.Mailbox.Transport.Host
      iex> row = %{status: "sending", host: "box", fence: 1, hand: 2}
      iex> Host.settle(row, [], 1)
      :ask
      iex> Host.settle(row, [%{host: "box", hand: 1, word: "refused", reason: "ended"}], 1)
      :ask
      iex> Host.settle(row, [%{host: "box", hand: 2, word: "refused", reason: "ended"}], 1)
      {:queued, {:refused, "ended"}}
      iex> Host.settle(row, [%{host: "box", hand: 2, word: nil, reason: nil}], 2)
      {:unknown, :given_up}
      iex> Host.settle(%{row | status: "unknown"}, [%{host: "box", hand: 2, word: "late"}], 2)
      :delivered
  """

  # How `Sessions.Orders` refuses an order `now` in a build from before it, as the fact has it.
  @no_now ~s(["unknown_kind","now"])

  @doc """
  Settles `row` by the `words` on its message and `fence`, the agent's fence on the row's host now.
  `fence` must be read before `words`: once it moved, no order is written under the older one, so a
  hand that is not in the words then never will be.

  `:ask` is for a row whose order is not known to be written. `{:queued, why}` makes it due again,
  `{:unknown, why}` and `{:undelivered, why}` are told to its sender, and so is `:delivered` after
  one of them. `{:next_turn, why}` makes a `now` row due again as a `next_turn` row, also for the run
  that refused it: its node does not know the order `now` (F-937, `model/tla/HostLanes.tla`).
  `{:text, why}` is a refusal for the order's text, which no other order of it would pass: the node
  could not write its file, or is of a build that writes none (F-1036).

      iex> alias CodingAgentFramework.Mailbox.Transport.Host
      iex> row = %{status: "sending", host: "box", fence: 1, hand: 1}
      iex> word = %{host: "box", hand: 1, word: "refused", reason: ~s(["unknown_kind","now"])}
      iex> Host.settle(row, [word], 1)
      {:next_turn, {:refused, ~s(["unknown_kind","now"])}}
      iex> Host.settle(%{row | hand: 2}, [word], 1)
      :ask
      iex> Host.settle(row, [%{word | reason: "too_long"}], 1)
      {:text, {:refused, "too_long"}}
  """
  @spec settle(map, [map], integer | nil) ::
          :keep
          | :ask
          | :delivered
          | {:queued | :next_turn | :text | :unknown | :undelivered, term}
  def settle(row, words, fence) do
    own = Enum.find(words, &(&1.host == row.host and &1.hand == row.hand))

    cond do
      Enum.any?(words, &(&1.word in ["done", "late"])) -> :delivered
      row.status == "sending" -> sending(own, fence != nil and fence > row.fence)
      row.status == "unknown" and refused?(own) -> {:undelivered, {:refused, own.reason}}
      true -> :keep
    end
  end

  defp sending(nil, true), do: {:queued, :given_up}
  defp sending(nil, false), do: :ask
  defp sending(%{word: "refused", reason: @no_now}, _), do: {:next_turn, {:refused, @no_now}}

  defp sending(%{word: "refused", reason: "too_long" = why}, _), do: {:text, {:refused, why}}

  defp sending(%{word: "refused", reason: ~s(["due_file",) <> _ = why}, _),
    do: {:text, {:refused, why}}

  defp sending(%{word: "refused", reason: why}, _given_up?), do: {:queued, {:refused, why}}
  defp sending(%{word: "unknown", reason: why}, _given_up?), do: {:unknown, why}
  defp sending(_open, true), do: {:unknown, :given_up}
  defp sending(_open, false), do: :keep

  defp refused?(own), do: match?(%{word: "refused"}, own)

  @doc """
  The answer in a `turn` of `Sessions.Hosts.turns_after/3`, as a result of `Stream.Fold` has it
  (F-931, `model/tla/HostReply.tla`). One of a run that was given up says so in its first line, and
  one that its node cut says how long the whole is and where.

      iex> turn = %{agent: "app-fix", host: "box", report: "Green.", cut: false, size: nil,
      ...>   subtype: "success", is_error: false}
      iex> alias CodingAgentFramework.Mailbox.Transport.Host
      iex> Host.reply(turn, false)
      %{text: "Green.", subtype: "success", is_error: false}
      iex> Host.reply(%{turn | cut: true, size: 200_000}, true).text
      "[From a run of app-fix that was given up on host box.]\\n\\nGreen.\\n\\n" <>
        "[Cut here. The whole report has 200000 bytes, and is on host box.]"
  """
  @spec reply(map, boolean) :: %{text: String.t(), subtype: String.t() | nil, is_error: boolean}
  def reply(turn, given_up?) do
    first = "[From a run of #{turn.agent} that was given up on host #{turn.host}.]"
    last = "[Cut here. The whole report has #{turn.size} bytes, and is on host #{turn.host}.]"
    parts = [given_up? && first, turn.report || turn[:error] || "", turn.cut && last]
    text = parts |> Enum.filter(& &1) |> Enum.join("\n\n")
    %{text: text, subtype: turn.subtype, is_error: turn.is_error}
  end

  @doc """
  What the sender of `row` is told when no answer came and one may still come, by the `run_over` of
  its message.

      iex> row = %{id: 7, to_agent: "app-fix", host: "box"}
      iex> CodingAgentFramework.Mailbox.Transport.Host.no_reply(row, "given_up")
      "no reply came to message 7: app-fix read it, and was given up on host box before it " <>
        "answered. A reply that still comes is given to you."
  """
  @spec no_reply(map, String.t()) :: String.t()
  def no_reply(row, why) do
    "no reply came to message #{row.id}: #{row.to_agent} read it, and #{over(why, row.host)}. " <>
      "A reply that still comes is given to you."
  end

  defp over("given_up", host), do: "was given up on host #{host} before it answered"
  defp over("gone", host), do: "its run on host #{host} is over with no answer told"
  defp over("store_lost", host), do: "host #{host} lost what it knew of that run"
  defp over("removed", host), do: "host #{host} was removed, and may still run it"
  defp over("passed", host), do: "a person passed over what host #{host} told of that run"
  defp over(_why, host), do: "what became of its run on host #{host} is not known"

  @doc """
  The `sent_at` of a row on its way to a host: a time that never comes, and none that is shown. A
  build from before this transport settles a `via` it does not know as a stream's row, and makes it
  due again unless its `sent_at` is still ahead. So after a step back such a build leaves the row
  `sending`, and sends it to nobody.
  """
  @spec held() :: pos_integer
  def held, do: 253_402_300_799_999
end
