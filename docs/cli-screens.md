# Claude Code 2.1.322: every screen, and what caf makes of it

This page lists each screen and modal state that the pinned Claude Code (2.1.322, `devenv.nix`)
can draw. For each one it gives how the screen is reached and what it shows. It also says what
`Screen` reads there, what caf can do there, and how a test brings it about. The hand runs
behind it are in `docs/build-notes/F-506.md`. The last section proposes a scripted endpoint
that would let tests bring each screen about.

## How to read an entry

- **Trigger**: what brings the screen up.
- **Shows**: its title or telltale line, its choices and their keys. Quoted text is the screen's
  own short label, so a reader can be written against it.
- **Reads**: what `CodingAgentFramework.Screen.read/2` answers with the 2.1.322 reading
  (`Screen.Reading.V2_1_322`), checked on a capture. `unrecognized` means
  `{:unknown, {:unrecognized, "2.1.322"}}`. A wrong answer is marked **misread**.
- **Acts**: the caf tool or function that acts on the screen today, or none.
- **Test**: how a scripted endpoint (`ANTHROPIC_BASE_URL` on loopback) or a scratch config
  directory brings the screen about, or why neither can.

Every entry marked *captured* was drawn by the pinned binary in a 120x40 tmux pane during
F-506. The rest come from the binary's own strings, caf's fixtures, or Claude Code's public
documentation and changelog, restated here.

Counts: 98 screens. `Screen` reads 42 right, misreads 9, and leaves 43 unrecognized; 4 were not
measured. caf can act on 47: on an idle or running screen, by a startup rule or prompt, or by its
permission hold, which answers a tool call whatever the screen reads.

## 1. Start and first run

### S-1. Onboarding connectivity check
- **Trigger**: a config directory with no `hasCompletedOnboarding` in its `.claude.json`.
- **Shows**: "Unable to connect to Anthropic services" and the failed host, then the program
  exits. It checks `api.anthropic.com` even when `ANTHROPIC_BASE_URL` points elsewhere.
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: a fresh config in a network namespace with loopback only.

### S-2. Theme picker
- **Trigger**: the first start of a config directory that passed S-1.
- **Shows**: "Let's get started.", "Choose the text style…", unnumbered options with `❯` and `✔`.
  Arrows move, Enter picks.
- **Reads**: dialog `:theme` (first run). **Acts**: the startup rule presses the default
  (F-499).
- **Test**: no offline test can reach it, because S-1 comes first. F-499's fixture covers it.

### S-3. Security notes
- **Trigger**: the step after S-2.
- **Shows**: "Security notes:" and "Press Enter to continue…".
- **Reads**: dialog `:security_notes`. **Acts**: the startup rule presses Enter (F-499).
- **Test**: as S-2, a fixture only.

### S-4. Login step of the onboarding
- **Trigger**: the onboarding with no token and no API key in the environment.
- **Shows**: "Select login method:" with three numbered choices: a subscription account, a
  Console account, and a third-party platform. It is the same list `/login` draws (S-80).
- **Reads**: unrecognized (not captured at start; the `/login` form is). **Acts**: none on the
  session. caf logs accounts in with `claude auth login` in a window of its own (`login_start`,
  `login_screen`, `login_send`).
- **Test**: as S-2. A token or an API key in the environment skips it.

### S-5. API key found in the environment
- **Trigger**: `ANTHROPIC_API_KEY` set, and no answer for it stored in `.claude.json`.
- **Shows**: "Detected a custom API key in your environment", the key's tail, then unnumbered
  "Yes" and "No (recommended)", with No selected. Footer "Enter to confirm · Esc to cancel".
- **Reads**: unrecognized: the reading wants numbered options under this footer.
  **Acts**: none. *Captured.*
- **Test**: a scratch config and a placeholder key in the environment.

### S-6. Trust this folder
- **Trigger**: a folder not yet marked trusted in the config.
- **Shows**: "Accessing workspace:", the path, a safety note, "❯ No, exit" and "Yes, I trust
  this folder". Footer "Enter to confirm · Esc to cancel".
- **Reads**: dialog `:trust`. **Acts**: `answer_startup`, and the trust mark written ahead of a
  start (F-255). *Captured.*
- **Test**: a scratch config with no trust entry for the folder.

### S-7. External imports
- **Trigger**: a `CLAUDE.md` that imports a file outside the folder.
- **Shows**: "Allow external CLAUDE.md file imports?", the paths, and two choices.
- **Reads**: dialog `:imports`. **Acts**: `answer_startup`. From F-140's fixture; not run in
  F-506.
- **Test**: a `CLAUDE.md` in the folder with an `@` import of a file outside it.

### S-8. New MCP server in this project
- **Trigger**: a `.mcp.json` in the folder whose servers the config has not approved.
- **Shows**: "New MCP server found in this project:" and the server's name. The unnumbered
  choices are to use it, to use it and all future ones, or to go on without it (selected).
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: a `.mcp.json` in the scratch folder. caf's starts pass `--strict-mcp-config`, which
  should keep this dialog away; F-506 did not measure that.

### S-9. Bypass permissions warning
- **Trigger**: `--dangerously-skip-permissions` (or the mode `bypassPermissions`) on a config
  that has not accepted it.
- **Shows**: a warning about the mode, then "❯ No, exit" and "Yes, I accept".
- **Reads**: unrecognized. **Acts**: none, though `ClaudeCli` accepts `bypassPermissions`.
  *Captured.*
- **Test**: the flag on a scratch config.

### S-10. Auto mode cannot check actions
- **Trigger**: auto mode with a custom `ANTHROPIC_BASE_URL`. The server-side check that auto
  mode relies on does not pass through a gateway.
- **Shows**: a long explanation, then "Enter to stay in auto mode · shift+Tab to leave for
  accept edits mode and stop · Esc to cancel". Every action then asks (S-50).
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: any start in auto mode against the scripted endpoint.

### S-11. Start notices
- **Trigger**: a start. This version prints lines marked `▎` above the box, for example that
  auto mode is now the default.
- **Reads**: idle, as the box under them is. **Acts**: as idle. *Captured.*
- **Test**: any start.

### S-12. Update notice
- **Trigger**: a newer version on the update channel.
- **Shows**: from the binary's strings, "Update available" and "Auto-update failed" notices.
- **Reads**: not measured. **Acts**: none.
- **Test**: none on the pin. Its nix wrapper sets `DISABLE_AUTOUPDATER=1`, so no check runs.

## 2. The prompt box

### S-13. Empty box
- **Shows**: `❯` and a no-break space between two `─` rules, sometimes a `Try "…"` placeholder.
  The footer names the mode, for example "⏸ manual mode on · ? for shortcuts".
- **Reads**: idle, box empty. **Acts**: `message` (through `Inlet.type`). *Captured.*
- **Test**: any start.

### S-14. Typed text
- **Reads**: idle with the text. **Acts**: as S-13. *Captured.*
- **Test**: type into the box.

### S-15. Several lines
- **Trigger**: backslash and Enter, or Shift+Enter once set up.
- **Reads**: unrecognized: a box of more than one line is not read. **Acts**: none.
  *Captured.*
- **Test**: type `a\`, Enter, `b`.

### S-16. Pasted text
- **Trigger**: a paste of many lines.
- **Shows**: "❯ [Pasted text #1 +40 lines]"; the footer says to paste again to expand it.
- **Reads**: idle with that label as the text, not the pasted text. **Acts**: as S-13.
  *Captured.*
- **Test**: a bracketed paste through tmux (`paste-buffer -p`).

### S-17. A message queued while a turn runs
- **Trigger**: Enter on typed text during a turn.
- **Shows**: the text above the box, "ctrl+x ctrl+s to send now", and "❯ Press up to edit
  queued messages" in the box.
- **Reads**: running. **Acts**: `interrupt`. *Captured.*
- **Test**: the scripted `slow` turn, then type and press Enter.

### S-18. Text typed during a turn, not yet sent
- **Shows**: the spinner above, the text in the box. The footer drops "esc to interrupt".
- **Reads**: **misread** as idle with the text. **Acts**: `message` would type more into it.
  *Captured.*
- **Test**: the `slow` turn, then type without Enter.

### S-19. Command menu
- **Trigger**: `/` in an empty box.
- **Shows**: matching commands and their descriptions, drawn above the box.
- **Reads**: **misread** as idle with the text `/`; the menu is not seen. **Acts**: none.
  *Captured.*
- **Test**: type `/`.

### S-20. File menu
- **Trigger**: `@` and a few letters.
- **Shows**: matching paths, each with `+`.
- **Reads**: **misread** as idle with the text; the menu is not seen. **Acts**: none.
  *Captured.*
- **Test**: type `@no` in a folder with `notes.txt`.

### S-21. Shell mode
- **Trigger**: `!` in an empty box.
- **Shows**: a `!` prompt and the footer "! for shell mode".
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: type `!`.

### S-22. Stashed prompt
- **Trigger**: Ctrl+S with text in the box.
- **Shows**: the box empties and "› stashed" sits at the right above it.
- **Reads**: idle, box empty. **Acts**: as S-13. *Captured.*
- **Test**: type, then Ctrl+S.

### S-23. History search
- **Trigger**: Ctrl+R.
- **Shows**: earlier prompts, a search field, and "↑/↓ to navigate · Enter to use · Esc to
  cancel · ctrl+s to scope".
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: Ctrl+R after one prompt.

### S-24. Shortcuts list
- **Trigger**: `?` in an empty box.
- **Shows**: three columns of keys under the box.
- **Reads**: idle, box empty. **Acts**: as S-13. *Captured.*
- **Test**: type `?`.

### S-25. Vim editing
- **Trigger**: `editorMode: "vim"` in `.claude.json`, or the editor mode setting.
- **Shows**: "-- INSERT --" before the footer in insert mode, nothing in normal mode.
- **Reads**: idle (box empty or text). **Acts**: as S-13, but `Inlet.type` types into normal
  mode as commands when the mode is normal. *Captured.*
- **Test**: the key in a scratch `.claude.json`.

### S-26. A named session
- **Trigger**: `--name <name>`.
- **Shows**: the name inside the top rule of the box, `──── name ─`.
- **Reads**: idle (the named rule is part of the reading). **Acts**: as S-13. *Captured.*
- **Test**: the flag.

## 3. A turn

### S-27. Running
- **Shows**: a spinner line ("✽ Unfurling… (2s · ↓ 3 tokens)"), a tip, and "esc to interrupt"
  at the end of the footer.
- **Reads**: running. **Acts**: `interrupt` (`Inlet.interrupt` presses Escape). *Captured.*
- **Test**: the scripted `slow` answer.

### S-28. Running in vim insert mode
- **Shows**: the spinner, and the footer "-- INSERT -- ⏵⏵ auto mode on (shift+tab to cycle)"
  with no "esc to interrupt". The first Escape only leaves insert mode.
- **Reads**: **misread** as idle. **Acts**: `interrupt` refuses (no turn seen); `message`
  types into a running turn. *Captured.*
- **Test**: S-25's config and any turn.

### S-29. Interrupted
- **Shows**: "⎿ Interrupted · What should Claude do instead?" under the turn.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: Escape during the `slow` answer.

### S-30. Turn ended
- **Shows**: "✻ <verb> for 3s · done 2:24 AM" above the box; with a thinking block, "Thought
  for 1s"; a long answer scrolls.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: the `text`, `thinking` and `long` answers.

### S-31. Output limit reached
- **Trigger**: an answer that stops at `max_tokens`.
- **Shows**: the CLI asks for more on its own; the turn then ends as S-30.
- **Reads**: running, then idle. **Acts**: as S-27. *Captured.*
- **Test**: the `maxtok` answer.

### S-32. Refusal
- **Trigger**: an answer that stops with `refusal`.
- **Shows**: a note that the model's safeguards stopped the answer, and that the CLI goes on
  once with that noted.
- **Reads**: idle; the note is not read. **Acts**: as S-13. *Captured.*
- **Test**: the `refuse` answer.

### S-33. Background shell
- **Trigger**: a Bash call with `run_in_background`.
- **Shows**: "1 shell · ↓ to manage" in the footer, and "· 1 shell still running" after the
  turn's time. It ran without asking.
- **Reads**: idle. **Acts**: none on the shell, which outlives the turn. *Captured.*
- **Test**: the `bg` answer (`sleep 600` in the background).

### S-34. Shell details
- **Trigger**: Down, then Enter, from S-33.
- **Shows**: "Shell details", its status, runtime, command, output, and "← to go back ·
  Esc/Enter/Space to close · x to stop".
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: S-33, then the keys.

### S-35. Background agent
- **Trigger**: an `Agent` call. In this version it runs in the background by default.
- **Shows**: "Backgrounded agent (↓ to manage · ctrl+o to expand)", "✻ Waiting for 1 background
  agent to finish", and a list under the footer: "● main", "◯ general-purpose <title>". When the
  agent ends, the main session starts a new turn by itself.
- **Reads**: idle while it waits. **Acts**: as S-13. *Captured.*
- **Test**: the `task` answer; its agent asks for the `slow` answer.

### S-36. A subagent's view
- **Trigger**: Left arrow ("← for agents") or the list in S-35, then pick the agent.
- **Shows**: a rule named after the agent and the placeholder "Message @general-purpose…". Text
  typed here goes to the subagent.
- **Reads**: **misread** as idle while the subagent runs. **Acts**: `message` would message the
  subagent, not the main session. *Captured.*
- **Test**: S-35, then the keys.

### S-37. Background tasks panel
- **Trigger**: `/tasks`, or Enter on "Enter to view tasks".
- **Shows**: "Background", "No tasks currently running", or the list.
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: `/tasks`.

### S-38. Transcript view
- **Trigger**: Ctrl+O.
- **Shows**: the full transcript and no box. Footer "Showing detailed transcript · ctrl+o to
  toggle · ↑↓ scroll · v to open in vi · ? for shortcuts".
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: Ctrl+O.

## 4. Permission dialogs

A tool call that needs a person's yes draws one of these. caf holds the call through its
`PermissionRequest` hook (600 s) and answers it there, not on the screen. The person sees it as
a `permission` prompt, and the `answer` tool answers it.

### S-39. Bash command
- **Shows**: "Bash command", a tip, the description, the command between `╌` rules, "Do you want
  to proceed?", then numbered: "Yes"; "Yes, and always allow access to <folder> from this
  project"; "Yes, and switch to auto mode · …"; "No". Footer "Esc to cancel · Tab to amend".
- **Reads**: permission when every option fits on one line, as in the `permission-dialog`
  fixture (folder `/work/repo`). Captured with a long folder path, option 2 wrapped at 120
  columns and the screen was unrecognized. caf's worktree paths are long. **Acts**: the
  permission hold. *Captured.*
- **Test**: the `bash` answer in manual mode.

### S-40. Bash command, amending
- **Trigger**: Tab on S-39.
- **Shows**: option 1 becomes "Yes, and tell Claude what to do next"; the footer is "Esc to
  cancel".
- **Reads**: unrecognized, as S-39 with its wrapped option. **Acts**: the permission hold.
  *Captured.*
- **Test**: S-39, then Tab.

### S-41. A call refused
- **Shows**: "⎿ Interrupted · What should Claude do instead?" under the call.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: No on S-39.

### S-42. Edit a file
- **Shows**: "Edit file", the file name, a numbered diff (`1 -first line`, `1 +changed line`),
  "Do you want to make this edit to notes.txt?", then "Yes"; "Yes, and switch to accept edits
  (…) for this session (shift+tab)"; "No".
- **Reads**: **misread** as the generic `menu` titled "Edit file", not `permission`.
  **Acts**: the permission hold; the menu reading also makes a second, `dialog` prompt for the
  same call (F-198). *Captured.*
- **Test**: the `edit` answer (Read, then Edit) in manual mode.

### S-43. Create a file
- **Shows**: "Create file", the new content, "Do you want to create f506-new.txt?", and S-42's
  options.
- **Reads**: **misread** as `menu` "Create file". **Acts**: as S-42. *Captured.*
- **Test**: the `write` answer.

### S-44. Fetch a page
- **Shows**: "Fetch", "Claude wants to fetch content from <host>", the URL and prompt, "Do you
  want to allow Claude to fetch this content?", then "Yes"; "Yes, and don't ask again for
  <host>"; "No, and tell Claude what to do differently (esc)".
- **Reads**: unrecognized. **Acts**: the permission hold. *Captured.*
- **Test**: the `fetch` answer.

### S-45. Fetch blocked by the domain check
- **Trigger**: Yes on S-44 with no network. The CLI asks claude.ai whether the domain is safe.
- **Shows**: an error that the domain could not be checked.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: S-44. A setting skips the check (`skipWebFetchPreflight`).

### S-46. An MCP tool, approval needed
- **Shows**: "Tool use", the server and tool ("f506 — Echo Tool: (MCP)"), its arguments, and
  "Do you want to proceed?". Under S-10 the options are unnumbered, "❯ No" then "Yes", with a
  line saying auto mode could not check this one.
- **Reads**: unrecognized. **Acts**: the permission hold. *Captured* (the auto mode form only).
- **Test**: the `mcp` answer with S-8's server approved.

### S-47. Read outside the folder
- **Shows**: a permission dialog for a path outside the working folder.
- **Reads**: permission (the fixture `permission-read-outside`). **Acts**: the permission hold.
- **Test**: the `readout` answer.

### S-48. A hook asks
- **Trigger**: a `PreToolUse` hook that answers `permissionDecision: "ask"` with a reason.
- **Shows**: the usual dialog, with a `│` block: "Hook PreToolUse:Bash requires confirmation for
  this command:" and the reason. Options "Yes" and "No".
- **Reads**: permission. **Acts**: the permission hold. *Captured.*
- **Test**: the hook in the scratch `settings.json`, then the `bash` answer.

### S-49. A hook refuses
- **Trigger**: a `PreToolUse` hook that exits with status 2.
- **Shows**: "Error: PreToolUse:Write hook error: …" and the hook's message under the call. No
  dialog.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: the hook, then the `write` answer.

### S-50. Approval under S-10
- **Shows**: the tool's dialog with "Auto mode can't check actions in this session, so this one
  needs your approval", unnumbered "❯ No" and "Yes", footer "Esc to cancel · Tab to amend".
- **Reads**: unrecognized. **Acts**: the permission hold. *Captured.*
- **Test**: auto mode against the scripted endpoint, then any tool call.

### S-51. Add a folder
- **Trigger**: `/add-dir <path>`.
- **Shows**: "Add directory to workspace", then "Yes, for this session"; "Yes, and remember this
  directory"; "No". Footer "Enter to confirm · Esc to cancel".
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: `/add-dir /tmp`.

## 5. Modes and plan mode

### S-52. Mode footers
- **Trigger**: Shift+Tab cycles auto, manual, accept edits and plan. `--permission-mode` sets the
  first. With the bypass flag the footer reads "⏵⏵ bypass permissions on".
- **Shows**: "⏵⏵ auto mode on", "⏸ manual mode on", "⏵⏵ accept edits on", "⏸ plan mode on".
- **Reads**: idle or running, by the rest of the screen. **Acts**: none changes the mode of a
  running session; the start's flag sets it. *Captured.*
- **Test**: Shift+Tab.

### S-53. Plan approval
- **Trigger**: `ExitPlanMode` in plan mode.
- **Shows**: a `▔` rule, "Exit plan mode?", "Claude wants to exit plan mode", the plan, then
  "1. Yes, and switch to default (ask each time) for this session" and "2. No". No footer
  showed at 40 rows.
- **Reads**: unrecognized. **Acts**: none; nothing in caf handles this tool's approval.
  *Captured.*
- **Test**: plan mode, then the `plan` answer.

### S-54. Plan refused
- **Shows**: "User rejected Claude's plan:" and the plan in a box.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: No on S-53.

### S-55. Plan approval outside plan mode
- **Shows**: the tool's error: the session is not in plan mode.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: the `plan` answer in another mode.

### S-56. Enter plan mode
- **Trigger**: `EnterPlanMode`.
- **Shows**: from the binary's strings, "Enter plan mode?" and that Claude wants to plan first.
- **Reads**: not measured. **Acts**: none.
- **Test**: the `planenter` answer.

## 6. Questions and requests for input

### S-57. One question
- **Trigger**: `AskUserQuestion` with one question.
- **Shows**: `☐ <header>`, the question, numbered options with descriptions, "Type something.",
  a rule, "Chat about this". Footer "Enter to select · ↑/↓ to navigate · Esc to cancel".
- **Reads**: `menu` titled by the question (F-230); free text is not one of the options read.
  **Acts**: the `dialog` prompt (`Sessions.answer_menu/5`) presses an option. *Captured.*
- **Test**: the `ask` answer.

### S-58. A form of several questions
- **Shows**: a tab row "←  ☐ Color  ☐ Size  ✔ Submit  →", checkboxes "[ ] Small" for a
  multi-select, and the footer "Enter to select · Tab/Arrow keys to navigate · Esc to cancel".
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: the `askmulti` answer.

### S-59. Review the form's answers
- **Shows**: "Review your answers", the answers, "Ready to submit your answers?", "1. Submit
  answers", "2. Cancel".
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: S-58, answered.

### S-60. An MCP server asks for input
- **Trigger**: a server's `elicitation/create` during a tool call.
- **Shows**: "MCP server "<name>" requests your input", its message, the form's fields ("* Name:
  Type something…", "Loud: not set"), "Accept" and "Decline". Footer "Esc to cancel · ↑/↓ to
  navigate · Backspace to unset".
- **Reads**: unrecognized. **Acts**: none; caf handles no `Elicitation` hook. *Captured.*
- **Test**: the `elicit` answer with the scratch MCP server.

## 7. Errors and retries

### S-61. Retrying
- **Trigger**: 500, 529, 401, or a refused connection.
- **Shows**: "✻ 500 Internal server error · Retrying in 4s · attempt 3/10", and a line naming the
  gateway. Up to 10 attempts, with a growing wait.
- **Reads**: running; a retry looks like work. **Acts**: `interrupt`. *Captured.*
- **Test**: the `e500`, `e529` and `e401` answers, or no endpoint.

### S-62. Retrying in vim insert mode
- **Reads**: **misread** as idle (S-28). **Acts**: none. *Captured.*
- **Test**: S-25's config and the `e529` answer.

### S-63. Error after the last retry
- **Shows**: "● API Error: 500 Internal server error. This is a server-side issue…" and the
  gateway line, then the box.
- **Reads**: idle; the error is not read. **Acts**: as S-13. *Captured.*
- **Test**: the `e500` answer, waited out.

### S-64. Error at once
- **Trigger**: a 400.
- **Shows**: "● API Error: 400 <message>".
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: the `e400` answer.

### S-65. Prompt too long
- **Shows**: "Prompt is too long", then that the automatic compaction failed, and "/clear to
  start fresh".
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: the `long_prompt` answer.

### S-66. Not logged in
- **Trigger**: no token and no key.
- **Shows**: "⎿ Not logged in · Please run /login" under the prompt, and a notice at the right.
- **Reads**: idle; the notice is not read. **Acts**: none on the session. *Captured.*
- **Test**: a start with no credentials.

## 8. Usage and limits

### S-67. Usage warning
- **Trigger**: response headers with a high `5h-utilization` and an `allowed_warning` status.
- **Shows**: "You've used 93% of your 5-hour limit · resets 4:22am (UTC)" at the right above
  the box.
- **Reads**: idle; the warning is not read. **Acts**: as S-13. *Captured.*
- **Test**: the `warn` answer.

### S-68. Limit reached, continuing later
- **Trigger**: a 429 with the unified `rejected` headers. Auto-continue is on by default.
- **Shows**: "⎿ You've hit your 5-hour limit · resets 5:22am (UTC)", "Usage limit reached ·
  continuing automatically at 5:22am", and under the box "Continuing automatically at 5:22am ·
  Esc to cancel".
- **Reads**: `usage_limit_wait` with `at: "5:22am"`. **Acts**: the `limit` prompt
  (`Sessions.press_limit`). *Captured.*
- **Test**: the `limit` answer.

### S-69. Auto-continue called off
- **Trigger**: Escape on S-68.
- **Shows**: a line that the automatic continue is off, and that `/rate-limit-options` arms it
  again.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: S-68, then Escape.

### S-70. What to do at the limit
- **Trigger**: `/rate-limit-options`, or the limit when auto-continue is off.
- **Shows**: a `▔` rule, "What do you want to do?", "1. Stop and wait for limit to reset", "2.
  Wait here, then continue automatically at 5:22am", "3. Upgrade your plan". Footer "Enter to
  confirm · Esc to cancel".
- **Reads**: `usage_limit_menu` when the rule is bare (its fixture). Unrecognized when a notice
  sits in the rule, as it did after S-69. **Acts**: the `limit` prompt. *Captured.*
- **Test**: S-69, then `/rate-limit-options`.

### S-71. Waiting for the reset
- **Trigger**: option 1 on S-70.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: S-70, then 1.

### S-72. Weekly, model and extra usage limits
- **Shows**: from the strings, notices for the weekly limit, an Opus limit, and extra usage
  ("You're now using extra usage").
- **Reads**: not measured. **Acts**: the `limit` and `usage_credits` prompts cover the menus
  caf knows.
- **Test**: the `7d-*` and `overage-*` headers from the scripted endpoint.

### S-73. Usage and cost panel
- **Trigger**: `/usage` or `/cost`. Both open the Usage tab of `/config`.
- **Shows**: the session's cost and tokens. Plan bars need an account; the placeholder token has
  none.
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: `/usage`.

## 9. Compaction and context

### S-74. Context nearly full
- **Shows**: "1% until auto-compact" at the right above the box.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: the `ctx` answer (usage `input_tokens` near the window).

### S-75. Compacting
- **Trigger**: `/compact`, or the next prompt after S-74.
- **Shows**: a spinner "Compacting conversation" (from the strings; it ended too fast to
  capture).
- **Reads**: not measured. **Acts**: `interrupt` if it reads running.
- **Test**: a summary answer that streams slowly.

### S-76. Compacted
- **Shows**: "⎿ Compacted (ctrl+o to see full summary)" for `/compact`; then for both, the files
  read again ("⎿ Read notes.txt (3 lines)") and "Skills restored".
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: `/compact`, or S-74 then any prompt.

### S-77. Compaction fails at the limit
- **Shows**: "Error during compaction:" with the limit's text, then S-70.
- **Reads**: as S-70. **Acts**: as S-70. *Captured.*
- **Test**: S-68, then `/compact`.

### S-78. Context grid
- **Trigger**: `/context`.
- **Shows**: a grid of the context's use by kind, printed under the command.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: `/context`.

## 10. Commands that draw a panel or a picker

Most of these draw a `▔` rule with the picker under it. The rule often holds text at its right:
the effort ("◐ medium · /effort") or the last notice. Escape closes each. None of them reads, and
caf acts on none of them, except where the row says.

| # | Command | Shows | Reads | Acts |
|---|---|---|---|---|
| S-79 | `/model` | "Select model", numbered models; "Enter to set as default · s to use this session only · Esc to cancel" | unrecognized | `set_model` types `/model <name>` and skips the picker |
| S-80 | `/login` | a warning that a token is set, "Select login method:", three numbered methods | unrecognized | none (see S-4) |
| S-81 | `/config` | tabs Settings, Status, Config, Usage, Stats; settings as a list to toggle | unrecognized | none |
| S-82 | `/status` | the config's Status tab: version, session, folder, account, base URL, model, setting sources | unrecognized | none |
| S-83 | `/permissions` | tabs Permissions, Recently blocked, Allow, Ask, Deny, Auto mode, Workspace | unrecognized | `allow_action` edits the rules in files, not here |
| S-84 | `/mcp` with a server | "Manage MCP servers", the servers and their tool counts | unrecognized | none |
| S-85 | `/hooks` | "Hooks", the events, read-only; "Enter to view · Esc to close" | unrecognized | none |
| S-86 | `/memory` | the memory files to open, with the one loaded from a parent folder | unrecognized | none |
| S-87 | `/theme` | "Theme" and S-2's list | unrecognized | none |
| S-88 | `/resume`, `--resume` | "Resume session", a search field, sessions with age, branch and size; "Ctrl+A to show all projects · … · Esc to cancel" | unrecognized | `resume` starts a session with `--resume <id>` and skips the picker |
| S-89 | `/rewind`, Escape twice | "Rewind", "Restore the code and/or conversation to the point before…", the prompts | unrecognized | none |
| S-90 | `/export` | "1. Copy to clipboard", "2. Save to file" | unrecognized | none |
| S-91 | `/effort` | a slider from low to max, an Ultracode switch; "←/→ to adjust · Enter to confirm · s for this session only · Esc to cancel" | unrecognized | `set_effort` types `/effort <level>` and skips the slider |
| S-92 | `/plugin` | tabs Discover, Installed, Marketplaces, Errors; a warning when the directory is out of reach | unrecognized | `reload_plugins` types `/reload-plugins` (read by its result line) |
| S-93 | `/skills` | the skills and where each comes from | unrecognized | none |
| S-94 | `/help` | tabs General, Commands, Custom commands | unrecognized | none |
| S-95 | `/btw <question>` | the side answer in a panel; "↑/↓ to scroll · c to copy · f to fork · Esc to close" | unrecognized | none |
| S-96 | `/fast` | "Fast mode is currently unavailable" here | unrecognized | none |

These print one result line under the command and leave the box idle. `Screen` reads them as
idle, which is right: `/mcp` with no server, `/agents` (it says the wizard was removed),
`/list-agents`, `/output-style` (its usage), `/btw` alone (its usage), `/resume` with no session,
`/reload-plugins` (read by `Screen.result/3`). They count as one entry, S-97.

Prompt commands start a model turn and show S-27, then S-30: `/doctor`, `/init`, `/code-review`
(this version has no `/review`), `/security-review`, `/simplify`, `/insights`, `/recap`,
`/verify`, `/run` and the other skill commands. They need no entry of their own.

Not run in F-506, by what `/help` says they do (restated):

- Pickers or panels, likely `▔` screens like the table: `/auto-mode-setup`,
  `/autocompact`, `/color`, `/ide`, `/keybindings` (opens a file), `/plan` (shows the plan),
  `/remote-env`, `/rename`, `/sandbox`, `/scroll-speed`, `/statusline`, `/terminal-setup`,
  `/tui`, `/release-notes`, `/powerup`, `/mobile`, `/stickers`, `/radio`, `/voice`, `/chrome`,
  `/install-github-app`, `/install-slack-app`, `/schedule`, `/teleport`, `/upgrade`, `/logout`.
- Session changes: `/clear` (a new session), `/branch`, `/fork`, `/cd`, `/background`, `/focus`,
  `/diff` (toggles a diff panel), `/copy`, `/debug`, `/goal`, `/loop`, `/subtask`, `/batch`,
  `/workflows`, `/tasks` (S-37).
- Most need an account, a network or a desktop, so the scripted endpoint cannot bring them about.

## 11. Leaving

### S-98. Exit
- **Trigger**: `/exit`, or Ctrl+C twice. One Ctrl+C shows "Press Ctrl-C again to exit" for a
  moment and reads idle.
- **Shows**: "Resume this session with:" and the command. The command repeats the start's
  `--model`, `--permission-mode`, `--effort` and `--dangerously-skip-permissions` flags, for
  example `claude --model sonnet --permission-mode default --effort medium --resume <id>`. It
  drops `--name`.
- **Reads**: exited only when the command is `claude --resume <id>`. With any of those flags it
  is **misread** as unrecognized, and caf always starts with `--model`. **Acts**: `resume`.
  *Captured.*
- **Test**: `/exit` after one turn, with and without the flags. A session with no turn prints no
  resume line.

## 12. Not shown by this version

- The todo list (Ctrl+T): `TodoWrite` is turned off in this build, so the panel stays empty.
- A `/vim` command: vim editing is the editor mode setting (S-25).
- The update notice (S-12), on the pin.

## Proposal: a scripted endpoint for screen tests

This is a proposal. Whether the gates may run the real CLI is the operator's decision
(`docs/build-notes/F-506.md`, new-1).

**The server's shape.** One Elixir module under `caf_test` serves the Messages API on a loopback
port the test picks. Each screen has one scenario file in
`apps/caf_test/priv/scenarios/<screen>.exs`, named after the entries above (`s39_bash.exs`). A
file returns the steps of one turn: the content blocks of each answer (text, thinking,
`tool_use`), its stop reason and usage, and its headers (the `anthropic-ratelimit-unified-*`
set). An error step gives a status and a body. The test's prompt names the scenario (`go s39`).
The step is counted from the `tool_result` messages after that prompt. A request with no tools
(a title, a summary) gets a fixed short text. Scenarios that need an MCP server ship one small
stdio server beside them.

**How a test drives it.** The test starts the server, makes a scratch config with
`hasCompletedOnboarding` and the folder's trust mark, and starts the CLI through caf's own
`Sessions` with `ANTHROPIC_BASE_URL`, a placeholder `CLAUDE_CODE_OAUTH_TOKEN`, and telemetry,
error reports and the updater off. It types `go <scenario>` through `Inlet` and waits on the
screen's reading as an announced event, never a sleep. It then asserts both the reading and
caf's act: the prompt it makes, and the key it sends. Each test also saves its capture, which
renews the fixtures per version.

**How the binary is pinned.** The CLI is the one `devenv.nix` names. A test reads its version
with `claude --version` and skips with a stated reason when the scenario set was not written
for it. The nix wrapper's environment stays: it already turns off the updater.

**How it runs.** Under its own tag and alias (`mix test.screens`), not the gates. It runs in a
network namespace with loopback only (`unshare -cn`), so the CLI cannot reach any host. The work
folder sits outside every repository, since the CLI loads `CLAUDE.md` files from parent folders.
Each test ends its tmux server by its socket and checks that no process it started is left.
