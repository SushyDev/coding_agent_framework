# F-891 unit 8f, part 2: an app's rule that reads the instance

An app's `pre_tool_use` may decide a call from the instance's state. On a node such a call was always denied. Now the node
asks the instance over the link (part 1), the rule runs there, and the node takes its decision.

## What was built

- **`HostRules`**, functions for both sides: what a node may ask, what an instance answers, and the decision or the deny
  that each answer stands for.
- **`NodeRules`** asks for a call that the app's `reads_instance/2` names. Its heavy and background rules apply to the
  instance's decision too. A call that the instance corrects to a heavy command takes its lease on this host, after
  `:allow` and `:pass`. After `:ask` it is denied, as an ask gets no wrapper (F-992's new-1).
- **The node has a part `:reads`**, after its link. On the instance it is the one of each `Link.Host`.
- **The instance answers only a run that its own row names**, by host and fence. It looks before the rule runs.

| How it ends | What the agent reads |
|---|---|
| The rule decided | The rule's own decision |
| No link, no free place, a cut, or the time passed | Denied, did not run. It may send the call again |
| The input or the decision is over 256 KiB | Denied. Write the file in parts |
| A newer run of the agent was started | Denied. Do not repeat it |
| The rule raised, or answered no decision | Denied. Do not repeat it, tell your main agent |
| The instance has no such rule, or did not order this run | Denied, as before |

## What limits the wait

A question waits for the link and for a place, at most the node's `tool_deadline` less 500 ms: 4.5 s by default. `Intake` ends
a rule at its `tool_deadline`, 5 s by default and 8.5 s at most, since Claude Code ends the hook at 10 s. The 500 ms let the
agent read the reason, not `Intake`'s own text for no word. They are not measured. An app that wants more sets
`parts: %{intake: %{tool_deadline: 8_500}}` on the node.

## Limits

- **A rule that reads the instance only reads.** It may run and its answer be lost. `reads_instance/2`'s doc says so.
- **A call over 256 KiB is always denied** where such a rule applies to it.
- **8 rules of one host at a time.** The next ones wait within their bound. The number is not measured.

## What was run

- **Tests**, before the rebase onto F-992: `host_rules_test`, `node_test`, `config_test` and `intake_test`, 144 tests,
  0 failures.
- **Model**: `bin/check-model LinkRead`, 13 of 13 configurations as expected. Only the header of the spec changed.

Each guard was taken out, and its test failed:

| Guard | What failed without it |
|---|---|
| A call with no answer is denied | `RunsOnWord` and the doctest of `decision/1`: the call passed |
| An answer that is no decision is a deny | "an answer that is no decision is a deny": it passed |
| Only the run with the instance's fence is answered | "a rule that reads the instance runs there, …" and the doctest of `answers/2`: the older run's call passed |
| A run that the instance did not order is asked for nothing | "an agent whose run the instance did not order …" and "a node answers its agents' tool calls …": the text said to send again |
| A decision that is too large says to write in parts | `RunsOnWord`: the text said that the rule failed |
| The corrected command of `:pass` is judged | "a rule that reads the instance runs there, …": `make it` passed with no lease |
| The corrected command of `:ask` is judged | The same test: the person would be asked, with no lease |

**Not run**: a real session, and two real hosts. The ssh between the two homes is a stand-in.

## Findings

### new-1. A heavy command that a rule corrects ran without its lease (F-992)

- **What happened:** read in the code, not run. On the instance `Runs.pre_tool_use` put its wrapper on a command after `:pass`,
  `:allow` and `{:allow, opts}` only. After `:ask`, `{:ask, opts}` or `{:pass, updated_input: …}` the command kept its form.
- **Why:** `runs_as_is/2` took those answers as no word that lets the call run.
- **What was done:** `NodeRules` looked at the corrected command of an `{:allow, opts}` alone. It now looks at that of
  `{:ask, opts}` and `{:pass, opts}` too, as the instance's decision goes through it.
- **What the design should change:** nothing more here. F-992 changed `Runs` for `{:pass, opts}`, and its new-1 has the ask.
