defmodule CodingAgentFramework.Acts.Waits do
  @moduledoc """
  The starts that waited because every usable account was at its limit, as `Delegates` records
  them: one `limited` act each time a start begins to wait for a new time.
  """

  alias CodingAgentFramework.Store.Page

  @doc """
  The waits in the file at `path`, oldest first (`Store.Page.read/3`'s `from:`, `until:`,
  `limit:` and `next:`). Each has `at`, when the start began to wait (ms), `project`, `model`,
  `delegate` (its name), `until`, the time it waits for (ms), and `actor`.

      Waits.read(path, from: since)
      #=> {:ok, %{rows: [%{delegate: "app-unit", until: 1800000000000, ...}], next: nil}}
  """
  @spec read(String.t(), keyword | map) :: {:ok, map} | {:refused, term}
  def read(path, query) do
    with {:ok, page} <-
           Page.read(path, query,
             table: "acts",
             time: :claimed_at,
             where: "act = 'limited'",
             columns: [:actor, :target, :detail]
           ),
         do: {:ok, %{page | rows: Enum.map(page.rows, &wait/1)}}
  end

  defp wait(row) do
    detail = JSON.decode!(row.detail)

    %{
      at: row.claimed_at,
      actor: row.actor,
      delegate: row.target,
      project: detail["project"],
      model: detail["model"],
      until: detail["until"]
    }
  end
end
