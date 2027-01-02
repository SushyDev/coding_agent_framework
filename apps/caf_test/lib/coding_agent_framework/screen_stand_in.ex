defmodule CodingAgentFramework.ScreenStandIn do
  @moduledoc """
  A stand-in for Claude Code's screen, so no test starts the real one. It is a bash script that
  draws a release's captured fixtures (`apps/caf_screen/test/fixtures/<release>/`), as `Screen`
  reads them, and reads its input one key at a time with no echo:

  - idle, it draws `text-typed`'s screen with the box holding what was typed since the last
    Enter (an empty box is `❯` and a no-break space);
  - it asks for bracketed paste (`ESC [?2004h`) at its start and again at each draw a resize
    makes, as Claude Code 2.1.322 appears to (F-287: multi-line pastes into real sessions a
    pane attached to under dtach long after their start arrived whole). Written with
    `paste_mode: :once`, it asks only at its start, so a pane that attaches under dtach later
    never sees it. It reads a paste by its markers (`ESC [200~` to `ESC [201~`) either way,
    as the framework brackets its paste itself. A paste goes into the box whole, its newlines kept (F-279), and is drawn as
    2.1.322 draws a paste (modeled, not captured): as its text when it is one line that fits,
    else folded, `[Pasted text #<n> +<newlines> lines]`;
  - at Enter it appends the box's text, as one line with each newline written `\n`, to
    `<dir>/submitted` (`submitted/2`), and runs a turn that ends at once: its session file
    says `busy`, then `idle`;
  - idle or running, Ctrl-L draws the screen again and leaves the box as it is, as the redraw
    key does in Claude Code; it is not recorded in `<dir>/redraws`;
  - started with `--screen running`, it draws `turn-running`'s screen, its session file `busy`,
    until Escape, which ends the turn: it writes `<dir>/interrupted`, says `idle` and draws the
    idle screen; with `--ignore-escapes n` too, the turn goes on past its first `n` Escapes,
    each a line `esc` in `<dir>/escapes`, its screen still running (F-270);
  - started with `--screen limit_wait`, it draws `usage-limit-wait`'s screen, Claude Code's own
    wait at a usage limit, and takes no key; its session file says `busy`, since what 2.1.322's
    says during the wait was never measured (F-191), so only the screen tells the wait;
  - written with `garbled: true`, it draws a pane whose redraw went wrong: the release's
    `garbled-pane` capture (F-548), lines drawn over each other and words one to a row at the
    right edge, and no box. `Screen` reads it unrecognized. Its session file says `idle`, as
    that session's did. It takes no key but Ctrl-L, which it appends to `<dir>/redraws`
    (`redraws/1`) and which leaves it as it is; with `garbled: :mends`, Ctrl-L draws the idle
    screen, its box empty, as a redraw that mends the pane would. Escape is a line `esc` in
    `<dir>/escapes` (`escapes/1`) and leaves it as it is; Ctrl-O, which a test sends, draws the
    idle screen, as Claude Code drawing the pane again on its own would (F-503c);
  - written with `unknown_dialog: true`, it draws a dialog that sends no hook event and that
    `Screen` does not know (modeled, not captured), its session file `idle`. It takes Ctrl-L
    as an unmended `garbled` pane does, and Escape, which is recorded as a garbled pane's is and
    leaves the dialog, drawing the idle screen (F-503c);
  - started with `--screen menu`, or written with `menu: true`, it draws the `menu` fixture's screen (F-198), a menu no rule
    names above the box, its marker on its first option, its session file `waiting` with
    `waitingFor` `dialog open`, as 2.1.322's says while its exit dialog is open (F-232). Down
    and Up move the marker; Enter answers its option and a lone Escape `esc`, each written to
    `<dir>/menu` (`menu_answer/1`), and the idle screen is drawn after, the file `idle`.
    Written with `countdown: seconds` too, the menu draws a line under its detail that counts
    down from `seconds`, "⚠ Claude Code will automatically block this request in 1:56, to
    avoid holding up an unattended session", and draws it again every second, one second less
    each time (F-664): 2.1.322's auto mode confirm draws the line so, once its classifier
    blocked three actions in a row. Modeled on the CLI's own text, not captured; the stand-in
    does nothing when the count ends;
  - written with `permission: :withheld`, it does as with `permission: true`, below, but the menu
    has the sentence Claude Code draws in place of a command it can't show in full (F-1014);
  - written with `permission: {:command, text}`, it does as with `permission: true`, below, but the
    menu asks about the command `text`. A pane with too few rows shows the end of a long one, as a
    menu taller than its pane stands (F-1014). `ask_command!/3` gives the menu another command, which
    the next draw shows, so one at a resize does;
  - written with `permission: true`, it draws Claude Code's permission menu for a hook's
    `ask` (F-994), the release's `permission-menu-hook-marker` captures at the stand-in's width,
    in the box's place, its marker on "Yes", and with `--name` the box's named rule under it. It
    takes keys as the menu does, and writes "Yes" or "No" itself to `<dir>/menu`. Its session
    file says `waiting` with `waitingFor` `permission prompt`, as 2.1.358's does (F-1092);
  - written with `permission: {:hint, text}`, it does as with `permission: true`, but the menu's
    last line ends with the hint `text`. `Screen` knows no such line, so the screen reads
    unrecognized, as a new release's menu may (F-1095). `ask_command!/3` takes the hint off at
    the next draw;
  - started with `--screen ask`, it draws the `ask-question` fixture's screen (F-230), Claude
    Code's own question in the box's place, its marker on its first of four options, its
    session file `waiting` as the menu's, and takes keys as the menu does: Enter writes its
    option's number as drawn to `<dir>/menu`;
  - `auth status` answers a logged-in login, as `HeadlessStandIn` does, so a whole tree's login
    check passes before a start;
  - `--version` prints the release as Claude Code does (`2.1.322 (Claude Code)`) and exits;
  - the argument after `--` is the start's prompt, run as its first turn: written to
    `<dir>/prompts/<pid>` (`prompts/1`), its session file `busy`, then `idle`; once that turn
    ended, or at its first `idle` with no prompt, `settled/2` answers that `idle`'s time;
  - written with `dialogs: [:trust, :imports]` (or `trust: true`, the trust dialog alone), it
    first draws each startup dialog's screen in turn, its first option selected, as 2.1.322
    does: `trust-dialog`'s, then `imports-dialog`'s. Down and Up move the selection, Enter
    answers: "Yes, I trust this folder" goes on (and writes `<dir>/trusted`), "No, exit" exits;
    either imports option goes on, and writes it to `<dir>/imports` (`yes` or `no`); `:menu`
    among them draws the `menu` screen as one more startup dialog (F-203), its answer written
    as a running menu's, and the start goes on; `:menu2` draws it with another title
    (`menu_titles/0`), a second onboarding step (F-206), and each menu's answer is appended
    to `<dir>/menus` (`menu_answers/1`); `:theme` and `:security_notes` among them draw a new
    account's onboarding screens (F-499's captures, `theme-picker` and `security-notes`), which
    take Enter alone and go on, each appending its kind to `<dir>/onboarding` (`onboarding/1`);
    each key the trust or imports dialog takes is
    appended to `<dir>/dialog_keys` (`dialog_keys/1`): `down`, `up`, `enter`. Written with
    `marks: true` too, it draws no trust dialog in a folder whose real path
    `$CLAUDE_CONFIG_DIR/.claude.json` marks under `projects`, as 2.1.322 does (F-255): the
    entry `{"hasTrustDialogAccepted":true}` as `Accounts.trust/3` writes a new one, compact;
  - written for 2.1.354 with `:add_dir` among `dialogs`, it draws that release's "Adding a new
    directory:" dialog (`add-dir-dialog`) after the trust dialog for each `--add-dir` it was
    given, one after another, with that path (F-749, F-1097). Each answer is a line of
    `<dir>/add_dir` (`added/1`), its keys go to `<dir>/dialog_keys` as the trust dialog's. Yes
    goes on. The other option is "No, exit" with a start's prompt, and exits, and "No, start
    without it" with none, and goes on, as 2.1.358 does. With `marks: true` too, it draws none
    for a path that `.claude.json` marks, as that path is given;
  - written for a release, it draws only the screens that release's fixtures hold: 2.1.354's
    have no `garbled-pane` and no `menu`, so its stand-in takes neither `garbled:` nor `menu:`,
    and its "Login expired" line is marked `∷`, as its capture draws it;
  - written with `redraw: ms` too, it draws the trust dialog again once, `ms` after its first
    draw, as 2.1.322 does about 150 ms after it (F-246): until then a key moves the marker on
    the screen only and an Enter is dropped, and the second draw puts the marker and the
    choice back on "No, exit". With `redraw: {:every, ms}` it draws it again every `ms`, the
    marker on the other option each time, so it never reads the same for longer;
  - written with `transcript: true`, the start's prompt also goes into its transcript
    (`$CLAUDE_CONFIG_DIR/projects/<cwd>/<session>.jsonl`) as 2.1.322 writes a start's first
    turn, past its startup dialogs and not before: the session's title, agent name and modes,
    a file-history snapshot, then the user line whose `content` is the prompt, with
    `promptSource` `typed` (from the first end-to-end run's transcript, F-153);
  - at an Enter with `/reload-plugins` in the box, it draws the command's echo and, under it,
    a result line above the box, as `Screen.result/3` reads 2.1.322's (modeled, not captured:
    F-233's new-1), one pair per reload; written with `reloaded: false`, the echo alone, a
    reload that never draws its result;
  - at an Enter with `/mcp reconnect <x>` in the box, it draws the command's echo and, under
    it, `⎿`, a space, a no-break space and the text of the file `reconnect/<x>` in its dir,
    when the test wrote one, as 2.1.354 draws the line (F-781). It runs no turn, as measured;
  - written for 2.1.354 with `switch_asks: true`, an Enter of `/model <m>` with another model
    draws that release's "Switch model?" dialog (`model-switch`, which names Haiku 5.5 whatever
    `m` is) and switches nothing (F-796). Enter takes its Yes: the model moves, the status line
    is drawn again as at a plain `/model`, and the echo and "Set model to <m> …" are drawn above
    the box. A lone Escape leaves it as it was. Each answer, `yes` or `esc`, goes to
    `<dir>/switch_answers` (`switch_answers/1`);
  - written with `status_line: :draw`, it draws its status line (F-356): it pipes an input to
    `$CLAUDE_CONFIG_DIR/framework/statusline.sh`, the command `Accounts.prepare/3` writes with
    `programs:`, once its idle or running screen is first shown, and again at each Enter of
    `/model <m>` or `/effort <l>`, with the new value. Such an Enter runs no turn: the two are
    local commands (F-353's new-5, an assumption). The input has the shape the 2.1.322 bundle
    builds, in the fields the framework reads: `session_id` first, then `model:{id:Je,
    display_name:bs(Je)}`, `cost:{…,total_duration_ms:lIe(),…}` (the time since the start,
    so no two draws have the same bytes) and `...Lw(Je)&&{effort:{level:HI(Je,Ce)}}`. A word
    `m` is drawn as id `claude-<m>-0`, as an alias resolves to a full id, and one that starts
    `claude-` as itself. It starts at `--model` and `--effort`, else `opus` and `medium`.
    When its `--settings` file's `statusLine` has `refreshInterval` (seconds, at least 1, as
    2.1.322 reads it; `Accounts.prepare/3` writes one, F-357), it also draws every interval
    while idle or running, keys or none, as the bundle's refresh timer does. Written with
    `status_line: :still`, it draws at its start only, never after a switch;
  - idle, at Ctrl-G it draws the garbled pane above and takes no key after but Ctrl-L, as a
    session whose screen went bad while idle (F-503b); a running menu (`--screen menu`) does
    the same at Ctrl-G, so a press of its answer finds the pane unrecognized (F-664);
  - written with `menu_garbles: true` too, a running menu's first Down draws the garbled pane
    and leaves the marker where it was, as a side panel drawn over the menu left 2.1.322's
    pane unread (F-681); then Ctrl-O draws the menu again, its marker on its first option, and
    Ctrl-T draws the menu `:menu2` draws in its place. With `menu_garbles: :enter`, its first
    Enter is dropped instead, and the menu stays as it was;
  - written for a release whose side question was captured (2.1.358, F-1100), an Enter of `/btw
    <question>` draws that panel with the question, its session file `waiting` at `dialog open`
    (F-1103). `side_answer!/2` says what it shows: `:drawn` at first, `:pending`, `:failed`, or
    `:hidden`, the box as if the panel were still to come. A lone Escape closes it; every other key
    draws it again. Each key it takes is a line of `<dir>/side_keys` (`side_keys/1`);
  - with `--name`, the rule above the box carries the name, as 2.1.322 draws a session started
    with `--name` (`──── name ─`, F-153's capture);
  - written with `logged_out: :expired`, each turn an Enter ends draws "● Login expired ·
    Please run /login" and a `done` line; with `logged_out: :logged_out`, "● Stop hook feedback"
    and its result "Not logged in · Please run /login" (F-545's captures, F-563). An Enter of
    `/login` draws its echo and "⎿  Login successful" under what was drawn, as F-857's
    recording on 2.1.322 does, and the turns after it end as usual. The real CLI then sends
    the failed turn again; the stand-in does not. The turns end as usual too once
    `$CLAUDE_CONFIG_DIR/.credentials.json` holds other bytes than at its start: a new login
    written outside it, which 2.1.322 takes up on its next request (F-571's new-1, F-582). The
    real CLI compares the file's modification time; the stand-in compares its bytes.

  - its arguments, one to a line, go to `<dir>/argv/<pid>` (`argvs/1`), so a test reads the
    launch line a start gave it, as `HeadlessStandIn.argv/2` does for a headless delegate.

  Started by `Sessions` (`CLAUDE_CONFIG_DIR` set), it writes its session file,
  `<CLAUDE_CONFIG_DIR>/sessions/<pid>.json`, once its startup dialogs are answered (2.1.322
  writes none while one is shown, F-140), making `sessions/` as Claude Code does, and removes
  it when it exits. Its `procStart` is macOS's form, `ps -o lstart=` in UTC; written with
  `proc_start: ticks` it is that string, Linux's form, a start in clock ticks (F-246); written
  with `proc_start: {:stat, dir}` it is the start in ticks that `<dir>/<pid>/stat` holds as it
  writes the file: `"/proc"` on Linux, or a test's own directory where it wrote that file. The file has 2.1.322's shape in the fields the framework reads (`pid`,
  `sessionId`, `cwd`, `startedAt`, `procStart`, `kind`, `name`, `status`, `updatedAt`, and
  `waitingFor` while a dialog is drawn) plus `version`. Written with `session_file: false`, it
  writes none. Written with `yield: suffix` (letters, digits, spaces and dashes), it plays a
  start whose `--name` another live session holds: its name is the launch's with `suffix`, in
  the file with `nameSource` `collision`, as 2.1.322 yields a held name (F-427b). It records its pid in `<dir>/pids/`, and exits after `idle` seconds with no key.
  """

  import CodingAgentFramework.TestHost, only: [program!: 1, stand_in_idle: 0]

  # A dialog no rule names and no hook event announces, its options unnumbered and with no
  # footer, so `Screen` reads it unrecognized (F-548). Modeled, not captured.
  # The added-directory dialog's first option with no start prompt, and where its path goes.
  @no_dir "No, start without it"
  @added "@ADDED@"
  # Where the side question's panel has its question.
  @side "@QUESTION@"
  @unknown_dialog """
  ╭──────────────────────────────────────────────╮
  │ A new setting is ready for this project.     │
  │                                              │
  │ ❯ Turn it on                                 │
  │   Keep it off                                │
  ╰──────────────────────────────────────────────╯\
  """

  # The options of the menu fixture (`menu.ansi`), in order.
  @menu ["Yes", "Not now", "Don't show again"]

  # The fixture's title, and the one `:menu2` draws in its place: a second onboarding step.
  @title "Teach auto mode about your environment?"
  # The fixture's detail line, under which a countdown is drawn.
  @detail "  Auto mode works better when it knows your environment. Takes about a minute."
  @title2 "Turn on notifications for this device?"

  @doc "The options of the menu `--screen menu` draws, in order."
  def menu, do: @menu

  @doc """
  Appends to transcript `path` a tool call and Claude Code's refusal of it, the two lines
  2.1.322 writes (F-381; from its bundle, never a live session): the assistant's `tool_use`,
  then one user line whose only block is the call's `tool_result` with `is_error: true`, its
  `toolUseResult` `"Error: <text>"` and its `toolDenialKind`, as the bundle's `De({content:
  [{type:"tool_result",content:fs,is_error:!0,tool_use_id:n}],toolUseResult:`Error: ${fs}`,
  toolDenialKind:$ce(rr),…})` builds it. Each `kind` gives the text and the denial kind its
  source gives:

  - `:rule`, a `deny` rule on a Bash command: "Permission to use Bash with command <command>
    has been denied.", `permission-rule`;
  - `:mode`, don't ask mode: "Permission to use <tool> has been denied because Claude Code is
    running in don't ask mode.", `permission-rule` (the bundle adds a sentence it reads from
    its state, left out here);
  - `:classifier`: "Permission for this action was denied by the Claude Code auto mode
    classifier. Reason: <reason>", `automode-blocked`;
  - `:hook`, a `PreToolUse` hook's deny: its reason, `permission-rule`, since `$ce` gives any
    deny that is not the classifier's or a person's that kind;
  - `:person`, a person's "No" at the dialog: `user-rejected`.

  Options: `id:` (the call's id), `tool:` ("Bash"), `input:` (`%{"command" => …}`), `reason:`
  (the classifier's or the hook's), `session:`, `at:` (an ISO 8601 time) and `agent:` (a
  subagent's id: the lines are a sidechain's). Answers the call's id.
  """
  def refuse(path, kind, opts \\ []) do
    id = Keyword.get(opts, :id, "toolu_#{System.unique_integer([:positive])}")
    tool = Keyword.get(opts, :tool, "Bash")
    input = Keyword.get(opts, :input, %{"command" => "rm -rf build"})
    reason = Keyword.get(opts, :reason, "Deleting files outside the task.")

    {text, denial} =
      case kind do
        :rule ->
          {"Permission to use Bash with command #{input["command"]} has been denied.",
           "permission-rule"}

        :mode ->
          {"Permission to use #{tool} has been denied because Claude Code is running in don't ask mode.",
           "permission-rule"}

        :classifier ->
          {"Permission for this action was denied by the Claude Code auto mode classifier. Reason: " <>
             reason, "automode-blocked"}

        :hook ->
          {reason, "permission-rule"}

        :person ->
          {"The user doesn't want to proceed with this tool use.", "user-rejected"}
      end

    base = %{
      "sessionId" => Keyword.get(opts, :session, "stand-in"),
      "timestamp" => Keyword.get(opts, :at, "2026-11-30T09:00:00.000Z"),
      "isSidechain" => Keyword.has_key?(opts, :agent),
      "userType" => "external",
      "version" => "2.1.322"
    }

    base = if opts[:agent], do: Map.put(base, "agentId", opts[:agent]), else: base
    use_uuid = "a-#{id}"

    call =
      Map.merge(base, %{
        "type" => "assistant",
        "uuid" => use_uuid,
        "message" => %{
          "id" => "msg-#{id}",
          "role" => "assistant",
          "stop_reason" => "tool_use",
          "content" => [%{"type" => "tool_use", "id" => id, "name" => tool, "input" => input}]
        }
      })

    refusal =
      Map.merge(base, %{
        "type" => "user",
        "uuid" => "u-#{id}",
        "parentUuid" => use_uuid,
        "sourceToolAssistantUUID" => use_uuid,
        "toolUseResult" => "Error: " <> text,
        "toolDenialKind" => denial,
        "message" => %{
          "role" => "user",
          "content" => [
            %{"type" => "tool_result", "content" => text, "is_error" => true, "tool_use_id" => id}
          ]
        }
      })

    File.write!(path, JSON.encode!(call) <> "\n" <> JSON.encode!(refusal) <> "\n", [:append])
    id
  end

  @doc "What a person or the framework answered the menu with in `dir`: a label, `esc`, or nil."
  def menu_answer(dir) do
    case File.read(Path.join(dir, "menu")) do
      {:ok, n} when n in ["1", "2", "3"] -> Enum.at(@menu, String.to_integer(n) - 1)
      {:ok, other} -> other
      {:error, :enoent} -> nil
    end
  end

  @doc "The titles of the menus `:menu` and `:menu2` draw among the startup dialogs, in order."
  def menu_titles, do: [@title, @title2]

  @doc "Every answer to a menu in `dir`, oldest first: labels, or `esc`."
  def menu_answers(dir) do
    case File.read(Path.join(dir, "menus")) do
      {:ok, text} ->
        for n <- String.split(text, "\n", trim: true),
            do: if(n in ["1", "2", "3"], do: Enum.at(@menu, String.to_integer(n) - 1), else: n)

      {:error, :enoent} ->
        []
    end
  end

  @doc "The onboarding screens an Enter answered in `dir`, oldest first: `theme`, `security_notes`."
  def onboarding(dir) do
    case File.read(Path.join(dir, "onboarding")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  @doc "The keys the trust and imports dialogs took in `dir`, oldest first: `down`, `up`, `enter`."
  def dialog_keys(dir) do
    case File.read(Path.join(dir, "dialog_keys")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  @doc "The answers the \"Switch model?\" dialog took in `dir`, oldest first: `yes`, `esc`."
  def switch_answers(dir) do
    case File.read(Path.join(dir, "switch_answers")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  @doc "What the side question's panel in `dir` shows from its next draw on (F-1103)."
  @spec side_answer!(Path.t(), :pending | :drawn | :failed | :hidden) :: :ok
  def side_answer!(dir, answer) when answer in [:pending, :drawn, :failed, :hidden],
    do: File.write!(Path.join(dir, "side_answer"), Atom.to_string(answer))

  @doc "The keys the side question's panel took in `dir`, oldest first: `esc`, or the key."
  def side_keys(dir) do
    case File.read(Path.join(dir, "side_keys")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  @doc "The fixtures directory of `release`, in `caf_screen`'s tests."
  def fixtures(release),
    do: Path.expand("../../../caf_screen/test/fixtures/#{release}", __DIR__)

  @doc """
  Writes the stand-in for `release` into `dir` and answers its path. The screens are written
  beside it, from the release's fixtures.
  """
  def write!(dir, release \\ "2.1.322", idle \\ stand_in_idle(), opts \\ []) do
    screens = Path.join(dir, "screens-#{release}")
    File.mkdir_p!(screens)
    File.mkdir_p!(Path.join(dir, "pids"))
    File.mkdir_p!(Path.join(dir, "prompts"))
    File.mkdir_p!(Path.join(dir, "settled"))
    File.mkdir_p!(Path.join(dir, "argv"))
    {top, bottom} = split_at_box(File.read!(Path.join(fixtures(release), "text-typed.txt")))
    # The rule above the box is drawn by the script, with the session's name when it has one.
    {top, [rule]} = Enum.split(top, -1)
    File.write!(Path.join(screens, "top"), Enum.map_join(top, &(&1 <> "\n")))
    File.write!(Path.join(screens, "rule"), rule <> "\n")
    File.write!(Path.join(screens, "bottom"), bottom)
    running = File.read!(Path.join(fixtures(release), "turn-running.txt"))
    File.write!(Path.join(screens, "running"), String.trim_trailing(running, "\n"))
    wait = File.read!(Path.join(fixtures(release), "usage-limit-wait.txt"))
    File.write!(Path.join(screens, "limit_wait"), String.trim_trailing(wait, "\n"))
    # A screen no capture of the release holds is not written: 2.1.354's fixtures have no
    # garbled pane and no menu no rule names, so its stand-in draws neither.
    captured? = &File.exists?(Path.join(fixtures(release), &1))

    if captured?.("garbled-pane.txt") do
      garbled = File.read!(Path.join(fixtures(release), "garbled-pane.txt"))
      File.write!(Path.join(screens, "garbled"), String.trim_trailing(garbled, "\n"))
    end

    if captured?.("model-switch.txt") do
      switch = File.read!(Path.join(fixtures(release), "model-switch.txt"))
      File.write!(Path.join(screens, "model_switch"), String.trim_trailing(switch, "\n"))
    end

    File.write!(Path.join(screens, "unknown_dialog"), @unknown_dialog)

    if captured?.("menu.ansi") do
      menu!(screens, release, "menu", @title)
      menu!(screens, release, "menu2", @title2)
    end

    if captured?.("side-question-failed.txt") do
      for {answer, file} <- [pending: "answering-wide", drawn: "answered-wide", failed: "failed"] do
        shown = File.read!(Path.join(fixtures(release), "side-question-#{file}.txt"))

        shown =
          Regex.replace(~r"^  /btw .*$"m, String.trim_trailing(shown, "\n"), "  /btw #{@side}")

        File.write!(Path.join(screens, "side-#{answer}"), shown)
      end
    end

    ask!(screens, release)

    if captured?.("permission-menu-hook-marker-1.txt"),
      do: permission!(screens, release, opts[:permission])

    dialog!(screens, release, "trust", " ", "No, exit", "Yes, I trust this folder")

    if captured?.("add-dir-dialog.txt") do
      dialog!(screens, release, "add_dir", " ", @no_dir, "Yes, add it")

      # The path is drawn by the script: each `--add-dir`'s own.
      for file <- ["add_dir-no", "add_dir-yes"], path = Path.join(screens, file) do
        shown = File.read!(path)
        File.write!(path, Regex.replace(~r/(new directory:\n\n ).*/, shown, "\\1#{@added}"))
      end
    end

    dialog!(
      screens,
      release,
      "imports",
      "  ",
      "No, disable external imports",
      "Yes, allow external imports"
    )

    for {name, file} <- [theme: "theme-picker.txt", security_notes: "security-notes.txt"] do
      shown = fixtures(release) |> Path.join(file) |> File.read!() |> String.trim_trailing("\n")
      File.write!(Path.join(screens, "#{name}"), shown)
    end

    dialogs = Keyword.get(opts, :dialogs, if(opts[:trust], do: [:trust], else: []))
    transcript = if opts[:transcript], do: "1", else: ""
    reloaded = if Keyword.get(opts, :reloaded, true), do: "1", else: ""

    first =
      cond do
        opts[:menu] -> "menu"
        opts[:permission] -> "permission"
        opts[:garbled] -> "garbled"
        opts[:unknown_dialog] -> "unknown_dialog"
        true -> "idle"
      end

    mends = if opts[:garbled] == :mends, do: "1", else: ""
    suffix = Enum.map_join(dialogs, &"-#{&1}") <> if(opts[:transcript], do: "-tx", else: "")
    suffix = suffix <> if(first in ["garbled", "unknown_dialog"], do: "-#{first}", else: "")
    suffix = suffix <> if(mends != "", do: "-mends", else: "")
    suffix = suffix <> if(opts[:menu], do: "-menu", else: "")
    suffix = suffix <> if(first == "permission", do: "-permission", else: "")
    suffix = suffix <> if(reloaded == "", do: "-silent", else: "")
    session_file = if Keyword.get(opts, :session_file, true), do: "1", else: ""
    suffix = suffix <> if(session_file == "", do: "-nofile", else: "")

    {redraw, every} =
      case Keyword.get(opts, :redraw) do
        nil -> {"", ""}
        {:every, ms} when is_integer(ms) and ms > 0 -> {"", "#{ms}"}
        ms when is_integer(ms) and ms > 0 -> {"#{ms}", ""}
      end

    suffix = suffix <> if(redraw != "", do: "-redraw#{redraw}", else: "")
    suffix = suffix <> if(every != "", do: "-every#{every}", else: "")
    dialogs = Enum.join(dialogs, " ")

    {proc_start, stat_dir} =
      case Keyword.get(opts, :proc_start, "") do
        {:stat, dir} when is_binary(dir) -> {"", dir}
        ticks when is_binary(ticks) -> {ticks, ""}
      end

    suffix = suffix <> if(proc_start <> stat_dir != "", do: "-ticks", else: "")
    marks = if opts[:marks], do: "1", else: ""
    suffix = suffix <> if(marks != "", do: "-marks", else: "")
    once = if opts[:paste_mode] == :once, do: "1", else: ""
    suffix = suffix <> if(once != "", do: "-once", else: "")

    status =
      case Keyword.get(opts, :status_line) do
        nil -> ""
        :draw -> "draw"
        :still -> "still"
      end

    suffix = suffix <> if(status != "", do: "-line#{status}", else: "")

    # A name a live session holds: Claude Code gives this one the name with a suffix (F-427b).
    yield = Keyword.get(opts, :yield, "")
    true = yield =~ ~r/\A[A-Za-z0-9 -]*\z/
    suffix = suffix <> if(yield != "", do: "-yield" <> String.replace(yield, " ", "_"), else: "")
    # The login lost (F-563): each turn's last block, as F-545's captures draw it.
    lost = if(reason = opts[:logged_out], do: Atom.to_string(reason), else: "")
    # 2.1.354 marks the line `∷` (its `login-expired` capture); 2.1.322 marks it `●`.
    reply = if release == "2.1.322", do: "●", else: "∷"

    File.write!(
      Path.join(screens, "lost-expired"),
      reply <> " Login expired · Please run /login\n"
    )

    File.write!(
      Path.join(screens, "lost-logged_out"),
      "● Stop hook feedback\n  ⎿  Not logged in · Please run /login\n"
    )

    suffix = suffix <> if(lost != "", do: "-lost#{lost}", else: "")

    countdown =
      case Keyword.get(opts, :countdown) do
        nil -> ""
        seconds when is_integer(seconds) and seconds > 0 -> "#{seconds}"
      end

    suffix = suffix <> if(countdown != "", do: "-countdown#{countdown}", else: "")

    garbles =
      case Keyword.get(opts, :menu_garbles) do
        nil -> ""
        :enter -> "enter"
        true -> "1"
      end

    suffix = suffix <> if(garbles != "", do: "-garbles#{garbles}", else: "")
    asks = if opts[:switch_asks], do: "1", else: ""
    suffix = suffix <> if(asks != "", do: "-asks", else: "")
    path = Path.join(dir, "claude-screen#{suffix}-#{release}")
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"

    flags =
      {release, idle, dialogs, transcript, first, session_file, reloaded,
       {redraw, every, proc_start, stat_dir, marks, once, status, yield, mends, lost, countdown,
        garbles, asks}}

    File.write!(tmp, script(dir, screens, flags))

    File.chmod!(tmp, 0o755)
    # Renamed into place, as `ClaudeStandIn.write!/3` does: a start may be running the path.
    File.rename!(tmp, path)
    path
  end

  @doc """
  Writes a drawer into `dir` and answers its path: a stand-in that draws whatever screen the
  test wrote last, for a reader of a screen's every line, such as a reply as it is written
  (F-751). At its start and at each line it reads (an Enter sent to its pane), it clears the
  pane and prints `<dir>/screen` as it is, escapes and all, so a captured `.ansi` screen is
  drawn again as captured, and then counts the draw in `<dir>/draws`. It records its pid in
  `<dir>/pids/` and exits after `idle` seconds with no line.

      path = ScreenStandIn.drawer!(dir)
      ScreenStandIn.draw!(dir, capture)
  """
  def drawer!(dir, idle \\ stand_in_idle()) do
    File.mkdir_p!(Path.join(dir, "pids"))
    path = Path.join(dir, "drawer")
    tmp = path <> ".tmp"

    File.write!(tmp, """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    #{program!(:stty)} -echo 2>/dev/null
    draw() {
      printf '\\033[H\\033[2J'
      [ -f "#{dir}/screen" ] && #{program!(:cat)} "#{dir}/screen"
      printf 'x\\n' >> "#{dir}/draws"
    }
    draw
    while IFS= read -r -t #{idle} _line; do draw; done
    """)

    File.chmod!(tmp, 0o755)
    File.rename!(tmp, path)
    path
  end

  @doc """
  Writes `screen` for the drawer in `dir` to draw at its next line. The last row has no line
  end, so a screen as tall as the pane does not scroll it.
  """
  def draw!(dir, screen),
    do: File.write!(Path.join(dir, "screen"), String.trim_trailing(screen, "\n"))

  @doc "How many times the drawer in `dir` has drawn."
  def draws(dir) do
    case File.read(Path.join(dir, "draws")) do
      {:ok, lines} -> lines |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  @doc """
  How many Ctrl-L keys a `garbled` or `unknown_dialog` stand-in started in `dir` took (F-548).
  """
  def redraws(dir) do
    case File.read(Path.join(dir, "redraws")) do
      {:ok, lines} -> lines |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  @doc """
  How many Escape keys the stand-ins started in `dir` recorded: a running turn's ignored ones
  (F-270), and a `garbled` or `unknown_dialog` pane's (F-503c).
  """
  def escapes(dir) do
    case File.read(Path.join(dir, "escapes")) do
      {:ok, lines} -> lines |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  @doc """
  The answers the stand-ins started in `dir` took on their added-directory dialogs, in order:
  `{"yes" | "no", path}` each (F-1097).
  """
  def added(dir) do
    case File.read(Path.join(dir, "add_dir")) do
      {:ok, lines} ->
        for line <- String.split(lines, "\n", trim: true),
            do: line |> String.split(" ", parts: 2) |> List.to_tuple()

      {:error, :enoent} ->
        []
    end
  end

  @doc "The start prompts (the argument after `--`) the stand-ins started in `dir` ran."
  def prompts(dir) do
    case File.ls(Path.join(dir, "prompts")) do
      {:ok, files} -> Enum.map(files, &File.read!(Path.join([dir, "prompts", &1])))
      {:error, :enoent} -> []
    end
  end

  @doc """
  Whether the stand-in started in `dir` as process `pid` has settled: its start's first turn,
  the start prompt's, has ended (F-401). `Sessions.start/4` may answer while that turn still
  runs, so a test that reads the session file's times or status right after a start reads this
  first, or it may take the session file's first `idle` for the turn's end (F-397's new-1).

  Answers `{:ok, updated_at}`, the `updatedAt` (epoch ms) of the session file's `idle` that
  ended the turn, or `{:ok, nil}` for a stand-in written with `session_file: false`; nil until
  then, so it fits `TestHost.await/2`:

      {:ok, since} = await(fn -> ScreenStandIn.settled(dir, pid) end)
  """
  def settled(dir, pid) do
    case File.read(Path.join([dir, "settled", "#{pid}"])) do
      {:ok, ""} -> {:ok, nil}
      {:ok, ms} -> {:ok, String.to_integer(ms)}
      {:error, :enoent} -> nil
    end
  end

  @doc """
  The arguments each stand-in started in `dir` was given, one list per start, in no order a
  test may rely on when it started more than one.
  """
  def argvs(dir) do
    case File.ls(Path.join(dir, "argv")) do
      {:ok, files} ->
        for f <- files,
            do: Path.join([dir, "argv", f]) |> File.read!() |> String.split("\n", trim: true)

      {:error, :enoent} ->
        []
    end
  end

  @doc "The lines the stand-in started in `dir` took at an Enter, oldest first."
  def submitted(dir) do
    case File.read(Path.join(dir, "submitted")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  # A two-option dialog's screens, each option selected: `<kind>-no` and `<kind>-yes`.
  defp dialog!(screens, release, kind, pad, no, yes) do
    file = Path.join(fixtures(release), "#{String.replace(kind, "_", "-")}-dialog.txt")
    shown = String.trim_trailing(File.read!(file), "\n")
    File.write!(Path.join(screens, "#{kind}-no"), shown)

    selected =
      shown
      |> String.replace(pad <> "❯ " <> no, pad <> "  " <> no)
      |> String.replace(pad <> "  " <> yes, pad <> "❯ " <> yes)

    File.write!(Path.join(screens, "#{kind}-yes"), selected)
  end

  # The menu no rule names (F-198) with the marker on each option: `<name>-1` to `<name>-3`,
  # its title `title`.
  defp menu!(screens, release, name, title) do
    shown = String.trim_trailing(File.read!(Path.join(fixtures(release), "menu.ansi")), "\n")
    shown = String.replace(shown, @title, title)
    options = Enum.with_index(@menu, 1)

    plain =
      Enum.reduce(options, shown, fn {o, n}, s ->
        String.replace(s, "❯ #{n}. #{o}", "  #{n}. #{o}")
      end)

    for {o, n} <- options,
        do:
          File.write!(
            Path.join(screens, "#{name}-#{n}"),
            String.replace(plain, "  #{n}. #{o}", "❯ #{n}. #{o}")
          )
  end

  @doc """
  The permission menu of the stand-in written to `dir` for `release` asks about the command `text`
  from its next draw on: another call's menu, drawn when the one before it was answered elsewhere
  (F-1014).
  """
  @spec ask_command!(Path.t(), String.t(), String.t()) :: :ok
  def ask_command!(dir, release, text) do
    permission!(Path.join(dir, "screens-#{release}"), release, {:command, text})
    :ok
  end

  # The permission menu of a hook's `ask` (F-994), the marker on Yes and on No, its rules at the stand-in's
  # width, so the pane wraps none of them.
  defp permission!(screens, release, how) do
    w = width(screens)
    withheld = " (value cannot be shown in full — approval withheld; one-time options only)"

    command =
      case how do
        :withheld -> withheld
        {:command, text} -> text |> String.split("\n") |> Enum.map_join("\n", &(" │ " <> &1))
        _ -> " touch ran"
      end

    hint = with {:hint, text} <- how, do: " · " <> text, else: (_ -> "")

    for n <- 1..2 do
      shown =
        Path.join(fixtures(release), "permission-menu-hook-marker-#{n}.txt")
        |> File.read!()
        |> String.trim_trailing("\n")
        |> String.replace(~r/^─+$/mu, String.duplicate("─", w))
        |> String.replace(~r/^╌+$/mu, String.duplicate("╌", w))
        |> String.replace(~r/^ touch ran$/mu, fn _ -> command end)
        |> String.replace(~r/^ Esc to cancel.*$/mu, &(&1 <> hint))

      File.write!(Path.join(screens, "permission-#{n}"), shown)
    end
  end

  # Claude Code's own question (F-230) with the marker on each of its four options: `ask-1` to
  # `ask-4`. Its rules, 200 columns in the fixture, are redrawn at the stand-in's width, so the
  # pane wraps none of them.
  defp ask!(screens, release) do
    w = width(screens)
    rule = String.duplicate("─", w)

    shown =
      Path.join(fixtures(release), "ask-question.txt")
      |> File.read!()
      |> String.trim_trailing("\n")
      |> String.replace(~r/^─+$/mu, rule)
      |> String.replace(
        ~r/^─+ capture-main ─$/mu,
        String.duplicate("─", w - 15) <> " capture-main ─"
      )

    plain = String.replace(shown, "❯ 1. ", "  1. ")

    for n <- 1..4,
        do:
          File.write!(
            Path.join(screens, "ask-#{n}"),
            String.replace(plain, "  #{n}. ", "❯ #{n}. ")
          )
  end

  # The lines above the box's line, and those below it, the last with no newline: a newline
  # after the last row would scroll the screen by one.
  defp split_at_box(text) do
    lines = text |> String.trim_trailing("\n") |> String.split("\n")
    at = Enum.find_index(lines, &String.starts_with?(&1, "❯ "))
    {before, [_box | rest]} = Enum.split(lines, at)
    {before, Enum.join(rest, "\n")}
  end

  # The fixture's width, which a named rule fills as the plain one does.
  defp width(screens),
    do: screens |> Path.join("rule") |> File.read!() |> String.trim() |> String.length()

  defp script(dir, screens, flags) do
    {release, idle, dialogs, transcript, first, session_file, reloaded,
     {redraw, every, proc_start, stat_dir, marks, once, status, yield, mends, lost, countdown,
      garbles, asks}} =
      flags

    ~s"""
    #!#{program!(:bash)}
    # The login check a whole tree runs before a start, answered as `HeadlessStandIn` does.
    if [ "$1 $2" = "auth status" ]; then
      printf '{"loggedIn": true, "authMethod": "stand_in", "loginExpiresAt": null}\\n'; exit 0
    fi
    name='' resume='' screen=#{first} sel=1 prompt='' dialogs='#{dialogs}' choice=no transcript='#{transcript}'
    reloaded='#{reloaded}' shown='' ignore=0 status='#{status}' model=opus effort=medium
    # `choice` is the option the dialog holds, `drawn` the one its marker is drawn on. Until a
    # pending second draw (`redraw`, once; `every`, always), only `drawn` moves.
    drawn=no redraw='#{redraw}' every='#{every}' pending='' first_at=0 settings=''
    # With `countdown`, the menu's count, the ticks drawn so far and the next tick's time.
    countdown='#{countdown}' ticks=0 tick_at=0 detail='#{@detail}'
    # With `menu_garbles`, the menu's first Down garbles the pane; `back` is the menu under it.
    garbles='#{garbles}' back='' adds=() asks='#{asks}' asked=''
    given=$(printf '%s\\n' "$@")
    while [ $# -gt 0 ]; do
      case $1 in
        --version) printf '%s (Claude Code)\\n' '#{release}'; exit 0 ;;
        --name) name=$2; shift 2 ;;
        --resume) resume=$2; shift 2 ;;
        --screen) screen=$2; shift 2 ;;
        --model) model=$2; shift 2 ;;
        --effort) effort=$2; shift 2 ;;
        --settings) settings=$2; shift 2 ;;
        # One flag takes every directory up to the next flag, as the real one does.
        --add-dir) shift; while [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; do adds+=("$1"); shift; done ;;
        --ignore-escapes) ignore=$2; shift 2 ;;
        --) prompt=$2; break ;;
        *) shift ;;
      esac
    done
    # With `yield`, the name a live session holds: the file gets it with the suffix, as
    # `collision` (F-427b), and the rule above the box draws that one.
    name_source=''
    if [ -n '#{yield}' ] && [ -n "$name" ]; then
      name="$name#{yield}" name_source=', "nameSource": "collision"'
    fi
    # With `marks`, a folder `.claude.json` marks trusted by its real path shows no trust
    # dialog (F-255). Only then is the file read: a test VM may inherit a config dir that is
    # not its own.
    if [ -n "#{marks}" ] && [ -n "$CLAUDE_CONFIG_DIR" ]; then
      json=$(#{program!(:cat)} "$CLAUDE_CONFIG_DIR/.claude.json" 2>/dev/null)
      mark="\\"$(pwd -P)\\":{\\"hasTrustDialogAccepted\\":true"
      [[ $json == *"$mark"* ]] && dialogs=${dialogs#trust}
      # 2.1.354 asks about no `--add-dir` directory such a mark names, by the path given
      # (F-749).
      unmarked=()
      for a in "${adds[@]}"; do
        [[ $json == *"\\"$a\\":{\\"hasTrustDialogAccepted\\":true"* ]] || unmarked+=("$a")
      done
      adds=("${unmarked[@]}")
    fi
    # One dialog for each directory left to ask about, none when there is none.
    each=''
    for a in "${adds[@]}"; do each="$each add_dir"; done
    dialogs=${dialogs/add_dir/$each}
    # The status line's `refreshInterval` from the `--settings` file (F-357), in seconds, at
    # least 1 as 2.1.322 takes it (`Math.max(1,n)*1000`): with `draw`, it draws again every
    # interval past its startup dialogs, a key or none.
    refresh=''
    if [ "$status" = draw ] && [ -n "$settings" ]; then
      s=$(#{program!(:cat)} "$settings" 2>/dev/null)
      [[ $s =~ \\"refreshInterval\\":[[:space:]]*([0-9]+) ]] && refresh=${BASH_REMATCH[1]}
      [ -n "$refresh" ] && [ "$refresh" -lt 1 ] && refresh=1
    fi
    next_at=0 idle_at=0
    # The startup dialogs left to answer; the first is shown.
    set -- $dialogs
    [ $# -gt 0 ] && screen=$1
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    printf '%s\\n' "$given" 2>/dev/null > "#{dir}/argv/$$"
    file='' wrote_at=''
    [ -n "#{session_file}" ] && file="${CLAUDE_CONFIG_DIR:+$CLAUDE_CONFIG_DIR/sessions/$$.json}"
    # Epoch milliseconds, as the real file's `startedAt` and `updatedAt` are.
    ms() { local t=${EPOCHREALTIME/./}; printf '%s' "${t:0:13}"; }
    started=$(ms)
    # The session file in 2.1.322's shape, the fields the framework reads and `version`;
    # `waitingFor` only with status `waiting`, as the real one writes it while a dialog is open.
    # Its directory is made here, as Claude Code makes it: no one else does in a whole tree.
    announce() {
      [ -n "$file" ] || return 0
      start=$(LC_ALL=C TZ=UTC #{program!(:ps)} -o lstart= -p $$)
      start=${start#"${start%%[![:space:]]*}"}
      start=${start%"${start##*[![:space:]]}"}
      # Linux's form, a start in clock ticks, when the stand-in is written with one (F-246).
      [ -n "#{proc_start}" ] && start='#{proc_start}'
      # Or the ticks of its own stat file: field 22, the 20th past the name's last `)`.
      if [ -n "#{stat_dir}" ]; then
        stat=$(<"#{stat_dir}/$$/stat"); stat=(${stat##*)}); start=${stat[19]}
      fi
      waiting=''
      [ "$1" = waiting ] && waiting=', "waitingFor": "dialog open"'
      [ -n "$waiting" ] && [ $screen = permission ] && waiting=', "waitingFor": "permission prompt"'
      #{program!(:mkdir)} -p "${file%/*}"
      wrote_at=$(ms)
      printf '{"pid": %d, "sessionId": "%s", "cwd": "%s", "startedAt": %s, "procStart": "%s", "version": "%s", "kind": "interactive", "name": "%s", "status": "%s", "updatedAt": %s%s%s}' \\
        $$ "${resume:-stand-in-$$}" "$(json "$PWD")" "$started" "$start" '#{release}' "$(json "$name")" "$1" "$wrote_at" "$waiting" "$name_source" > "$file.tmp"
      #{program!(:mv)} -f "$file.tmp" "$file"
    }
    # The rule above the box: the fixture's, or with --name the name in it, as 2.1.322 draws it.
    rule() {
      if [ -z "$name" ]; then #{program!(:cat)} "#{screens}/rule"; return; fi
      r='' i=0
      while [ $i -lt $((#{width(screens)} - ${#name} - 3)) ]; do r="$r─"; i=$((i + 1)); done
      printf '%s %s ─\\n' "$r" "$name"
    }
    # A string as JSON's string body: backslash, quote, newline and tab escaped.
    json() {
      local s=$1
      s=${s//\\\\/\\\\\\\\}; s=${s//\\"/\\\\\\"}; s=${s//$'\\n'/\\\\n}; s=${s//$'\\t'/\\\\t}
      printf '%s' "$s"
    }
    # The status line drawn (F-356): its input, in 2.1.322's shape where the framework reads it,
    # piped to the account's own `statusline.sh`, which `Accounts.prepare/3` writes. Its
    # `total_duration_ms` is the time since the start, so no two draws have the same bytes. A
    # model's word resolves to an id that holds it, as an alias resolves to a full id.
    statusline() {
      [ -n "$status" ] && [ -n "$CLAUDE_CONFIG_DIR" ] || return 0
      local s="$CLAUDE_CONFIG_DIR/framework/statusline.sh" id=$model
      [ -f "$s" ] || return 0
      [[ $id == claude-* ]] || id="claude-$id-0"
      printf '{"session_id":"%s","transcript_path":"","cwd":"%s","model":{"id":"%s","display_name":"%s"},"cost":{"total_cost_usd":0,"total_duration_ms":%d},"effort":{"level":"%s"}}' \\
        "${resume:-stand-in-$$}" "$(json "$PWD")" "$(json "$id")" "$(json "$model")" $(($(ms) - started)) "$(json "$effort")" |
        #{program!(:sh)} "$s"
    }
    # The first turn's lines in the transcript, as 2.1.322 writes a start's prompt.
    tx() {
      [ -n "$transcript" ] && [ -n "$CLAUDE_CONFIG_DIR" ] || return 0
      sid=${resume:-stand-in-$$} at='2026-11-18T09:42:50.291Z'
      d="$CLAUDE_CONFIG_DIR/projects/${PWD//[^a-zA-Z0-9]/-}"
      #{program!(:mkdir)} -p "$d"
      {
        printf '{"type":"custom-title","customTitle":"%s","sessionId":"%s"}\\n' "$name" "$sid"
        printf '{"type":"agent-name","agentName":"%s","sessionId":"%s"}\\n' "$name" "$sid"
        printf '{"type":"mode","mode":"normal","sessionId":"%s"}\\n' "$sid"
        printf '{"type":"permission-mode","permissionMode":"auto","sessionId":"%s"}\\n' "$sid"
        printf '{"type":"file-history-snapshot","messageId":"m-%s","snapshot":{"messageId":"m-%s","trackedFileBackups":{},"timestamp":"%s"},"isSnapshotUpdate":false}\\n' $$ $$ "$at"
        printf '{"parentUuid":null,"isSidechain":false,"promptId":"p-%s","type":"user","message":{"role":"user","content":"%s"},"uuid":"m-%s","timestamp":"%s","permissionMode":"auto","origin":{"kind":"human"},"promptSource":"typed","turnOrigin":"human","turnPosition":{"promptIndex":1,"turnIndex":1},"userType":"external","entrypoint":"cli","cwd":"%s","sessionId":"%s","version":"#{release}","gitBranch":"main"}\\n' \\
          $$ "$(json "$prompt")" $$ "$at" "$(json "$PWD")" "$sid"
      } >> "$d/$sid.jsonl"
    }
    draw() {
      drawing=1
      paint
      drawing=''
      if [ -n "$winched" ]; then resized; fi
    }
    # What the side question's panel shows, as the test last said (F-1103).
    question=''
    side() { if [ -f "#{dir}/side_answer" ]; then printf '%s' "$(<"#{dir}/side_answer")"; else printf drawn; fi; }
    paint() {
      printf '\\033[H\\033[2J'
      if [ $screen = running ] || [ $screen = limit_wait ] || [ $screen = garbled ] ||
         [ $screen = unknown_dialog ] || [ $screen = model_switch ]; then
        #{program!(:cat)} "#{screens}/$screen"
      elif [ $screen = side ] && [ "$(side)" != hidden ]; then
        local s; s=$(<"#{screens}/side-$(side)"); printf '%s' "${s/#{@side}/"$question"}"
      elif [ $screen = trust ] || [ $screen = imports ]; then
        #{program!(:cat)} "#{screens}/$screen-$drawn"
      elif [ $screen = add_dir ]; then
        local s; s=$(<"#{screens}/$screen-$drawn") s=${s/#{@added}/${adds[0]}}
        [ -n "$prompt" ] && s=${s/#{@no_dir}/No, exit}
        printf '%s' "$s"
      elif [ $screen = menu ] && [ -n "$countdown" ]; then
        # The countdown's line under the menu's detail, one second less at each tick (F-664).
        local s left; s=$(<"#{screens}/$screen-$sel") left=$((countdown - ticks))
        [ $left -lt 0 ] && left=0
        printf '%s' "${s/"$detail"/"$detail"$'\\n'"  ⚠ Claude Code will automatically block this request in $((left / 60)):$(printf '%02d' $((left % 60))), to avoid holding up an unattended session"}"
      elif [ $screen = menu ] || [ $screen = menu2 ] || [ $screen = ask ]; then
        #{program!(:cat)} "#{screens}/$screen-$sel"
      elif [ $screen = permission ]; then
        # A named session draws the rule with its name under the menu, as the screen's last line.
        #{program!(:cat)} "#{screens}/$screen-$sel"
        printf '\\n'
        [ -n "$name" ] && rule
      elif [ $screen = theme ] || [ $screen = security_notes ]; then
        #{program!(:cat)} "#{screens}/$screen"
      else
        #{program!(:cat)} "#{screens}/top"
        printf '%s' "$shown"
        rule
        printf '❯ %s\\n' "$view"
        #{program!(:cat)} "#{screens}/bottom"
      fi
    }
    trap '[ -n "$file" ] && #{program!(:rm)} -f "$file"; #{program!(:stty)} echo icanon 2>/dev/null' EXIT
    trap 'exit 143' TERM
    # Keys are read one at a time with no echo, so text typed without an Enter is drawn by the
    # stand-in, in its box, as Claude Code draws it, and the terminal shows nothing else.
    #{program!(:stty)} -echo -icanon min 1
    # macOS's terminal takes Ctrl-O itself, as its `discard` character, unless that is off (F-822).
    #{program!(:stty)} discard undef 2>/dev/null || :
    # Bracketed paste on, as Claude Code asks for it. dtach keeps no output, so a pane that
    # attaches later sees it only when a resize asks again (`resized`); with `paste_mode: :once`
    # none does.
    printf '\\033[?2004h'
    # Claude Code draws again when its size changes, and only then (F-272). dtach keeps no
    # output, so a screen drawn before a viewer attached shows only once the viewer's grow
    # makes it draw again. Bash runs the trap while a read waits, and the read goes on.
    # A trap also runs between a draw's commands, so a resize then waits for the draw's end.
    resized() {
      winched=''
      local now; now=$(#{program!(:stty)} size 2>/dev/null)
      [ "$now" = "$size" ] && return 0
      size=$now
      [ -n "#{once}" ] || printf '\\033[?2004h'
      draw
    }
    winched='' drawing='' size=$(#{program!(:stty)} size 2>/dev/null)
    trap 'if [ -n "$drawing" ]; then winched=1; else resized; fi' WINCH
    # Past the startup dialogs: the session file, then the start's prompt as the first turn.
    # `busy` comes before the prompt's file, so a test that has seen the prompt knows the file's
    # next `idle` is the turn's end, not the one before it.
    # Once that turn has ended (or at once, with no prompt), `<dir>/settled/<pid>` holds the
    # `updatedAt` of the session file's `idle` that ended it (`settled/2`), renamed into place.
    # The prompt too is renamed into place: a test that lists the prompts would read an empty one.
    first() {
      announce idle
      statusline
      if [ -n "$prompt" ]; then
        announce busy
        printf '%s' "$prompt" > "#{dir}/prompt.$$.tmp"
        #{program!(:mv)} -f "#{dir}/prompt.$$.tmp" "#{dir}/prompts/$$"
        tx
        announce idle
      fi
      printf '%s' "$wrote_at" > "#{dir}/settled/$$.tmp"
      #{program!(:mv)} -f "#{dir}/settled/$$.tmp" "#{dir}/settled/$$"
    }
    # `box` is the text the box holds, `view` how it is drawn, `pastes` the pastes in it.
    box='' view='' pastes=0
    # With the login lost, each turn ends on its line.
    lost='#{lost}'
    lose() { shown="$shown$(#{program!(:cat)} "#{screens}/lost-$lost")"$'\\n'"✻ Baked for 0s · done"$'\\n'; }
    # The login on disk, read again before each turn's request (F-571's new-1, F-582).
    creds() { local c="${CLAUDE_CONFIG_DIR:+$CLAUDE_CONFIG_DIR/.credentials.json}"; [ -n "$c" ] && [ -e "$c" ] && printf '%s' "$(<"$c")"; }
    login_seen=$(creds)
    { [ $screen = idle ] || [ $screen = garbled ] || [ $screen = unknown_dialog ]; } && first
    [ $screen = running ] && announce busy && statusline
    [ $screen = limit_wait ] && announce busy
    # A menu among the startup dialogs is shown before the session file; a running one after it,
    # which says `waiting` while it is drawn, as Claude Code's own question does.
    [ $screen = menu ] && [ $# -eq 0 ] && announce waiting
    { [ $screen = ask ] || [ $screen = permission ]; } && announce waiting
    last=3; [ $screen = ask ] && last=4; [ $screen = permission ] && last=2
    draw
    # The trust dialog's second draw is pending from its first (F-246).
    if [ $screen = trust ] && [ -n "$redraw$every" ]; then pending=1; first_at=$(ms); fi
    # The second draw: the marker and the choice back on the first option; with `every`, the
    # marker on the other option each time, and another draw pending.
    again() {
      choice=no
      if [ -n "$every" ]; then
        [ $drawn = no ] && drawn=yes || drawn=no
        first_at=$(ms)
      else
        drawn=no; pending=''
      fi
      draw
    }
    # The refresh's clock: a draw every interval while idle or running, and the stand-in's own
    # exit still `idle` seconds after its last key.
    ticking() { [ -n "$refresh" ] && { [ $screen = idle ] || [ $screen = running ]; }; }
    # The countdown's clock: the menu drawn again every second while it is shown (F-664).
    counting() { [ -n "$countdown" ] && [ $screen = menu ]; }
    idle_at=$(($(ms) + #{idle} * 1000))
    while :; do
      wait=#{idle}
      if [ -n "$pending" ]; then
        left=$((first_at + ${redraw:-$every} - $(ms)))
        if [ $left -le 0 ]; then again; continue; fi
        wait=$(printf '%d.%03d' $((left / 1000)) $((left % 1000)))
      elif counting; then
        now=$(ms)
        [ $tick_at -eq 0 ] && tick_at=$((now + 1000))
        if [ $now -ge $idle_at ]; then break; fi
        if [ $now -ge $tick_at ]; then
          ticks=$((ticks + 1)); tick_at=$((tick_at + 1000)); draw; continue
        fi
        left=$((tick_at - now)); [ $((idle_at - now)) -lt $left ] && left=$((idle_at - now))
        wait=$(printf '%d.%03d' $((left / 1000)) $((left % 1000)))
      elif ticking; then
        now=$(ms)
        [ $next_at -eq 0 ] && next_at=$((now + refresh * 1000))
        if [ $now -ge $idle_at ]; then break; fi
        if [ $now -ge $next_at ]; then
          statusline; next_at=$((now + refresh * 1000)); continue
        fi
        left=$((next_at - now)); [ $((idle_at - now)) -lt $left ] && left=$((idle_at - now))
        wait=$(printf '%d.%03d' $((left / 1000)) $((left % 1000)))
      fi
      IFS= read -r -N1 -t $wait key
      got=$?
      # A read that timed out on a pending draw, or the refresh's, draws it; any other end of
      # input ends.
      if [ $got -ne 0 ]; then
        { [ -n "$pending" ] || ticking || counting; } && [ $got -gt 128 ] && continue
        break
      fi
      idle_at=$(($(ms) + #{idle} * 1000))
      if [ $screen = limit_wait ]; then
        continue
      elif [ $screen = garbled ] || [ $screen = unknown_dialog ]; then
        # Ctrl-L, the redraw (F-548): recorded; a pane that mends is drawn idle, its box empty.
        if [ "$key" = $'\\f' ]; then
          printf 'redraw\\n' >> "#{dir}/redraws"
          if [ $screen = garbled ] && [ -n "#{mends}" ]; then screen=idle; draw; fi
        elif [ "$key" = $'\\e' ]; then
          # Escape (F-503c): recorded; it leaves the unknown dialog, and a garbled pane as it is.
          printf 'esc\\n' >> "#{dir}/escapes"
          if [ $screen = unknown_dialog ]; then screen=idle; draw; fi
        elif [ "$key" = $'\\x0f' ] && [ $screen = garbled ]; then
          # Ctrl-O, the test's: the pane draws itself whole again, as Claude Code may on its own:
          # the menu under it, its marker on its first option, or else the idle screen.
          if [ -n "$back" ]; then screen=$back sel=1 back=''; else screen=idle; fi
          draw
        elif [ "$key" = $'\\x14' ] && [ -n "$back" ]; then
          # Ctrl-T, the test's: another menu drawn in its place (F-681).
          screen=menu2 sel=1 back=''; draw
        fi
        continue
      elif [ $screen = idle ] && [ "$key" = $'\\a' ]; then
        # Ctrl-G, idle: a screen no fixture matches, as a terminal left in a bad state draws.
        screen=garbled
      elif [ $screen = menu ] || [ $screen = menu2 ] || [ $screen = ask ] || [ $screen = permission ]; then
        # The marker moves; Enter answers its option, a lone Escape esc: the idle screen after,
        # or for a startup menu the next dialog, then the session as past the others.
        answer=''
        case $key in
          $'\\e') seq=''; IFS= read -r -N2 -t 0.2 seq
                 case $seq in
                   '[B') if [ "$garbles" = 1 ] && [ $screen = menu ]; then
                           # F-681: the Down goes and the pane garbles, the marker unmoved.
                           garbles='' back=menu screen=garbled
                         elif [ $sel -lt $last ]; then
                           sel=$((sel + 1))
                         fi ;;
                   '[A') [ $sel -gt 1 ] && sel=$((sel - 1)) ;;
                   '') answer=esc ;;
                 esac ;;
          # With `menu_garbles: :enter`, the first Enter is dropped: the menu stays (F-681).
          $'\\n'|$'\\r') if [ "$garbles" = enter ]; then garbles=''; else answer=$sel; fi ;;
          # Ctrl-G, the test's: the garbled pane, as on an idle screen (F-664).
          $'\\a') screen=garbled ;;
        esac
        if [ $screen = permission ]; then
          case $answer in 1) answer=Yes ;; 2) answer=No ;; esac
        fi
        if [ -n "$answer" ]; then
          printf '%s' $answer > "#{dir}/menu"
          printf '%s\\n' $answer >> "#{dir}/menus"
          if [ $# -gt 0 ]; then
            shift; sel=1
            if [ $# -gt 0 ]; then screen=$1; else screen=idle; first; fi
          else
            screen=idle
            announce idle
          fi
        fi
      elif [ $screen = model_switch ]; then
        # Enter takes its selected Yes: the model moves, with 2.1.354's result line under the
        # echo. A lone Escape leaves it, the model as it was.
        case $key in
          $'\\n'|$'\\r')
            printf 'yes\\n' >> "#{dir}/switch_answers"
            model=$asked
            shown="$shown❯ /model $asked"$'\\n'"  ⎿  Set model to $asked and saved as your default for new sessions"$'\\n'
            screen=idle
            [ "$status" = draw ] && statusline
            announce idle ;;
          $'\\e') seq=''; IFS= read -r -N2 -t 0.2 seq
                 if [ -z "$seq" ]; then
                   printf 'esc\\n' >> "#{dir}/switch_answers"
                   screen=idle
                   announce idle
                 fi ;;
        esac
      elif [ $screen = side ]; then
        # The side question's panel takes every key until a lone Escape (F-1087).
        if [ "$key" = $'\\e' ]; then
          seq=''; IFS= read -r -N2 -t 0.2 seq
          key="esc$seq"
          [ -z "$seq" ] && screen=idle && announce idle
        fi
        printf '%s\\n' "$key" >> "#{dir}/side_keys"
      elif [ $screen = theme ] || [ $screen = security_notes ]; then
        # An onboarding screen goes on at Enter, with its selected default (F-499).
        case $key in
          $'\\n'|$'\\r')
            printf '%s\\n' $screen >> "#{dir}/onboarding"
            shift
            if [ $# -gt 0 ]; then screen=$1; else screen=idle; first; fi ;;
        esac
      elif [ $screen = trust ] || [ $screen = imports ] || [ $screen = add_dir ]; then
        case $key in
          $'\\e') IFS= read -r -N2 -t 1 seq
                 case $seq in
                   '[B') drawn=yes; printf 'down\\n' >> "#{dir}/dialog_keys" ;;
                   '[A') drawn=no; printf 'up\\n' >> "#{dir}/dialog_keys" ;;
                 esac
                 [ -n "$pending" ] || choice=$drawn ;;
          $'\\n'|$'\\r')
            printf 'enter\\n' >> "#{dir}/dialog_keys"
            # Before the dialog's second draw an Enter is dropped, as 2.1.322 drops it.
            [ -n "$pending" ] && continue
            if [ $screen = trust ]; then
              [ $choice = yes ] || exit 1
              : > "#{dir}/trusted"
            elif [ $screen = add_dir ]; then
              printf '%s %s\\n' $choice "${adds[0]}" >> "#{dir}/add_dir"
              [ $choice = no ] && [ -n "$prompt" ] && exit 1
              adds=("${adds[@]:1}")
            else
              printf '%s' $choice > "#{dir}/imports"
            fi
            shift; choice=no drawn=no
            if [ $# -gt 0 ]; then screen=$1; else screen=idle; first; fi ;;
        esac
      elif [ $screen = running ] && [ "$key" = $'\\e' ] && [ "$ignore" -gt 0 ]; then
        # A turn that goes on past an Escape (F-270): the key is taken, the screen unchanged.
        ignore=$((ignore - 1))
        printf 'esc\\n' >> "#{dir}/escapes"
      elif [ $screen = running ] && [ "$key" = $'\\e' ]; then
        # Escape interrupts the turn: the idle screen, as 2.1.322 shows after it.
        screen=idle
        : > "#{dir}/interrupted"
        announce idle
      elif [ "$key" = $'\\f' ]; then
        # Ctrl-L, the redraw key: Claude Code draws again and types nothing. `Inlet` sends it at
        # a screen read mid-draw, which a loaded host shows; typed, it left the box unreadable.
        :
      elif [ "$key" = $'\\n' ] || [ "$key" = $'\\r' ]; then
        [ $screen = running ] && continue
        printf '%s\\n' "${box//$'\\n'/\\\\n}" >> "#{dir}/submitted"
        # With `switch_asks`, a `/model` to another model draws 2.1.354's "Switch model?" dialog
        # and switches only on its Yes (F-796); its answer goes to `<dir>/switch_answers`.
        if [ -n "$asks" ] && [[ $box == '/model '* ]] && [ "${box#/model }" != "$model" ]; then
          asked=${box#/model } box='' view='' pastes=0 screen=model_switch
          read -t 0 || draw
          continue
        fi
        # `/model <m>` and `/effort <l>`: local commands that run no turn (F-353's assumption);
        # the value moves, and the status line is drawn again unless the stand-in is `:still`.
        if [[ $box == '/model '* ]] || [[ $box == '/effort '* ]]; then
          if [[ $box == '/model '* ]]; then model=${box#/model }; else effort=${box#/effort }; fi
          box='' view='' pastes=0
          [ "$status" = draw ] && statusline
          read -t 0 || draw
          continue
        fi
        # `/btw <question>`: its panel in the box's place, and no turn (F-1087).
        if [[ $box == '/btw '* ]] && [ -f "#{screens}/side-drawn" ]; then
          question=${box#/btw } box='' view='' pastes=0 screen=side
          announce waiting
          read -t 0 || draw
          continue
        fi
        # `/mcp reconnect <x>`: a local command that runs no turn, as measured on 2.1.354
        # (F-781). Its result line is the text of `reconnect/<x>` when the test wrote one, read by
        # the shell itself: the stand-in's PATH has no `cat`.
        if [[ $box == '/mcp reconnect '* ]]; then
          shown="$shown❯ $box"$'\\n'
          said="#{dir}/reconnect/${box#/mcp reconnect }"
          [ -f "$said" ] && shown="$shown  ⎿ \u00a0$(<"$said")"$'\\n'
          box='' view='' pastes=0
          read -t 0 || draw
          continue
        fi
        if [ "$box" = /reload-plugins ]; then
          shown="$shown❯ /reload-plugins"$'\\n'
          [ -n "$reloaded" ] && shown="$shown  ⎿  Reloaded: 1 plugin · 0 skills · 0 agents · 0 hooks"$'\\n'
        fi
        # A person's `/login` logs the session in and draws its success line (F-857's
        # recording); any other turn ends on the line again.
        if [ -n "$lost" ] && [ "$box" = /login ]; then
          shown="$shown❯ /login"$'\\n'"  ⎿  Login successful"$'\\n' lost=''
        elif [ -n "$lost" ] && [ "$(creds)" != "$login_seen" ]; then
          # A login written since: this turn's request takes it up, and the turn ends on a reply.
          lost='' shown="$shown● Done."$'\\n'"✻ Baked for 0s · done"$'\\n'
        elif [ -n "$lost" ]; then
          lose
        fi
        box='' view='' pastes=0
        announce busy
        announce idle
      elif [ "$key" = $'\\e' ]; then
        # A bracketed paste: its text, any newline in it, up to the closing marker, read so
        # whatever the pane saw. Its text holds no escape: `Tmux.paste_text/1` refuses one.
        seq=''; IFS= read -r -N5 -t 1 seq
        if [ "$seq" = '[200~' ]; then
          text=''; IFS= read -r -d $'\\e' text; IFS= read -r -N5 -t 1 seq
          box="$box$text"; pastes=$((pastes + 1))
          if [[ $text == *$'\\n'* ]] || [ ${#text} -gt $((#{width(screens)} - 4 - ${#view})) ]; then
            nl=${text//[!$'\\n']/}
            view="$view[Pasted text #$pastes +${#nl} lines]"
          else
            view="$view$text"
          fi
        else
          box="$box$key$seq" view="$view$key$seq"
        fi
      else
        box="$box$key" view="$view$key"
      fi
      # Drawn once no more keys wait, so a burst of keys is one draw, as Claude Code draws it.
      read -t 0 || draw
    done
    """
  end
end
