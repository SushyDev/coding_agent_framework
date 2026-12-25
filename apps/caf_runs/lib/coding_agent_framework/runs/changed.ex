defmodule CodingAgentFramework.Runs.Changed do
  @moduledoc """
  The end line's words for what a run changed in its copy on another host (F-894, `RemoteRun.tla`'s
  `ChangeTold`). Nothing but the paths a fetch names comes back, and the next sync writes over the
  rest, so the wrapper prints them (`Runs`' wrapper reads the words after ` changed `). Pure.
  """

  @doc """
  The words for `changed`, as `Jobs.changed/1` answers it: none for a run that changed nothing or was
  not compared. A path's control characters are shown as `?`, so the line stays one line.

      iex> alias CodingAgentFramework.Runs.Changed
      iex> Changed.words({:ok, %{count: 2, paths: ["lib/a.ex", "b\\nc"]}})
      " changed 2 lib/a.ex, b?c"
      iex> Changed.words({:ok, %{count: 60, paths: ["a"]}})
      " changed 60 a and 59 more"
      iex> Changed.words({:unknown, "timeout"})
      " changed unknown"
      iex> Changed.words({:ok, %{count: 0, paths: []}}) <> Changed.words(:not_compared)
      ""
  """
  @spec words({:ok, map} | {:unknown, term} | :not_compared) :: String.t()
  def words({:ok, %{count: 0}}), do: ""

  def words({:ok, %{count: n, paths: paths}}) do
    more = if n > length(paths), do: " and #{n - length(paths)} more", else: ""
    " changed #{n} #{Enum.map_join(paths, ", ", &one_line/1)}#{more}"
  end

  def words({:unknown, _why}), do: " changed unknown"
  def words(:not_compared), do: ""

  defp one_line(path),
    do: String.replace(path, ~r/[[:cntrl:]]/, "?")
end
