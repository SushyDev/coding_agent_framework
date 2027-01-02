defmodule CodingAgentFramework.Screen.Reading.V2_1_354 do
  @moduledoc """
  The reading of Claude Code 2.1.354, from its fixtures (`apps/caf_screen/test/fixtures/2.1.354`,
  captured in F-749 against the scripted server). It starts from 2.1.322's reading
  (`Reading.V2_1_322`) and replaces each field the 2.1.354 captures draw differently.

  Unchanged, as the captures show: the input box (`❯`, a no-break space, the text), a wrapped or
  many-line text two columns in, a paste fold with "paste again to expand" under the lower rule,
  Ctrl-L that redraws and keeps the box's text, the rule that carries the session's name, the
  footer's "esc to interrupt", the spinner and the `… · done` line, the echo of a prompt, the
  `⎿` result line, the logged-out lines, the exit screen and the theme picker.

  Changed:

    * every dialog's footer is in lower case, and some say other words: the trust dialog's
      "enter to confirm · esc to cancel", the imports dialog's "enter to confirm · esc to
      disable", a permission dialog's hints "tab to amend", the hint that stops background
      agents, then "esc to cancel";
    * the trust dialog's title is "Trust this folder?";
    * a directory given by `--add-dir` that no trust mark covers draws a dialog of its own
      before the first turn, "Adding a new directory:" (kind `:add_dir`), the directory's path
      under that title, footer "enter to confirm · esc to exit". A Yes holds for that session only; a mark on the directory
      itself in `.claude.json` (`Accounts.trust/3`) keeps it from being drawn;
    * Claude Code's own question draws its header as "Ask · <header>", its options two columns
      in, "Type something else" as its free-text option, no rule inside the dialog and no "Chat
      about this", and the footer "↑/↓ to navigate · enter to select · esc to cancel";
    * a turn that ends on an error, a timeout or a lost login draws its last reply with the
      mark `∷`; a timeout is such a reply ("Request timed out. If the API is slow to answer,
      …"), no longer a result line;
    * the retry line says "retrying" in lower case ("API error · retrying in 1s · attempt
      1/10"), and the wait's notice "esc to cancel";
    * after an error or a lost login the empty box shows a placeholder ("Send a message to try
      again", "Once fixed, send a message"), drawn dim with the cursor on its first letter; an
      empty box otherwise shows no placeholder;
    * the security notes end with "Press Enter to continue", with no ellipsis;
    * the usage limit's menu (F-774's captures, a limit days away) is drawn under its rule of
      `▔`, its title, numbered options and footer two columns in with no blank line between
      them, the footer "enter to confirm · esc to cancel"; its third option is what the
      account allows ("Switch to usage credits"). With the wait off, 2.1.354 drew no menu,
      only the limit's result line and an empty box (F-749).

  Not captured on 2.1.354, so kept as 2.1.322 draws them: a menu no rule names, the side panel
  and the countdown clock. The `/reload-plugins` result is not captured either; its pattern
  takes a space or a no-break space after the mark, as every 2.1.354 result line draws it.

  Measured on 2.1.354 only: the result lines of `/mcp reconnect` (F-781, `mcp_reconnect`).
  """

  @behaviour CodingAgentFramework.Screen.Reading

  alias CodingAgentFramework.Screen.Reading.V2_1_322

  # Drawn first in a Write's and an Edit's menu whose text has a line cut (F-1014).
  @withheld_hints ["One-time Yes only: not all shown", "One-time Yes only: places not shown"]

  # As on 2.1.322, in lower case and drawn in another order: the cancel last (F-993's recording).
  @permission_hints %{
    known: [
      "tab to amend",
      "ctrl+x ctrl+k twice to stop background agents",
      "ctrl+x ctrl+k again to stop background agents",
      "esc to cancel"
      | @withheld_hints
    ],
    cancel: "esc to cancel"
  }

  @impl true
  def reading do
    old = V2_1_322.reading()

    Map.merge(old, %{
      placeholder: ~r/\A(?:Try ".*"|Send a message to try again|Once fixed, send a message)\z/u,
      wait: ~r/\AContinuing (?:automatically at (.+?)|shortly) · esc to cancel(?: · .+)?\z/u,
      retrying: ~r/\A\S \S.* · retrying in \d+s · attempt \d+\/\d+\z/u,
      message: ~r/\A[●⏺∷] /u,
      # A folded tool call's summary is drawn in 248 (`turn-ended-after-tool`); the mark is as
      # on 2.1.322.
      partial: %{old.partial | tool: 248},
      error: ~r/\A((?:API Error: \d{3}\b|Request timed out\. ).*)\z/u,
      menu: %{
        footers: [
          "enter to confirm · esc to cancel",
          "↑/↓ to navigate · enter to select · esc to cancel"
        ],
        hints: @permission_hints,
        # The menu for a call auto mode can't check (F-996's capture): No first, no numbers.
        unnumbered: ["No", "Yes"],
        # Drawn before the main agent's first such menu (F-1007). Its shift+tab is no option.
        notice: %{
          title: "Auto mode can't check actions in this session",
          footer:
            "enter to stay in auto mode · shift+tab to leave for accept edits mode and stop · esc to cancel",
          option: "Stay in auto mode"
        },
        # Drawn in place of the hints while the box holds a person's text (F-1025's recording).
        behind_text: ["Send or clear your message to answer", "ctrl+s to stash"],
        # The sentences are 2.1.322's, and the hints are this release's own (F-1014's recordings).
        withheld: Map.put(old.menu.withheld, :hints, @withheld_hints),
        # Over the hints of a menu taller than its pane (F-1014).
        more: ~r/\A ↑ \d+ more lines?\z/u,
        # One question has one header; a form of several is not read, as on 2.1.322.
        ask: %{
          header: ~r/\A *Ask · [^·☐☒✔←→]+\z/u,
          free_text: "Type something else",
          inner_rule: false
        }
      },
      first_run: [
        Enum.find(old.first_run, &(&1.kind == :theme)),
        %{kind: :security_notes, title: "Security notes:", footer: "Press Enter to continue"}
      ],
      dialogs: [
        %{
          kind: :trust,
          title: "Trust this folder?",
          footer: "enter to confirm · esc to cancel",
          numbered: false,
          indent: 1
        },
        %{
          kind: :add_dir,
          title: "Adding a new directory:",
          footer: "enter to confirm · esc to exit",
          numbered: false,
          indent: 1,
          path: true
        },
        %{
          kind: :imports,
          title: "Allow external CLAUDE.md file imports?",
          footer: "enter to confirm · esc to disable",
          numbered: false,
          indent: 2,
          paths: "External imports:",
          shortened: "…"
        },
        %{
          kind: :permission,
          title: "Do you want to proceed?",
          hints: @permission_hints,
          numbered: true,
          indent: 1
        },
        %{
          kind: :usage_limit_menu,
          title: "What do you want to do?",
          footer: "enter to confirm · esc to cancel",
          numbered: true,
          # F-774's captures: the title, the options and the footer two columns in, no blank
          # line between them; 2.1.322 drew them three in, with blank lines.
          indent: 2,
          rule: "▔"
        },
        # F-796's capture: a `/model` into a session whose prompt cache is warm switches only
        # on this dialog's Yes, its first option, "Yes, switch to <name>".
        %{
          kind: :model_switch,
          title: "Switch model?",
          footer: "enter to confirm · esc to cancel",
          numbered: true,
          indent: 2,
          rule: "▔"
        }
      ],
      # Every 2.1.354 result line draws a space and a no-break space after the mark (F-774's
      # new-5); the `/reload-plugins` result was not captured, so its pattern takes either. A
      # `/model`'s result: "Set model to <name> …" when it switched at once (F-796).
      commands:
        Map.merge(old.commands, %{
          "/reload-plugins" => ~r/\A  ⎿[ \x{a0}]+Reloaded\b/u,
          "/model" => ~r/\A  ⎿[ \x{a0}]+Set model to\b/u
        }),
      # Measured in F-781 by the CLI tier (`cli_mcp_reconnect_test.exs`). Every line is `⎿`, a
      # space and a no-break space, then the text. A reconnect by name names its server; `all`
      # names none and counts only the servers it tried, those not connected.
      mcp_reconnect: %{
        server: [
          reconnected: ~r/\A  ⎿ \x{A0}Reconnected to (?<server>\S+)\z/u,
          failed: ~r/\A  ⎿ \x{A0}Couldn't reconnect to (?<server>\S+)\z/u,
          no_server: ~r/\A  ⎿ \x{A0}MCP server "(?<server>\S+)" not found\z/u
        ],
        none_needed: ~r/\A  ⎿ \x{A0}No MCP servers need reconnecting\z/u,
        counts:
          ~r/\A  ⎿ \x{A0}Reconnected (?<connected>\d+) of (?<of>\d+) MCP servers?(?: \(\d+ still not connected · run \/mcp to check\))?\z/u
      }
    })
  end
end
