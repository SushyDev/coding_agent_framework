defmodule CodingAgentFramework.Intake.Injected do
  @moduledoc """
  Finds the text a person typed in a prompt by removing every block Claude Code itself writes
  into a user turn (F-430c; `docs/design.md`, "Which prompt is a request"; read by `Records.Requests` and `Interventions`). A pure module.

  Each shape is read from the pinned release, 2.1.322:

  - **An envelope**: a block `<tag …>…</tag>` whose tag is one of the release's harness envelope
    tags (its list of them, which it neutralizes in text that is not its own), the channel tag
    and `system-reminder`. A cross-session message (`<cross-session-message from="…">`) and a
    Stop hook's feedback (`<system-reminder>` holding `Stop hook blocking error from command
    "…": …`) are envelopes.
  - **A task notification**: `<task-notification>` at a line's start, its fields, and the text
    the release writes after its close (a check-in, a review's findings). The release batches a
    notification only with another bare notification, and one with text after its close with
    none, never with a typed prompt. So all from the first notification to the prompt's end is
    injected, and a person's text before it is kept.
  - **A peer's frame**: the line the release puts before a message from another session
    (`Another Claude session sent a message:`, its `… while you were working:` form, and the
    peer and bound-conversation forms), the message, and the one paragraph of guidance the
    release writes after it.
  - **A subagent's hand-back**: the frame line `[Subagent hand-back] …` and the report's lines
    the release indents by two spaces under it, with the indented notes above it.

  What is left, trimmed, is the person's. A prompt with nothing left is Claude Code's own turn.

      iex> alias CodingAgentFramework.Intake.Injected
      iex> Injected.typed("Add dark mode.")
      "Add dark mode."
      iex> Injected.typed("<task-notification>\\n<status>completed</status>\\n</task-notification>")
      ""
      iex> Injected.typed("Add dark mode.\\n<system-reminder>\\nA note.\\n</system-reminder>")
      "Add dark mode."
  """

  # The release's harness envelope tags, its channel tag, and `system-reminder` (2.1.322).
  # `task-notification` is handled apart: its text runs past its close.
  @envelopes ~w(agent-message teammate-message cross-session-message remote-review slack-ping
                slack-tag-message tick fetched-web-content untrusted-widget-state
                coordinator-relay artifact-type-instructions cowritten-artifact-html
                artifact-file-content artifact-origin-notes artifact-stored-declaration channel
                system-reminder)

  # The lines before a message from another session that the release follows with one
  # paragraph of guidance (2.1.322).
  @leads [
    "Another Claude session sent a message while you were working:",
    "Another Claude session sent a message:",
    "A peer session sent a message while you were working:",
    "Activity was observed in the bound conversation while you were working:",
    "Activity was observed in the bound conversation:"
  ]

  @envelope Regex.compile!(
              "<(#{Enum.map_join(@envelopes, "|", &Regex.escape/1)})(?:[ \\t][^>\\n]*)?>" <>
                ".*?</\\1>",
              "s"
            )
  @handback ~r/(?:^  [^\n]*\n)*^\[Subagent hand-back\] [^\n]*(?:\n  [^\n]*)*/m
  @frame Regex.compile!(
           "^(?:#{Enum.map_join(@leads, "|", &Regex.escape/1)})[ \\t]*\\n.*?\\n[ \\t]*\\n[^\\n]*",
           "ms"
         )
  @notification ~r/^<task-notification>.*\z/ms

  @doc """
  The prompt's text with every block Claude Code writes removed, trimmed: `""` when nothing a
  person typed is left.

      iex> CodingAgentFramework.Intake.Injected.typed("<task-notification>\\n<summary>done</summary>")
      ""
  """
  @spec typed(String.t()) :: String.t()
  def typed(prompt) when is_binary(prompt) do
    prompt
    |> String.replace(@envelope, "")
    |> String.replace(@handback, "")
    |> String.replace(@frame, "")
    |> String.replace(@notification, "")
    |> String.trim()
  end
end
