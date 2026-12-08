defmodule CodingAgentFramework.HomeMove.Journal do
  @moduledoc """
  The journal of a home's move (`model/tla/HomeMove.tla`'s `journal`): a text file in the new
  home, `caf-move.journal`. Its first line is `plan <JSON>`, the move it belongs to; each line
  after it is `entry <JSON>`, a fact a step found that a later step reads (a tree copied, a file
  the chown left alone), or `done <step>`, appended and synced once that step's work is done,
  never before.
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
      {:ok, %{plan: ~s({"a":1}), done: MapSet.new(["move 0"]), entries: []}}
  """

  @name "caf-move.journal"

  @doc "The journal's path in `new_home`."
  @spec path(String.t()) :: String.t()
  def path(new_home), do: Path.join(new_home, @name)

  @doc """
  Reads the journal: `{:ok, nil}` when there is none, `{:ok, %{plan:, done:, entries:}}`, or `{:refused,
  {:journal_unreadable, path}}` when its first line is not a plan.
  """
  @spec read(String.t()) ::
          {:ok, nil | %{plan: String.t(), done: MapSet.t(String.t()), entries: [map]}}
          | {:refused, term}
  def read(path) do
    case File.read(path) do
      {:error, :enoent} ->
        {:ok, nil}

      {:ok, text} ->
        lines = text |> String.split("\n") |> Enum.drop(-1)

        case lines do
          ["plan " <> plan | rest] ->
            {:ok,
             %{
               plan: plan,
               done: MapSet.new(for "done " <> step <- rest, do: step),
               entries: for("entry " <> entry <- rest, do: JSON.decode!(entry))
             }}

          _ ->
            {:refused, {:journal_unreadable, path}}
        end

      {:error, reason} ->
        {:refused, {:journal_unreadable, {path, reason}}}
    end
  end

  @doc """
  Writes a new journal holding `plan` alone, synced, made new: a journal already there is a
  `File.Error`. The caller syncs its directory.
  """
  @spec start(String.t(), String.t()) :: :ok
  def start(path, plan), do: File.write!(path, "plan #{plan}\n", [:sync, :exclusive])

  @doc "Appends `done <step>`, synced."
  @spec mark(String.t(), String.t()) :: :ok
  def mark(path, step), do: File.write!(path, "done #{step}\n", [:append, :sync])

  @doc "Appends `entry <JSON>`, synced: a fact of a step, written before the step's `done`."
  @spec record(String.t(), map) :: :ok
  def record(path, entry),
    do: File.write!(path, "entry #{JSON.encode!(entry)}\n", [:append, :sync])
end
