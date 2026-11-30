defmodule CodingAgentFramework.Refusals.RuleTest do
  @moduledoc """
  The narrowest rule for a refused call (F-384): each shape and each refusal, and every rule
  made read back, by Claude Code 2.1.322's grammar (`Rule.parse/1`), as the same tool and the
  content that names exactly the call.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.Refusals.Rule

  doctest Rule

  defp row(tool, input), do: %{tool_name: tool, tool_input: JSON.encode!(input)}

  test "each shape, from a refusal row as Refusals keeps it" do
    assert Rule.text(row("Bash", %{"command" => "mix test --only real"})) ==
             {:ok, "Bash(mix test --only real)"}

    # An escaped star is no wildcard, as the bundle's `sGs` reads it.
    assert Rule.text(row("Bash", %{"command" => ~S(echo \*)})) == {:ok, ~S"Bash(echo \\*)"}
    assert Rule.text(row("Edit", %{"file_path" => "/w/a.ex"})) == {:ok, "Edit(//w/a.ex)"}
    assert Rule.text(row("Write", %{"file_path" => "/w/b.md"})) == {:ok, "Write(//w/b.md)"}

    assert Rule.text(row("Read", %{"file_path" => "/w/c (2).txt"})) ==
             {:ok, ~S"Read(//w/c \(2\).txt)"}

    assert Rule.text(row("mcp__caf__ask", %{})) == {:ok, "mcp__caf__ask"}

    assert Rule.text(row("Artifact", %{"url" => "https://claude.ai/artifact/a(1)"})) ==
             {:ok, ~S"Artifact(url:https://claude.ai/artifact/a\(1\))"}

    # A row's input already decoded is read the same.
    assert Rule.text(%{tool_name: "Bash", tool_input: %{"command" => "ls"}}) == {:ok, "Bash(ls)"}
  end

  test "each refusal of a call no rule names exactly" do
    refused = {:refused, :no_narrow_rule}

    for {tool, input} <- [
          {"Bash", %{"command" => "rm -rf *"}},
          {"Bash", %{"command" => ~S(echo \\*)}},
          {"Bash", %{"command" => "npm run:*"}},
          {"Bash", %{"command" => ""}},
          {"Bash", %{}},
          {"Edit", %{"file_path" => "lib/a.ex"}},
          {"Write", %{"file_path" => "/w/{a,b}.ex"}},
          {"Read", %{"file_path" => "/w/a?.ex"}},
          {"Read", %{"file_path" => "/w/[ab].ex"}},
          {"Edit", %{"file_path" => ~S(/w/a\b.ex)}},
          {"mcp__caf", %{}},
          {"mcp__caf__look(x)", %{}},
          {"Artifact", %{"type_url" => "https://claude.ai/type/t"}},
          {"Artifact", %{"url" => ""}},
          {"Agent", %{"prompt" => "go"}},
          {"WebSearch", %{"query" => "q"}}
        ] do
      assert Rule.text(row(tool, input)) == refused, inspect({tool, input})
    end

    # An input that was cut, or is not an object, names no exact call.
    assert Rule.text(%{tool_name: "Bash", tool_input: ~s({"command":"ls"}), tool_input_cut: true}) ==
             refused

    assert Rule.text(%{tool_name: "Bash", tool_input: ~s({"command":"l)}) == refused
    assert Rule.text(%{tool_name: "Bash", tool_input: ~s(["ls"])}) == refused
    assert Rule.text(%{tool_name: nil, tool_input: "{}"}) == refused
  end

  test "the grammar reads the bare name, the content and a malformed rule as the bundle does" do
    assert Rule.parse("Bash") == {:ok, {"Bash", nil}}
    assert Rule.parse("Bash()") == {:ok, {"Bash", nil}}
    assert Rule.parse("Bash(*)") == {:ok, {"Bash", nil}}
    assert Rule.parse(~S"Bash(a \\\) b)") == {:ok, {"Bash", ~S"a \) b"}}
    assert Rule.parse("Bash(a") == {:refused, :malformed}
    assert Rule.parse("Read(x(y)") == {:ok, {"Read", "x(y"}}
    assert Rule.parse("Re)ad(x)") == {:refused, :malformed}
    assert Rule.parse(~S"Bash(a\)") == {:refused, :malformed}
  end

  # Text with the characters the escapes are about, and others.
  defp text, do: string([?a..?z, ?\s, ?\\, ?(, ?), ?:, ?/, ?., ?-, ?é], min_length: 1)

  property "every rule made reads back as its tool and the call's own content" do
    check all command <- text(),
              path <- text(),
              url <- text(),
              server <- string(:alphanumeric, min_length: 1),
              name <- string(:alphanumeric, min_length: 1) do
      cases = [
        {"Bash", %{"command" => command}, command},
        {"Edit", %{"file_path" => "/" <> path}, "//" <> path},
        {"Write", %{"file_path" => "/" <> path}, "//" <> path},
        {"Read", %{"file_path" => "/" <> path}, "//" <> path},
        {"Artifact", %{"url" => url}, "url:" <> url},
        {"mcp__#{server}__#{name}", %{"x" => command}, nil}
      ]

      for {tool, input, content} <- cases do
        case Rule.text(row(tool, input)) do
          {:ok, rule} ->
            assert Rule.parse(rule) == {:ok, {tool, content}}, rule

          {:refused, :no_narrow_rule} ->
            # Only a path with `\` is refused here: the text holds no other glob or star.
            assert tool in ~w(Edit Write Read) and String.contains?(path, "\\")
        end
      end
    end
  end
end
