defmodule CodingAgentFramework.Refusals.Rule do
  @moduledoc ~S"""
  The narrowest permission rule Claude Code 2.1.322 accepts for exactly one refused call, from a
  refusal row's `tool_name` and `tool_input` (F-382's measure, built in F-384). Pure: it reads
  no file and writes none; the rules' writer (F-385) puts the text into the agent's
  `.claude/settings.local.json`.

  A rule is `Tool(content)`, or the bare `Tool`. The content is written as the bundle's own
  escaper writes it, `\` as `\\`, then `(` and `)` as `\(` and `\)`
  (`function A(e){return e.replaceAll("\\","\\\\").replaceAll("(","\\(")
  .replaceAll(")","\\)")}`), and `parse/1` reads it back as the bundle's `Z0` and `Er` do.

  | Tool | Rule | Refused `{:no_narrow_rule, reason}` |
  |---|---|---|
  | `Bash` | `Bash(<exact command>)` | `:empty_command`, a command empty or absent; `:star`, one with any `*`: unescaped it is a wildcard rule, at the end after `:` a prefix rule, and escaped (`\*`) it is held until a real test shows how an exact rule matches it (F-382's new-5, F-514's new-1) |
  | `Edit`, `Read` | `<Tool>(//<absolute path>)` | `:relative_path`, a path that is relative or absent; `:glob_path`, one with a glob character (`*`, `?`, `[`, `]`, `{`, `}`, `\`) |
  | `Write` | `Edit(//<absolute path>)` | as `Edit` |
  | an MCP tool, `mcp__<server>__<tool>` | its bare name | `:tool`, a name not of that shape |
  | `Artifact` | `Artifact(url:<url>)` | `:no_url`, a call with no `url` (a first publish): only the bare name covers it, which is wider than the call, so that is the operator's choice, not this function's |
  | any other | — | `:tool`, always |

  A file-writing call's rule is an `Edit` rule (F-588): 2.1.322 checks `Write` against `Edit`
  rules only, so a `Write(...)` rule matches nothing and the call goes on to auto mode's
  classifier. The CLI's own check of a settings file says so ("only Edit(path) rules are
  [matched by file permission checks]... Edit rules cover all file-editing tools"), and
  `caf_real`'s `ClassifierAllowTest` measures it. The `Edit` rule names the one path, so it is
  as narrow.

  A row whose input was cut (`tool_input_cut`) has no exact call to name, `:input_cut`, and one
  whose input is not a JSON object, or that names no tool, `:not_object`.

      iex> alias CodingAgentFramework.Refusals.Rule
      iex> Rule.text(%{tool_name: "Bash", tool_input: ~s({"command":"mix test"})})
      {:ok, "Bash(mix test)"}
      iex> Rule.text(%{tool_name: "Bash", tool_input: ~s|{"command":"echo (a) \\\\ b"}|})
      {:ok, "Bash(echo \\(a\\) \\\\ b)"}
      iex> Rule.text(%{tool_name: "Bash", tool_input: ~s({"command":"rm *.log"})})
      {:refused, {:no_narrow_rule, :star}}
      iex> Rule.text(%{tool_name: "Bash", tool_input: ~s({"command":"git status:*"})})
      {:refused, {:no_narrow_rule, :star}}
      iex> Rule.text(%{tool_name: "Edit", tool_input: ~s({"file_path":"/w/lib/a.ex"})})
      {:ok, "Edit(//w/lib/a.ex)"}
      iex> Rule.text(%{tool_name: "Write", tool_input: ~s|{"file_path":"/w/notes (1).md"}|})
      {:ok, "Edit(//w/notes \\(1\\).md)"}
      iex> Rule.text(%{tool_name: "Read", tool_input: ~s({"file_path":"lib/a.ex"})})
      {:refused, {:no_narrow_rule, :relative_path}}
      iex> Rule.text(%{tool_name: "Read", tool_input: ~s({"file_path":"/w/lib/*.ex"})})
      {:refused, {:no_narrow_rule, :glob_path}}
      iex> Rule.text(%{tool_name: "mcp__caf__look", tool_input: ~s({"agent":"a"})})
      {:ok, "mcp__caf__look"}
      iex> Rule.text(%{tool_name: "Artifact", tool_input: ~s({"url":"https://claude.ai/artifact/x1"})})
      {:ok, "Artifact(url:https://claude.ai/artifact/x1)"}
      iex> Rule.text(%{tool_name: "Artifact", tool_input: ~s({"file_path":"/w/page.html"})})
      {:refused, {:no_narrow_rule, :no_url}}
      iex> Rule.text(%{tool_name: "WebFetch", tool_input: ~s({"url":"https://example.com"})})
      {:refused, {:no_narrow_rule, :tool}}
      iex> Rule.text(%{tool_name: "Bash", tool_input: ~s({"command":"ls"}), tool_input_cut: true})
      {:refused, {:no_narrow_rule, :input_cut}}
  """

  @globs ~w(* ? [ ] { } \\)
  # The bundle's `nxs` (its `Rxr` and the shells after it): an allow rule that names one of these
  # as the whole command is set aside as dangerous when auto mode starts (`ite`, `xxr`).
  @interpreters ["python", "python3", "python2", "node", "deno", "tsx", "ruby", "perl", "php"] ++
                  ["lua", "npx", "bunx", "npm run", "yarn run", "pnpm run", "bun run", "bash"] ++
                  ["sh", "ssh", "zsh", "fish", "eval", "exec", "env", "xargs", "sudo"]

  @typedoc "Why no rule names exactly one call; the module's table says each."
  @type reason ::
          :input_cut
          | :not_object
          | :empty_command
          | :star
          | :relative_path
          | :glob_path
          | :no_url
          | :tool

  @typedoc "What an allow of a refused call answers before it reads any state (`verdict/1`)."
  @type verdict ::
          {:ok, String.t()}
          | {:refused, :classifier_only | :input_cut | {:no_narrow_rule, reason}}

  @doc """
  The narrowest rule for the refused call `row`: `{:ok, text}` or `{:refused, {:no_narrow_rule,
  reason}}`. `row` has `tool_name` and `tool_input`, the input as the refusal row keeps it (JSON
  text) or already decoded, and may have `tool_input_cut`.
  """
  @spec text(map) :: {:ok, String.t()} | {:refused, {:no_narrow_rule, reason}}
  def text(%{tool_name: tool, tool_input: input} = row) when is_binary(tool) do
    with {:ok, input} <- whole(row, input),
         {:ok, _} = ok <- rule(tool, input) do
      ok
    else
      {:error, reason} -> {:refused, {:no_narrow_rule, reason}}
    end
  end

  def text(_row), do: {:refused, {:no_narrow_rule, :not_object}}

  @doc """
  Whether an allow of the refused call `row` can name it, as the operator's allow
  (`Refusals.allow_action/5`, `Refusals.decide_held/6`) answers before it reads any state. So an
  app shows the verdict before the press (F-514): refusal rows and `denied` prompts carry it as
  `rule`. `{:ok, text}` is the rule an allow writes. `{:refused, :classifier_only}`
  (`classifier_only?/1`), `{:refused, :input_cut}`, or `text/1`'s `{:refused, {:no_narrow_rule,
  reason}}` is the refusal it answers.

      iex> alias CodingAgentFramework.Refusals.Rule
      iex> Rule.verdict(%{tool_name: "Bash", tool_input: ~s({"command":"mix test"})})
      {:ok, "Bash(mix test)"}
      iex> Rule.verdict(%{tool_name: "Bash", tool_input: ~s({"command":"node"})})
      {:refused, :classifier_only}
      iex> Rule.verdict(%{tool_name: "Bash", tool_input: ~s({"command":"node -e 'a*'"})})
      {:refused, {:no_narrow_rule, :star}}
  """
  @spec verdict(map) :: verdict
  def verdict(row) do
    cond do
      classifier_only?(row) -> {:refused, :classifier_only}
      row[:tool_input_cut] == true -> {:refused, :input_cut}
      true -> text(row)
    end
  end

  @doc """
  Whether a held denial of call `row` can be allowed once (F-660), from the call alone: `:ok`,
  or `{:refused, :classifier_only}` or `{:refused, :input_cut}`. A grant names the whole input,
  not a rule's text, so every `{:no_narrow_rule, _}` call is `:ok`. A cut input is refused
  since the operator sees only part of what would run. A tool the classifier alone reviews is
  refused since a hook's ask for it was not measured (F-659's new-4).

      iex> alias CodingAgentFramework.Refusals.Rule
      iex> Rule.once(%{tool_name: "Bash", tool_input: ~s({"command":"rm *.log"})})
      :ok
      iex> Rule.once(%{tool_name: "Bash", tool_input: ~s({"command":"node"})})
      {:refused, :classifier_only}
  """
  @spec once(map) :: :ok | {:refused, :classifier_only | :input_cut}
  def once(row) do
    cond do
      classifier_only?(row) -> {:refused, :classifier_only}
      row[:tool_input_cut] == true -> {:refused, :input_cut}
      true -> :ok
    end
  end

  @doc """
  Whether Claude Code 2.1.322 would set aside any allow rule for the refused call `row`, so the
  auto mode classifier still reviews it (F-382's "Auto mode's classifier and allow rules";
  F-385): the tool declares `classifierOnly()` (in 2.1.322 only `SubagentHandback`), or the
  rule is one `ite` calls dangerous. For an exact `Bash` rule that is a command that, trimmed
  and in lower case, is one of the shells and interpreters of the bundle's list (`xxr` over
  `nxs`); its other cases need a `*`, which `text/1` refuses anyway.

      iex> alias CodingAgentFramework.Refusals.Rule
      iex> Rule.classifier_only?(%{tool_name: "SubagentHandback", tool_input: ~s({"message":"x"})})
      true
      iex> Rule.classifier_only?(%{tool_name: "Bash", tool_input: ~s({"command":" Python3 "})})
      true
      iex> Rule.classifier_only?(%{tool_name: "Bash", tool_input: ~s({"command":"python3 a.py"})})
      false
  """
  @spec classifier_only?(map) :: boolean
  def classifier_only?(%{tool_name: "SubagentHandback"}), do: true

  def classifier_only?(%{tool_name: "Bash", tool_input: input}) do
    case decode(input) do
      {:ok, %{"command" => command}} when is_binary(command) ->
        String.downcase(String.trim(command)) in @interpreters

      _ ->
        false
    end
  end

  def classifier_only?(_row), do: false

  @doc """
  A rule's text read back as Claude Code 2.1.322 reads it (`Z0`, `Er`, `g2s`): the first `(`
  and the last `)` that no odd run of `\\` escapes, the content unescaped (`\\(` and `\\)`, then
  `\\\\`); an empty or `*` content, or none, is the bare tool. `{:ok, {tool, content | nil}}`,
  or `{:refused, :malformed}` when the `)` is not the last character or the name holds a
  parenthesis.

      iex> CodingAgentFramework.Refusals.Rule.parse("Bash(echo \\\\(a\\\\))")
      {:ok, {"Bash", "echo (a)"}}
      iex> CodingAgentFramework.Refusals.Rule.parse("mcp__caf__look")
      {:ok, {"mcp__caf__look", nil}}
      iex> CodingAgentFramework.Refusals.Rule.parse("Bash(a) b")
      {:refused, :malformed}
  """
  @spec parse(String.t()) :: {:ok, {String.t(), String.t() | nil}} | {:refused, :malformed}
  def parse(text) when is_binary(text) do
    chars = String.codepoints(text)
    {open, close} = {List.first(unescaped(chars, "(")), List.last(unescaped(chars, ")"))}
    name = if open, do: Enum.join(Enum.take(chars, open)), else: ""

    cond do
      is_nil(open) and is_nil(close) ->
        {:ok, {text, nil}}

      is_nil(open) or is_nil(close) or close <= open or close != length(chars) - 1 or
          String.contains?(name, ["(", ")"]) ->
        {:refused, :malformed}

      true ->
        raw = chars |> Enum.slice((open + 1)..(close - 1)//1) |> Enum.join()
        {:ok, {name, content(raw)}}
    end
  end

  defp content(raw) when raw in ["", "*"], do: nil

  defp content(raw),
    do:
      raw
      |> String.replace("\\(", "(")
      |> String.replace("\\)", ")")
      |> String.replace("\\\\", "\\")

  # The indexes of `char` with an even run of `\` before it, ascending, as the bundle's `E`, `C`
  # and `sGs` find one: in one pass, so a 16 KiB command costs its length and no more.
  defp unescaped(chars, char) do
    {found, _run, _i} =
      Enum.reduce(chars, {[], 0, 0}, fn c, {found, run, i} ->
        found = if c == char and rem(run, 2) == 0, do: [i | found], else: found
        {found, if(c == "\\", do: run + 1, else: 0), i + 1}
      end)

    Enum.reverse(found)
  end

  defp decode(input) when is_binary(input), do: JSON.decode(input)
  defp decode(%{} = input), do: {:ok, input}
  defp decode(_), do: :error

  defp whole(%{tool_input_cut: true}, _input), do: {:error, :input_cut}

  defp whole(_row, input) do
    case decode(input) do
      {:ok, %{} = input} -> {:ok, input}
      _ -> {:error, :not_object}
    end
  end

  defp rule("Bash", %{"command" => command}) when is_binary(command) and command != "" do
    # The bundle's `S4e`: `:*` at the end is a prefix rule, an unescaped `*` a wildcard. An
    # escaped `\*` is refused too until a real test shows how an exact rule matches it (F-382's
    # new-5; `caf_real`'s `EscapedStarTest` measures it): the safe side for a permission rule.
    if String.contains?(command, "*"),
      do: {:error, :star},
      else: {:ok, "Bash(#{escape(command)})"}
  end

  defp rule("Bash", _input), do: {:error, :empty_command}

  defp rule(tool, %{"file_path" => "/" <> _ = path}) when tool in ~w(Edit Write Read) do
    # `//` is an absolute path (`cyo`); its pattern reads `\x` and `[x]` as escapes, so a path
    # with a glob character would match more, or less, than itself.
    if String.contains?(path, @globs),
      do: {:error, :glob_path},
      else: {:ok, "#{rule_tool(tool)}(/#{escape(path)})"}
  end

  defp rule(tool, _input) when tool in ~w(Edit Write Read), do: {:error, :relative_path}

  defp rule("mcp__" <> rest = tool, _input) do
    if rest =~ ~r/\A[A-Za-z0-9_-]+__[A-Za-z0-9_-]+\z/, do: {:ok, tool}, else: {:error, :tool}
  end

  defp rule("Artifact", %{"url" => url}) when is_binary(url) and url != "",
    do: {:ok, "Artifact(#{escape("url:" <> url)})"}

  defp rule("Artifact", _input), do: {:error, :no_url}

  defp rule(_tool, _input), do: {:error, :tool}

  # The bundle's `$n` maps the file-editing check to `Edit` rules alone (F-588).
  defp rule_tool("Write"), do: "Edit"
  defp rule_tool(tool), do: tool

  defp escape(content),
    do:
      content
      |> String.replace("\\", "\\\\")
      |> String.replace("(", "\\(")
      |> String.replace(")", "\\)")
end
