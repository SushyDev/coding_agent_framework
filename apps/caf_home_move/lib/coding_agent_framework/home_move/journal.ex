defmodule CodingAgentFramework.HomeMove.Journal do
  @moduledoc """
  The journal of a home's move (`model/tla/HomeMove.tla`'s `journal`): a text file in the new
  home, `caf-move.journal`. Its first line is `plan <JSON>`, the move it belongs to; each line
  after it is `done <step>`, appended and synced once that step's work is done, never before.
  A run that dies is started again and skips each step the journal holds.

  A line not ended by a newline is one a run that died was writing, and is not read: its step
  is done again, as every step is idempotent.

      iex> alias CodingAgentFramework.HomeMove.Journal
      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> path = Journal.path(dir)
      iex> Journal.read(path)
      {:ok, nil}
      iex> :ok = Journal.start(path, ~s({"a":1}))
      iex> :ok = Journal.mark(path, "move 0")
      iex> Journal.read(path)
      {:ok, %{plan: ~s({"a":1}), done: MapSet.new(["move 0"])}}
  """

  @name "caf-move.journal"

  @doc "The journal's path in `new_home`."
  @spec path(String.t()) :: String.t()
  def path(new_home), do: Path.join(new_home, @name)

  @doc """
  Reads the journal: `{:ok, nil}` when there is none, `{:ok, %{plan:, done:}}`, or `{:refused,
  {:journal_unreadable, path}}` when its first line is not a plan.
  """
  @spec read(String.t()) ::
          {:ok, nil | %{plan: String.t(), done: MapSet.t(String.t())}} | {:refused, term}
  def read(path) do
    case File.read(path) do
      {:error, :enoent} ->
        {:ok, nil}

      {:ok, text} ->
        lines = text |> String.split("\n") |> Enum.drop(-1)

        case lines do
          ["plan " <> plan | rest] ->
            {:ok, %{plan: plan, done: MapSet.new(for "done " <> step <- rest, do: step)}}

          _ ->
            {:refused, {:journal_unreadable, path}}
        end

      {:error, reason} ->
        {:refused, {:journal_unreadable, {path, reason}}}
    end
  end

  @doc "Writes a new journal holding `plan` alone, synced."
  @spec start(String.t(), String.t()) :: :ok
  def start(path, plan), do: File.write!(path, "plan #{plan}\n", [:sync])

  @doc "Appends `done <step>`, synced."
  @spec mark(String.t(), String.t()) :: :ok
  def mark(path, step), do: File.write!(path, "done #{step}\n", [:append, :sync])
end
