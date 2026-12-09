# Taxonomy appendix: refusal and unknown reasons

This appendix lists the reasons the library returns in `{:refused, reason}` and
`{:unknown, reason}`, for `docs/research/taxonomy.md` section 2.5. It covers `apps/*/lib`,
without `caf_test` and `caf_example`, at the parent of the commit that adds it.

## How to rerun

A reason is the tuple's head atom: `{:refused, {:x, a, b}}` counts as `:x`, and
`{:refused, {:bad, :y}}` is kept as `{:bad,:y}`. A count is the number of places in code that
build the tuple, not docs, specs or match patterns. Save the scanner below as `inv.pl` and the
summing step as `agg.sh` in a folder of your own, then run from the repository root:

```sh
find apps/*/lib -name '*.ex' ! -path 'apps/caf_test/*' ! -path 'apps/caf_example/*' | sort > files.txt
perl inv.pl code $(cat files.txt) > code.tsv
bash agg.sh refused   # reason, count, apps, first file:line, shape
bash agg.sh unknown
```

`inv.pl`:

```perl
#!/usr/bin/perl
# usage: inv.pl MODE files...   MODE=code|doc|spec ; prints kind\treason\tapp\tfile:line\tctx
use strict;
my $mode=shift;
my $A=':[a-z_][a-zA-Z_0-9?!]*';
for my $f (@ARGV){
  my ($app)=$f=~m{^apps/([^/]+)/};
  open my $h,'<',$f or next; my $indoc=0; my $n=0;
  while(my $l=<$h>){ $n++; (my $s=$l)=~s/^\s+|\s+$//g;
    my $q=()=$s=~/"""/g; my $isdoc=$indoc;
    if($q%2==1){$indoc=!$indoc;$isdoc=1}
    my $kl = ($isdoc||$s=~/^#/) ? 'doc' : ($s=~/^\@(spec|type|typep|callback|opaque)/ ? 'spec':'code');
    next if $kl ne $mode;
    while($l=~/\{:(refused|unknown),\s*(\{\s*:bad\s*,\s*(\{\s*$A|$A|[a-z_][a-z_0-9]*)|\{\s*($A)|($A)|\{\s*[a-z_][a-z_0-9]*\s*,|[a-z_][a-z_0-9]*)/g){
      my $st0=$-[0]; my($k,$whole,$bad,$th,$at)=($1,$2,$3,$4,$5); my $r;
      if(defined $bad){ $bad=~s/\s//g; $bad=~s/^\{/{/; $r= $bad=~/^\{/ ? "{:bad, $bad,…}" : ($bad=~/^:/ ? "{:bad, $bad}" : "{:bad, (var)}"); }
      elsif(defined $th){ $r="{$th,…}" }
      elsif(defined $at){ $r=$at }
      elsif($whole=~/^\{/){ $r="{(var),…}" }
      else { $r="(var)" }
      my $c=substr($s,0,110);
      my $st=$st0; my $d=0; my $e=$st; my @ch=split(//,$l);
      for(my $i=$st;$i<@ch;$i++){ $d++ if $ch[$i] eq "{"; if($ch[$i] eq "}"){$d--; if($d==0){$e=$i+1;last}} }
      my $rest=substr($l,$e); my $role=($rest=~/^\s*(->|<-|when\b|=[^=>])/)?"pat":"con";
      print "$k\t$r\t$app\t$f:$n\t$role\t$c\n";
    }
  }
}
```

`agg.sh` (it reads `code.tsv` from its own folder):

```sh
#!/usr/bin/env bash
# usage: agg.sh kind  -> reason<TAB>count<TAB>apps<TAB>first<TAB>shape   (constructions in code, head atom; {:bad,X} kept as sub-reason)
S=$(dirname "$0")
awk -F'\t' -v k="$1" '$1==k && $5=="con" && $2!~/\(var\)/ {
  r=$2; shape="atom"; if (r ~ /^\{:bad, /) { sub(/^\{:bad, /,"bad:",r); sub(/[},…]+$/,"",r); r="{:bad,"substr(r,5)"}"; shape="tuple" }
  else if (r ~ /^\{/) { sub(/^\{/,"",r); sub(/,…\}$/,"",r); shape="tuple" }
  c[r]++; if(!(r in first)) first[r]=$4; split($4,a,":"); split(a[1],p,"/"); ap[r]=ap[r] (index(ap[r]," "p[2]" ")?"":" "p[2]" "); sh[r]=sh[r] (index(sh[r],shape)?"":shape" ")
} END { for (r in c) printf "%s\t%d\t%s\t%s\t%s\n", r,c[r],ap[r],first[r],sh[r] }' $S/code.tsv | sort -t$'\t' -k2,2nr -k1,1
```

A tuple whose reason sits on the next line is not seen (about 29 places), and a few function
heads read as constructions, so a few counts are one too high.

A quicker grep gives close counts, docs included:

```sh
grep -rhoE '\{:(refused|unknown), *\{?:[a-z_0-9]+' apps/*/lib \
  | sed -E 's/\{:(refused|unknown), *\{?:/\1 /' | sort | uniq -c | sort -rn
```

**Totals.** Refused: 615 distinct reasons (171 of them `{:bad, X}`) over 1,337 places in 43
apps. Unknown: 130 distinct reasons over 319 places. Paths below are under
`apps/<app>/lib/coding_agent_framework/`, written `<app>/<file>:<line>`. Each meaning is read from the
reason's name and its first place, not from a full read of its module.

## 1. Refusal reasons (count >= 3; 137 of 615)

| Reason | Count | Apps | First defined at | Meaning |
|---|---|---|---|---|
| `{:bad,:args}` | 22 | mcp refusals | caf_mcp/mcp.ex:1193 | MCP tool arguments are missing or malformed |
| `:no_session` | 21 | mains mcp mover sessions surface tmux | caf_mains/mains.ex:756 | no session row for that agent name |
| `:settled` | 18 | delegates mailbox mains prompts sessions watch | caf_delegates/delegates.ex:761 | the request or row already ended; nothing left to act on |
| `:missing` | 16 | cli home_move mains sessions | caf_cli/claude_cli.ex:468 | a required option or key was not given (names the key) |
| `:no_program` | 14 | accounts holder home_move hosts mains sessions shell surface tmux | caf_accounts/accounts.ex:719 | a program the call needs (sh, tmux, dtach, curl) is not installed on the host |
| `:sqlite` | 13 | store | caf_store/reader.ex:146 | SQLite refused the read or write (busy, locked, bad schema) |
| `{:bad,:choice}` | 11 | delegates mains prompts sessions watch | caf_delegates/delegates.ex:1339 | answer choice is not one the request offers |
| `{:bad,:heavy}` | 11 | runs surface | caf_runs/runs.ex:529 | a heavy-job request is malformed or over its allowance |
| `:db` | 11 | jobs runs | caf_jobs/jobs/database.ex:176 | a job database step refused (missing files, bad server shape) |
| `:operator_only` | 11 | mcp | caf_mcp/mcp.ex:1206 | call needs the operator as caller |
| `:forward` | 10 | jobs services | caf_jobs/jobs.ex:975 | port-forward setup refused (no listener, path too long, host, live) |
| `:no_job` | 10 | jobs runs | caf_jobs/jobs.ex:1328 | no job with that id |
| `:not_running` | 10 | logins mailbox mover sessions | caf_logins/logins.ex:249 | the agent or session is not running, so the act does not apply |
| `:no_inlet` | 9 | delegates inlet mailbox mains sessions | caf_delegates/delegates.ex:2562 | no inlet process wired in for this call |
| `:no_instance` | 9 | surface | caf_surface/coding_agent_framework.ex:354 | the named framework instance is not started |
| `:not_held` | 9 | delegates intake mains mcp refusals services sessions | caf_delegates/delegates.ex:2577 | request is not held by the caller (names the hold) |
| `:pool` | 9 | hosts runs | caf_hosts/hosts.ex:210 | host pool definition is malformed |
| `:bad_answer` | 8 | intake | caf_intake/intake.ex:1717 | an answer or check output is not in the expected shape |
| `:no_option` | 8 | screen sessions | caf_screen/screen.ex:181 | screen has no such menu option |
| `:too_long` | 8 | inlet logins mailbox sessions stream tmux | caf_inlet/inlet.ex:751 | text over the length limit (names the limit) |
| `:bad_session` | 7 | tmux | caf_tmux/tmux.ex:149 | tmux session name is not valid |
| `:ended` | 7 | jobs mailbox refusals sessions | caf_jobs/jobs.ex:1467 | the delegate, run or session already ended |
| `:no_release` | 7 | inlet mcp | caf_inlet/inlet.ex:457 | no release id given or known |
| `:screen` | 7 | inlet screen | caf_inlet/inlet.ex:642 | the screen shows a state that does not allow the act |
| `:start` | 7 | copies jobs services | caf_copies/copies/held.ex:302 | a start step failed with a named reason |
| `:unknown_session` | 7 | mains mcp transcripts | caf_mains/mains/import.ex:319 | session was never seen by the reader |
| `:worktree` | 7 | sessions | caf_sessions/sessions.ex:3142 | worktree is in a state that blocks the act (such as removing) |
| `:allowance` | 6 | delegates mains usage | caf_delegates/delegates.ex:929 | usage allowance reached; names when it frees |
| `:bad_text` | 6 | logins tmux | caf_logins/logins/window.ex:91 | text to send is empty or not a string |
| `:moved` | 6 | delegates mains sessions | caf_delegates/delegates.ex:2662 | work was already moved; names where |
| `:moving` | 6 | delegates mover sessions | caf_delegates/delegates.ex:442 | a move is in flight for that agent (names the phase) |
| `:no_message` | 6 | mailbox | caf_mailbox/mailbox.ex:1280 | no message with that key |
| `:no_run` | 6 | jobs runs | caf_jobs/jobs.ex:1527 | no run with that id |
| `:no_transcripts` | 6 | mailbox mcp transcripts | caf_mailbox/mailbox.ex:1193 | transcripts part is not wired in |
| `:no_worktree` | 6 | refusals runs sessions | caf_refusals/refusals.ex:589 | row has no worktree to work in |
| `:unknown_project` | 6 | delegates mains | caf_delegates/delegates.ex:2440 | project not in the tree |
| `:bad_option` | 5 | cli | caf_cli/claude_cli/options.ex:51 | command-line option unknown or invalid |
| `:bad_target` | 5 | tmux | caf_tmux/tmux.ex:173 | tmux pane target is malformed |
| `:live` | 5 | delegates holder stream | caf_delegates/delegates.ex:430 | something is still live (socket, session); refuse to replace |
| `:no_ask` | 5 | mailbox | caf_mailbox/mailbox.ex:1116 | no ask with that id |
| `:no_host` | 5 | copies hosts services | caf_copies/copies/held.ex:114 | no host of that name configured |
| `:not_main` | 5 | grants mains sessions | caf_grants/grants.ex:159 | caller is a delegate, but the act is for a main only |
| `:unknown_account` | 5 | accounts logins mover usage | caf_accounts/accounts.ex:106 | no account of that name |
| `:bad_data` | 4 | widgets | caf_widgets/widget.ex:86 | widget data is not a map |
| `:bad_secret` | 4 | intake runs | caf_intake/intake.ex:380 | webhook secret does not match |
| `:gone` | 4 | delegates mains stream | caf_delegates/delegates.ex:455 | session or stream is gone (exit seen) |
| `:no_account` | 4 | usage | caf_usage/usage.ex:125 | no account bound to the call |
| `:no_account_dir` | 4 | cli | caf_cli/claude_cli.ex:202 | account has no config directory |
| `:no_delegate` | 4 | delegates | caf_delegates/delegates.ex:778 | no delegate with that name |
| `:no_mover` | 4 | mcp mover recoveries | caf_mcp/mcp.ex:1219 | mover part is not wired in |
| `:no_prompts` | 4 | mcp prompts | caf_mcp/mcp.ex:1231 | prompts part is not wired in |
| `:no_record` | 4 | jobs records | caf_jobs/jobs.ex:594 | job has no kept record |
| `:no_stream` | 4 | sessions stream | caf_sessions/sessions.ex:1611 | stream (reader of the session's output) not running |
| `:not_followed` | 4 | stream | caf_stream/stream.ex:303 | stream does not follow that session |
| `:not_found` | 4 | refusals shell | caf_refusals/refusals.ex:400 | a row or program is not there (refusals row; programs not installed) |
| `:not_free` | 4 | mailbox sessions | caf_mailbox/mailbox.ex:1319 | target message or session is not free to take it (names status) |
| `:not_settings` | 4 | accounts mains | caf_accounts/accounts.ex:243 | file is not a settings file |
| `:setup` | 4 | sessions | caf_sessions/sessions.ex:3543 | program setup step failed (names program, status, output tail) |
| `:stopping` | 4 | runs sessions | caf_runs/runs/drain.ex:64 | the library is draining; no new work accepted |
| `:target_exists` | 4 | home_move | caf_home_move/home_move.ex:477 | move target already exists |
| `:unknown_act` | 4 | acts | caf_acts/acts.ex:247 | no act with that id |
| `:unread` | 4 | sessions | caf_sessions/sessions.ex:1538 | a read returned something unexpected (names it) |
| `:acts` | 3 | sessions | caf_sessions/sessions.ex:1680 | acts part answered with a refusal (wrapped) |
| `:bad_decision` | 3 | intake | caf_intake/intake.ex:1812 | decision text did not parse |
| `:bad_name` | 3 | copies holder mains | caf_copies/copies.ex:155 | project or file name malformed |
| `:bad_paths` | 3 | intake shell | caf_intake/intake.ex:381 | path list malformed |
| `:busy` | 3 | inlet mailbox | caf_inlet/inlet.ex:424 | the single slot is taken; answered at once, nothing queued |
| `:cycle` | 3 | grants records | caf_grants/grants.ex:270 | parent chain loops back to the same name |
| `:dir` | 3 | hosts jobs surface | caf_hosts/hosts.ex:453 | a directory could not be made or read |
| `:extension` | 3 | grants | caf_grants/extension.ex:101 | an extension refused (wrapped with its name) |
| `:git_config` | 3 | copies | caf_copies/copies.ex:284 | git config step failed |
| `:headless` | 3 | mailbox sessions | caf_mailbox/mailbox.ex:1422 | session has no pane to type into |
| `:host_away` | 3 | hosts | caf_hosts/hosts.ex:334 | host did not answer within its bound |
| `:index` | 3 | copies | caf_copies/copies.ex:567 | git index step failed |
| `:instance_running` | 3 | surface | caf_surface/coding_agent_framework.ex:1243 | instance already started |
| `:lease` | 3 | delegates jobs | caf_delegates/delegates.ex:881 | scheduler lease refused (names why) |
| `:malformed` | 3 | refusals usage | caf_refusals/refusals/rule.ex:135 | rule text is not well formed |
| `:merge_check` | 3 | merge | caf_merge/merge.ex:286 | merge check answered with an unusable answer |
| `:no_acts` | 3 | acts refusals sessions | caf_acts/acts.ex:305 | acts process not running |
| `:no_answer` | 3 | mailbox sessions | caf_mailbox/mailbox.ex:1410 | no answer recorded for that ask |
| `:no_healer` | 3 | recoveries | caf_recoveries/absent_mains.ex:75 | healer process not running |
| `:no_intake` | 3 | intake mains refusals | caf_intake/intake.ex:714 | intake process not running |
| `:no_mains` | 3 | mains mcp | caf_mains/mains.ex:413 | mains process not running |
| `:no_pane` | 3 | inlet mcp tmux | caf_inlet/inlet.ex:725 | no pane for that agent |
| `:no_pool` | 3 | jobs scheduler | caf_jobs/jobs.ex:649 | no pool of that name |
| `:no_refusals` | 3 | mcp prompts refusals | caf_mcp/mcp.ex:1299 | refusals part is not wired in |
| `:no_repo` | 3 | records repo_acts | caf_records/records/extension.ex:116 | no repo named in the call |
| `:no_scheduler` | 3 | mcp runs scheduler | caf_mcp/mcp.ex:1309 | scheduler not wired in |
| `:not_absolute` | 3 | home_move repo_acts shell | caf_home_move/home_move.ex:153 | path must be absolute |
| `:not_an_agent` | 3 | grants mailbox | caf_grants/grants.ex:264 | name is the operator or a project, not an agent |
| `:not_an_extension` | 3 | surface | caf_surface/config.ex:822 | config entry is not an extension |
| `:not_json` | 3 | accounts | caf_accounts/accounts.ex:592 | file is not valid JSON |
| `:not_pool` | 3 | hosts scheduler | caf_hosts/hosts.ex:485 | host is not a pool |
| `:not_prepared` | 3 | accounts | caf_accounts/accounts.ex:332 | account home not prepared |
| `:not_started` | 3 | delegates | caf_delegates/delegates.ex:834 | delegate has not started yet |
| `:open` | 3 | delegates sessions | caf_delegates/delegates.ex:2111 | turns still open; the end would drop them (names ids) |
| `:placement` | 3 | jobs | caf_jobs/jobs.ex:774 | placement of a job refused (names why) |
| `:reserved` | 3 | grants mains mcp | caf_grants/grants.ex:320 | name is reserved |
| `:scheduler_ended` | 3 | delegates jobs mains | caf_delegates/delegates.ex:895 | scheduler ended before the lease answered |
| `:scope` | 3 | grants holder tmux | caf_grants/extension.ex:151 | call outside the grant's scope |
| `:turn` | 3 | copies inlet | caf_copies/copies.ex:784 | a turn holds the row (names holder and state) |
| `:unknown_agent` | 3 | grants surface tracker | caf_grants/grants.ex:321 | name is not an agent in the tree |
| `:unknown_release` | 3 | screen | caf_screen/screen.ex:96 | release id not known to the screen |
| `:unknown_resource` | 3 | scheduler | caf_scheduler/scheduler.ex:1305 | scheduler resource not known |
| `:unknown_token` | 3 | mcp | caf_mcp/mcp.ex:1028 | MCP token not issued |
| `:usage` | 3 | delegates mains mover | caf_delegates/delegates.ex:2816 | usage not readable yet (`:unread`) |
| `:uses` | 3 | sessions | caf_sessions/sessions.ex:3755 | uses check refused (wrapped) |
| `:waiting` | 3 | delegates mains refusals | caf_delegates/delegates/turn.ex:95 | a request is waiting on that row |

`{:bad, X}` with count 3 to 10 (24 reasons, each: argument X is missing or malformed; first sites in `agg_refused.tsv`): :limit(10) :name(10) :meta(9) :by(8) :kind(7) :filter(6) :agent(5) :project(5) :cwd(4) :message(4) :request(4) :branch(3) :change(3) :db(3) :effort(3) :first(3) :include(3) :model(3) {:option}(3) :place(3) :prompt(3) :remedies(3) :user(3) :wait(3)


## 2. Unknown reasons (count >= 2; 53 of 130)

| Reason | Count | Apps | First defined at | Meaning |
|---|---|---|---|---|
| `:timeout` | 42 | acts delegates grants inlet intake jobs logins mailbox mains mcp mover prompts records recoveries refusals repo_acts runs scheduler services sessions shell store stream tracker transcripts watch | caf_acts/acts.ex:306 | a call exited with `:timeout`; the work may still have happened |
| `:exit` | 34 | acts delegates inlet intake logins mailbox mains mcp mover prompts records recoveries refusals repo_acts runs scheduler sessions store stream surface tracker watch | caf_acts/acts.ex:307 | a call to a process exited (noproc, killed); effect unknown |
| `:sh` | 12 | holder hosts registry shell stream transcripts | caf_holder/holder.ex:201 | `sh` ran but its status/output were not understood |
| `:read` | 11 | holder jobs recoveries services surface | caf_holder/holder/process.ex:257 | a read of a file or table returned an unexpected value |
| `:db` | 9 | jobs | caf_jobs/jobs/database.ex:312 | database server answer was not understood |
| `:sqlite` | 7 | home_move | caf_home_move/home_move/drain.ex:112 | SQLite read failed in home move |
| `:store_busy` | 7 | logins mailbox scheduler store | caf_logins/logins.ex:321 | the store was busy; write may not have happened |
| `:held` | 6 | jobs mailbox sessions | caf_jobs/jobs.ex:1164 | operator held the host and asked work to end (fence) |
| `:raised` | 5 | mailbox runs sessions surface tracker | caf_mailbox/mailbox.ex:2103 | a process raised while handling the call |
| `:id` | 4 | surface | caf_surface/home/owner.ex:102 | `id` output unreadable |
| `:log` | 4 | jobs services | caf_jobs/jobs.ex:1285 | job log read unexpected |
| `:unread` | 4 | hosts sessions | caf_hosts/hosts/measure.ex:130 | host measurement unreadable |
| `:unreadable` | 4 | holder recoveries sessions tracker | caf_holder/holder/process.ex:531 | line or file unreadable |
| `:unrecognized` | 4 | inlet screen | caf_inlet/inlet.ex:785 | screen shows something the reader does not know |
| `:crashed` | 3 | grants | caf_grants/extension.ex:211 | extension crashed |
| `:dialog` | 3 | sessions tracker | caf_sessions/sessions.ex:2012 | session is at a dialog the call could not pass |
| `:dropped` | 3 | jobs | caf_jobs/jobs.ex:1145 | forward dropped while live |
| `:forward` | 3 | services | caf_services/services.ex:846 | forward status read unexpected |
| `:home_lock` | 3 | home_move surface | caf_home_move/home_move/drain.ex:63 | home lock read failed |
| `:no_exit` | 3 | jobs sessions | caf_jobs/jobs.ex:1258 | job lost; no exit status kept |
| `:no_part` | 3 | surface | caf_surface/coding_agent_framework.ex:533 | needed part not wired in |
| `:notice` | 3 | refusals | caf_refusals/refusals.ex:484 | notice send failed |
| `:not_in_tree` | 3 | mcp | caf_mcp/mcp/agent_view.ex:207 | name not in the tree |
| `:secret` | 3 | intake | caf_intake/intake.ex:428 | secret file unreadable |
| `:stale` | 3 | jobs recoveries | caf_jobs/jobs.ex:1770 | the run was granted again under a newer fence; this answer is stale |

Count 2 (27 reasons; first sites in `agg_unknown.tsv`): :account account step ended unknown; :acts acts step ended unknown; :agent_gone agent gone before the answer; :bad_answer extension answer unusable; :cancel cancel result unexpected; :canceled job canceled on its host; nothing fetched; :dtach dtach output not understood; :end end of a service read unknown; :escape escape key send unknown; :fetch fetch result unexpected; :home_owner home owner read failed; :host host reader not available; :launch launch result unknown; :no_answer the callee exited without answering (cues); :no_read_back write not read back; :no_session no session known to hook; :no_stop no stop recorded; :no_stream no stream fold to read; :not_followed session not followed; :not_mine key not owned by caller; :not_seen text not seen on screen; :offset offset read unexpected; :settled the row already held an end when called; :tmux tmux exited non-zero with unusable output; :tmux_output tmux output not parseable; :write settings write failed;


## 3. Near-duplicates

Paths below are under `apps/<app>/lib/coding_agent_framework/`. "Differs" says whether the
situations differ in fact or only in name.

**3.1 A named thing is not there.** Same shape (`{:refused, {:x, name}}`), different noun and prefix:
- `{:no_delegate, name}` delegates.ex:778, 788, 2499; `{:unknown_agent, name}` grants.ex:321 (also 200);
  `{:not_an_agent, name}` grants.ex:264; `:no_agent` example/console.ex:515 (excluded app, same idea);
  `{:no_record, id}` jobs.ex:594; `{:no_job, id}` jobs.ex:1328; `{:no_run, run}` jobs.ex:1527;
  `:no_message` mailbox.ex:1280; `:no_ask` mailbox.ex:1116; `:unknown_act` acts.ex:247;
  `:no_session` mains.ex:756, sessions.ex:1108; `:unknown_session` transcripts.ex:245, mcp.ex:1693;
  `:no_session_id` mover.ex:688; `{:unknown_project, p}` delegates.ex:2440; `{:unknown_account, n}` accounts.ex:106;
  `:no_account` usage.ex:125; `:not_found` refusals.ex:400, 560 (no payload); `{:not_found, names}` programs.ex:285.
- Differs: only the noun, the prefix (`no_` vs `unknown_`) and whether the payload is name or id.
  `:no_session` means "no row for that agent" (sessions table), `:unknown_session` means "reader never saw that
  session id" (transcripts), and `:no_session_id` means "row has no id yet". `:not_an_agent` is not
  "missing": the name exists as the operator or a project. `:not_found` (programs) means "program not installed",
  and hosts.ex:333 rewrites it to `{:no_program, name, missing}`: two names for one fact at two layers.
- `:no_delegate` vs `:unknown_agent`: delegates look in their own table; grants look in the tree. A caller of the
  MCP tools sees either for a mistyped agent name.

**3.2 A part is not wired or its process is gone.** `:no_inlet` delegates.ex:2562, `:no_mover` mcp.ex:1219,
`:no_prompts` mcp.ex:1231, `:no_refusals` mcp.ex:1299, `:no_scheduler` mcp.ex:1309, `:no_transcripts` mailbox.ex:1193,
`:no_part` (unknown) surface coding_agent_framework.ex:533, `:no_instance` surface:354; and the noproc family:
`:no_acts` acts.ex:305, `:no_healer` recoveries/absent_mains.ex:75, `:no_intake` intake.ex:714,
`:no_mains` mains.ex:413, `:no_sessions` sessions.ex:867, `:no_delegates` delegates.ex:542, `:no_records` records.ex:229,
`:no_stream` stream.ex:217. Differs: the first set is "option is nil"; the second is `catch :exit, {:noproc, _}`.
Both mean "the part is not there"; the noproc ones are `{:refused,…}` while a dead process in
other apps is `{:unknown, {:exit, reason}}` (see 4.4).

**3.3 Busy, claimed, in use, held.**
- `:busy` inlet.ex:424, 442 (single slot taken, never queued); `{:not_free, status}` mailbox.ex:1319;
  `{:turn, holder, state}` copies.ex:784; `{:turn_held, holder}` copies.ex:722; `:turn_running` stream/fold.ex:244, 263;
  `{:session_running}` delegates.ex:432, 2311; `:login_running` logins.ex:223; `{:running, name}` mains.ex:1385, 1423;
  `{:running, names}` mains/import.ex:289, 301; `:running` mailbox/transport.ex:358; `:instance_running` surface:1243;
  `{:claimed, by}` / `{:already_claimed, by}` acts.ex:423, 503 (both chosen by one `if`: `:claimed` while open,
  `:already_claimed` after); `{:not_claimed, status}` acts.ex:369; `{:not_held, hold}` intake.ex:834, delegates.ex:2577;
  `:held` home_move/drain.ex:62 and `{:home_held, path}`; `{:waiting, name}` delegates/turn.ex:95.
- Differs: `:busy` is a one-slot guard in the inlet; `:claimed`/`:already_claimed` is act ownership by a person
  or main; `:turn_*` is a turn in progress. Callers match `{:already_claimed, _}` as benign in five apps
  (delegates.ex:2463, prompts.ex:899, 951, tmux_sampler.ex:249, interventions.ex:244): the split is
  by whether the act is still open. No `:in_use` exists.

**3.4 Timeout and no answer.**
- Unknown: `{:timeout, ms}` (42 sites, 25+ apps; acts.ex:306, inlet.ex:392, logins.ex:156): a call to a process
  exited `:timeout`. `{:exit, reason}` (34 sites): same `catch :exit` for any other exit. `{:no_answer, reason}`
  cues.ex:103 (`:exit, reason`, same catch, other name).
- Refused: `{:host_away, name}` hosts.ex:334, 357, 391 (no answer within the host's bound, kept and replayed
  as `{:unknown, {:host_away, name}}` at hosts.ex:314); `:no_answer` mailbox.ex:1410 (no recorded answer
  for an ask: not a time bound at all); `{:unknown_past_deadline, why}` mover.ex:471 (a refusal whose
  atom says unknown); `:caller_gone` sessions.ex:158 / scheduler.ex:691 (the caller's `:caller_deadline` passed);
  `{:bad, :timeout}`, `{:bad, :tool_timeout}` claude_cli.ex:603, `{:bad, :caller_deadline}`, `:bad_remote_timeout`
  (these are argument errors, not outcomes).
- Differs: only `:timeout`/`:no_answer` (cues) and `{:exit,_}` are one situation with one catch clause each
  in 25 apps (a candidate for one shared helper); `:host_away` carries state (kept across calls);
  `:no_answer` in the mailbox is a missing row and should read `:no_answer_row`/`:no_answer_yet`.

**3.5 Not owner, not main, not parent.** `:not_main` grants.ex:159 (delegate where a main is needed);
`{:not_an_agent, n}` grants.ex:264; `{:reserved, n}` grants.ex:320; `:operator_only` mcp.ex:1206 (11 sites);
`{:cycle, name}` grants.ex:270; `{:not_mine, key}` (unknown) delegates/work.ex:99; `{:not_in_tree, name}`
(unknown) mcp/agent_view.ex:207; `:scope` extension.ex:151. `:not_owner`, `:not_yours`, `:not_parent`,
`:not_child`, `:no_edge` do not exist. Differs: `:not_mine` (delegate work not the caller's) is an `:unknown`,
while `:not_main` and `:operator_only` are refusals. Note `:not_in_tree` is an `:unknown` for a name
that grants answers `{:refused, {:unknown_agent, n}}` (grants.ex:321): same fact, two outcomes.

**3.6 Ended, gone, stopped, dead.**
- `:ended` mailbox.ex:1462 and refusals.ex:573 (atom), `{:ended, state}` jobs.ex:1467 and sessions.ex:3013 (`{:ended, name}`),
  `:gone` delegates.ex:455, stream.ex:483, stream/fold.ex:233, `:group_gone` stuck_backgrounds.ex:298,
  `:caller_gone` scheduler.ex:691, `:agent_gone` (unknown) recoveries.ex:651, `{:not_stopped, status}` mains.ex:301,
  1465, `:stopped` (doc only, sessions.ex:117), `:stopping` runs/drain.ex:60 and runs/remote.ex:296,
  `:scheduler_ended` delegates.ex:895, `:settled` (18 sites, delegates.ex:761), `:canceled` (unknown) jobs.ex:1256,
  `{:not_dead, _}` (unknown) holder/process.ex:366.
- Differs: `:ended` is "the run or agent is done" (state changes); `:gone` is "the stream saw the exit";
  `:stopping` is "the library drains", for new work, not an end; `:settled` is "no longer waiting"
  (see 4). `{:ended, state}` at jobs.ex:1074 becomes `{:unknown, {:settled, state}}` for the same row:
  one end, two names.

**3.7 Running and live.** `:not_running` logins.ex:249, mover.ex:251, mailbox.ex:1465, sessions.ex:1123 (all
payload `status` except logins); `{:running, _}` see 3.3; `:live` delegates.ex:430 and `{:live, name}` holder.ex:215
(a dtach socket is live), `{:live, socket}` stream.ex:407; `:forward_live` services.ex:1007;
`{:forward, {:live, name}}` jobs/forwards.ex:282; `{:not_live, state}` stream.ex:476; `{:still_running, reading}`
(unknown) inlet.ex:660. Differs: `:live` / `{:live, name}` mean "the thing you would make already exists and is alive"
(a conflict); `:not_running` / `{:not_live, state}` mean "the thing you act on is not alive" (a missing precondition).
Opposite sense, adjacent spelling: `:live` (refuse because alive) vs `:not_live` (refuse because not alive).

**3.8 Bad argument.** 171 `{:bad, X}` subs plus `{:bad_name,…}`, `{:bad_option,…}`, `{:bad_session,…}`, `{:bad_target,…}`,
`{:bad_text,…}`, `{:bad_data,…}`, `{:bad_answer,…}`, `{:bad_paths,…}`, `{:bad_decision,…}`, `{:bad_secret}`, `{:bad_remote_timeout}`.
`{:bad, :name}` (10 sites, mains/sessions/...) and `:bad_name` (copies.ex:155, holder, mains) and
`:bad_session` (tmux.ex:149) all say "that name is malformed". Differs: none in kind; `{:bad, X}` takes the field as
payload, `:bad_x` takes it in the atom and the offending value as payload. Two conventions in one library.

## 4. Same atom, two meanings

| Atom | Meaning A (file:line) | Meaning B (file:line) |
|---|---|---|
| `:settled` | Refused: a request or row no longer waiting, so a late `answer`/`wait` is refused (delegates.ex:761, 1326; mains.ex:247) | Unknown: the job row already held an end when called (jobs.ex:15, 1074 `{:unknown,{:settled,state}}`) |
| `:no_exit` | Refused `{:no_exit, :trust}` and the like: the dialog has no exit key to press (sessions/dialog.ex:359-374) | Unknown: the job's socket is dead and no exit file exists (jobs.ex:20, 1258); also unknown `{:no_exit, sent}`: process alive at its deadline (sessions.ex:150) |
| `:no_answer` | Refused: no recorded answer for an ask (mailbox.ex:1410) | Unknown `{:no_answer, reason}`: callee exited without answering (cues.ex:103) |
| `:sqlite` | Refused `{:sqlite, reason}`: store/app_widgets write refused (reader.ex:146; app_widgets.ex:61) | Unknown `{:sqlite, path, reason}`: read of SQLite in home move failed (home_move/drain.ex:112, files.ex:251) |
| `:db` | Refused `{:db, {:no_files, missing}}` jobs/database.ex:176 | Unknown `{:db, {:server, other}}` jobs/database.ex:312 |
| `:forward` | Refused `{:forward, {...}}`: setup refused (jobs/forwards.ex:195-325) | Unknown `{:forward, other}`: a forward status read was unexpected (services.ex:846) |
| `:no_stream` | Refused: sessions has no stream process (sessions.ex:1611, 3355, 3804; stream.ex:217) | Unknown: tracker has no fold for a headless agent (tracker/background.ex:54, 57); sessions.ex:3866 |
| `:not_followed` | Refused: stream does not follow that session (stream.ex:303) | Unknown: delegates found no followed session (delegates.ex:2798) |
| `:no_session` | Refused: no row for the agent (mains.ex:756; sessions.ex:1108) | Unknown: hook has no session (delegates.ex:2792) |
| `:usage` | Refused `{:usage, :unread}` (delegates.ex:2816) | Unknown `{:usage, :unread}` (delegates.ex:2371, the same fact converted) |
| `:not_found` | Refused `:not_found` refusals.ex:400: no refusal row | Refused `{:not_found, names}` programs.ex:285: program not installed |
| `:timeout` | Unknown `{:timeout, ms}`: call timed out | Refused `{:bad, :timeout}`: argument bad (2 sites) |
| `:live` | `:live` delegates.ex:430: an agent is live (refuse to replace) | `{:live, name}` holder.ex:215: dtach socket answers live |

The Refused/Unknown pairs (`:sqlite`, `:db`, `:git`, `:file`, `:forward`, `:settled`, `:no_stream`,
`:no_session`, `:not_followed`, `:usage`) are a single fact whose class depends on the caller:
a failed read is `unknown`, a refused write is `refused`; the head atom names the layer, not the outcome.

## 5. Rare reasons, names only

Each list is the reasons built in one or two places; a group of them is wrapped in one code block.

### Refused, count 2

```text
:account :answered :app {:bad,:agents} {:bad,:answers} :bad_argv {:bad,:by_kind} {:bad,:ca} {:bad,{:checkout} {:bad,:class} {:bad,:cmd} {:bad,:env}
:bad_forward {:bad,:forwards} {:bad,:from} {:bad,:group_by} :bad_home {:bad,:home} :bad_input {:bad,:instance} {:bad,:key} {:bad,:label}
{:bad,:lease} :bad_line {:bad,:mcp} {:bad,:next} {:bad,:nice} {:bad,:overlay} {:bad,:parts} :bad_pause {:bad,{:permissions} {:bad,:pool}
{:bad,:projects} {:bad,:query} {:bad,:questions} {:bad,:reason} {:bad,:ref} {:bad,:run} :bad_scope {:bad,:scope} {:bad,:session_id} {:bad,:setup}
{:bad,:since} :bad_size :bad_spec {:bad,:start} {:bad,:status} {:bad,:taken} {:bad,:text} {:bad,:timeout} {:bad,:title} {:bad,:tools}
{:bad,:tool_timeout} {:bad,:topics} {:bad,:type} {:bad,:units} {:bad,:who} {:bad,:widget_rules} :both :caller_gone :cannot_start :cd :checkout :copy
:copy_differs :ending :exists :extensions :fd_unusable :git_failed :held :host :host_mismatch :in_flight :journal_unreadable :load :main_session_only
:message_due :no_agent :no_delegates :no_exit :no_file :no_lease :no_logins :no_mailbox :no_mcp :no_merge_check :no_narrow_rule :no_operator
:no_prompt :no_reason :no_remedy :no_server :no_service :no_sessions :no_signing_key :no_start :no_status_line :no_symptom :not_a_feature
:not_allowed :not_answered :not_drained :not_limited :not_on_dialog :not_stopped :not_utf8 :no_waiter :outside :report :same_account :same_dir
:sending :session_running :shown :starting :step :timeout :turn_held :turn_running :unknown_host :unknown_kind :unknown_login :unreadable
:verify_failed
### Refused, count 1
:absent :act_failed :alias_taken :allowed :along_edges :already_logged_in :ambiguous :args :awaited :bad {:bad,:account} {:bad,:act} {:bad,:after}
{:bad,:alias} {:bad,:alone} {:bad,:app_widgets} :bad_arg {:bad,:asked} {:bad,:at} {:bad,:author} {:bad,:before} {:bad,:bound} {:bad,:brief}
:bad_buffer {:bad,:caller_deadline} {:bad,:cap} {:bad,:check} {:bad,:claude_settings} {:bad,:claude_settings_by_kind} :bad_command {:bad,:copy}
:bad_cwd {:bad,:data} {:bad,:decision} {:bad,:detail} {:bad,:dialogs} {:bad,:dir} {:bad,:direction} :bad_effort {:bad,:efforts} {:bad,:email}
{:bad,:end} {:bad,:ended} {:bad,:entry} {:bad,:extensions} {:bad,:fact} {:bad,:fetch} {:bad,:fields} :bad_folder {:bad,:frame} {:bad,:full}
{:bad,:history} {:bad,:hosts} {:bad,:id} {:bad,:intake_db} {:bad,:keep} :bad_key :bad_kind {:bad,:last} {:bad,:linked} {:bad,:match}
{:bad,:max_bytes} {:bad,:merge_check} {:bad,:mode} :bad_names {:bad,:needs} :bad_nice {:bad,:op} {:bad,:operator} {:bad,:operator_user}
{:bad,:origin} {:bad,:parent} :bad_pattern {:bad,:permission_mode} {:bad,:permission_modes} {:bad,:phase} {:bad,:pid} :bad_place {:bad,:ports}
{:bad,:pr} :bad_prefix {:bad,:press_see} {:bad,:priority} {:bad,{:project} {:bad,:quiet} {:bad,:raw} {:bad,:remedy_bound} :bad_remote_branch
:bad_remote_timeout :bad_rename {:bad,:repo} {:bad,:repo_acts} {:bad,:restarts} {:bad,:restart_wait} :bad_role {:bad,:rule_id} {:bad,:secret_file}
:bad_session_id :bad_settings {:bad,:settings} {:bad,:settle_steer} {:bad,:signing_key} {:bad,{:skillOverrides} {:bad,:source} {:bad,:steer}
{:bad,:stream_interval} {:bad,:subagent} {:bad,:subagents} {:bad,:symptom} {:bad,:then} {:bad,:tool_hooks} {:bad,:trunk} {:bad,:trusted}
:bad_unanswered {:bad,:undeclared_cues} :bad_until {:bad,:until} {:bad,:usable} {:bad,:uuids} :bad_variable {:bad,:viewer} :bad_wait {:bad,{:waiter}
{:bad,:where} {:bad,:why} {:bad,:widget} {:bad,:widget_bound} {:bad,:widget_budget} {:bad,:widget_context} {:bad,:widgets} {:bad,:worktree} :call
:cap :changed :changed_since_copy :checkout_locked :checkout_taken :clashes :classifier_only :clear :close_read_along_edges :config :config_and_flags
:conflicts :context_too_long :copy_busy :copy_missing :counts :cut :delegate :delegates :delegate_without_brief :deleted :denied_by_rule :description
:draining :due_dir :duplicate_uuid :effort :empty_text :expired :fd_not_loopback :fence :fetch_paths :finished :follow :fork :forward_live :github
:group_gone :handed_along_edge :handed_by_owner :hidden :home_held :home_is_link :home_kind :home_mark :home_parent_open :hosts :inlet :input
:input_cut :input_too_long :interrupted :job_exists :journal_differs :left_at_old :leftovers :links_elsewhere :local_taken :locked :logged_out :login
:login_running :long_cwd :main :main_fixed_by_operator_only :main_has_no_parent :mains_only :may_run :memory :message_waiting :meta_without_name
:missing_args :name :name_taken :name_too_long :name_twice :nested :no_act :no_allow :no_app_start :no_buffer :no_checkout :no_column :no_config_dir
:no_costs :no_detector :no_dialog :no_end :no_facts :no_first_run :no_home :no_ledger :no_locale :no_login :no_move :none_usable :no_open_request
:no_parent :no_pr :no_project :no_reader :no_reaper :no_records :no_recoveries :no_registry :no_request :no_requests :no_row :no_self_fix :no_sender
:no_session_id :no_source :no_state :no_subscription :not :not_a_folder :not_a_map :not_a_message :not_a_mover :not_built :not_caf_user :not_claimed
:not_cut :not_delivered :not_git :not_github :not_hidden :not_idle :not_launched :not_live :not_mergeable :no_tmux :not_open :not_paused :not_queued
:no_tracker :not_read :not_root :no_trust :not_ssh :not_taken :not_trunk :not_yours :no_user :no_uses :no_viewer_command :no_watch :no_window :nul
:old_rsync :only_parent_fixes :operator :operator_owns_nothing :option :origin :origin_mismatch :os :other_locale :other_parent :other_process
:out_of_scope :outside_roots :own_project_only :own_subtree_only :parent_ended :parent_or_operator :place_unknown :pool_and_host :pool_host :project
:projects :prompt_file :raised :read :registry :removed :removing :replaced :resumed_once :rm :roles :row :run_ended :sample_failed :schema
:secret_readable :service_exists :service_fixed_by_owner_or_parent :session_exists :session_id_or_resume :sessions_unread :shared_directory :size
:socket_path_too_long :state :stopped :sync :tagged_for :tool :too_long_for_pool :tools :tools_twice :tracked :two_parents :unanswered :undeclared
:undelivered :unknown_args :unknown_ask :unknown_command :unknown_key :unknown_model :unknown_names :unknown_past_deadline :unknown_step
:unknown_tool :unsettled :untagged :waited :waiter :worktrees
### Unknown, count 1
:app_launch :app_widget :app_widgets :bad_key :chown :clear :copies :crash :cut :due_file :enter :exclude :github :home_mark :host_away :hosts
:intake_unread :jobs :keys :level :liveness :lock_left :login :login_check :login_not_readable :lost :mailbox :mkdir :no_claude :no_db :no_first_line
:no_intake :no_job :no_mcp :no_owner :no_proc :no_reading :no_records :no_registry :no_release :no_result :no_scheduler :not_dead :no_tree
:not_selected :not_settled :not_stored :open :ps :psi :push :release :request_closed :resize :retry :revoke :rm :screen :send :sending :server_access
:services :signal :socket_left :socket_mode :starting :starting_until :state :still_listed :still_running :still_shown :stream_rows :sync :sysctl
:usage :viewer :word
```
