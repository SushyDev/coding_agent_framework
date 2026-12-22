defmodule CodingAgentFramework.Recoveries.Cut do
  @moduledoc """
  A healer's restart cut (F-192): the claims its actor wrote, or a person's it took, and did not
  act on, which `Acts.interrupt/2` marks interrupted. Each such row goes to `on_row`, since its
  state is a person's now.

  A healer takes its cut after its start, not in `init/1` (F-739, the design's "A start waits
  on nothing"), and no check acts before it is taken. While `Acts` does not answer, the healer
  runs on and each check asks again: its checks are periodic, so the next one is the next try.
  The healer's state holds `cut:`, `:owed` at the start, `:done` once taken, or the last answer
  that was not `{:ok, _}`, which is logged.

      s = Cut.take(s, &ask(s, &1, :interrupted))
      s.cut
      #=> :done
  """

  require Logger

  alias CodingAgentFramework.Acts

  @doc "Takes the cut of `s.actor` in `s.acts` once, as the module's doc says."
  @spec take(map, (map -> term)) :: map
  def take(%{cut: :done} = s, _on_row), do: s

  def take(s, on_row) do
    case Acts.interrupt(s.acts, s.actor) do
      {:ok, ids} ->
        for id <- ids, {:ok, row} <- [Acts.get(s.acts, id)], do: on_row.(row)
        %{s | cut: :done}

      other ->
        Logger.warning("caf: #{s.actor}'s restart cut is not taken yet: #{inspect(other)}")
        %{s | cut: other}
    end
  end
end
