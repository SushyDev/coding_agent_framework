defmodule CodingAgentFramework.MCP.Renamed do
  @moduledoc """
  The one table of the agents' tool names and arguments a rename removed, so that a session
  whose client read its tool list before the rename can still recover (`docs/design.md`,
  "Renamed tools").

  A client reads its tool list once, at its start. After the framework renames a tool, a
  running session still offers its agent the old name. A call of that name is refused with the
  new name, `{:renamed, old, new}`, and the answer carries a line that tells the agent to call
  `reload_tools`, then the new name. A renamed argument is refused the same way, as
  `{:renamed_argument, tool, old, new}`.

  The reload tool is the one exception: its old names stay working aliases, since a session
  whose list lacks `reload_tools` has no other way to refresh it. An alias is never listed in
  `tools/list`, so a new session sees only `reload_tools`.

  An entry stays until a later unit removes it, once every embedding app is pinned past the
  rename.

      iex> alias CodingAgentFramework.MCP.Renamed
      iex> Renamed.refusal("stop")
      {:renamed, "stop", "end"}
      iex> Renamed.refusal("frobnicate")
      {:unknown_tool, "frobnicate"}
      iex> Renamed.tool("reload")
      "reload_tools"
  """

  # Decisions: F-518, F-519, F-550, F-557.
  @tools %{"stop" => "end", "end_main" => "end"}
  @arguments %{{"answer", "dialog"} => "request"}
  @aliases %{"reload" => "reload_tools"}

  @doc """
  The name a call of `tool` runs as: the current tool for an alias, else `tool` itself.

      iex> CodingAgentFramework.MCP.Renamed.tool("end")
      "end"
  """
  @spec tool(String.t()) :: String.t()
  def tool(tool), do: Map.get(@aliases, tool, tool)

  @doc """
  The refusal of a call of `tool`, a name the endpoint does not serve: `{:renamed, old, new}`
  for a renamed tool, else `{:unknown_tool, tool}`.

      iex> CodingAgentFramework.MCP.Renamed.refusal("end_main")
      {:renamed, "end_main", "end"}
  """
  @spec refusal(String.t()) :: {:renamed, String.t(), String.t()} | {:unknown_tool, String.t()}
  def refusal(tool) do
    case @tools do
      %{^tool => new} -> {:renamed, tool, new}
      _ -> {:unknown_tool, tool}
    end
  end

  @doc """
  Checks `args` of a call of `tool` for an argument a rename removed. Answers `:ok`, or
  `{:refused, {:renamed_argument, tool, old, new}}` when `args` holds the old name, even beside
  the new one.

      iex> CodingAgentFramework.MCP.Renamed.arguments("answer", %{"dialog" => "r1"})
      {:refused, {:renamed_argument, "answer", "dialog", "request"}}
      iex> CodingAgentFramework.MCP.Renamed.arguments("answer", %{"request" => "r1"})
      :ok
  """
  @spec arguments(String.t(), map) ::
          :ok | {:refused, {:renamed_argument, String.t(), String.t(), String.t()}}
  def arguments(tool, args) when is_map(args) do
    Enum.find_value(@arguments, :ok, fn
      {{^tool, old}, new} when is_map_key(args, old) ->
        {:refused, {:renamed_argument, tool, old, new}}

      _other ->
        nil
    end)
  end

  @doc """
  Every name the table holds, old tools and aliases, which no app's tool may take: an app's
  tool of such a name would never be reached.

      iex> "reload" in CodingAgentFramework.MCP.Renamed.names()
      true
  """
  @spec names() :: [String.t()]
  def names, do: Map.keys(@tools) ++ Map.keys(@aliases)

  @doc """
  The line an agent reads after a refusal of a renamed tool or argument, or `nil` for any
  other outcome.

      iex> CodingAgentFramework.MCP.Renamed.hint({:refused, {:renamed, "stop", "end"}})
      "The tool `stop` is now `end`. Call `reload_tools` to read your tools again, then call `end`."
      iex> CodingAgentFramework.MCP.Renamed.hint({:ok, %{}})
      nil
  """
  @spec hint(term) :: String.t() | nil
  def hint({:refused, {:renamed, old, new}}),
    do:
      "The tool `#{old}` is now `#{new}`. " <>
        "Call `reload_tools` to read your tools again, then call `#{new}`."

  def hint({:refused, {:renamed_argument, tool, old, new}}),
    do:
      "The `#{tool}` argument `#{old}` is now `#{new}`. " <>
        "Call `reload_tools` to read your tools again, then call `#{tool}` with `#{new}`."

  def hint(_outcome), do: nil
end
