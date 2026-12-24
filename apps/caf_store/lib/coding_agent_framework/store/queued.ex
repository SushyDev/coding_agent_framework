defmodule CodingAgentFramework.Store.Queued do
  @moduledoc """
  One check for the cues queued before it (F-860, `model/tla/CueMerge.tla`). A part whose cue
  runs a check that reads afresh calls `take/1` as the check starts, before its first read:
  the check answers every copy of the cue queued until then, and a cue that comes after the
  read stays queued and brings one more check. A part that ran one whole check per message
  grew its mailbox without bound whenever cues came faster than a check ended.

  A check that took its cues and then could not read leaves nothing else to bring the next
  one, so it arms a bounded timer with `again/4`. The timer is not an immediate message to
  itself, so a store held for long makes no busy loop.

      def handle_info(:check, s) do
        Queued.take(:check)
        {outcome, s} = check_now(s)
        {:noreply, %{s | again: Queued.again(outcome, s.again, :check, s.again_after)}}
      end

  A cast is queued as `{:"$gen_cast", message}`; `take/1` takes it by that form.

  It sits in `caf_store` beside `Store.Skip`, the other rule of a part's tick, because every
  part that checks on a cue already uses this app; it touches no store itself.
  """

  @doc """
  Takes every copy of `message` queued in the calling process's mailbox, and answers how many
  it took. It never waits: a mailbox with none answers 0 at once.

      iex> send(self(), :check)
      iex> send(self(), :other)
      iex> send(self(), :check)
      iex> CodingAgentFramework.Store.Queued.take(:check)
      2
      iex> receive do: (m -> m)
      :other
  """
  @spec take(term) :: non_neg_integer
  def take(message), do: take(message, 0)

  defp take(message, n) do
    receive do
      ^message -> take(message, n + 1)
    after
      0 -> n
    end
  end

  @doc """
  After a check whose `outcome` is not `{:ok, _}`, arms one `message` to the calling process in
  `ms`, and answers its timer. A timer `ref` it armed before and still pending is kept, so one
  is pending at a time. After `{:ok, _}`, answers `ref` as it is: the next cue or tick brings
  the next check.

      iex> alias CodingAgentFramework.Store.Queued
      iex> Queued.again({:ok, %{}}, nil, :check, 50)
      nil
      iex> ref = Queued.again({:unknown, :timeout}, nil, :check, 50)
      iex> Queued.again({:refused, :busy}, ref, :check, 50) == ref
      true
      iex> receive do: (:check -> :came), after: (1_000 -> :none)
      :came
  """
  @spec again(term, reference | nil, term, pos_integer) :: reference | nil
  def again({:ok, _}, ref, _message, _ms), do: ref

  def again(_failed, ref, message, ms) when is_integer(ms) and ms > 0 do
    if is_reference(ref) and is_integer(Process.read_timer(ref)),
      do: ref,
      else: Process.send_after(self(), message, ms)
  end
end
