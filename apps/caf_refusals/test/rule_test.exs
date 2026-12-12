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

    assert Rule.text(row("Edit", %{"file_path" => "/w/a.ex"})) == {:ok, "Edit(//w/a.ex)"}
    # A Write's rule is an Edit rule: 2.1.322 matches no `Write(...)` rule (F-588).
    assert Rule.text(row("Write", %{"file_path" => "/w/b.md"})) == {:ok, "Edit(//w/b.md)"}

    assert Rule.text(row("Read", %{"file_path" => "/w/c (2).txt"})) ==
             {:ok, ~S"Read(//w/c \(2\).txt)"}

    assert Rule.text(row("mcp__caf__ask", %{})) == {:ok, "mcp__caf__ask"}

    assert Rule.text(row("Artifact", %{"url" => "https://claude.ai/artifact/a(1)"})) ==
             {:ok, ~S"Artifact(url:https://claude.ai/artifact/a\(1\))"}

    # A row's input already decoded is read the same.
    assert Rule.text(%{tool_name: "Bash", tool_input: %{"command" => "ls"}}) == {:ok, "Bash(ls)"}
  end

  test "each refusal of a call no rule names exactly, with its reason" do
    for {reason, tool, input} <- [
          {:star, "Bash", %{"command" => "rm -rf *"}},
          {:star, "Bash", %{"command" => ~S(echo \\*)}},
          # An escaped star too, held until a real test shows how it matches (F-382's new-5).
          {:star, "Bash", %{"command" => ~S(echo \*)}},
          {:star, "Bash", %{"command" => "npm run:*"}},
          # The call the operator could not allow (F-514): a regular expression's star.
          {:star, "Bash", %{"command" => ~S|node -e 'x.match(/a[^\n]*b/)'|}},
          {:empty_command, "Bash", %{"command" => ""}},
          {:empty_command, "Bash", %{}},
          {:relative_path, "Edit", %{"file_path" => "lib/a.ex"}},
          {:relative_path, "Read", %{}},
          {:glob_path, "Write", %{"file_path" => "/w/{a,b}.ex"}},
          {:glob_path, "Read", %{"file_path" => "/w/a?.ex"}},
          {:glob_path, "Read", %{"file_path" => "/w/[ab].ex"}},
          {:glob_path, "Edit", %{"file_path" => ~S(/w/a\b.ex)}},
          {:tool, "mcp__caf", %{}},
          {:tool, "mcp__caf__look(x)", %{}},
          {:no_url, "Artifact", %{"type_url" => "https://claude.ai/type/t"}},
          {:no_url, "Artifact", %{"url" => ""}},
          {:tool, "Agent", %{"prompt" => "go"}},
          {:tool, "WebSearch", %{"query" => "q"}}
        ] do
      assert Rule.text(row(tool, input)) == {:refused, {:no_narrow_rule, reason}},
             inspect({tool, input})
    end

    # An input that was cut, or is not an object, names no exact call.
    assert Rule.text(%{tool_name: "Bash", tool_input: ~s({"command":"ls"}), tool_input_cut: true}) ==
             {:refused, {:no_narrow_rule, :input_cut}}

    for row <- [
          %{tool_name: "Bash", tool_input: ~s({"command":"l)},
          %{tool_name: "Bash", tool_input: ~s(["ls"])},
          %{tool_name: "Bash", tool_input: nil},
          %{tool_name: nil, tool_input: "{}"}
        ],
        do: assert(Rule.text(row) == {:refused, {:no_narrow_rule, :not_object}}, inspect(row))
  end

  test "the verdict is what an allow answers from the call alone, in the allow's order" do
    assert Rule.verdict(row("Bash", %{"command" => "mix test"})) == {:ok, "Bash(mix test)"}

    # An interpreter alone is a rule auto mode sets aside; with arguments it is a rule.
    assert Rule.verdict(row("Bash", %{"command" => "node"})) == {:refused, :classifier_only}
    assert Rule.verdict(row("Bash", %{"command" => "node -e 1"})) == {:ok, "Bash(node -e 1)"}

    assert Rule.verdict(row("SubagentHandback", %{"message" => "x"})) ==
             {:refused, :classifier_only}

    # A cut input is the allow's own refusal, ahead of the rule's.
    assert Rule.verdict(%{tool_name: "Bash", tool_input: ~s({"command":"l), tool_input_cut: true}) ==
             {:refused, :input_cut}

    assert Rule.verdict(row("Bash", %{"command" => "rm *.log"})) ==
             {:refused, {:no_narrow_rule, :star}}

    assert Rule.verdict(row("Read", %{"file_path" => "a.ex"})) ==
             {:refused, {:no_narrow_rule, :relative_path}}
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
      # Each case: the call's tool, its input, the rule's tool and the rule's content. A Write
      # call's rule is an Edit rule (F-588).
      cases = [
        {"Bash", %{"command" => command}, "Bash", command},
        {"Edit", %{"file_path" => "/" <> path}, "Edit", "//" <> path},
        {"Write", %{"file_path" => "/" <> path}, "Edit", "//" <> path},
        {"Read", %{"file_path" => "/" <> path}, "Read", "//" <> path},
        {"Artifact", %{"url" => url}, "Artifact", "url:" <> url},
        {"mcp__#{server}__#{name}", %{"x" => command}, "mcp__#{server}__#{name}", nil}
      ]

      for {call, input, tool, content} <- cases do
        case Rule.text(row(call, input)) do
          {:ok, rule} ->
            assert Rule.parse(rule) == {:ok, {tool, content}}, rule

          {:refused, {:no_narrow_rule, :glob_path}} ->
            # Only a path with `\` is refused here: the text holds no other glob or star.
            assert call in ~w(Edit Write Read) and String.contains?(path, "\\")
        end
      end
    end
  end
end
