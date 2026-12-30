defmodule CodingAgentFramework.Acts.Waits do
  @moduledoc """
  The starts that waited because every usable account was at its limit, as `Delegates` records
  them: one `limited` act each time a start begins to wait for a new time.
  """

  alias CodingAgentFramework.Store.Page

  @doc """
  The waits in the file at `path`, oldest first (`Store.Page.read/3`'s query). Each has `at`,
  when it began (ms), `delegate`, `project`, `model` and `until`, what it waits for (ms).

      Waits.read(path, from: since)
  """
  @spec read(String.t(), keyword | map) :: {:ok, map} | {:refused, term}
  def read(path, query) do
    spec = [table: "acts", time: :claimed_at, where: "act = 'limited'"]

    with {:ok, page} <- Page.read(path, query, spec ++ [columns: [:target, :detail]]),
         do: {:ok, %{page | rows: Enum.map(page.rows, &wait/1)}}
  end

  defp wait(row) do
    detail = JSON.decode!(row.detail)
    said = Map.new(~w(project model until)a, &{&1, detail[Atom.to_string(&1)]})
    Map.merge(said, %{at: row.claimed_at, delegate: row.target})
  end
end
