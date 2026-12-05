defmodule CodingAgentFramework.InjectedTurns do
  @moduledoc """
  Reads the prompts Claude Code 2.1.322 writes into a turn itself (F-430c), kept in this app's
  `priv/injected/` with each one's source in its `SOURCES.md`. The tests of every part that tells
  a person's typing from Claude Code's own turn read the same files.

      iex> "subagent_handback" in Map.keys(CodingAgentFramework.InjectedTurns.all())
      true
  """

  @doc "Every fixture's text, by its file's base name."
  @spec all() :: %{String.t() => String.t()}
  def all do
    Path.join(Application.app_dir(:caf_test, "priv"), "injected/*.txt")
    |> Path.wildcard()
    |> Map.new(&{Path.basename(&1, ".txt"), File.read!(&1)})
  end

  @doc "One fixture's text, by its base name: `read(\"task_notification\")`."
  @spec read(String.t()) :: String.t()
  def read(name), do: Map.fetch!(all(), name)
end
