defmodule CodingAgentFramework.HeadlessStandIn do
  @moduledoc """
  A stand-in for Claude Code in `-p` stream-json mode, so no test starts the real one. It is a
  bash script run by `ClaudeCLI.wrapper/4` under dtach. It reads stream-json lines on stdin and
  writes events on stdout in the shapes `docs/build-notes/F-31.md` records, with synthetic values:

  - `system`/`init` with the `--session-id` or `--resume` id: on the first line it reads
    (`:on_message`, the default: Claude Code 2.1.322 writes it only then, F-152), at its start
    (`:at_start`, only for a test that needs it so and says why), or never (`:never`);
  - before each init, the text of a file `<dir>/before_init`, such as a `SessionStart` hook's
    line, and in it the fields a file `<dir>/init_fields` holds (`,"claude_code_version":"…"`),
    each read then (F-893); with neither file, the init names its session alone;
  - for a user line: its replay (`isReplay` and its uuid), then `assistant`, a
    `rate_limit_event` and a `result` naming the uuid, whose text is `done <uuid>`. A message
    whose text starts with `ask` (after a `From <name> (<kind>): ` sender line, F-170) first asks a `can_use_tool` permission when launched with `--permission-prompt-tool stdio`, and is denied at once (`permission_denied`, no request) without it, as the real one is (F-221) (`request_id`
    `req-<uuid>`), and ends its turn when the answer comes; so does every message while a file
    `<dir>/hold` exists; the answer is replayed. While a file `<dir>/limit` exists (its text a
    reset in Unix seconds), every message hits a usage limit as Claude Code 2.1.322 does
    headless (F-181's measure): a `rate_limit_event` `rejected` with that reset, the assistant
    line with `api_error: "usage_limit_reached"`, a `result` with `is_error` and the same
    `api_error` naming the message, and an exit with status 1 at once. While a file
    `<dir>/logged_out` exists, every message ends on a lost login (F-570): an assistant line
    with `error: "authentication_failed"`, a `result` with `is_error` whose text is "Login
    expired · Please run /login" when the file reads `expired`, else "Not logged in · Please
    run /login", naming the message, and an exit with status 1. That shape is an assumption,
    not a capture: no headless lost login was captured. It takes the interactive lines (F-545)
    and the measured headless limit's shape (F-181). When the file's text ends in ` stays`
    (`expired stays`), the process stays and reads the next line instead of exiting, the
    other shape F-570's new-2 leaves open (F-589). `half` ends its turn
    with half a
    `rate_limit_event` line, and the next message finishes it; `self` ends its turn, then
    starts one of its own at once, whose `result` (`on its own`, uuid `r-self-<uuid>`) names no message; `quiet`
    ends its turn with an empty `result` that names no message, so no report is read from it;
    `retry` writes one `system`/`api_retry` line, in the documented shape (F-893), and leaves the
    turn open; a test appends the lines that follow to the log;
    `bg` plays a background command as Claude Code 2.1.322 does (F-184): `task_started` and
    `background_tasks_changed` listing it, then the turn's `result` while it runs; a line the
    test writes to the FIFO `<dir>/bg.fifo` ends it (`task_updated`, `task_notification` and the
    list empty), a second line writes the new `system`/`init` that begins a turn of its own (two
    events, so a test reads the moment between them, F-204), and a third ends that turn with a
    `result` (`the command ended`, uuid `r-bg-<uuid>`) that names no message. Each wait takes one
    whole line, so one write never passes two. While a file `<dir>/bg_hold` exists, the message's
    own turn waits for a line before all of these, with its command open;
  - a message whose text is `bash <command>` is a `Bash` call of that command: refused, with
    the `permission_denied` line a rule's refusal writes headless (F-381) and `refused
    <command>` in `taken`, unless the session applies an allow rule `Bash(<command>)`, written
    as `Refusals.Rule.text/1` writes it, when it runs (`ran <command>`); either way the turn
    ends;
  - a message whose text is `write <absolute path>` is a `Write` of that path, refused as auto
    mode's classifier refuses it (`decision_reason_type` `classifier`, `refused write <path>`
    in `taken`) unless the session applies the allow rule `Edit(/<path>)`, when it runs
    (`wrote <path>`). As in 2.1.322, only an `Edit` rule lets a Write past the classifier: a
    `Write(/<path>)` rule changes nothing (F-588, `caf_real`'s `ClassifierAllowTest`). The
    stand-in plays no classifier that holds a call under its rule; either way the turn ends;
  - written with `local_settings: true` (F-384), it watches `<cwd>/.claude/settings.local.json`
    as Claude Code 2.1.322 does (F-382): it reads the file at its start, and once the file has
    changed and then been still for 1 s (`awaitWriteFinish:{stabilityThreshold:n,
    pollInterval:r}` with `pa=1000,ha=500`, polled here every 0.5 s too) it posts
    `ConfigChange` to the `ConfigChange` hook its `--settings` file names, with the hook's
    `x-caf-secret` header, records `config_change`, and only then applies the file (and
    records `applied`), as the
    bundle applies it in the hook's answer (`vs(le,Z).then((ve)=>{if(ve){…return} … Wn(le)})`).
    The post is the bundle's `ccs`: `{...Ip(e,Sy()),hook_event_name:"ConfigChange",source:n,
    file_path:r}`, `n` from `zRr` (`case"localSettings":return"local_settings"`), so its body
    is `session_id`, `transcript_path`, `cwd`, `permission_mode`, `hook_event_name`, `source`
    `local_settings` and `file_path`. A post that fails still applies the file, as a hook that
    fails open does. It reads the rule as a string of the file's `permissions.allow` list (a
    command with `]` or `"` is not read); a session with none applied refuses every call;
  - for `interrupt`: a cancel of the request pending, and a `result`;
  - `end_session` ends it; a line that is not a JSON object ends it with status 1.

  With a file `<dir>/question` it stops as `claude -p` does before it goes on with another
  account's conversation (2.1.341, F-1066): with that text on the stream the file names, `stdout`
  or `stderr`, and status 1, once its first line came, which it neither records nor replays. With
  `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG` set it goes on, and
  `no_question/1` names its session.

  It records each line it takes in `<dir>/taken` (`message <uuid>`, `answer <id>`, `interrupt`,
  `end`, `invalid`, and `refused`, `ran`, `config_change` and `applied` above), its arguments in `<dir>/argv/<session id>`, and its pid in `<dir>/pids/`, so a test ends what it started by pid; it
  exits at once if that directory was already ended (`TestHost.end_recorded/2`). It ends after
  `idle` seconds with no input (`TestHost.stand_in_idle/0` by default), so no run leaves it for
  long.
  """

  import CodingAgentFramework.TestHost, only: [program!: 1, kill: 1, stand_in_idle: 0]

  @doc """
  Writes the stand-in for `mode` into `dir` and answers its path. It is written whole under
  another name and renamed into place, since a start may be running the path (F-39). `opts`:
  `local_settings: true` watches the working directory's local settings (F-384).
  """
  def write!(dir, mode \\ :on_message, idle \\ stand_in_idle(), opts \\ [])
      when mode in [:at_start, :on_message, :never] do
    local = if opts[:local_settings], do: "1", else: ""
    path = Path.join(dir, "headless-#{mode}" <> if(local == "1", do: "-local", else: ""))
    File.mkdir_p!(Path.join(dir, "pids"))
    File.mkdir_p!(Path.join(dir, "argv"))
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, script(dir, mode, idle, local))
    File.chmod!(tmp, 0o755)
    File.rename!(tmp, path)
    path
  end

  @doc "The arguments the stand-in for session `session_id` was started with, or nil."
  def argv(dir, session_id) do
    case File.read(Path.join([dir, "argv", session_id])) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      _ -> nil
    end
  end

  @doc "The lines the stand-in started from `dir` took, in order."
  def taken(dir) do
    case File.read(Path.join(dir, "taken")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      _ -> []
    end
  end

  @doc """
  The session id of each launch from `dir` that had `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG` set, in
  order (F-1066).
  """
  def no_question(dir) do
    case File.read(Path.join(dir, "no_question")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      _ -> []
    end
  end

  @doc """
  Ends every stand-in started from `dir`, by the pid each recorded. A test that started none has
  no `pids` directory, and nothing to end.
  """
  def kill_all(dir) do
    case File.ls(Path.join(dir, "pids")) do
      {:ok, pids} -> Enum.each(pids, &kill/1)
      {:error, :enoent} -> :ok
    end
  end

  defp script(dir, mode, idle, local) do
    ~S"""
    #!BASH
    if [ "$1 $2" = "auth status" ]; then
      printf '{"loggedIn": true, "authMethod": "stand_in", "loginExpiresAt": null}\n'; exit 0
    fi
    sid='' args=("$@") prompt_tool='' settings=''
    while [ $# -gt 0 ]; do
      case $1 in
        --session-id|--resume) sid=$2; shift 2 ;;
        --permission-prompt-tool) prompt_tool=$2; shift 2 ;;
        --settings) settings=$2; shift 2 ;;
        *) shift ;;
      esac
    done
    : 2>/dev/null > "DIR/pids/$$" || exit 0
    [ -n "$sid" ] && printf '%s\n' "${args[@]}" > "DIR/argv/$sid"
    rec() { printf '%s\n' "$1" >> "DIR/taken"; }
    if [ -n "$CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG" ]; then printf '%s\n' "$sid" >> "DIR/no_question"
    elif [ -e "DIR/question" ]; then
      # Once its line came: one that went before it would leave the line unwritten (F-1097).
      IFS= read -r -t IDLE _
      said='This session was started with another sign-in, and this run would send its history.'
      [ "$(< "DIR/question")" = stdout ] && printf '%s\n' "$said" || printf '%s\n' "$said" >&2
      exit 1
    fi
    ev() { printf '%s\n' "$1"; }
    field() { [[ $line =~ \"$1\":\"([^\"]*)\" ]] && printf '%s' "${BASH_REMATCH[1]}"; }
    # Epoch milliseconds; a string as JSON's string body.
    ms() { local t=${EPOCHREALTIME/[.,]/}; printf '%s' "${t:0:13}"; }
    json() { local s=${1//\\/\\\\}; s=${s//\"/\\\"}; printf '%s' "$s"; }
    # A rule's content as Claude Code escapes it: `\`, then `(` and `)`.
    esc() { local s=${1//\\/\\\\}; s=${s//\(/\\(}; s=${s//\)/\\)}; printf '%s' "$s"; }
    # The local settings the session applies (F-384), as it last read them.
    lset="$PWD/.claude/settings.local.json" applied="DIR/applied-$$" tick="DIR/tick-$$"
    # Whether the applied file's `permissions.allow` holds rule $1 as a string.
    allowed() {
      local a; [ -f "$applied" ] || return 1; a=$(<"$applied")
      [[ $a =~ \"allow\"[[:space:]]*:[[:space:]]*\[([^]]*)\] ]] || return 1
      [[ ${BASH_REMATCH[1]} == *"\"$(json "$1")\""* ]]
    }
    # The watcher: a change seen, then the file still for 1 s, is posted as `ConfigChange` and
    # only then applied. It reads a FIFO no one writes, so each read waits its whole timeout,
    # and ends within one once the stand-in has.
    watch() {
      : > "DIR/pids/$BASHPID"
      exec 3<> "$tick"
      local seen cur cand='' at=0 pending='' body
      seen=$(<"$applied")
      while kill -0 $$ 2>/dev/null; do
        read -r -t 0.5 -u 3 _
        cur=''; [ -f "$lset" ] && cur=$(<"$lset")
        if [ "$cur" = "$seen" ]; then pending=''; continue; fi
        if [ -z "$pending" ] || [ "$cur" != "$cand" ]; then
          pending=1 cand=$cur at=$(ms); continue
        fi
        [ $(($(ms) - at)) -lt 1000 ] && continue
        if [ -n "$hook_url" ]; then
          body='{"session_id":"'"$sid"'","transcript_path":"","cwd":"'"$(json "$PWD")"'","permission_mode":"default","hook_event_name":"ConfigChange","source":"local_settings","file_path":"'"$(json "$lset")"'"}'
          CURL -s -o /dev/null --max-time 10 -H 'content-type: application/json' \
            -H "x-caf-secret: $hook_secret" --data-binary "$body" "$hook_url"
          rec config_change
        fi
        printf '%s' "$cur" > "$applied.tmp"; MV -f "$applied.tmp" "$applied"
        rec applied
        seen=$cur pending=''
      done
    }
    if [ -n "LOCAL" ]; then
      : > "$applied"; [ -f "$lset" ] && printf '%s' "$(<"$lset")" > "$applied"
      # The `ConfigChange` hook the `--settings` file names: its `url` and secret.
      hook_url='' hook_secret='' s=''
      [ -n "$settings" ] && s=$(<"$settings")
      [[ $s == *'"ConfigChange"'* ]] && s=${s#*\"ConfigChange\"} || s=''
      [[ $s =~ \"url\":[[:space:]]*\"([^\"]*)\" ]] && hook_url=${BASH_REMATCH[1]}
      [[ $s =~ \"x-caf-secret\":[[:space:]]*\"([^\"]*)\" ]] && hook_secret=${BASH_REMATCH[1]}
      MKFIFO "$tick" && watch < /dev/null > /dev/null &
    fi
    turn_end() {
      ev '{"type":"assistant","session_id":"'"$sid"'","uuid":"a-'"$1"'","message":{"content":[]}}'
      ev '{"type":"rate_limit_event","session_id":"'"$sid"'","rate_limit_info":{"status":"allowed","unifiedWindows":{"seven_day":{"utilization":0.25,"resetsAt":1900000000}}}}'
      ev '{"type":"result","subtype":"'"${2:-success}"'","is_error":false,"result":"done '"$1"'","session_id":"'"$sid"'","uuid":"r-'"$1"'","user_message_uuids":["'"$1"'"]}'
    }
    init() {
      local more=''
      [ -e "DIR/before_init" ] && ev "$(<"DIR/before_init")"
      [ -e "DIR/init_fields" ] && more=$(<"DIR/init_fields")
      ev '{"type":"system","subtype":"init","session_id":"'"$sid"'","uuid":"init"'"$more"'}'
    }
    # The test's next line on bg.fifo, which the background command holds open for reading and
    # writing. Opened again for each line, a line written before the last open was closed went
    # with that open and was lost (F-943). Held, it never reads end-of-file either (F-204).
    word() { read -r _ <&4; }
    mode=MODE
    [ $mode = at_start ] && init
    pending='' asker='' half=''
    while IFS= read -r -t IDLE line; do
      [ -z "$line" ] && continue
      [ $mode = on_message ] && { init; mode=done; }
      case $line in \{*\}) ;; *) rec invalid; exit 1 ;; esac
      case $line in
        *'"type":"user"'*)
          u=$(field uuid); rec "message $u"
          if [ -n "$half" ]; then printf '"utilization":0.5}}\n'; half=''; fi
          ev '{"type":"user","isReplay":true,"session_id":"'"$sid"'","uuid":"'"$u"'","message":{"role":"user","content":""}}'
          if [ -e "DIR/limit" ]; then
            r=$(cat "DIR/limit") w="You've hit your 5-hour limit"
            ev '{"type":"rate_limit_event","session_id":"'"$sid"'","rate_limit_info":{"status":"rejected","resetsAt":'"$r"',"rateLimitType":"five_hour","overageStatus":"rejected","overageDisabledReason":"org_level_disabled","isUsingOverage":false,"unifiedWindows":{"five_hour":{"utilization":1,"resetsAt":'"$r"',"status":"rejected"}}}}'
            ev '{"type":"assistant","session_id":"'"$sid"'","uuid":"a-'"$u"'","error":"rate_limit","is_api_error_message":true,"api_error_status":429,"api_error":"usage_limit_reached","message":{"model":"<synthetic>","content":[{"type":"text","text":"'"$w"'"}]}}'
            ev '{"type":"result","subtype":"success","is_error":true,"api_error_status":429,"api_error":"usage_limit_reached","terminal_reason":"api_error","result":"'"$w"'","session_id":"'"$sid"'","uuid":"r-'"$u"'","user_message_uuids":["'"$u"'"]}'
            exit 1
          fi
          if [ -e "DIR/logged_out" ]; then
            w="Not logged in · Please run /login" lost=$(<"DIR/logged_out")
            case $lost in expired*) w="Login expired · Please run /login" ;; esac
            ev '{"type":"assistant","session_id":"'"$sid"'","uuid":"a-'"$u"'","error":"authentication_failed","is_api_error_message":true,"message":{"model":"<synthetic>","content":[{"type":"text","text":"'"$w"'"}]}}'
            ev '{"type":"result","subtype":"success","is_error":true,"result":"'"$w"'","session_id":"'"$sid"'","uuid":"r-'"$u"'","user_message_uuids":["'"$u"'"]}'
            case $lost in *' stays') continue ;; esac
            exit 1
          fi
          [ -e "DIR/hold" ] && line='"content":"ask'
          use='"tool_name":"Bash","input":{"command":"true"}'
          # A line that names a file is read, which asks for one outside the start's directories.
          if [[ $line =~ is\ in\ \`([^\`]*)\` ]] &&
             [[ " ${args[*]} " != *" ${BASH_REMATCH[1]%/*} "* ]]; then
            use='"tool_name":"Read","input":{"file_path":"'"${BASH_REMATCH[1]}"'"}'
            line='"content":"ask'
          fi
          case $line in
            *'"content":"ask'*|*'"content":"From '*'): ask'*)
              # As the pinned Claude Code does: with no stdio prompt tool, what would prompt is
              # denied at once, and no can_use_tool is sent (F-221).
              if [ "$prompt_tool" != stdio ]; then
                ev '{"type":"system","subtype":"permission_denied","tool_name":"Bash","tool_use_id":"tu-'"$u"'","message":"Claude requested permissions to use Bash, but you have not granted it yet.","session_id":"'"$sid"'"}'
                turn_end "$u"; continue
              fi
              pending="req-$u" asker=$u
              ev '{"type":"control_request","request_id":"'"$pending"'","request":{"subtype":"can_use_tool",'"$use"',"tool_use_id":"tu-'"$u"'"}}' ;;
            *'"content":"self'*|*'"content":"From '*'): self'*)
              turn_end "$u"
              ev '{"type":"result","subtype":"success","is_error":false,"result":"on its own","session_id":"'"$sid"'","uuid":"r-self-'"$u"'","user_message_uuids":[]}' ;;
            *'"content":"bg'*|*'"content":"From '*'): bg'*)
              t='"task_id":"t-'"$u"'","run_id":"run-'"$u"'","task_type":"local_bash","description":"wait"'
              ev '{"type":"system","subtype":"task_started",'"$t"',"tool_use_id":"tu-'"$u"'","session_id":"'"$sid"'"}'
              ev '{"type":"system","subtype":"background_tasks_changed","tasks":[{'"$t"'}],"session_id":"'"$sid"'"}'
              [ -e "DIR/bg_hold" ] && read -r _ < "DIR/bg.fifo"
              turn_end "$u"
              (
                : > "DIR/pids/$BASHPID"
                exec 4<> "DIR/bg.fifo"
                word
                ev '{"type":"system","subtype":"task_updated","task_id":"t-'"$u"'","patch":{"status":"completed"}}'
                ev '{"type":"system","subtype":"task_notification","task_id":"t-'"$u"'","status":"completed"}'
                ev '{"type":"system","subtype":"background_tasks_changed","tasks":[],"session_id":"'"$sid"'"}'
                word
                init
                word
                ev '{"type":"result","subtype":"success","is_error":false,"result":"the command ended","session_id":"'"$sid"'","uuid":"r-bg-'"$u"'","user_message_uuids":[]}'
              ) & ;;
            *'"content":"quiet'*|*'"content":"From '*'): quiet'*)
              ev '{"type":"result","subtype":"success","is_error":false,"result":"","session_id":"'"$sid"'","uuid":"r-quiet-'"$u"'","user_message_uuids":[]}' ;;
            *'"content":"retry'*|*'"content":"From '*'): retry'*)
              ev '{"type":"system","subtype":"api_retry","attempt":1,"max_retries":10,"retry_delay_ms":500,"error_status":529,"error":"overloaded","session_id":"'"$sid"'","uuid":"y-'"$u"'"}' ;;
            *'"content":"half'*|*'"content":"From '*'): half'*)
              turn_end "$u"; half=1
              printf '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed",' ;;
            *'"content":"bash '*|*'"content":"From '*'): bash '*)
              # A Bash call: run under an applied allow rule, else refused as a rule refuses it.
              c=$(field content); c=${c#From *): }; c=${c#bash }
              if allowed "Bash($(esc "$c"))"; then
                rec "ran $c"
              else
                ev '{"type":"system","subtype":"permission_denied","tool_name":"Bash","tool_use_id":"tu-'"$u"'","decision_reason_type":"rule","message":"Permission to use Bash with command '"$c"' has been denied.","session_id":"'"$sid"'"}'
                rec "refused $c"
              fi
              turn_end "$u" ;;
            *'"content":"write /'*|*'"content":"From '*'): write /'*)
              # A Write: run under an applied Edit rule, the one form 2.1.322's file check
              # matches (F-588), else refused as auto mode's classifier refuses it.
              p=$(field content); p=${p#From *): }; p=${p#write }
              if allowed "Edit(/$(esc "$p"))"; then
                rec "wrote $p"
              else
                ev '{"type":"system","subtype":"permission_denied","tool_name":"Write","tool_use_id":"tu-'"$u"'","decision_reason_type":"classifier","message":"Permission for this action was denied by the Claude Code auto mode classifier. Reason: the stand-in holds it.","session_id":"'"$sid"'"}'
                rec "refused write $p"
              fi
              turn_end "$u" ;;
            *) turn_end "$u" ;;
          esac ;;
        *'"type":"control_response"'*)
          id=$(field request_id); rec "answer $id"
          if [ "$id" = "$pending" ]; then
            ev '{"type":"control_response","response":{"subtype":"success","request_id":"'"$id"'"}}'
            pending=''; turn_end "$asker"
          fi ;;
        *'"subtype":"interrupt"'*)
          rec interrupt
          if [ -n "$pending" ]; then
            ev '{"type":"control_cancel_request","request_id":"'"$pending"'"}'
            pending=''; turn_end "$asker" error_during_execution
          fi ;;
        *'"subtype":"end_session"'*) rec end; exit 0 ;;
      esac
    done
    """
    # The words are replaced before the test's directory goes in, so no name in it is taken for one.
    |> String.replace("BASH", program!(:bash), global: false)
    |> String.replace("MODE", Atom.to_string(mode))
    |> String.replace("IDLE", Integer.to_string(idle))
    |> String.replace("LOCAL", local)
    |> String.replace("MKFIFO", program!(:mkfifo))
    |> String.replace("CURL", program!(:curl))
    |> String.replace(" MV ", " #{program!(:mv)} ")
    |> String.replace("DIR", dir)
  end
end
