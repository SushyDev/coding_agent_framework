# Where each injected turn's shape comes from

Each file is a `UserPromptSubmit` prompt that Claude Code 2.1.322 writes into a turn itself.
The fixed text (frame lines, guidance paragraphs, tags) is copied from that release's bundle,
and the variable parts (a peer's address, a report, a task id) are this repository's own.
No file here was cut from a real session's transcript: none of these shapes was captured in
this repository before (F-430c's build note, new-1).

| File | Shape | Source in 2.1.322 |
| --- | --- | --- |
| `cross_session_message.txt` | a message from another session, at a turn's start | the frame line `Another Claude session sent a message:`, the `<cross-session-message from="…" from-name="…">` envelope, and the peer guidance paragraph the release writes after it |
| `cross_session_while_working.txt` | the same, queued while a turn ran, with a paragraph break inside the message | the `… while you were working:` frame line and the guidance with its reply suffix |
| `subagent_handback.txt` | a subagent's final report handed back to its parent | the frame line, the envelope, the `[Subagent hand-back] …` frame with the report indented two spaces (a blank line as two spaces), and the guidance for an agent inside this session |
| `subagent_handback_bare.txt` | the same with no envelope | as above; the incident of 2026-12-05 quotes the frame line and the hand-back frame only |
| `task_notification.txt` | a background command's end | the `<task-notification>` fields the release writes (`task-id`, `tool-use-id`, `output-file`, `status`, `summary`) and its summary text `Background command "…" completed (exit code 0)` |
| `task_notification_checkin.txt` | a background command's check-in | the same fields with the whole check-in text the release writes after the close tag, its wait filled in |
| `stop_hook_feedback.txt` | a waiting Stop hook's feedback | the notification `Stop hook feedback` and the `<system-reminder>` with `Stop hook blocking error from command "Stop": …`, as F-114 measured and `WaiterStandIn` writes |
| `task_notification_stall.txt` | a background command waiting on input | the same fields, then `Last output:`, the output, and the advice the release writes for a command blocked on a prompt |
