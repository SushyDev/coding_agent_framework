defmodule CodingAgentFramework.Screen.Reading.V2_1_358 do
  @moduledoc """
  The reading of Claude Code 2.1.358, checked on its own captures
  (`apps/caf_screen/test/fixtures/2.1.358/`). It is 2.1.354's map (`Reading.V2_1_354`) and one hint of a permission menu (F-1091): the same
  scenarios, captured on both releases with one script, drew the same screens. They differ only
  in the version, the clock, the server's port and the spinner's verb.

  A compacting turn, its retry and its end were read live on 2.1.358
  (`cli_compaction_pane_test.exs`), and no fixture holds them.

  No capture shows these on 2.1.358, so they are read as 2.1.354 draws them:

    * a pane's `/login` and its success line;
    * a permission menu with a hook's reason, or for a subagent's call;
    * a background agent's notices under a lost login.
  """

  @behaviour CodingAgentFramework.Screen.Reading

  alias CodingAgentFramework.Screen.Reading.V2_1_354

  # In the last line of a live MCP tool's menu (F-1091), though no capture shows it. By its text its keys
  # report the prompt and answer nothing, so the reading knows the hint and names no option.
  @report "ctrl+x r to report unwanted prompt"

  # Auto mode's confirm, captured (F-1091). A narrow pane may start a line with the clock.
  @countdown ~r/(\bthis request in |\A(?:in )?(?=[^,]+, to avoid))(\d+:\d{2}|about \d+ (?:minute|second)s?)/u

  # The sentence that clock is in goes away at the first key that moves the marker (F-1094). Every capture
  # of the confirm has the first sentence above it.
  @note %{
    under: "Auto mode needs your confirmation",
    text:
      "⚠ Claude Code will automatically block this request in …, to avoid holding up an unattended session"
  }

  @impl true
  def reading do
    old = V2_1_354.reading()
    hints = Map.update!(old.menu.hints, :known, &[@report | &1])

    dialogs =
      for dialog <- old.dialogs,
          do: if(dialog.kind == :permission, do: %{dialog | hints: hints}, else: dialog)

    Map.merge(old, %{
      menu: %{old.menu | hints: hints},
      dialogs: dialogs,
      countdown: @countdown,
      countdown_note: @note
    })
  end
end
