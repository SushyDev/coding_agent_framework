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

  @doc """
  Settles `row` by the `words` on its message and `fence`, the agent's fence on the row's host now.
  `fence` must be read before `words`: once it moved, no order is written under the older one, so a
  hand that is not in the words then never will be.

  `:ask` is for a row whose order is not known to be written. `{:queued, why}` makes it due again,
  `{:unknown, why}` and `{:undelivered, why}` are told to its sender, and so is `:delivered` after
  one of them.
  """
  @spec settle(map, [map], integer | nil) ::
          :keep | :ask | :delivered | {:queued | :unknown | :undelivered, term}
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
  defp sending(%{word: "refused", reason: why}, _given_up?), do: {:queued, {:refused, why}}
  defp sending(%{word: "unknown", reason: why}, _given_up?), do: {:unknown, why}
  defp sending(_open, true), do: {:unknown, :given_up}
  defp sending(_open, false), do: :keep

  defp refused?(own), do: match?(%{word: "refused"}, own)

  @doc """
  The `sent_at` of a row on its way to a host: a time that never comes, and none that is shown. A
  build from before this transport settles a `via` it does not know as a stream's row, and makes it
  due again unless its `sent_at` is still ahead. So after a step back such a build leaves the row
  `sending`, and sends it to nobody.
  """
  @spec held() :: pos_integer
  def held, do: 253_402_300_799_999
end
