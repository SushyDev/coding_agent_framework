defmodule CodingAgentFramework.Screen.Reading.V2_1_322 do
  @moduledoc """
  The reading of Claude Code 2.1.322, from its fixtures (`docs/build-notes/F-105.md`, and
  F-140's for the imports dialog).

  The input box is one line between two rules of `─`: `❯`, a no-break space, then the typed text
  or the placeholder `Try "…"`. A text wider than the pane, or with a newline in it, takes more
  lines, each further one two columns in; a paste of many lines is folded on the box's one
  line as `[Pasted text #1 +11 lines]`, with "paste again to expand" under the lower rule
  (F-544's captures, the CLI tier at 200 columns). An earlier prompt in the conversation shows `❯` and a plain
  space, so it never reads as the box. The trust dialog's options are bare labels one column in;
  the imports dialog's two columns in, under the external paths it lists, one a line: a path
  wider than the pane is shortened in its middle with `…` and never wrapped (F-144's capture);
  a permission dialog's are numbered. A session started with `--name` draws its name inside the
  rule above the box, one space either side and one `─` after it, at any width (F-153's capture
  of a main session at 120 and 400 columns).

  At a usage limit (F-181's captures, against a local endpoint): Claude Code's own wait draws
  the empty box with its notice under the lower rule, "Continuing automatically at <time> · Esc
  to cancel", and the menu replaces the box, under a rule of `▔`, its numbered options three
  columns in under "What do you want to do?". F-545's CLI tier captures more: past the reset
  the notice reads "Continuing shortly · Esc to cancel", with no time; the menu's rule may hold
  a usage warning at its right ("▔▔▔ You've used 95% of your weekly limit · …"); and while
  the CLI waits to try a request again, the line just above the box reads "Request timed out. ·
  Retrying in 2s · attempt 2/2", with nothing in the footer that says a turn runs.

  A menu no rule names (F-198's capture of "Teach auto mode about your environment?") is drawn
  under a rule of `─`, above the box's named rule: its title two columns in, a line under it,
  its numbered options with the marker two columns in, and "Enter to confirm · Esc to cancel".
  A permission dialog no reading names (F-228's "Allow this read outside the working
  directories?") is drawn the same way in the box's place, its tool and input between rules of
  `╌`, its footer "Esc to cancel · Tab to amend", with the box's named rule under it.
  Claude Code's own question (`AskUserQuestion`, F-230's stand-in from F-223's run) is drawn
  in the box's place: under a rule of `─`, its header (`☐ <header>`) one column in, the question,
  numbered options with the marker in the first column and each one's description five columns
  in, "Type something." last, a rule of `─` inside the dialog, "Chat about this" after it, the
  footer "Enter to select · ↑/↓ to navigate · Esc to cancel", and the box's named rule.
  The box under a menu may hold a prompt suggestion, drawn dim (`ESC[2m` up to `ESC[0m`) after the
  prompt mark and its no-break space, as the placeholder is.

  A session may draw a side panel at the screen's right (F-679's capture of a Bash permission
  dialog beside it): an edge `│` in one column on every line, `✕` right of it on the first line,
  "source: Current ▾" on the second, and the panel's own text under them. The main column's
  rules end at the edge. That Bash dialog boxes its command, then a note ("<path> resolves
  through a symlink to <path>, which is outside the allowed working directories"), each line
  behind a left edge `│`, between rules of `╌`, and wraps its second option under its label.

  A new account's onboarding (F-499's captures, before the trust dialog) draws no rule and no
  box. Its theme picker: "Let's get started.", then its title, one line of help, a blank line,
  and its options one column in, each the marker or a space, then `✔` on the theme in use or a
  space, then the label; a preview of the theme under them, between rules of `╌`. Its security
  notes: "Security notes:", two numbered notes, and "Press Enter to continue…" last.
  """

  @behaviour CodingAgentFramework.Screen.Reading

  # A permission menu's footer hints, in the order drawn (F-993's recording): the cancel, "Tab
  # to amend" while the marked option takes a comment, and the hint that stops background agents
  # for a background subagent's call, "twice", or "again" once its default key was pressed once.
  # A dialog that passes hints of its own draws them in a frame, not on this line (F-993's note).
  @permission_hints %{
    known: [
      "Esc to cancel",
      "Tab to amend",
      "ctrl+x ctrl+k twice to stop background agents",
      "ctrl+x ctrl+k again to stop background agents"
    ],
    cancel: "Esc to cancel"
  }

  # F-1014's recordings: a text with one line too long to draw has a sentence in its place, and
  # a Write's or an Edit's line over 2,000 characters ends in how many more it has.
  @withheld %{
    none: [
      "(value cannot be shown in full",
      "Proposed content cannot be shown in full",
      "Proposed edit cannot be shown in full"
    ],
    part: ~r/…\[\+\d+chars\]\z/u,
    titles: ["Create file", "Edit file", "Overwrite file"],
    maybe: "Fetch"
  }

  @impl true
  def reading do
    %{
      box: "❯\u00a0",
      prompt: "❯",
      # F-544's captures: a wrapped or many-line text draws each further line two columns in.
      continued: "  ",
      # F-544's captures: Ctrl-L redraws and keeps the text in the box, one line, many or a
      # paste fold, and sends nothing. Its keymap names it `chat:clearInput`.
      redraw: "C-l",
      named_rule: ~r/\A─+ \S(?:.*\S)? ─\z/u,
      placeholder: ~r/\ATry ".*"\z/u,
      running: "esc to interrupt",
      # On a subscription the line goes on, "· /usage-credits to continue now" (F-545's capture).
      wait: ~r/\AContinuing (?:automatically at (.+?)|shortly) · Esc to cancel(?: · .+)?\z/u,
      retrying: ~r/\A\S \S.* · Retrying in \d+s · attempt \d+\/\d+\z/u,
      # A turn's spinner: its mark, a verb with `…`, and what runs in parentheses ("(running
      # Stop hooks… 1/2 · 0s)", F-545's capture). Once the turn ends, the line reads `done`.
      spinner: ~r/\A[·✢✳✶✻✽*] \S[^·]*…(?: \(.+\))?\z/u,
      done: ~r/\A\S \S+ for .+ · done\b/u,
      # What a turn that runs is doing (F-750): its spinner's verb and what its parentheses
      # hold, each part between ` · ` (F-545's capture, "(running Stop hooks… 1/2 · 0s)"); a
      # time in minutes or hours ("2m 5s", "1h 2m 3s") and the token count ("↓ 1.2k tokens") are
      # modeled on the CLI's own text, not captured. A tool's
      # line as it runs, two columns in above the spinner (F-679's capture, "Running rm …").
      activity: %{
        spinner: ~r/\A[·✢✳✶✻✽*] (\S[^·…]*)…(?: \((.+)\))?\z/u,
        # F-884's recordings, on both releases: "✢ Compacting conversation… (0s)".
        compacting: "Compacting conversation",
        elapsed: ~r/\A(?:(\d+)h )?(?:(\d+)m )?(\d+)s\z/u,
        tokens: ~r/\A↓ (\d+(?:\.\d+)?)(k?) tokens\z/u,
        tool: ~r/\A  (Running .+)\z/u
      },
      # A reply's text as it is drawn (F-751, `turn-ended-after-tool`): its mark in color 231
      # (an auto mode notice's is in 246, an error's in 220), and a folded tool call's summary
      # (`  Ran 1 shell command`), two columns in as a reply's further lines are, in 246.
      partial: %{marks: ["⏺", "●"], mark: 231, tool: 246},
      # A reply's mark, an earlier prompt's echo, and a result line under it: `⎿`, a space and
      # a no-break space, each further line five columns in (F-555's capture of the timeout).
      message: ~r/\A[●⏺] /u,
      echo: "❯ ",
      result: %{mark: ~r/\A  ⎿[ \x{a0}]+/u, continued: "     "},
      # The error a turn ends on after its last try (F-545's and F-555's captures): a 500's or
      # a 529's reply, or the timeout's result line, drawn with no reply.
      error: ~r/\A((?:API Error: \d{3}\b|Request timed out \(API_TIMEOUT_MS=).*)\z/u,
      # A turn that ends with the login lost (F-545's captures): a refresh refused, or a plan on
      # hold, draws the first as a reply; the credentials gone, the second as a result line.
      # F-857 adds a helper's line seen on 23 December and F-571's revoked token, read as the
      # first. 2.1.354 keeps this table.
      logged_out: %{
        "Login expired · Please run /login" => :expired,
        "Login reached its time limit · Please run /login" => :expired,
        "OAuth token revoked · Please run /login" => :expired,
        "Not logged in · Please run /login" => :logged_out
      },
      # What helpers draw under a turn's last line while they run (`docs/cli-screens.md` S-35,
      # as recorded there; no fixture holds it): the `Agent` call's block with its
      # "Backgrounded agent" result, and the line that waits for them. A logged-out line is read
      # past them (F-857).
      notices: %{
        agent: ~r/\A[●⏺] Agent\(.*\)\z/u,
        backgrounded: ~r/\A  ⎿[ \x{a0}]+Backgrounded agent \(/u,
        waiting: ~r/\A[·✢✳✶✻✽*] Waiting for \d+ background agents? to finish\z/u
      },
      # A person's `/login` in the pane that succeeded: the result line under its echo (F-857's
      # recording, `pane-login-success`). 2.1.354 draws the same.
      login_success: "Login successful",
      exited: "Resume this session with:",
      resume: "claude --resume ",
      # A menu's footer: most dialogs', and Claude Code's own question's (F-230). That question
      # has one header, `☐ <header>`; a form of several draws more, a `✔` or arrows on that
      # line, and is not read. A permission menu's footer is its hints (F-993's recording).
      menu: %{
        footers: [
          "Enter to confirm · Esc to cancel",
          "Enter to select · ↑/↓ to navigate · Esc to cancel"
        ],
        hints: @permission_hints,
        # The menu for a call auto mode can't check (F-996's capture), the main agent's alone:
        # a subagent's call is denied with no menu.
        unnumbered: ["No", "Yes"],
        # Drawn before the main agent's first such menu (F-1007). Its shift+Tab is no option.
        notice: %{
          title: "Auto mode can't check actions in this session",
          footer:
            "Enter to stay in auto mode · shift+Tab to leave for accept edits mode and stop · Esc to cancel",
          option: "Stay in auto mode"
        },
        # WebFetch's menu draws no last line of keys (F-1007's capture).
        bare: "No, and tell Claude what to do differently (esc)",
        withheld: @withheld,
        ask: %{header: ~r/\A *☐ [^☐☒✔←→]+\z/u, free_text: "Type something."}
      },
      # Not captured (F-664): the CLI's own text, which its auto mode confirm draws once its
      # classifier blocked three actions in a row, "in 1:56" and, for a screen reader, "in
      # about 2 minutes". Unanchored: a narrow pane may wrap the line after the clock.
      countdown:
        ~r/(Claude Code will automatically block this request in )(\d+:\d{2}|about \d+ (?:minute|second)s?)/u,
      # Not captured (F-233's new-1): modeled on the result line a captured prompt shows under
      # its echo, `  ⎿  ` and the text (the usage limit's notice).
      commands: %{"/reload-plugins" => ~r/\A  ⎿  Reloaded\b/u},
      # A side panel at the screen's right (F-679's capture): its edge in one column on every
      # line, `✕` alone right of it on the first line and its source picker on the second.
      side_panel: %{edge: "│", close: "✕", source: ~r/\Asource: \S.* ▾\z/u},
      # A new account's onboarding screens (F-499), drawn with no box under them.
      first_run: [
        %{
          kind: :theme,
          intro: "Let's get started.",
          title: "Choose the text style that looks best with your terminal",
          option: ~r/\A ([❯ ]) [✔ ] (\S.*)\z/u
        },
        %{kind: :security_notes, title: "Security notes:", footer: "Press Enter to continue…"}
      ],
      dialogs: [
        %{
          kind: :trust,
          title: "Accessing workspace:",
          footer: "Enter to confirm · Esc to cancel",
          numbered: false,
          indent: 1
        },
        %{
          kind: :imports,
          title: "Allow external CLAUDE.md file imports?",
          footer: "Enter to confirm · Esc to cancel",
          numbered: false,
          indent: 2,
          paths: "External imports:",
          # A path wider than the pane is cut in its middle with this, on one line (F-144).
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
          footer: "Enter to confirm · Esc to cancel",
          numbered: true,
          indent: 3,
          rule: "▔"
        }
      ]
    }
  end
end
