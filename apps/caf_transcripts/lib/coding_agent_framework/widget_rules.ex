defmodule CodingAgentFramework.WidgetRules do
  @moduledoc """
  The behavior of an app's widget rules (F-478; `docs/design.md`, "Widgets"). The config
  names them as data, `widget_rules: {module, opts}`, as it names the app's other callbacks.

  - `rules/3` takes a tool call's `pair`, `%{tool, input, result, is_error, tool_use_id, at}`
    (`at` the result's time), the `context`, `%{agent, session, project, cwd, rules_version}`,
    and `opts`. It answers `{:ok, specs}`, each `%{kind: "show." <> _, data: map}`
    (`CodingAgentFramework.Widget.show/3` checks it), or `{:refused, reason}`.
  - `version/1` takes `opts` and answers the rules' version, any term. An answer is kept by
    the call's id, the module, its options and that version, so rules that answer a new
    version are asked again. A version that raises or runs past the bound is each call's
    problem, `{:version, why}`, and no call gets a widget.

      defmodule App.Shows do
        @behaviour CodingAgentFramework.WidgetRules

        def rules(%{tool: "mcp__app__show_image", input: input}, _context, _opts),
          do: {:ok, [%{kind: "show.image", data: %{path: input["path"]}}]}

        def rules(_pair, _context, _opts), do: {:ok, []}

        def version(opts), do: Keyword.get(opts, :version, 1)
      end
  """

  @callback rules(pair :: map, context :: map, opts :: term) ::
              {:ok, [map]} | {:refused, term}
  @callback version(opts :: term) :: term

  @doc """
  Whether `module` implements both callbacks.

      iex> CodingAgentFramework.WidgetRules.implemented?(Enum)
      false
      iex> CodingAgentFramework.WidgetRules.implemented?(NoSuchModule)
      false
  """
  @spec implemented?(module) :: boolean
  def implemented?(module) when is_atom(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :rules, 3) and
      function_exported?(module, :version, 1)
  end
end
