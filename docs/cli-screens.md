# Claude Code 2.1.322: every screen, and what caf makes of it

This page lists each screen and modal state that the pinned Claude Code (2.1.322, `devenv.nix`)
can draw. For each one it gives how the screen is reached and what it shows. It also says what
`Screen` reads there, what caf can do there, and how a test brings it about. The hand runs
behind it are in `docs/build-notes/F-506.md`. Four sections close it: the endpoints the CLI
calls besides the Messages API, a table of account lifecycle scenarios, the chat elements and
how caf can capture each, and a proposal for a scripted endpoint that would let tests bring
each screen and scenario about.

## How to read an entry

- **Trigger**: what brings the screen up.
- **Shows**: its title or telltale line, its choices and their keys. Quoted text is the screen's
  own short label, so a reader can be written against it.
- **Reads**: what `CodingAgentFramework.Screen.read/2` answers with the 2.1.322 reading
  (`Screen.Reading.V2_1_322`), checked on a capture. `unrecognized` means
  `{:unknown, {:unrecognized, "2.1.322"}}`. A wrong answer is marked **misread**.
- **Acts**: the caf tool or function that acts on the screen today, or none.
- **Test**: how a scripted endpoint (`ANTHROPIC_BASE_URL` on loopback) or a scratch config
  directory brings the screen about, or why neither can. "The proxy" is the scripted account
  endpoint of the section Endpoints: a loopback HTTPS proxy with a scratch certificate authority.

Every entry marked *captured* was drawn by the pinned binary in a 120x40 tmux pane during
F-506. The rest come from the binary's own strings, caf's fixtures, or Claude Code's public
documentation and changelog, restated here.

Counts: 104 screens. `Screen` reads 42 right, misreads 14, and leaves 44 unrecognized; 4 were not
measured. caf can act on 48: on an idle or running screen, by a startup rule or prompt, or by its
permission hold, which answers a tool call whatever the screen reads.

## 1. Start and first run

### S-1. Onboarding connectivity check
- **Trigger**: a config directory with no `hasCompletedOnboarding` in its `.claude.json`, or
  one with it false. `/logout` sets it false (S-103).
- **Shows**: "Unable to connect to Anthropic services" and the failed host, then the program
  exits. It checks `api.anthropic.com/api/hello` and `platform.claude.com/v1/oauth/hello` even
  when `ANTHROPIC_BASE_URL` points elsewhere. Behind a proxy it adds "A proxy is configured".
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: a fresh config in a network namespace with loopback only. With the proxy answering
  both checks with 200, the check passes.

### S-2. Theme picker
- **Trigger**: the first start of a config directory that passed S-1.
- **Shows**: "Let's get started.", "Choose the text style…", unnumbered options with `❯` and `✔`.
  Arrows move, Enter picks.
- **Reads**: dialog `:theme` (first run). **Acts**: the startup rule presses the default
  (F-499).
- **Test**: the proxy answering S-1's checks (not run past S-1 in F-506). With no proxy, no
  offline test reaches it. F-499's fixture covers it.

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
- **Test**: as S-2. A token or an API key in the environment skips it. The proxy can finish
  the login it starts (S-99).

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
- **On 2.1.358** the dialog says what the tool does: "About the … Tool:", then its description, cut
  with "…" and "(ctrl+o to expand description)". A tool whose `_meta` holds
  `anthropic/requiresUserInteraction` asks before each call, also in auto mode. Its dialog has Yes and No
  alone, and gives no reason. An ask rule or a `PreToolUse` hook that answers `ask` adds "Yes, and don't
  ask again for …" and a line with the reason. In auto mode `destructiveHint` alone did not ask.
- **The hint** "ctrl+x r to report unwanted prompt" may stand in the last line on 2.1.358, before "esc to
  cancel". By its text its keys report the prompt and answer nothing, so it is no option. No capture of
  ours shows it: the text is from a live 2.1.358 screen, passed on as text.
- **Reads**: a permission menu, by the release's reading; with any other unknown hint, unrecognized. **Acts**: the
  menu's card. The `PermissionRequest` is posted with no `tool_use_id`, so it opens no card of its own.
  *Captured* on 2.1.358 in panes 180 and 60 columns wide, with a short and a long input.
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

### S-104. Auto mode asks after three blocked actions
- **Trigger**: auto mode, once its check blocked three actions in a row.
- **Shows**: the tool's dialog, such as "Bash command", with a `│` block: "Auto mode needs your confirmation
  for this command. 3 consecutive actions were blocked. Please review the transcript before continuing."
  and "Latest blocked action: " with the check's reason. Then "⚠ Claude Code will automatically block this
  request in 1:53, to avoid holding up an unattended session", its clock drawn again every second (with a
  screen reader, "in about 2 minutes"), "Do you want to proceed?", and the tool's options.
- **The countdown** goes away at the first key that moves the marker, and the dialog then stays. At its
  end the call is denied, as S-41. The next blocked call asks at once, with "4 consecutive" and no countdown.
- **Reads**: a permission menu, also with S-46's hint. Its reason and countdown are in the detail.
  **Acts**: the menu's card, which closes with the dialog. A No is lost at the first press
  (F-1091, new-4). *Captured* on 2.1.358 in panes 180 and 60 columns wide.
- **Test**: three `{:judged, :flagged, _}` steps in a row (`cli_mcp_dialog_record_test.exs`).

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
- **Test**: the `e500`, `e529` and `e401` answers, or no endpoint. With a credentials file, a
  401 first makes the CLI refresh its token (`platform.claude.com/v1/oauth/token`) and retry
  ("API error · Retrying in 1s · attempt 1/10"); when the refresh is refused, see S-66.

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
- **Trigger**: no token and no key; or a credentials file whose access token has expired and
  whose refresh is refused (`400 invalid_grant`), at start or on a 401 during a turn. A
  refused refresh blanks both tokens in `.credentials.json` and keeps the file.
- **Shows**: "⎿ Not logged in · Please run /login" under the prompt, and "Not logged in · Run
  /login" at the right of the footer. A turn ends at once, with no retry.
- **Reads**: idle; the notice is not read. **Acts**: none on the session. *Captured.*
- **Test**: a start with no credentials; or the proxy refusing the refresh, with an expired
  `expiresAt` or with the `e401` answer.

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
  Esc to cancel". On a subscription config (a credentials file, profile and usage from the
  proxy) the line ends "· /usage-credits to continue now", whether extra usage is on or off.
  The limit line then adds "/usage-credits to finish what you're working on."
- **Reads**: `usage_limit_wait` with `at: "5:22am"`, with or without the `/usage-credits`
  suffix (F-545). **Acts**: the `limit` prompt (`Sessions.press_limit`). *Captured.*
- **Test**: the `limit` answer; the suffix with the proxy and `lim-5h-<seconds>`.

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
  confirm · Esc to cancel". On a subscription config option 3 is "Switch to usage credits".
  When the headers refuse extra usage, choosing it prints only "Visit
  https://claude.ai/settings/usage… to manage usage credits." and the box comes back.
- **Reads**: `usage_limit_menu` when the rule is bare (its fixture). Unrecognized when a notice
  sits in the rule, as it did after S-69. **Misread** as a generic `menu` dialog when the rule
  holds the effort (S-72's captures), so caf's healer leaves it unplaced. **Acts**: the `limit`
  prompt for `usage_limit_menu`; F-198's `dialog` prompt for the generic menu. *Captured.*
- **Test**: S-69, then `/rate-limit-options`; or `lim-7d-<seconds>` with a far reset.

### S-71. Waiting for the reset
- **Trigger**: option 1 on S-70.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: S-70, then 1.

### S-72. Weekly, model and extra usage limits
- **Trigger**: a 429 whose `representative-claim` is `seven_day`, `seven_day_opus` or
  `seven_day_sonnet`, with `overage-status` `rejected` or `allowed`.
- **Shows**: "⎿ You've hit your weekly limit · resets Dec 13, 2:54am (UTC)", or "…your Opus
  limit…". A reset four days away opens S-70 at once (as `/rate-limit-options`), not the wait of
  S-68. With extra usage allowed, the CLI switches by itself: the turn ends, and the footer says
  "Now using usage credits" and "You're now using usage credits · Your Opus limit resets …".
- **Reads**: S-70's menu as a generic `menu` (**misread**, see S-70); the switch as idle, with
  its footer not read. **Acts**: F-198's `dialog` prompt for the menu. *Captured.*
- **Test**: `lim-7d-345600`, `lim-opus-345600` and `lim-opus-345600-ov` on the scripted
  endpoint, with the proxy.

### S-73. Usage and cost panel
- **Trigger**: `/usage` or `/cost`. Both open the Usage tab of `/config`.
- **Shows**: the session's cost and tokens. With a credentials file it calls
  `api.anthropic.com/api/oauth/usage` and draws a bar per window ("Current session", "Current
  week", a model's week) and the usage credits spent of the monthly limit. Unanswered, it says
  "Could not refresh usage data · r to retry". An environment token skips the call.
- **Reads**: unrecognized. **Acts**: none. *Captured.*
- **Test**: `/usage`, with the proxy answering the usage call.

## 9. Compaction and context

### S-74. Context nearly full
- **Shows**: "1% until auto-compact" at the right above the box.
- **Reads**: idle. **Acts**: as S-13. *Captured.*
- **Test**: the `ctx` answer (usage `input_tokens` near the window).

### S-75. Compacting
- **Trigger**: `/compact`, or the next prompt after S-74.
- **Shows**: "✢ Compacting conversation… (0s)" with a tip line under it, over an empty box. The
  footer says "esc to interrupt". The clock counts from the compaction's start. A failed request
  puts "✻ API error · retrying in 1s · attempt 1/3" in the spinner's place, and 2.1.322 writes
  "Retrying". While its hooks run the spinner says "Running PreCompact hooks…" or "Running
  PostCompact hooks…".
- **Reads**: running, with `compacting: %{elapsed_s: 0}`; on the retry line running with
  `retrying: true`, and on a hooks' spinner running alone. `Screen.activity/2` gives the verb
  "Compacting conversation", the clock and `compacting: true`, and none of them on the retry line.
  **Acts**: `interrupt` (Escape) ends it: the box is idle and holds `/compact` and its hint again.
  *Captured* on 2.1.322 and 2.1.354, and read live on 2.1.358.
- **Test**: a summary answer held back (`ScriptedApi`'s `compact:` with `:hold`).

### S-76. Compacted
- **Shows**: "⎿ Compacted (ctrl+o to see full summary)" for `/compact`; then for both, the files
  read again ("⎿ Read notes.txt (3 lines)") and "Skills restored". On 2.1.354 a line for each
  compaction hook that ran follows, with the hook's command or URL.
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
| S-80 | `/login` | with an environment token, a warning that a token is set, then "Select login method:", three numbered methods; with a credentials file, the flow of S-99 at once | unrecognized | none (see S-4) |
| S-81 | `/config` | tabs Settings, Status, Config, Usage, Stats; settings as a list to toggle | unrecognized | none |
| S-82 | `/status` | the config's Status tab: version, session, folder, login method, email, base URL, proxy, extra CA, model, setting sources; with a custom base URL, "Managed settings (remote): not fetched" and "Organization policy: not fetched" | unrecognized | none |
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
| S-95 | `/btw <question>` | under a `▔` rule, `/btw` and the question, then "Answering…" over "esc to close", then the answer over "c to copy · f to fork · esc to close", with "↑/↓ to scroll" before it for a long one; a failed request shows its error and no fork | unrecognized; `Screen.side_question/2` reads it on 2.1.358 | none |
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
  `/install-github-app`, `/install-slack-app`, `/schedule`, `/teleport`, `/upgrade`. (`/logout`
  is S-103.)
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

## 12. Account and network

### S-99. Login with a code
- **Trigger**: `/login` on a config with a credentials file, or the subscription choice of S-4.
- **Shows**: "Login", "Browser didn't open? Use the url below to sign in (c to copy)", the
  authorize address (`claude.com/cai/oauth/authorize`, its callback on `platform.claude.com`),
  and "Paste code here if prompted >", which masks what is typed. After a code: "Logged in as
  <email>", "Login successful. Press Enter to continue…", then "⎿ Login successful" in the
  session, which goes on.
- **Reads**: unrecognized while the dialog shows. After it, on 2.1.322 and 2.1.354, the
  session's screen reads `login: :success` while the echo and "⎿ Login successful" are its
  last block (F-857's recordings). The session then sends the failed turn again by itself,
  and a line that turn draws goes under the same echo. **Acts**: none in the session. caf
  logs in with `claude auth login` in a window of its own (`login_start`, `login_screen`,
  `login_send`). *Captured.*
- **Test**: the proxy answering the code exchange and the profile; type any `<code>#<state>`,
  the state copied from the address.

### S-100. The stream breaks
- **Trigger**: the connection closes in the middle of a streamed answer.
- **Shows**: "Streaming response ended before any complete data was received. Retrying without
  streaming.", then, when the retry fails too, "● API Error: API returned an empty or malformed
  response (HTTP 200)" with the stream's counts.
- **Reads**: running, then idle. **Acts**: as S-13. *Captured.*
- **Test**: the `net-cut` answer: headers and the first events, then the socket closes.

### S-101. The wait past its reset
- **Trigger**: S-68 at and after the reset time.
- **Shows**: under the box, "⚠ Usage limit reached · limit resets 2:52am" and "Continuing
  shortly · Esc to cancel". About 90 s after the reset the CLI sent its turn: "● Usage limit
  reset · Continuing automatically". A limit that comes back arms S-68 again for the new reset.
- **Reads**: **misread** as idle. **Acts**: caf's healer, reading idle, types its go-on at the
  reset plus 2 min, which can race the CLI's own turn. *Captured.*
- **Test**: `lim-5h-90`, then wait out the reset.

### S-102. The reset passed while the machine slept
- **Shows**: from the strings, "Your usage limit has reset" and "Press enter to continue", in
  place of S-101 when the clock jumped past the reset.
- **Reads**: not measured. **Acts**: none.
- **Test**: not reachable without moving the clock; a fixture from the strings.

### S-103. Logout
- **Trigger**: `/logout`.
- **Shows**: the CLI revokes the refresh token, deletes `.credentials.json`, sets
  `hasCompletedOnboarding` false in `.claude.json`, and exits with S-98's resume line. The next
  start meets S-1 and the onboarding again.
- **Reads**: as S-98, **misread** with caf's flags. **Acts**: none. caf finds the account logged
  out only at its next `claude auth status` check. *Captured.*
- **Test**: the proxy answering the revoke call, a credentials file, then `/logout`.

## 13. Not shown by this version

- The todo list (Ctrl+T): `TodoWrite` is turned off in this build, so the panel stays empty.
- A `/vim` command: vim editing is the editor mode setting (S-25).
- The update notice (S-12), on the pin.

## Endpoints

This section lists each address the pinned CLI called besides the Messages API, measured by hand
against a logging proxy on loopback (`docs/build-notes/F-506.md`). No real account was used.

**How a local server answers them.** `ANTHROPIC_BASE_URL` moves only the Messages calls. Every
account call goes to `api.anthropic.com`, `platform.claude.com` or a download host, whatever the
base URL says. They all honor `HTTPS_PROXY`, and the CLI trusts an extra certificate authority
from `NODE_EXTRA_CA_CERTS` (the nix wrapper sets `CLAUDE_CODE_CERT_STORE=system`, so
`SSL_CERT_FILE` counts too). A loopback proxy that ends TLS with a scratch authority's
certificate can then log and answer every call. That is "proxy" below.

**What the credentials decide.** With `CLAUDE_CODE_OAUTH_TOKEN` in the environment the session
has the inference scope only, and the CLI skips the profile and usage calls. With a
`.credentials.json` holding the profile scope it makes all of them. A test of the account
lifecycle needs the file, with placeholder tokens.

| Address | When | What the CLI reads | Answered by |
|---|---|---|---|
| `POST /v1/messages`, streamed | each turn | the answer; the `anthropic-ratelimit-unified-*` headers: status, reset, representative claim, per window (`5h`, `7d`) status, reset and utilization, overage status, reset and disabled reason | base URL |
| `POST /v1/messages/count_tokens` | before a turn, for the context count | `input_tokens` | base URL |
| `POST /v1/messages`, not streamed | auto mode's check of an action, with a credentials file | the check's verdict; an unusable answer blocks the action (S-10, S-50) | base URL |
| `GET api.anthropic.com/api/hello`, `GET platform.claude.com/v1/oauth/hello` | the onboarding (S-1) | the status only | proxy |
| `POST platform.claude.com/v1/oauth/token` | a login code (S-99); an expired token or a 401 (refresh) | `access_token`, `refresh_token`, `expires_in`, `scope`, written to `.credentials.json`; `400 invalid_grant` blanks them (S-66) | proxy |
| `POST platform.claude.com/v1/oauth/token/revoke` | `/logout` (S-103) | the status only | proxy |
| `GET /api/oauth/profile` | start, after a login or refresh | the email, name, `has_claude_max`, `has_claude_pro`, the organization's type, billing type and `rate_limit_tier`: the banner's plan and `/status`'s email | proxy |
| `GET /api/oauth/usage` | `/usage` (S-73) | per window `utilization` and `resets_at` (`five_hour`, `seven_day`, `seven_day_opus`, `seven_day_sonnet`), and `extra_usage` (on, monthly limit, credits used) | proxy |
| `POST /api/eval/sdk-<key>` | start | feature flags for the account; a 404 leaves the defaults | proxy |
| `GET /api/claude_cli/bootstrap?entrypoint=cli&model=…` | start, `/model` | start settings; a 404 is accepted | proxy |
| `GET /api/oauth/claude_cli/roles`, `GET /api/organization/claude_code_first_token_date` | after a login | the account's roles and first use; a 404 is accepted | proxy |
| `GET /api/oauth/organizations/<id>/referral/eligibility`, `GET /v1/privacy-consents/checkup` | start, with a profile | offers and consent notices; a 404 is accepted | proxy |
| `GET /api/claude_code_penguin_mode` | start | an organization switch, by its name likely fast mode's (S-96); not confirmed | proxy |
| `GET /mcp-registry/v0/servers?…`, `GET /api/directory/plugins?…` | start, plugin refresh | the MCP registry and the plugin directory; a 404 gives "Anthropic Directory is unavailable" | proxy |
| `GET downloads.claude.ai/claude-code-releases/plugins/claude-plugins-official/latest`, `github.com/anthropics/claude-plugins-official.git` | start | the official plugin marketplace | proxy |
| `GET raw.githubusercontent.com/anthropics/claude-code/refs/heads/main/CHANGELOG.md` | start | the release notes | proxy |
| `POST /api/event_logging/v2/batch` | every few seconds | nothing; a 404 is logged and dropped | proxy; off with `DISABLE_TELEMETRY` |
| `GET /api/web/domain_info?domain=…` | WebFetch's domain check (S-45), from the strings | whether the domain may be fetched | proxy; not measured |

Not called in F-506's runs:

- The model list: `/model` draws a built-in list (S-79); `/v1/models` was not called.
- The update check: the nix wrapper sets `DISABLE_AUTOUPDATER=1`.
- Remote managed settings and the organization policy: `/status` says neither is fetched with a
  custom base URL. A test of them would send the Messages calls through the proxy as well.
- Remote and cloud features in the strings: `/v1/code/sessions…`, `/v1/sessions`,
  `/v1/environments`, `/v1/files`, `/v1/mcp_servers`, `/api/oauth/account/settings`.
- Address variables in the strings, not tried: `CLAUDE_CODE_API_BASE_URL`,
  `CLAUDE_CODE_CUSTOM_OAUTH_URL` (refused unless approved: "is not an approved endpoint"),
  `CLAUDE_LOCAL_OAUTH_API_BASE`, `CLAUDE_CODE_GB_BASE_URL`, `CLAUDE_CODE_CLIENT_DATA_URL`. The
  proxy needs none of them.

No address was found that a local server cannot answer. The browser's authorize page is not
called by the CLI; a test types a code instead (S-99).

## Scenarios of the account lifecycle

One row per case. **Script** is how the scripted endpoint (`go <scenario>`), the proxy or a
scratch config brings it about. **Screen** is the entry above. **Hold** is the state and the
owner caf should record: the owner is the one who must act, caf itself, the person (through a
main's prompt) or the parent (for a delegate). **Way out** is what that owner can do.
**Mailboxes** says whose messages caf must hold, and when it frees them. **Today** says what caf
does now; a gap names its finding in `docs/build-notes/F-506.md`.

Limits are scripted with `lim-<window>-<seconds>[-ov]`: a 429 for the window `5h`, `7d`,
`opus` or `sonnet`, with its reset that many seconds away, and `ov` when extra usage is allowed.

| # | Case | Script | Screen | Hold | Way out | Mailboxes | Today |
|---|---|---|---|---|---|---|---|
| L-1 | An account added | the proxy answers the code exchange and the profile; `claude auth login` in caf's login window | S-99 | the account usable, no agent yet; owner the person | `login_send` with the code | none | handled by `Logins` |
| L-2 | The first start on a new account | a config without `hasCompletedOnboarding`; the proxy answers S-1 | S-1 to S-4 | a startup dialog; owner caf (startup rule) | the startup rule presses through | the new agent's, until it is idle | S-1 unread; new-3 and F-499 |
| L-3 | An account removed: logout | `/logout` in a session, or the revoke answered and the refresh refused | S-103, then S-66 in its other sessions | each agent on the account logged out; owner the person (main) or the parent (delegate) | log in again and resume, or move to another account | held for every agent on the account until a login or a move | seen only at the next start; new-16 |
| L-4 | Auth expired, refresh works | an expired `expiresAt`, the proxy answers the refresh | none; one retry of S-61 on a 401 | unchanged | none needed | unchanged | right: nothing to do |
| L-5 | Token revoked mid-turn | `e401` and the refresh refused | S-66 | the agent logged out; owner as L-3 | as L-3 | held as L-3 | reads idle; a delegate's error result counts as a finished turn; new-16 |
| L-6 | Session limit, reset seconds away | `lim-5h-30` | S-68, S-101, then a turn | limited until the reset, window `five_hour`; owner the CLI's own wait, watched by caf | the wait; Escape; `/usage-credits` | the agent's held until the reset, then freed | S-68 misread with its suffix, S-101 misread; new-14 |
| L-7 | Session limit, minutes away | `lim-5h-600` | S-68 | as L-6 | as L-6 | as L-6 | as L-6 |
| L-8 | Session limit, hours away | `lim-5h-10800` | S-68 | as L-6; past 2 h a delegate moves to an account with room, a main's `limit` prompt offers the move | wait, move, or leave | held until the reset or the move | the healer moves and prompts; the reading as L-6 |
| L-9 | Weekly limit, days away | `lim-7d-345600` | S-72, then S-70 at once | limited, window `seven_day`; owner the person (main) or caf's move (delegate) | wait, move, credits, or leave | held until the reset or the move | the menu reads as a generic menu: two prompts; new-15 |
| L-10 | Model limit | `lim-opus-345600` | S-72, S-70 | limited for that model only; the account has room for other models; owner the person | switch the model (`set_model`), move, or wait | the agent's held; the account's other agents free | the whole account is marked and its delegates held; new-17 |
| L-11 | The reset passes while the agent waits | `lim-5h-90`, then wait | S-101, then "Usage limit reset · Continuing automatically" | limited, then running; owner the CLI | none needed | freed at the reset | S-101 reads idle; the healer types a second go-on; new-14 |
| L-12 | The reset passes while the machine sleeps | a clock jump past the reset | S-102 | limited past its reset; owner caf | press Enter | freed at the reset | not read; not measured |
| L-13 | The limit comes back at once | the `lim-*` answer again after the reset | S-68 again, with the new reset | limited again; caf counts the go-on | the wait, or a move after `bound:` go-ons | held again | the CLI's own continues are not counted; new-14 |
| L-14 | Subscription canceled mid-turn | the profile without a plan and a 403 on the next call (the real answer is not known) | S-63 or S-64 | the account without a plan; owner the person | renew the plan, or move the agents | held for the account's agents | not recognized; new-18 |
| L-15 | Subscription canceled mid-wait | as L-14, after a `lim-*` wait | S-101, then S-63 | as L-14 | as L-14 | as L-14 | as L-14 |
| L-16 | Subscription reactivated | the profile with a plan again | none | the account usable; owner the person | `login` prompt's "check", then resume | freed | the `login` prompt covers only a logged-out account; new-18 |
| L-17 | Plan changed | the profile's `rate_limit_tier` changed; new headers | S-70's option 3 changes label | unchanged; new windows apply | none | unchanged | the `usage_credits` prompt offers whatever option 3 says, "Upgrade your plan" included; new-18 |
| L-18 | Extra usage offered | `lim-7d-345600` with the overage `allowed` | S-70 with "Switch to usage credits" | limited, `can_spend`; owner the person, with a deadline | switch to credits, wait, or move | held until answered | the `usage_credits` prompt; the menu as L-9 |
| L-19 | Extra usage accepted | `lim-opus-345600-ov`, or option 3 | S-72's switch, "Now using usage credits" | running on credits; owner none | none needed | freed | the switch is not read; the limit record stays; new-17 |
| L-20 | Extra usage declined or not answered | L-18, then "Stop and wait" | S-71 | limited until the reset | the wait | held until the reset | the healer presses "Stop and wait" |
| L-21 | Extra usage refused by the account | `lim-7d-345600` (overage `rejected`) | S-70, option 3 prints a link | limited; owner caf | wait or move | held until the reset or the move | with `can_spend` false the healer presses "Stop and wait"; the menu as L-9 |
| L-22 | 401 or 403 | `e401`, `e403` | S-61, then S-66 or S-63 | as L-5 for 401; an error for 403; owner the person | log in, or retry | freed: the agent is idle | errors not read; new-12, new-16 |
| L-23 | 429 that is not a usage limit | a 429 without the unified `rejected` headers | S-61 | running (retrying) | none needed | freed | reads running |
| L-24 | 529 overloaded, 5xx | `e529`, `e500` | S-61, then S-63 | running, then an error; owner caf, then the person | retry the turn | freed | the final error reads idle; new-12 |
| L-25 | Network lost mid-stream | `net-cut` | S-100 | as L-24 | as L-24 | freed | the error reads idle; new-12 |
| L-26 | The model picker | `/model` | S-79 | unchanged | Escape; `set_model` skips it | unchanged | handled by `set_model` |
| L-27 | Permissions | `go bash`, `go edit`, hooks | S-39 to S-51 | waiting on a permission; owner the person or the parent | `answer` | held while the hook holds | handled by the hook hold; new-4, new-5 |
| L-28 | Compaction | `ctx`, `/compact` | S-74 to S-77 | running, then idle | `interrupt` | unchanged | reads idle or running |
| L-29 | An update | off in the wrapper | S-12 | unchanged | none | unchanged | not shown on the pin |
| L-30 | **Regression (F-498, F-498b, F-498c):** a limit copied from another account | account A hits `lim-5h-10800`; caf moves the agent to account B, and the copy marks `<session>.copied`; B's endpoint answers normally | none on B | B is not limited, and neither is the moved agent; owner none | none needed | B's delegates' and the moved agent's stay free | `Usage.copied?/2` and `drop_foreign/2`, `Limit.belongs?/2`, `Agents.limit/1`, the healer's Foreign clause, and `mark` of same-account delegates only. F-498c clears a delegate's account mark once the account's record no longer holds it. Tests: `usage_test.exs:144`, `:185`, `:265`; `limits_test.exs:566`, `:598`, `:620` and F-498c's; `mailbox_test.exs:269`. One gap found by reading; new-19 |

Rows L-14 to L-17 script what a lapsed or changed plan likely looks like. The real server's
answer to a lapsed plan was not measured, since no real account may be used.

## Chat elements

This section lists what the CLI draws inside the conversation besides plain text. For each
element it says where caf can capture it and how live that is. It also says what caf captures
today and sketches the typed event it would become, so a chat view can draw each element and
follow subagents while they run.

**The sources and their delay**, measured on 2.1.322 in F-506 and before:

- **Screen**: what the pane draws, token by token, read by `Screen` at the rate caf captures
  it. Only the screen shows a reply while it streams, the spinner, and retries.
- **Session transcript**: `<config>/projects/<project>/<session>.jsonl`, appended once per
  finished block. A reply streamed for 120 s was written as one line at its end (or at an
  interrupt). A `tool_use` line is in the file when the tool starts (F-235). caf reads it with
  `Transcripts`, every `interval:` ms.
- **A subagent's transcript**: `<session>/subagents/agent-<id>.jsonl` and its `.meta.json`
  (`toolUseId`, `agentType`, `description`), appended as the session's own file is (F-237).
  Each line has `isSidechain: true` and the `agentId`.
- **A task's output file**: `/tmp/claude-<uid>/<project>/<session>/tasks/<id>.output`, named by
  the `<task-notification>` and by the Agent result's `outputFile`. The command writes it as it
  runs; F-506 did not time it.
- **Hooks**: posted to caf's `Intake` when the event happens. caf registers SessionEnd, Stop,
  StopFailure, SubagentStart, SubagentStop, Notification, UserPromptSubmit, PermissionRequest,
  PermissionDenied, PostToolUse, PostToolUseFailure and ConfigChange, and PreToolUse and
  SessionStart through a callback. The binary also names PreCompact, PostCompact,
  PostToolBatch, TaskCreated, TaskCompleted, Elicitation, ElicitationResult,
  InstructionsLoaded, CwdChanged, FileChanged, WorktreeCreate and TeammateIdle; their payloads
  were not measured.

**What caf captures today**: `Transcripts.Fold.entries/2` turns transcript lines into
`prompt`, `assistant`, `tool_call`, `notice`, `interrupt` and `system` entries, and its fold keeps
tool calls, subagents (`agent_tools`, `take_file/3`), open background shells (`shells`),
Claude Code's queue and the last usage limit. `Intake` keeps the hook events above. The table
names the entry or field, or "none".

| Element | Where caf can capture it | Live: source and delay | caf today | Typed event |
|---|---|---|---|---|
| Reply text | screen; transcript `assistant` text block | screen per token; transcript per finished block | `assistant` entry | `reply` {id, text, done} |
| Thinking | transcript `thinking` block (its text and signature) | per finished block | none: skipped | `thinking` {id, text} |
| Tool call and result | transcript `tool_use` and `tool_result`; PreToolUse, PostToolUse, PostToolUseFailure | the call at its start, the result at its end | `tool_call` entry: input, result text (20,000 characters at most), error, duration | `tool.started` {id, name, input}; `tool.ended` {id, result, is_error, ms} |
| Diff of an edit | Edit's `toolUseResult.structuredPatch` and `originalFile`; Write's input; PostToolUse's `tool_response` | at the result | the input only; the patch is dropped | `diff` {tool_id, path, hunks, created?} |
| A permission asked and answered | PermissionRequest, PreToolUse (held); screen S-39 to S-51; a refusal's `tool_result` | at the event | `Intake` holds and the `permission` prompt | `permission.asked` {tool_id, name, input, reason}; `permission.answered` {tool_id, by, choice} |
| Hook output | a refusal's `tool_result` text ("PreToolUse:Write hook error: …", measured); `hook_*` attachments (`hook_success`, `hook_additional_context`, `hook_blocking_error`, `hook_system_message`, from the strings) | at the hook's end | none | `hook` {event, tool_id?, outcome, text} |
| Subagent block and progress | the Agent `tool_use` (description, prompt, type) and its result (`agentId`, `isAsync`, `outputFile`, `status`, `resolvedModel`); the subagent's own file; SubagentStart and SubagentStop | start and stop at the event; progress per finished block of its own file | fold `subagents`, `agent_tools`, `files`; `Intake` SubagentStart and SubagentStop | `agent.started` {agent_id, tool_id, type, description}; then every event above with `agent_id`; `agent.ended` {agent_id, status} |
| Background shell | Bash with `run_in_background` and its `backgroundTaskId`; the task's output file; the `<task-notification>` (`queued_command` attachment) | output live in its file; the end at the notification | fold `shells` (F-443), `notice` entry with `task_id` and `status` | `task.started` {task_id, tool_id, command}; `task.output` {task_id, bytes}; `task.ended` {task_id, status} |
| Background agent | as a subagent, with `isAsync` and the notification | as a subagent | as a subagent and a shell | as a subagent, and `task.ended` |
| Todo list | none: `TodoWrite` is off in this build, and no Task tool was called | none | none | `todos` {items: [{text, status}]} when a version shows one |
| Plan mode and its exit | `permission-mode` lines (`permissionMode`); `plan_mode` and `plan_mode_exit` attachments; ExitPlanMode's `tool_use` (`input.plan`) and its result | per line | `tool_call` entry only | `mode` {mode}; `plan` {tool_id, text, outcome} |
| Questions | AskUserQuestion's `tool_use` (`questions`) and `toolUseResult` (`answers`, `annotations`); screen S-57 to S-59 | at the call and the answer | `tool_call` entry | `question` {tool_id, questions}; `answered` {tool_id, answers} |
| Compaction | `system` `compact_boundary` (`compactMetadata`: trigger, tokens before and after, ms) and the `isCompactSummary` prompt; PreCompact and PostCompact; screen S-75 | at the boundary; "Compacting" only on the screen | `system` entry with `compact`, the summary widget (F-449) | `compact` {trigger, pre_tokens, post_tokens, summary} |
| Errors | the `isApiErrorMessage` reply (`apiError`, `apiErrorStatus`, `error`); StopFailure | at the turn's end | `system` entry `api_error`; the usage limit | `error` {kind, status, text} |
| Retries | screen only (S-61: "attempt 3/10", the wait) | screen | none (reads running) | `retry` {attempt, of, wait_s, status} |
| Notices | `system` `informational` lines with a `level` (the limit wait, auto mode's notice, a refusal noted, a stream retried) | per line | `system` entry; the level is dropped | `notice` {level, text} |
| Turn end | `system` `turn_duration` (`durationMs`, `messageCount`); Stop | per line | `system` entry | `turn.ended` {ms, messages} |
| Interrupt | the `[Request interrupted by user]` prompt line | per line | `interrupt` entry | `interrupt` {tool_use} |
| Queued message | `queue-operation` lines; screen S-17 | per line | fold `queue` (F-267) | `queued` {text}; `dequeued` {text} |
| Local command | `system` `local_command` lines (`/model` and the rest) | per line | `system` entry | `command` {name, output} |
| Files and skills attached | `file`, `invoked_skills`, `queued_command` attachments | per line | none, but `queued_command` | `attached` {kind, name} |
| Usage warning | screen S-67; the headers, not the transcript | screen | none | `usage` {window, percent, resets_at} |

Elements found only in the strings and not drawn in F-506's runs: the Task tools' lists
(`TaskCreate`, `TaskUpdate`, `TaskList`, `TaskGet`), teammates (`TeammateIdle`), and worktrees
(`WorktreeCreate`).

### What the pane draws for each

caf's pane capture reads none of these blocks today: `Screen` answers the box's state (idle,
running, a dialog), not the conversation above it.

- **A subagent**: "● Agent(<description>)", then "⎿ Backgrounded agent (↓ to manage · ctrl+o to
  expand)" for a background one, and the turn line "✻ Waiting for 1 background agent to
  finish". Its own steps show only in its view (S-36, after "← for agents") or the tasks panel
  (S-37). Its end comes back as a notification and a new turn (S-35, new-8).
- **A tool call**: collapsed to a summary, "Ran 1 shell command", "Read notes.txt (3 lines)";
  Ctrl+O opens the full calls and results (S-38).
- **A background shell**: the call's summary, then "· 1 shell still running" on the turn's end
  line; its output in the tasks panel and S-34; its end as a notification.
- **A permission or choice inside a turn**: the dialogs of S-39 to S-51 and S-57 to S-59 take
  the box's place; when answered, the call's block shows the outcome ("User answered Claude's
  questions", "User rejected Claude's plan").
- **Plan mode**: the footer "⏸ plan mode on"; the plan's approval (S-53) draws the plan in a
  box, and a refusal keeps it under "User rejected Claude's plan".
- **Todo list**: none in this build (section 13).
- **Compaction**: "Compacting conversation" while it runs (S-75), then "⎿ Compacted (ctrl+o to
  see full summary)" and the files read again (S-76).
- **Errors, retries and notices**: S-61 to S-66, the limit lines of section 8, and the
  notices at the right above the box (S-67, S-74).

### Tool results that get cut

A result is cut in four places, and only the first is caf's:

- caf keeps a result's text up to 20,000 characters in a `tool_call` entry (`Fold`).
- The pane collapses each call to a summary line (above).
- The CLI writes a large result to a file under the session's `tool-results/` folder and gives
  the model `<persisted-output>` with a preview; `<truncated-output>` marks a cut result
  (strings; not measured in F-506).
- Later in a long session the CLI replaces old results with "[Old tool result content
  cleared]" (strings).

The transcript's `toolUseResult` keeps the tool's own structured answer (for Edit the
`structuredPatch` and `originalFile`), so a full result can come from it or from the persisted
file, not from the pane.

### Live output: a sketch

This is a design sketch; nothing of it is built. A chat view that watches a subagent live
needs one ordered stream per session, of typed events made from the sources above. Each event
has `session`, `agent_id` (nil for the main session), `at` (the source's timestamp, ms), and
`source` (`transcript`, `agent_file`, `task_file`, `hook` or `pane`).

| Event | Source | Fields | Delay |
|---|---|---|---|
| `subagent_started` | the Agent `tool_use` line; SubagentStart; the subagent's `.meta.json` | `agent_id`, `tool_use_id`, `type`, `description`, `prompt`, `background` | at the call |
| `subagent_progress` | each new line of `subagents/agent-<id>.jsonl`, folded as the session's own | `agent_id`, then one of the events below for that step | per finished block |
| `subagent_finished` | the Agent result (`status`, `resolvedModel`), the `<task-notification>` for a background one, SubagentStop | `agent_id`, `status` (`completed`, `stopped`, `failed`), `summary`, `tokens` | at the result or notification |
| `tool_started` | a `tool_use` block; PreToolUse | `tool_use_id`, `name`, `input` | at the call (F-235) |
| `tool_finished` | its `tool_result` and `toolUseResult`; PostToolUse or PostToolUseFailure | `tool_use_id`, `is_error`, `text` (cut), `structured` (a patch, answers, a task id), `ms` | at the result |
| `reply` | an `assistant` text block | `text` | per finished block |
| `reply_streaming` | the pane: the text above the box while the footer shows a turn | `text` drawn so far | at caf's capture rate |
| `thinking` | a `thinking` block | `text` | per finished block |
| `task_output` | a tail of the task's output file | `task_id`, `bytes` | as the file grows |
| `task_finished` | the `<task-notification>` | `task_id`, `status`, `summary` | at the notification |
| `retry` | the pane's retry line (S-61) | `attempt`, `of`, `wait_s`, `status` | at caf's capture rate |
| `compacted` | `compact_boundary` and the summary prompt; PreCompact | `trigger`, `pre_tokens`, `post_tokens`, `summary` | at the boundary |
| `notice` | `system` `informational` lines | `level`, `text` | per line |
| `turn_finished` | `turn_duration`; Stop or StopFailure | `ms`, `messages`, `error` | at the turn's end |

The transcript and the subagent files give the order and the content; hooks give the earliest
signal and join by `tool_use_id` and `agent_id`; the pane fills only what no file holds, the
streaming reply and the retry. A pane event is replaced by the file's event for the same block
once that is written.

## Proposal: a scripted endpoint for screen tests

The operator decided the tier (`docs/design.md`, Tests): `mix test.cli`, tagged `:cli`, runs
the pinned CLI against a scripted local server. This section sketches that server and its use.

**The server's shape.** One Elixir module under `caf_test` serves the Messages API on a loopback
port the test picks. Each screen has one scenario file in
`apps/caf_test/priv/scenarios/<screen>.exs`, named after the entries above (`s39_bash.exs`). A
file returns the steps of one turn: the content blocks of each answer (text, thinking,
`tool_use`), its stop reason and usage, and its headers (the `anthropic-ratelimit-unified-*`
set). An error step gives a status and a body. The test's prompt names the scenario (`go s39`).
The step is counted from the `tool_result` messages after that prompt. A request with no tools
(a title, a summary) gets a fixed short text. Scenarios that need an MCP server ship one small
stdio server beside them.

**The account endpoint.** The account lifecycle (L-1 to L-21) needs the calls of the section
Endpoints answered too. A second module serves them as an HTTPS proxy on loopback: it accepts
`CONNECT`, ends TLS with a leaf certificate from a scratch authority the test makes, and answers
by method, host and path from the scenario: profile, usage, token exchange and refresh, revoke,
and the two onboarding checks; a 404 for the rest. The CLI gets `HTTPS_PROXY`,
`NODE_EXTRA_CA_CERTS`, and a scratch `.credentials.json` with placeholder tokens and the
profile scope. A scenario that needs no account calls keeps the environment token and no
proxy.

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

**How it runs.** As `mix test.cli`, a proof each unit attaches, until it is fast and clean enough
to join the gates. It runs in a network namespace with loopback only (`unshare -cn`), so the
CLI cannot reach any host. The work folder sits outside every repository, since the CLI loads
`CLAUDE.md` files from parent folders. Each test ends its tmux server by its socket and checks
that no process it started is left.
