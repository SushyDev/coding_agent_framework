defmodule CodingAgentFramework.Scheduler do
  @moduledoc """
  The lease ledger in front of every agent start, heavy run and landing (`docs/design.md`, "A
  lease"; `model/tla/Schedule.tla`). One process per instance, with no name, started by the
  embedding app; the one writer of the `leases` table (`Scheduler.Table`).

  **A request** names its `id` (the requester's; asking again under it is safe), its `class`
  (`:main`, `:landing`, `:delegate` or `:heavy`), its `module` (who asks, for the turns inside a
  class), its `account` (or nil), the `units` of each declared resource it needs, all taken in
  one lease, and its `holder`, `{kind, key}`: the row of the work the lease admits (an agent
  row, a job row), whose owner says when that work ended, and optionally its caller's `wait`
  (ms from now that the caller waits for its answer, its call's bound; F-276), optionally
  its host, `where: %{host: name}`, absent for the `Scheduler`'s own (F-292), and optionally
  `first`, the wall-clock ms (on the `clock:`) of its first ask, for a request asked again
  after a stop (F-412): it is taken as the time it asked, never later than now, so it keeps
  its place among its module's requests (which go in the order they first asked) and its age.
  Optionally `place`, a key of 1 to 64 bytes (F-451, below), or `{:bad, :place}`, and with
  it `taken`, `%{at: ms, kept: n}`, the place this id took as its queued answer gave it
  (F-452, below), or `{:bad, :taken}`.
  The answer comes at once:

    * `{:ok, lease}`: granted now, or granted before under this id (the lease is looked up
      before any refusal is decided);
    * `{:queued, %{id: id, position: n, barred: barred, taken: taken}}`: exactly one more
      answer follows, as a message to the requester's process, `{:lease, id, {:ok, lease}}` or
      `{:lease, id, {:refused, {reason, retry_at}}}`, and no position updates. `barred` is nil,
      or `{:pressure, level, reading}` when pressure bars the class now, or `{:held, why}` while
      a hold keeps this host's own lease of its class waiting (`hold_host/4`'s `own:`), so a
      caller can show why it waits. `taken` is nil, or `%{at: ms, kept: n}` when the request took a kept place
      (F-452): the time it is ordered by and its count, which it sends when it asks again;
    * `{:refused, {reason, retry_at}}`, final for the request, holding nothing, never a failed
      run: `:allowance` (the account's five-hour or weekly window has no room; `retry_at` is its
      reset), `:queue_full` (its class's queue is full and it holds no kept place, F-765),
      `:deadline` (a queued request waited its class's `max_wait`),
      `{:pressure, level, reading}` (it waited its class's `max_wait` and pressure bars the
      class still: the level and the reading that set it, `Scheduler.Pressure`'s),
      `{:memory, reading}` (F-648: a heavy run held by free memory at its `max_wait`, the
      reading naming the threshold that held it, `Pressure.veto/3`'s), or
      `:caller_gone` (its caller died, or its `wait` passed), `:stopping` (a stop's drain,
      below), or `:place_unknown` (its `taken` is not the place the rows say this id took,
      F-452). `retry_at` is wall-clock ms, or nil for `:stopping` and `:place_unknown`.
      The row's `reason` is the atom's name, or the pressure refusal as JSON,
      `["pressure","severe",{"at":…}]`.

  **A place kept after a wait** (F-451, `Schedule.tla`'s shapes `Place`, `Chain` and
  `Requeue`). A queued request with a `place` key whose wait ends keeps its first ask's time
  under its unit, `{module, class, place}`, for `place_grace:` ms: refused `:caller_gone` at its
  own `wait` or at its caller's death (F-607), or `:deadline` at its class's `max_wait` (F-452).
  Its requester is told `{:lease, id, {:refused, {reason, retry_at, %{place: key, until:
  ms}}}}`, the one refusal with three elements. A
  new request of that module and class under that key within the grace takes that time when it
  is queued: it goes before the requests first asked after it, and the place goes, so one ended
  wait's place is kept once. Its own deadline runs from its ask. A chain of such asks keeps a
  place at most `place_keeps:` times: a request whose time was kept that often keeps none when
  its wait ends. A count, not an age, since waits run from seconds to an hour. A caller that
  died keeps its place too: a builder that stops its queued run to merge its trunk asks again
  from the same worktree, and its app's key names the worktree and the command, never the
  head. One key holds one place, so the later of two ended waits under it wins: a key names a
  run, not a kind of run. The kept place is the ended wait's refused row, which names its key
  (`Scheduler.Table.place/4`), so a restart keeps it.

  **A kept place passes a full queue** (F-765, `Schedule.tla`'s shape `PlaceBound`). A wait
  that ends frees its spot, and another request may fill it before the ask again comes. The
  request that takes the kept place is still queued then, and so is an id's ask again under the
  place it took, until a refusal other than `:stopping` ends that id. Every other refusal
  stays. So only requests holding a taken place are past `queue_bound`. A place key asks one
  run at a time, so a class's queue holds at most `queue_bound` plus its waiting place keys: a
  count of requesters that waited already, not a setting.

  **A taken place through a restart** (F-452, `Schedule.tla`'s shapes `PlaceStop` and
  `PlaceCrash`). Every row keeps its request's count, `kept`, and the take is written in the
  ended wait's row, `taken_by` (a compare-and-set, so one row's place is taken once). The queued
  answer's `taken` carries the time and count to the requester, which sends them when it asks
  again after a stop. Each request under a place key is looked up by the row its id took. With
  one, it is ordered by that row's time and count plus one, whether it carries `taken` or not:
  only this id took that row, so an answer lost to a crash between the take and the reply
  costs nothing. A `taken` that is not that row's, or one sent by an id that took no place, is
  refused `{:place_unknown, nil}`. A request that took no place takes a kept one only when that
  place's time is earlier than its own, so the time it takes is always its row's.

  **A stop drains first** (F-340, `Schedule.tla`'s `DrainStarts`). `drain/2` refuses every
  queued request `{:stopping, nil}`, its row written and its requester told, so a wrapper
  queued on the hooks' listener reads its refusal before that listener stops, and no lease
  goes to it later. From then on, until `reopen/1`, every request that has no lease yet is
  refused so at once. `CodingAgentFramework.Scheduler.Drain` calls both: the tree starts it
  right after the `Scheduler`, so `rest_for_one` stops it first.

  A refused request is a row too, so a view shows it, but for one: a call read after its
  caller stopped waiting (its call's `timeout:` passed while the call waited in the mailbox,
  or its process died) answers `{:refused, :caller_gone}`, writes no row and is not queued,
  since it holds nothing (F-306, `Schedule.tla`'s `LateHoldsNothing`); a caller that still
  reads it gets the unknown its timer gives (F-832, `request/3`). A queued request is never granted once
  its caller is gone: the grant reads the deadline the request carries against the clock and
  whether the caller's process lives, before its timer or monitor is read (`Schedule.tla`'s
  `NoGrantToGone`). The queue is in memory, so after a restart a requester still waiting asks
  again under its id, and is handed the lease if the grant was written.

  **Hosts** (F-292, `model/tla/HostSlots.tla`). A resource is declared by its name, the
  `Scheduler`'s own host's or a resource of no host (a seat, a lock), or for another host as
  `{name, host}` (`{"slot", "mac"} => 2`). A name declared for any host is per host, and its
  plain name is this host's. A request on another host takes that host's unit of each
  per-host resource it names and the shared ones as they are; it is refused at once
  `{:unknown_resource, {name, host}}` when that host has no such resource, and
  `{:unknown_host, host}` when it would take nothing of that host's, so it never takes this
  host's slot. Its row's `units` name that host's as `"<name>@<host>"` (`key/1`). Pressure is
  this host's: it gates only requests on this host, and another host's runs are bounded by
  their slots alone.

  **The pool** (F-370, `model/tla/Pool.tla`). A request `where: :pool` carries `needs:`
  (`Pool.Place.needs/1`'s shape; refused `{:bad, :needs}`, or `{:bad, :share}`) and `key:` (its run's history key,
  or nil), and its `units` may be empty or name shared resources only. Its grant is one step:
  the pool hosts' beat rows are read (only a fresh one, before its `late_at`, counts), then one
  transaction reads the unreleased leases (so work granted and not yet running counts), ranks
  the hosts by `Pool.Place.rank/3` with the key's history (`Scheduler.Pool` maps each row onto
  its fields), and writes the lease on the first with its `host` and `needs`; its id is its
  fence. With no host that takes it now but one that may in time, it waits in the queue like
  any request and is refused `:deadline` at its `max_wait` ("No member in time" below). A host's labels are the pool's `has:` for it (F-613), so a
  request whose `needs` name labels goes only to a host that declares each one. Its veto is
  its host's beat's, never this host's pressure,
  which still gates the requests on this host. A pool host takes only pool requests: one
  named by `where: %{host: name}` is refused `{:pool_host, name}`, so no host is counted by
  both. At each check a lease on a pool host whose beat expired is marked `lost_at` and keeps
  its room, and the mark is cleared at the host's next good beat (F-913); its holder's end releases it as any lease, or, once its host has been expired for
  the pool's `lost` ms, it is released `host_lost`. A lease whose holder's kind is `"host_run"`, a
  command that an agent on that host runs itself, is never released so (F-891, `Pool.tla`'s shape
  "own"): the command has no timeout. A warning names it as it is marked, and `view/2` says which
  host it waits for. A host a placement found away
  (`away/3`, F-394) is passed over, as a late beat is, until a beat of it written after the
  mark. A pool request may name its `run:` (F-399) and its `copy:` (F-400, the key of the copy
  its job holds; `Pool.tla`'s `NoGrantBesideOwn`), each a non-empty string or nil, else
  `{:bad, :run}` or `{:bad, :copy}`, both written on its lease, and `alone:` (F-402, a
  boolean, false when left out, else `{:bad, :alone}`). It is not granted a host where an
  unreleased lease of the same run is, nor, when `alone`, one where an unreleased lease of the
  same copy is, alone or not: that lease's job, the run's older one or another run's in the
  copy, running or not yet read ended, holds the copy, and a placement alone there would be
  refused `copy_busy` at once. It takes that host again once that lease is released, so with
  no other host it waits in the queue. No ssh: the grant reads the leases it already reads.
  Without `pool:` a pool request is refused `:no_pool`. A pool host the operator holds
  (`hold_host/4`, F-465) is passed over by every grant until it is released; the hold is a
  `host_holds` row, read in the grant's own transaction, so a restart keeps it.

  **A quiet window** (F-621, `model/tla/HostQuiet.tla`). A member, a pool host or this host as a
  member, may have windows of local time (`Pool.Quiet`) in which every grant passes it over, as
  if it were held. The grant reads them with the `clock:` it reads everything else by. Work
  already granted there goes on. No cue marks a window's end, so the `interval:` tick serves the
  queue then, or the pass's own timer when a request waits (F-941): a request waiting only on a
  window is granted at the first tick after it ends at the latest, and a pool with a quiet window
  and no `interval:` stops the `Scheduler` at its start. The operator lifts a running window until
  its end with `release_host/3` and sets it back with `resume_quiet/3` (F-1003). The lift is a
  `quiet_lifts` row, so a restart keeps it, and it never reaches into the next window.

  **No member in time** (F-635, `Pool.tla`'s shape "member"). A pool request that no member can
  take before its deadline (its caller's `wait` or its class's `max_wait`, whichever ends first)
  is refused at once, `{:refused, {:no_member, reasons}}`: at its ask, and at each pass of the
  queue while it waits, when its requester is told `{:lease, id, {:refused, {:no_member,
  reasons}}}`. Its row's `reason` holds the same as JSON. `reasons` names each member with
  `Pool.Place.why_not/2`'s reason, from the same members the grant ranks (`{:held, why}`,
  `{:quiet, until_ms}`, `:no_beat`, `:no_reply`, `:refused`,
  `:no_link`, `:busy`, `{:lacks, what}`, `{:vetoed, veto}`, `{:pressure,
  veto}`, `:full`), and `Pool.Place.final?/2` says which of them hold past the deadline. With no
  member at all it is `{:no_member, []}`. A request that some member may still take in time,
  one only full, busy, under pressure or quiet until before its deadline, waits, and its
  queued answer's `members` lists the reasons (`Scheduler.Pool.line/1` says them in a line).

  **Waiting for a faster host** (F-904, `Pool.tla`'s shape "faster"; `Pool.Faster`). A request
  whose `key:` has history on the free host and on a faster one that is only `:full` waits for
  the faster one while it is expected to end sooner there, its wait and the requests ahead of it
  counted. The free host's reason is then `{:slower, faster_host, until_ms}`. It waits so at most
  the difference of its two times, counted once, from the first pass that held it back. Each
  serve decides again, and a timer serves at the latest when time alone may change the answer.
  A request held back holds up no other: a later one may take the free host. The workstation is
  passed over so too, and never waited for. `history:` has no rows for it, as no job runs there:
  its times are this `Scheduler`'s own leases of the key there (`Table.own_times/4`), which the
  ranking reads as well. Each pass reads each key's history once.

  **A whole run's turn** (F-969, `Pool.tla`'s shapes "turn", "turns" and "load"; `Pool.Turn`). A
  `whole` pool request needs a host with no lease. Once it has waited the pool's `whole_after:` ms
  since its first ask, one pool host is kept for it: every other request but a landing finds that
  host out, `{:kept, request_id}`, and its own reason there is `{:full, :kept}`, or `{:full,
  :kept_landing}` once landings alone still run there. The oldest such request that has a host
  gets one, and only one host is kept in the whole pool. Each pass and each grant works it out
  again from the queue, the leases and the clock; nothing is stored. So it ends with the
  request, and a restart loses it until the caller asks again with its `first:`. A host that is held, quiet, vetoed, away, late or busy with the request's own copy is not kept, and the
  next one is. A request with its turn does not wait for a faster host. The wait is then at most
  `whole_after:`, the longest run on the host and the landings granted there meanwhile. A host that
  goes out, or a restart, starts the last two again, and landings without end leave no bound.
  This host is never kept: its room is its units.

  **A whole run that accepts a share** (F-1030, `Pool.tla`'s shapes "share" and "shares";
  `Pool.Turn.stays/4`). Its needs may name a `share:`. Then a host is kept for it, or granted
  to it whole, only while every other run has somewhere to go. A host it may not close reads
  `:needed` or `:last` while it waits for one that it may. When it may close none, before its bound too, it
  takes its share of any host with room, ranked as any run, and a full one reads `{:full,
  :share}`. Past its bound it takes its share too when another request has the turn. A share is
  granted for good: one missed beat of the only other host is enough. A lease granted whole
  stays whole when the other host goes. This host is closed only while two pool hosts take runs.
  All of it is worked out again by each pass and grant; only the lease's `needs` say what was
  granted: `whole`, or the share's cores and memory.

  **A check that skips its pass** (F-941, `model/tla/PassSkip.tla`, `Scheduler.Mark`). A pass reads
  each table once, for all the requests that wait, and decides by that one value and the
  process's own facts. It keeps the value as its mark. A check, at a cue or a tick, reads the
  same facts, and passes only when they are not the mark's, or when a time has come at which an
  answer changes though no fact does: a beat late, a window's start or end, a request's age, a
  wait for a faster host, a whole run's turn. One timer runs to the first such time. A write of
  the check itself is read again before the pass. No mark is kept while the store was busy, an
  owner, a history, the beats or an account gave no answer, a lease outlasts its estimate, or a request held back for
  a faster host has others ahead of it: then each check passes. Every `heal:` ms the next check
  passes whatever it read, and logs what that changed, as a fact or a time was missed.

  **A request answered at once** (F-894, `RemotePlace.tla`'s `Here`). A pool request with `now:
  true` never waits in the queue: it is granted in the step that reads it, or refused `{:no_member,
  reasons}` whatever its reasons are, those that may pass included. A member that would take it
  but for the requests asked before it reads `:others_first`. `now:` is a boolean, false when left
  out, and only a pool request may carry it, else `{:bad, :now}`.

  **The workstation as a member** (F-619, `Pool.tla`'s shape "ws"). With the pool's
  `workstation: %{os: os, cores: n, mem: bytes, has: labels, units: units}`, this host is a
  member too, under its own name, ranked by `Pool.Place.rank/3` as any member is: its `os`,
  `cores`, `mem` and `has` are what it offers a run. Its room is not a beat's: a grant there
  takes `units` (its heavy slot), over the request's own, from the same ledger as every local
  lease, in the grant's one transaction, beside the units held and the units a waiting
  request of a higher class holds (the hold above). So a local heavy lease and a pool grant
  never pass its capacity together, and a landing waiting on it is never passed by a pool
  grant asked after it. This host's pressure vetoes it for the request's class, as it vetoes
  a local request. It needs no beat and is never lost: its liveness is the app's. Only a
  request that names `local:`, the holder its wrapper holds a local run's lease by, may be
  granted it: the lease is written with that holder, so the run is held as a local run is,
  and the wrapper runs it in its own worktree. An operator's hold on this host (`hold_host/4`,
  F-624) keeps every pool grant off it, as a hold keeps one off a remote member. With `own: true`
  it keeps this host's own new delegates and heavy runs waiting too (F-1052).

  While its pressure is `high` or `severe` it comes last for a request that the level does not
  bar, a landing's too (F-1035, `Pool.tla`'s shape "pressed"): it is granted only when no other
  member can take the request now. A request that passes it over so, though it has room here,
  takes the other member at once and waits for no faster one.

  **A wrapper on a pool host** (F-891, `Pool.tla`'s shape "elsewhere"). It names its own host too:
  `local: %{host: name, holder: {"host_run", key}}`. The one request may then be granted that host,
  ranked as any member, and the lease is written with that holder: the wrapper runs the command
  itself. On any other host the lease is the request's `holder:`'s, a job's. A wrapper hears of
  its grant over the link to its host, so while the pool's `links:` does not name the host, it is
  passed over as `:no_link`, whatever its beat. That is no reason to refuse the request for good, as
  a link comes back. A `local:` of another shape, or one that names no other host, is refused
  `{:bad, :local}`.

  The workstation takes such a request only when its entry says `other_hosts: true` (`Pool.tla`'s
  shape "elsewherews"), false when left out: else it is passed over as `{:lacks, [:local]}`. It is
  a job there too, so the lease is the request's `holder:`'s. It comes last: only when no other
  member can take the request now. A full member can't, and is not waited for (`FreeWsTaken`).

  **A whole run there** (F-959, `Pool.tla`'s shape "wswhole") takes every unit of each resource
  `units` names, the ones kept for landings and short runs too. So it starts only while no lease
  holds one, and nothing that needs one starts beside it. A lease that takes none, a light
  run's, neither bars it nor waits for it. A waiting landing goes first, but one asked while the
  whole run goes waits for its end, at most that run's own timeout. So a whole run takes the
  workstation only when no remote member can take it now, unless its needs name this host.

  **A slot a long run cannot take** (F-438, `model/tla/ShortSlot.tla`). With `short:
  %{resource: "slot", reserve: 1, under: 1_800_000}`, `reserve` units of this host's
  `resource` are kept for short runs. A request may carry its history `key:` (a string; the
  heavy entry's, F-369) and its own declared `bound:` (ms). One that takes the resource is
  estimated when it is received, and again before each grant while it waits taken as short
  (`Scheduler.Short`): its key's times on this host, or its bound when larger or the key has
  none; else none. Under `under` it is short and takes any free unit; otherwise it is long and
  takes one only while the long runs' leases hold fewer than the capacity less `reserve`, so
  a kept unit stays free while only long runs wait. A waiting long request of a higher class
  holds no kept unit while the long runs' share is full (`Queue.reserved/4`). The lease row
  keeps the `key`, the `estimate` and `short`, and its release writes `overrun`, the ms its
  time passed its estimate: the run is never ended for it, and the key's next ask (and its
  queued short ones) read that time, so a key wrongly taken as short holds the kept unit at
  most once in a row before it is long.

  **A slot kept for landings** (F-672, `Schedule.tla`'s `KeepsReserve`, `ReserveKept` and
  `LandingFindsSlot`; `Scheduler.Reserve`). With `landing_reserve: %{resource: "slot", reserve:
  1}`, `reserve` units of this host's `resource` are kept for the landing class. A request of
  any other class, a pool grant on this host among them, takes a unit only while that class's
  leases, with it, hold no more than the capacity less `reserve`. So a landing that asks while
  the landings' leases hold fewer than `reserve` units is granted at once. A landing that fits
  in the kept units is not held back by a heavy run's turn, and its grant leaves the streak as
  it is. A waiting request of any other class holds no kept unit while the other classes'
  share is full (`Queue.reserved/5`). With `classes: [:landing, :delegate]` in the option
  (F-970, `Schedule.tla`'s `KeptFor`) the kept units serve delegates as they serve landings, a
  waiting landing first; `[:landing]` when left out.

  **The kept slot lent to a short heavy run** (F-1101, `Schedule.tla`'s `MayLend` and the shapes
  `Lend…`). With `lend: %{under: 600_000}` in `landing_reserve:` (off when left out), a kept unit
  that is free may be lent to a heavy run whose estimate is under `under` ms: the estimate of
  `Scheduler.Short`, read with `short:` or without it. None is long, so a key's first run on this
  host takes no loan unless it declares a `bound:`.

    * A loan is made only when nothing else can be granted, so a run that fits an ordinary unit
      takes that one. At most `reserve` units are lent (`LoansWithin`).
    * None is made while a request of a class the kept units serve waits here
      (`NoLoanWhileWaits`). A lander row whose holder is gone does not wait: it can't be granted.
    * The loan is in no share of the other classes, so a long run finds the room it had
      (`LongFindsSlot`). It moves neither the modules' turns nor a streak, so short runs that keep
      coming take nothing from a long run that waits (`LoanTakesNoTurn`).
    * A landing that asks while the unit is lent waits for the loans then under way at most, and
      takes the first unit that ends, before any heavy run (`LandingNext`, `LentGoesFirst`). It
      counts as a landing in the kept units. If it took an ordinary unit, a long run has one less
      until the loan ends.

  A lent run is never ended for passing its estimate. **The landing's wait is then bounded only by
  the run's own bound**, such as its timeout. The overrun makes the key's next ask long at once, as
  with `short:`. The lease row says `lent`, so a restart keeps it. A pool grant on the
  workstation is lent a unit by the same rules, only when no other member can take the run now.

  **Both reserves on one resource** (F-680, `Schedule.tla`'s shapes `Reserves` and
  `ReservesLand`). With `short:` and `landing_reserve:` on the same resource, the short units
  are for short runs of any class and the landing units for landings, short or long. A long
  run of any class but landing is checked a third time, against the capacity less both
  reserves (`{:long_not_landing, r}`, `Reserve.check/3`). So a short run that asks while the
  short runs' leases hold fewer than `short.reserve` is granted at once (`ShortFindsSlot`), and
  so is a landing while the landings' leases hold fewer than `landing_reserve`. A loan (F-1101) to a
  run that is long by `short.under` leaves the short units.

  **A pool grant on the workstation** (F-747, `Schedule.tla`'s shape `ReservesPool`) is
  estimated as a local heavy run is, when this host is checked as its member: by its `key:`'s
  times on this host and its `bound:` (`Short.estimate/3`), with the workstation's `units`. A
  short one takes any free unit, the short ones among them; one with no estimate is long. Its
  lease row keeps the `estimate` and `short`, so the shares count it as they count a local
  lease, and its time joins the key's. A grant on a remote member keeps neither: a remote
  member keeps no short share.

  **The grant** (`Scheduler.Queue` picks the next request) is one immediate transaction that
  sums the units the unreleased rows hold and inserts only within each resource's capacity and
  beside what waiting higher classes hold (`Scheduler.Table.grant/5`). Its id is the lease's
  fencing token.

  **A heavy run's turn** (F-648, bounded by F-668; `Schedule.tla`'s shapes `Turn` and `Streak`,
  `LandingFirst`, `HeavyServed`). A waiting landing ranks before every heavy run on its host.
  A heavy run's streak is the landing grants on this host since the last heavy grant that came
  after its first ask; once a heavy run waiting here has a streak of `landing_run:`, the oldest
  heavy run waiting here has its turn: it goes after a person's main session and before every
  landing and delegate, and no landing is granted until it is (`Queue.next/8`). Only a landing
  on this host counts (F-661, `TurnFromHere`). The streak is read from the lease rows (F-675,
  `StreakRestart`): at its start the `Scheduler` reads the last `landing_run` landing grants here
  since the last heavy grant (`Table.landings/3`), so a restart or a stop loses none. A heavy
  run that asks again with `first:` (or takes a kept place) counts every landing granted at or
  after that time, the restart's too; one asked now counts the landing grants after it. A
  landing granted after a restart but before a waiting heavy run asks again still passes it,
  since the `Scheduler` does not know of it yet; it counts in that heavy run's streak.

  **Lander rows** (F-668, `model/tla/Lander.tla`; `Scheduler.Landers`). A landing that batches
  units asks with `lander:` (its id, 1 to 64 bytes), `members:` (1 to 64 strings, for show),
  optionally `hold_ms:` (5 400 000 by default, 3 h at most) and, for a bisect child,
  `from:` (its parent's id); else `{:refused, {:bad, field}}`. The ask writes a durable row:
  no deadline, never refused `caller_gone`, kept through its caller's exit, a stop's drain and
  a restart. It answers `{:ok, {:granted, %{lease, host, granted_at, hold_until}}}` or `{:ok,
  {:queued, %{place, row}}}`; asked again while queued it keeps its first ask's time and
  stores the members sent; while granted it is refused `{:lander_busy, lease}`. A child takes
  its parent's first ask's time, the parent's row live or ended; a `from` with no row is
  refused `{:no_lander, from}`. Rows go first in their class by place 1, first ask and insert
  order (`Queue`). Only a row whose holder (the process that asked or last attached,
  `attach/3`) lives is granted, and its holder is then told `{:lander, id, {:granted, info}}`.
  A granted row whose holder is dead for `hold_grace:` ms goes back to place 1, its lease
  released `hold_grace`; one that held its lease `hold_ms` since its first grant ends
  `hold_expired` (`release/3`). `cancel/3` and `release/3` end a row; an ended row is kept for
  show.

  **The gates.** Pressure (`Scheduler.Pressure`, read on its own interval): `high` admits no new
  heavy run, `severe` nothing new but a person's main session and a landing (F-648). A heavy run
  that waited half its class's `max_wait` is held only by the lines other than cpu's, so the
  landings' own load does not cut it; its timer serves the queue then. Free memory, read on
  Linux from `/proc/meminfo` for the whole host, holds a heavy run under 20%, or under 40% while
  a landing holds a lease on this host, aged or not, and a landing never.

  Each change of the level is cued,
  `%{topic: "scheduler:<host>", pressure: level, ids: []}`, and `pressure/2` answers the level
  with the reading that set it, its source and its last sample's time; a sample that could not
  be read (an unknown value included) changes nothing and is named there, never read as `ok`. A request its class is barred
  from queues like any other and keeps its place (F-276, `KeepsPlace`): it is served in order
  once the level falls, or refused at its deadline. The allowance, the function
  `allowance:`, answers `:room` or `{:spent, retry_at}` for an account: a spent one is refused at
  once, and a queued request whose account is spent is refused then. Gates stop new starts only:
  no lease is taken back.

  **The end.** A lease lasts as long as its work. The `Scheduler` asks the holder's owner (the
  function `holders:` gives for its kind) whether the work ended: `:live` (a row still starting
  is live), `:ended`, or `{:unknown, reason}`, which decides nothing. At each cue (`reads/0`),
  on its `interval:` and when it starts, it asks about every unreleased row: the leases it
  monitors (the monitor) and every other (the reclaimer), a lander's lease aside, which its
  row's steps end. Both release by a compare-and-set on the lease id
  (`Scheduler.Table.release/4`), so one succeeds. It reads the rows, not the leases this process
  holds in memory (F-706): a busy store met after a grant's commit puts its state back to before
  the call or tick, so a lease can be written, handed back on an ask again, and not monitored.

  **The sweep** (F-442, `Schedule.tla`'s `HolderGoneReleased`): the check at start and on each
  `interval:` asks the owner about every unreleased row, so a holder that died with no cue is
  read gone there (a run's pid with its start time on its host, `Runs.states/2`, so a reused pid
  is another program's and its holder is gone; a job's end read on its host). An owner may
  answer `{:unknown, reason}` for as long as it cannot read the work, as `ps` under load does,
  and forever for work that ended. Only a failed read counts (`:ps`, `:timeout`, `{:read, _}`
  or `{:timeout, _}`): a fixed answer, as `{:not_mine, key}` after a host's name changed in the
  config or `{:bad_key, key}`, would stay so while the work runs, so it decides nothing and is
  logged once per lease. The row's `unknown_since` keeps the time of the first of an
  unbroken line of failed reads about its holder: a `:live` answer ends the line, and since
  it is in the row a restart (as at every deploy) does not start it again. An unknown answer
  `unknown_bound:` ms after the line's first counts the holder gone, and the lease is released
  `holder_gone`. A live run is released so only when its owner answered nothing known about it
  for the whole bound: each `:live` read starts the bound again, so a run that is only slow to
  answer, read once in the bound, keeps its lease. The bound is set past the longest its owners
  stay unable to read live work (`Schedule.tla`'s `Outage`); under that it never counts a live
  run gone.

  **Telemetry**: `[:coding_agent_framework, :scheduler, :grant]` with `%{wait: ms}`, and
  `[:coding_agent_framework, :scheduler, :refusal]` with `%{count: 1}`, each with the class,
  module and account (and the reason) as metadata. After each write `notify` gets
  `%{topic: "scheduler:<host>", ids: [id]}`, at the end of its start once
  `%{topic: "scheduler:<host>"}`, which names every row, and once a held pool host drains,
  `%{topic: "scheduler:<host>", drained: host, ids: []}` (`held_hosts/2`).

      {:ok, s} = Scheduler.start_link(db: path, host: "ws", resources: %{"seat" => 4},
        holders: %{"delegate" => &Delegates.Work.states(work, &1)},
        allowance: &Usage.Allowance.room(usage, &1))
      Scheduler.request(s, %{id: "delegate:ws:7", class: :delegate, module: "app",
        account: "work", units: %{"seat" => 1}, holder: {"delegate", "ws:7"}})
      #=> {:ok, %{id: 12, request_id: "delegate:ws:7", ...}}
  """

  use GenServer

  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.{Queued, Skip}

  require Logger

  alias CodingAgentFramework.Pool.{Faster, Place, Quiet, Turn}
  alias CodingAgentFramework.Scheduler.{Landers, Mark, Pool, Pressure, Queue, Reserve, Short}
  alias CodingAgentFramework.Scheduler.Table

  @call 5_000
  # The time a pool host stays expired before its leases are released `host_lost` (F-370): a
  # placeholder, which must pass every job's own timeout, since a job's wrapper ends it there.
  @lost 3_600_000
  # How long a whole pool request waits before a host is kept for it (F-969).
  @whole_after 1_800_000
  @beat_interval 15_000
  # The time an owner's answers about a lease stay unknown before its holder counts as gone
  # (F-442): a placeholder, which must pass the longest an owner cannot read live work.
  @unknown_bound 3_600_000
  @reasons [:queue_full, :deadline, :allowance, :caller_gone, :stopping, :place_unknown]
  # F-451, F-607: how long an ended wait's place is kept, and how many times a chain of asks
  # keeps one. The grace covers a builder's merge of its trunk and its gates before it asks
  # again; 24 keeps of an hour's wait cover a day, and still end a stuck caller's chain.
  @place_grace 1_800_000
  @place_keeps 24
  # F-668: how long a granted lander row waits for a dead holder, and how long a row holds its
  # lease by default and at most.
  @hold_grace 120_000
  # How soon a serve a busy store skipped runs again (F-810).
  @serve_again 1_000
  @heal 30_000
  # The longest an edge's timer runs: an early pass only arms the next one.
  @edge_max 86_400_000

  # F-941: the process's own facts a pass decides by, all of them (`own_facts/1`), and what it
  # takes from the options (`seat/2`). A pass reads nothing else of the state, so a fact it needs
  # is in its mark, or it stops with a missing key.
  @own ~w(entries rot away refusals draining landings landers pressure)a
  @declared ~w(host capacity short landing_reserve age max_wait landing_run)a
  @hold_ms 5_400_000
  @hold_max 10_800_000

  @doc """
  Starts the `Scheduler`. Options: `db:` (its file), `host:` (its own host, and its topic's),
  `resources:` (each resource's name, or `{name, host}` for another host's, to its capacity;
  a key out of shape, or a name with `@`, stops it `{:bad, :resources}`), and optionally `holders:` (each holder kind to a function
  of a list of its keys, answering a map of each key to `:live`, `:ended` or `{:unknown,
  reason}`, or one `{:unknown, reason}` for all), `allowance:` (a function of
  an account answering `:room` or `{:spent, retry_at}`; without it every account has room),
  `pressure:` (`source: :psi | {:level, read} | :none`, `dir:` for `:psi`, `files:` (a map of
  `cpu`, `memory` or `io` to that file's own path, F-1027; out of shape, it stops the start `{:bad, :pressure}`), `meminfo:` (the
  free memory's file, `/proc/meminfo` for `:psi` and none otherwise, F-648), `name:` for a
  `{:level, read}` source as `pressure/2` names it (`level` by default), `interval:` ms, and
  `Scheduler.Pressure`'s thresholds; `:none` by default), `queue_bound:` (requests one class's
  queue holds, default 4, or a map by class), `max_wait:` (ms a queued request waits, default
  240 000, or a map by class), `age:` (ms after which a request goes first in its class, default
  120 000; nil for none), `interval:` (ms between asks of the holders' owners; without it only
  at cues), `again_after:` (ms after a check a busy store skipped until it checks again,
  default 5 000), `notify:`, `clock:` (wall-clock ms, which the beats' times are on too), and
  `pool:` (F-370): `hosts:` (the pool hosts' names), `beats:` (a function answering their
  `host_beats` rows, as `Hosts.Beats.all/1` reads them; any other answer is no beat), `links:`
  (F-891, a function answering the names of the hosts whose link is up, read only while a request
  names its wrapper's host; any other answer, and the default, is none),
  `history:` (a function of a key answering its `run_history` rows), `has:` (F-613, each pool
  host's name to its labels, `Pool.Place.labels?/1`'s shape; a host left out has none, and
  none by default), `runs:` (F-820, each pool host's name to the most runs it holds at once, a
  positive integer, against its unreleased leases, `Pool.Place`'s `runs`; a host left out has
  no limit, and none by default), `lost:` (ms, one hour by default),
  `interval:` (F-891, ms between two beats of a pool host, 15 000 by default: a mark on this host,
  which has no beat, holds as long), `whole_after:` (F-969, ms, 30
  minutes by default) and `workstation:` (F-619, "The
  workstation as a member" above; nil by default); out of shape it stops `{:bad,
  :pool}`. The pool may also name `quiet:` (F-621, each member's name to its windows,
  `Pool.Quiet`'s shape; none by default) and `time_zone_database:` (a module that implements
  `Calendar.TimeZoneDatabase`, which resolves the windows' zones; nil by default, which
  resolves `"Etc/UTC"` alone). A window out of shape stops it `{:bad, :quiet, {name, why}}`,
  `why` as `Pool.Quiet.check/2` names it, or `:not_member` for a name that is no member, or
  `:no_interval` without `interval:`. And `short:` (F-438, above; none by
  default), which stops it `{:bad, :short}` when out of shape, naming a resource not declared,
  or keeping every unit of it. And `landing_reserve:` (F-672, above; none by default), which
  stops it `{:bad, :landing_reserve}` when out of shape, naming a resource not declared,
  keeping every unit of it, or, beside `short:` on the same resource, leaving no unit beside
  both reserves (F-680: a long heavy run needs one), or naming `classes` that lack `:landing`,
  hold one twice or one unknown, or are all of them (F-970), or a `lend` that is not `%{under: ms}`
  or stands beside a served `:heavy` (F-1101). And `unknown_bound:` (F-442, "The sweep" above: ms, one hour by
  default, or nil for none), which stops it `{:bad, :unknown_bound}` when it is not a positive
  integer or nil. And `place_grace:` (F-451, ms, 1 800 000 by default), which stops it
  `{:bad, :place_grace}` when it is not a positive integer, and `place_keeps:` (24 by default,
  F-607), which stops it `{:bad, :place_keeps}` when it is not a non-negative integer; 0 keeps
  no place. And `hold_grace:` (F-668, ms a granted lander row waits for a dead holder, 120 000
  by default) and `landing_run:` (F-668, the landing grants that pass a waiting heavy run
  before its turn, 2 by default), each a positive integer, else it stops `{:bad, key}`. And
  `heal:` (F-941, "A check that skips its pass" above: ms, 30 000 by default, or nil for none),
  which stops it `{:bad, :heal}` when it is not a non-negative integer or nil.

  Every number here is a placeholder until it is measured on the workstation.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `scheduler:<host>`, a lease's row or the pressure's level.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(scheduler:*)

  @doc """
  Asks for a lease (see the module's doc). Option `timeout:` (ms, default 5 000). A call the
  `Scheduler` read after that bound answers `{:unknown, {:timeout, ms}}`, whichever comes
  first, its late refusal or this caller's own timer (F-832).

  A longer bound keeps the one request in the mailbox of a `Scheduler` that reads late, in the
  place it was sent (F-874). The request's wait, its own `wait` or its class's, runs from this
  call and not from the read, so a late read never lengthens it: one read after its wait passed
  is refused as at its wait's end, and nothing is granted.
  """
  @spec request(GenServer.server(), map, keyword) ::
          {:ok, map}
          | {:queued,
             %{id: String.t(), position: pos_integer, barred: nil | tuple, members: nil | list}}
          | {:refused, term}
          | {:unknown, term}
  def request(scheduler, request, opts \\ []) do
    # The time this caller stops waiting rides with the call, so a call read after it is
    # refused rather than granted to nobody (F-306).
    timeout = Keyword.get(opts, :timeout, @call)
    asked = mono()
    by = asked + timeout

    # F-832: that refusal can come just before this caller's own timer fires, and then it is
    # read. It says what the timer would have said, so it is the same answer: a caller that
    # asks again after an unknown one must not end for a refusal meant for nobody.
    case call(scheduler, {:request, request, self(), {asked, by}}, opts) do
      {:refused, :caller_gone} -> {:unknown, {:timeout, timeout}}
      answer -> answer
    end
  end

  @doc """
  Makes the caller lander row `id`'s holder (F-668, "Lander rows" above) and serves the queue,
  so a row first in line is granted in this call. Answers `{:ok, {:queued, %{place, row,
  members}}}`, `{:ok, {:granted, %{lease, host, granted_at, hold_until}}}`, or `{:refused,
  {:no_lander, id}}` when no live row has that id.

      Scheduler.attach(s, "batch-7")
      #=> {:ok, {:queued, %{place: 2, row: %{id: "batch-7", ...}, members: ["unit-1"]}}}
  """
  @spec attach(GenServer.server(), String.t(), keyword) ::
          {:ok, tuple} | {:refused, term} | {:unknown, term}
  def attach(scheduler, id, opts \\ []), do: call(scheduler, {:attach, id, self()}, opts)

  @doc """
  Ends live lander row `id`, queued or granted, its lease released: `{:ok, :canceled}`, or
  `{:refused, {:no_lander, id}}`.
  """
  @spec cancel(GenServer.server(), String.t(), keyword) ::
          {:ok, :canceled} | {:refused, term} | {:unknown, term}
  def cancel(scheduler, id, opts \\ []), do: call(scheduler, {:cancel, id}, opts)

  @doc """
  Releases a lander row's lease (its id) with the batch's `outcome:`, `:landed`, `:red` or
  `:bisected`, which the ended row keeps for show: `{:ok, :released}`, `{:refused, {:no_lease,
  lease}}` when no live lander row holds it, or `{:refused, {:bad, :outcome}}`. One batch is
  one lease. A row that held its lease `hold_ms` is released without this call, and its holder
  is told `{:lander, id, {:released, :hold_expired}}`: it stops its suite then, which is the
  embedding app's job, since the next lander may be granted the slot at once.

      Scheduler.release(s, 41, outcome: :landed)
      #=> {:ok, :released}
  """
  @spec release(GenServer.server(), integer, keyword) ::
          {:ok, :released} | {:refused, term} | {:unknown, term}
  def release(scheduler, lease, opts),
    do: call(scheduler, {:release, lease, Keyword.get(opts, :outcome)}, opts)

  @doc """
  A stop's drain (F-340): every queued request is refused `{:stopping, nil}`, its row written
  and its requester told `{:lease, id, {:refused, {:stopping, nil}}}`, and every request from
  now that has no lease yet is refused so at once, until `reopen/1`. A lease granted before
  is untouched: its work runs on, and its row is read again after the next start. Answers
  `{:ok, %{refused: n}}`. Option `timeout:` (ms, default 5 000).

      Scheduler.drain(s, timeout: 2_000)
      #=> {:ok, %{refused: 1}}
  """
  @spec drain(GenServer.server(), keyword) ::
          {:ok, %{refused: non_neg_integer}} | {:refused, term} | {:unknown, term}
  def drain(scheduler, opts \\ []), do: call(scheduler, :drain, opts)

  @doc """
  Ends a drain: requests queue again. `CodingAgentFramework.Scheduler.Drain` calls it right
  after it starts, outside its `init/1` (F-721), so a drain whose stop was a restart of the
  parts after the `Scheduler` ends with it. Answers `{:ok, :open}`, also when the store is busy:
  the drain is memory alone, so it ends, and only the serve waits for the next event (F-756,
  `Schedule.tla`'s ReopenOpens).
  """
  @spec reopen(GenServer.server(), keyword) :: {:ok, :open} | {:refused, term} | {:unknown, term}
  def reopen(scheduler, opts \\ []), do: call(scheduler, :reopen, opts)

  @doc "Every row, granted and refused, oldest first: for a view or a test."
  @spec leases(GenServer.server(), keyword) :: [map] | {:refused, term} | {:unknown, term}
  def leases(scheduler, opts \\ []), do: call(scheduler, :leases, opts)

  @doc """
  Lease `id`'s row (F-387): `{:ok, row}`, or `{:refused, {:no_lease, id}}`. A pool job whose
  host does not answer reads it to know whether its lease was marked lost (`lost_at`).

      Scheduler.lease(s, 12)
      #=> {:ok, %{id: 12, host: "a", lost_at: nil, released_at: nil, ...}}
  """
  @spec lease(GenServer.server(), integer, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def lease(scheduler, id, opts \\ []), do: call(scheduler, {:lease, id}, opts)

  @doc """
  Marks pool lease `id`'s host away to the grant (F-394, `Pool.tla`'s `away`): its placement
  found the host away, so no pool request is granted that host until a beat of it written
  after now, as a late beat is not. A host whose sshd stopped keeps a fresh beat until its next
  beat fails; without the mark a run asked again would be granted it at once. `Jobs` calls it
  for a pool job whose placement is refused `host_away`, before it answers. No ssh: the mark
  is in this process's memory, and a restart forgets it (the host is then granted at most
  once more before its next beat).

  Answers `{:ok, host}`; `{:refused, {:no_lease, id}}`, or `{:refused, {:not_pool, id}}` for a
  lease with no pool host. Option `timeout:` (ms, default 5 000).

      Scheduler.away(s, 12)
      #=> {:ok, "a"}
  """
  @spec away(GenServer.server(), integer, keyword) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def away(scheduler, id, opts \\ []), do: call(scheduler, {:away, id}, opts)

  @doc """
  Bars pool lease `id`'s run from the lease's host (F-891, `Pool.tla`'s `tried`): the host
  answered, and refused the run's placement. The run is not granted that host until a beat of it
  written after now. Every other run still is, as the cause may be this run's. `Jobs` calls it
  before it answers such a refusal. This host has no beat: a mark or a bar on it ends when the
  pool's `interval:` has passed. The bar is in this process's memory, by the run's own id, and a
  restart forgets it (the host is then granted to the run at most once more before its next beat).

  Answers `{:ok, host}`; `{:refused, {:no_lease, id}}`, `{:refused, {:not_pool, id}}` for a lease
  with no pool host, or `{:refused, {:no_run, id}}` for one whose request named no `run:`. Option
  `timeout:` (ms, default 5 000).

      Scheduler.bar(s, 12)
      #=> {:ok, "a"}
  """
  @spec bar(GenServer.server(), integer, keyword) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def bar(scheduler, id, opts \\ []), do: call(scheduler, {:bar, id}, opts)

  @doc """
  Holds `host` for the operator (F-465, `Pool.tla`'s `Hold`, `NoGrantWhileHeld`; F-624,
  `RemotePlace.tla`'s `NoPlaceOnHeld`): no new placement goes there until `release_host/3`.
  `host` is any host this `Scheduler` leases for: a pool host, this host, or a host a `{name,
  host}` resource names. The pool's grant passes over a held member, this host included, and
  `Runs.Plug`'s host order reads the holds with `held_hosts/2` and passes a held host over.
  A request that names another host which is held is refused `{:held, why}` when it has a deadline,
  at its ask or at the next pass, since a hold has no end; a lander's waits (F-1003). This host's
  own leases are still granted, unless `own: true` (below). `why` is a non-empty string the hosts' read shows. The hold
  is a row, so a restart keeps it, and it outlasts a quiet window. It takes a running lift of the
  host's window away (`release_host/3`). Work already granted there goes on, unless `end: true`,
  which only a remote pool host takes: then each unreleased lease on the host is marked to end (its
  row's `end_asked`), and `Jobs` ends its job on the host at its next read of the lease, and
  answers its caller `{:unknown, {:held, fence}}`. The lease is released once that end is read,
  as any.

  `own: true` (F-1052, `HostQuiet.tla`'s `NoOwnGrantHeld`), for this host alone, keeps its own new
  leases of the classes `:delegate` and `:heavy` waiting too, as an app wants when its disk is nearly
  full. `:landing` and `:main` are still granted: a landing's row writes little and frees worktrees,
  and a main session must be able to resume. A lease already held goes on, and an id that has its
  lease is answered it. A request held so is `barred: {:held, why}` in its queued answer. When its
  wait ends, its own or its class's, it is refused `{{:held, why}, retry_at}`, and keeps its place
  under a place key. It holds nothing back: a held heavy run's turn does not stop a landing.

  Answers `{:ok, :held}`, `{:ok, :already_held}` (the first hold's row is kept, and nothing is
  marked), `{:ok, :changed}` when `own:` is given and is not what the hold has: this hold takes the
  first one's place, for the requests that wait too. Without `own:` a second hold changes nothing.
  Refusals: `{:refused, {:unknown_host, host}}` for a host it does not lease for, `{:refused,
  {:no_end, host}}` for `end: true` on a host that is not a remote pool host, since nothing
  there reads the mark, `{:refused, {:no_own, host}}` for `own: true` on any host but this one, and
  `{:refused, {:bad, option}}` for a bad `why`, `:end` or `:own`. Options: `end:` and `own:`
  (booleans, false by default), `by:`, the name of who asks, and `timeout:` (ms, default 5 000).

  The `Scheduler` logs one line for each hold, `release_host/3` and `resume_quiet/3` it decides
  (F-1022): the host, the hold's reason, and who asked, or that no name was given. A release says
  who held the host and since when. An act that changed nothing says so and why. A `by:` that is no
  non-empty string is refused `{:bad, :by}`.

      Scheduler.hold_host(s, "laptop", "the operator works on it", end: true, by: "op")
      #=> {:ok, :held}
  """
  @spec hold_host(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, :held | :already_held | :changed} | {:refused, term} | {:unknown, term}
  def hold_host(scheduler, host, why, opts \\ []) do
    end_work = Keyword.get(opts, :end, false)
    # nil: not given, so a second hold leaves the first one's option as it is.
    own = opts[:own]

    cond do
      not (is_binary(why) and why != "") -> {:refused, {:bad, :why}}
      not is_boolean(end_work) -> {:refused, {:bad, :end}}
      not (own == nil or is_boolean(own)) -> {:refused, {:bad, :own}}
      true -> asked_by(opts, &call(scheduler, {:hold, host, why, {end_work, own}, &1}, opts))
    end
  end

  @doc """
  Lets new work go to `host` again (F-465, `Pool.tla`'s `Release`; F-1003, `HostQuiet.tla`'s): it
  takes the hold away and, in a quiet window, lifts that window until its end, both in one
  transaction, and serves the queue at once. The next window holds again. Answers:

    * `{:ok, :released}`: a hold was taken away, and no window holds the host;
    * `{:ok, {:lifted, until}}`: the window is lifted until `until`, wall-clock ms, held before or
      not. Asked again while it is lifted, it answers the same;
    * `{:ok, :not_held}`: neither a hold nor a window;
    * `{:ok, {:quiet, nil}}`: the hold was taken away, but the host's window never ends (windows end
      to end, or a zone that does not resolve), so it still keeps the host out;
    * `{:refused, {:endless, host}}`: such a window, and no hold.

  Options: `by:`, as `hold_host/4` takes it, and `timeout:` (ms, default 5 000).

      Scheduler.release_host(s, "laptop", by: "op")
      #=> {:ok, {:lifted, 1_796_020_200_000}}
  """
  @spec release_host(GenServer.server(), String.t(), keyword) ::
          {:ok, :released | :not_held | {:lifted, integer} | {:quiet, nil}}
          | {:refused, term}
          | {:unknown, term}
  def release_host(scheduler, host, opts \\ []),
    do: asked_by(opts, &call(scheduler, {:release_host, host, &1}, opts))

  @doc """
  Sets a quiet window back that `release_host/3` lifted (F-1003, `HostQuiet.tla`'s `Resume`): no new
  grant goes to `host` until the window ends. Work already granted there goes on. Answers `{:ok,
  {:quiet, until}}` (nil when the window never ends), `{:refused, :not_lifted}` for a host whose
  window is not lifted now, or `{:refused, {:unknown_host, host}}` as `hold_host/4` does. Options:
  `by:`, as `hold_host/4` takes it, and `timeout:` (ms, default 5 000).

      Scheduler.resume_quiet(s, "laptop", by: "op")
      #=> {:ok, {:quiet, 1_796_020_200_000}}
  """
  @spec resume_quiet(GenServer.server(), String.t(), keyword) ::
          {:ok, {:quiet, integer | nil}} | {:refused, term} | {:unknown, term}
  def resume_quiet(scheduler, host, opts \\ []),
    do: asked_by(opts, &call(scheduler, {:resume_quiet, host, &1}, opts))

  defp asked_by(opts, ask) do
    case opts[:by] do
      nil -> ask.(nil)
      by when is_binary(by) and by != "" -> ask.(by)
      _ -> {:refused, {:bad, :by}}
    end
  end

  @doc """
  Whether `host` takes new work now that may last `ms` (F-1010), for work that is not to run into a
  quiet window, as a build of a deploy. It reads what a grant reads: the operator's hold, and the
  host's quiet windows up to `ms` from now, but for the running one while it is lifted. Answers:

    * `:ok`: the host takes it;
    * `{:refused, {:held, why}}`: the operator holds the host;
    * `{:refused, {:quiet, until}}`: a window that holds the host in that time ends at `until`,
      wall-clock ms, or nil when it never does;
    * `{:refused, {:unknown_host, host}}` as `hold_host/4` does, or `{:refused, {:bad, :ms}}`.

  It keeps nothing for the caller: work that needs a lease asks for it, and the grant reads all this
  again. Option `timeout:` (ms, default 5 000).

      Scheduler.open(s, "pi", 3_600_000)
      #=> {:refused, {:quiet, 1_796_020_200_000}}
  """
  @spec open(GenServer.server(), String.t(), non_neg_integer, keyword) ::
          :ok | {:refused, term} | {:unknown, term}
  def open(scheduler, host, ms, opts \\ []) do
    if is_integer(ms) and ms >= 0,
      do: call(scheduler, {:open, host, ms}, opts),
      else: {:refused, {:bad, :ms}}
  end

  @doc """
  The hosts held now (F-465), for the hosts' view: `{:ok, [%{host, why, since, end_work, own,
  held_by, state, open}]}`, `own` true when this host's own leases wait too (`hold_host/4`,
  F-1052), false in every other row, `since` in wall-clock ms on the `clock:`, and `held_by` who asked for the
  hold, or nil when that is not known (F-1022). For a remote pool host, `open` counts its
  leases not yet released and `state` is `:draining` while there are some, `:drained` once
  there are none (F-716, `Pool.tla`'s `Drained`): nothing runs there for this `Scheduler`, and
  nothing is granted there until its release, so it may be powered off. `notify` is told
  `%{topic: "scheduler:<host>", drained: host, ids: []}` once, at the release of the host's last lease,
  or at the hold when it had none. Any other host's `state` and `open` are nil: its leases are not
  counted here. A member in a quiet window now and held by no row follows the rows, with `why:
  :quiet`, `until` (when the window ends, or nil when it never does), `since: nil`, `end_work:
  false`, `own: false`, `state: nil` and `open: nil` (F-621). One whose window is lifted has `why: :lifted`, the
  lift's `until` and `since` (F-1003): **new work goes there**, so a reader that asks which hosts
  are held leaves it out. Option `timeout:` (ms, default 5 000).

  Each hold, release, lift and resume tells `notify` `%{topic: "scheduler:<this host>", host: host,
  ids: []}`.

      Scheduler.held_hosts(s)
      #=> {:ok, [%{host: "pi", why: "power off", since: 1_796_000_000_000, end_work: false,
      #=>          own: false, held_by: "op", state: :draining, open: 2},
      #=>        %{host: "ws", why: :quiet, since: nil, end_work: false, own: false, state: nil,
      #=>          open: nil, until: 1_796_020_200_000}]}
  """
  @spec held_hosts(GenServer.server(), keyword) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def held_hosts(scheduler, opts \\ []), do: call(scheduler, :held_hosts, opts)

  @doc """
  The host's pressure now: `level` (`:ok`, `:high` or `:severe`, as the gates read it), the
  `reading` that set it (`Scheduler.Pressure`'s, nil at `ok`), its
  `source` (`:psi`, `:none`, or a `{:level, read}` source's `name:`), `at` (the wall-clock ms of
  the last sample read, nil before any) and `unread` (nil, or why the last sample could not be
  read: it changed nothing).

  `shares` (F-300) are the numbers behind the level at every level, `ok` included: each line
  the last span read with its `share`, its `threshold` and the level it `asks` for
  (`Scheduler.Pressure`'s module doc), from the sample the `Scheduler` already took, so no read
  is added; nil before a span was read. On macOS they are the kernel's level alone, held to
  each threshold. `hosts` has an entry for each other host the `Scheduler` leases for, in the
  same shape: its pressure is never sampled (F-292), so its `level` is `:ok`, as the gates take
  it, and `unread` is `:not_sampled`.

  `aged` (F-648) is the level and reading a heavy run that waited half its class's `max_wait`
  is held to: the lines other than cpu's. `free` is the last reading of free memory,
  `%{share, available, total, at}` (kB), or nil where none is read (no `meminfo:`).

      Scheduler.pressure(s)
      #=> %{level: :ok, reading: nil, source: :psi, at: 1_763_500_000_000, unread: nil,
      #=>   shares: [%{file: :memory, line: :full, share: 0.0, threshold: 0.01, asks: :severe,
      #=>              at: 1_763_500_000_000},
      #=>            %{file: :cpu, line: :some, share: 0.04, threshold: 0.25, asks: :high,
      #=>              at: 1_763_500_000_000}, ...],
      #=>   aged: %{level: :ok, reading: nil},
      #=>   free: %{share: 0.62, available: 39_680_000, total: 64_000_000, at: 1_763_500_000_000},
      #=>   hosts: %{"mac" => %{level: :ok, reading: nil, source: :none, at: nil,
      #=>                       unread: :not_sampled, shares: nil, aged: nil, free: nil}}}
  """
  @spec pressure(GenServer.server(), keyword) ::
          %{
            level: Pressure.level(),
            reading: Pressure.reading() | nil,
            source: atom | String.t(),
            at: integer | nil,
            unread: term,
            shares: [Pressure.share()] | nil,
            aged: %{level: Pressure.level(), reading: Pressure.reading() | nil},
            free: map | nil,
            hosts: %{String.t() => map}
          }
          | {:unknown, term}
  def pressure(scheduler, opts \\ []), do: call(scheduler, :pressure, opts)

  @doc """
  Each queue's length (F-300): for every resource it leases, by its key (`key/1`: `"seat"`,
  `"slot@mac"`, `"land:app"`), the number of requests waiting that need some of it; 0 when
  none does. A request waiting for two resources counts in each.

      Scheduler.waiting(s)
      #=> %{"seat" => 0, "slot" => 2, "slot@mac" => 0, "land:app" => 0}
  """
  @spec waiting(GenServer.server(), keyword) ::
          %{String.t() => non_neg_integer} | {:refused, term} | {:unknown, term}
  def waiting(scheduler, opts \\ []), do: call(scheduler, :waiting, opts)

  @doc """
  Why the queue stands as it does now (F-729), in one bounded answer: a read that writes no row,
  takes no lease and serves nothing. `{:ok, %{at, hosts, leases, waiting, left}}`:

    * `hosts`, each host it leases for: `host`, `state` (`:ready`, `:held`, `:quiet`, `:lifted`, a
      host ready in a window that is lifted, and for a pool host `:away`, a late beat or an away
      mark, or `:lost`, no beat or an expired one), `held` (the hold's why), `held_by` and
      `held_since` (who asked for it, and when, in ms; F-1022), `quiet` (when its window ends) and
      `lifted` (when its window's lift ends). This host and a host a resource names
      have `units`, each resource key to `%{declared, taken}`; this host has
      its `pressure` (`level`, `reading`, `free`) and `vetoes`, each class to what
      `Pressure.veto/3` holds it by now. A pool host has its beat's `veto`, its labels `has`, and
      `room` (`cores`, `mem`, `free_cores`, `free_mem`, `granted`), as the grant reads it;
    * `leases`, the unreleased rows, oldest first: `fence` (its id), `request`, `run`, `class`,
      `owner` (the request's `module`, the agent a run's wrapper asks for), `holder`, `pid` (a
      run's, from its holder `"<pid> <start>"`), `host`, `units`, `age` (ms since its grant),
      `lost_at`, `end_asked`, `lent` (true for a heavy run in a unit kept for landings, F-1101) and
      `waits_for`: `{:host, name}` for a lease that is marked lost and
      never released `host_lost` (F-891). Only that host's word, or its removal by a person, frees
      it. nil for any other. A class a later build wrote is `{:unknown, text}` (F-982);
    * `waiting`, the queued requests by class, then first ask: `id`, `class`, `owner`, `place`
      (its key), `age`, `to` (the hosts it may go to: its own, or each pool member) and `why`,
      `Queue.why_not/6` with the grant's own gates: `{:turn, id}`, `{:full, keys}`, this host's
      `{:pressure, level, reading}` or `{:memory, reading}`, a named host's `{:held, why}`, this host's
      own under a hold with `own: true`, one of a loan's (below), or
      `{:members, [{host, why}]}`,
      each member's `Pool.Place.why_not/2` (`{:held, why}`, `{:quiet, until}`, `:no_beat`,
      `:no_reply`, `:refused`, `:no_link`,
      `:busy`, `{:lacks, what}`, `{:vetoed, veto}`, `{:pressure, veto}`, `:full`, `{:full, :kept}`,
      `{:full, :kept_landing}`, `{:kept, id}`). A lander row
      whose holder is gone says `:no_holder`, and one in a stop's drain `:stopping`. With `lend:`
      (F-1101), here and for this host as a member: `{:full, {:lent, fences}}`, a landing that waits
      only for the leases lent; and for a heavy run that a free kept unit is refused,
      `{:full, :long}`, its estimate is not under the bound or it has none, or
      `{:full, {:waits, id}}`, request `id`, which the unit is kept for, waits;
    * `left`, how many leases and waiting requests the `limit:` left out.

  Options: `host:` (that host's entry, the leases on it, and the requests that may go to it),
  `class:`, `owner:` (only what that module asked), `limit:` (each list's, 1 to 200, 25 by
  default; else `{:refused, {:bad, :limit}}`) and `timeout:` (ms, 5 000 by default), past which
  it answers `{:unknown, {:timeout, ms}}`.

      Scheduler.view(s, class: :heavy, limit: 5)
      #=> {:ok, %{at: 1_796_000_000_000, hosts: [%{host: "ws", state: :ready, ...}],
      #=>   leases: [%{fence: 41, class: :heavy, owner: "app-main", pid: 4242, ...}],
      #=>   waiting: [%{id: "run:t1", why: {:memory, %{share: 0.12, ...}}, ...}],
      #=>   left: %{leases: 0, waiting: 0}}}
  """
  @spec view(GenServer.server(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def view(scheduler, opts \\ []) do
    filter = Map.new(Keyword.take(opts, [:host, :class, :owner]))

    case Keyword.get(opts, :limit, 25) do
      n when is_integer(n) and n in 1..200 -> call(scheduler, {:view, {filter, n}}, opts)
      _ -> {:refused, {:bad, :limit}}
    end
  end

  @doc """
  Why the queued request `id` waits, as the last pass of the queue decided it: `{:ok, why}`, `why`
  as in `view/2`'s `waiting`, or nil for a request it did not read (F-969). It reads no table, so
  a caller may ask it often.

      Scheduler.said(s, "run:t1")
      #=> {:ok, {:members, [{"host_a", {:kept, "run:t0"}}]}}
  """
  @spec said(GenServer.server(), String.t(), keyword) ::
          {:ok, term} | {:refused, term} | {:unknown, term}
  def said(scheduler, id, opts \\ []), do: call(scheduler, {:said, id}, opts)

  @doc """
  The runs that wait or go on here (F-722, F-918), those of `module:` or all: `{:ok, %{open:
  open, ended: at}}`. `open` has each request of a run (holder kind `"run"` or `"job"`) that the
  queue holds, `state: :queued`, and each lease of one granted and not released, `state: :held`.
  A lease marked lost is left out, but for a host's own run, which goes on (F-891). Each has its `id`, `module` and `caller`, the asking wrapper's
  `"<pid> <start>"`, nil for a job's. `ended` is the wall-clock ms on the `clock:` at which
  `module:`'s latest such request was refused or its lease released, nil without a `module:`.
  `Runs.Open` asks it: a delegate whose run is open is not stalled.

      Scheduler.open_runs(s, module: "fix-1")
      #=> {:ok, %{open: [%{id: "run:toolu_1", module: "fix-1", state: :queued,
      #=>   caller: "4242 Thu Nov 19 01:00:00 2026"}], ended: nil}}
  """
  @spec open_runs(GenServer.server(), keyword) ::
          {:ok, %{open: [map], ended: integer | nil}} | {:refused, term} | {:unknown, term}
  def open_runs(scheduler, opts \\ []),
    do: call(scheduler, {:open_runs, opts[:module]}, opts)

  @doc """
  Hands it a cue: each lease it monitors is asked about again, and the queue served. Answers
  `:ok` at once.
  """
  @spec cue(GenServer.server(), map) :: :ok
  def cue(scheduler, %{topic: _}), do: GenServer.cast(scheduler, :check)

  @doc """
  What the `Scheduler` reads, for `Cues`: the agent rows, the delegates' rows, the main
  sessions' starts and the job rows (a delegate's, a main session's or a job's work ended), the runs
  of agents on other hosts (one is over, F-891), the links to those hosts (one is heard again), and the accounts'
  readings (a window's room).
  """
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(sessions delegates mains jobs host_runs links usage), cue: &cue/2}

  defp call(scheduler, request, opts) do
    timeout = Keyword.get(opts, :timeout, @call)
    GenServer.call(scheduler, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_scheduler}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @call)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    host = Keyword.fetch!(opts, :host)

    with {:ok, {capacity, per_host}} <- capacity(Keyword.fetch!(opts, :resources), host),
         {:ok, pool} <- pool(Keyword.get(opts, :pool)),
         :ok <- member_units(pool, capacity),
         :ok <- quiet(pool, host, Keyword.get(opts, :interval)),
         {:ok, short} <- short(Keyword.get(opts, :short), capacity),
         {:ok, keep} <- landing_reserve(Keyword.get(opts, :landing_reserve), capacity, short),
         {:ok, unknown_bound} <- unknown_bound(Keyword.get(opts, :unknown_bound, @unknown_bound)),
         {:ok, place_grace} <- place_grace(Keyword.get(opts, :place_grace, @place_grace)),
         {:ok, place_keeps} <- place_keeps(Keyword.get(opts, :place_keeps, @place_keeps)),
         {:ok, hold_grace} <- positive(opts, :hold_grace, @hold_grace),
         {:ok, landing_run} <- positive(opts, :landing_run, 2),
         {:ok, heal} <- heal(Keyword.get(opts, :heal, @heal)),
         {:ok, files} <- stall_files(Keyword.get(opts, :pressure, [])[:files] || %{}),
         {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)) do
      pressure = Keyword.get(opts, :pressure, source: :none)

      s = %{
        db: db,
        host: host,
        capacity: capacity |> Short.capacity(short) |> Reserve.capacity(keep, short),
        short: short,
        landing_reserve: keep,
        per_host: per_host,
        hosts: hosts(Keyword.fetch!(opts, :resources), host),
        holders: Keyword.get(opts, :holders, %{}),
        allowance: Keyword.get(opts, :allowance, fn _ -> :room end),
        bound: Keyword.get(opts, :queue_bound, 4),
        max_wait: Keyword.get(opts, :max_wait, 240_000),
        age: Keyword.get(opts, :age, 120_000),
        interval: Keyword.get(opts, :interval),
        notify: Keyword.get(opts, :notify, fn _ -> :ok end),
        clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
        source: Keyword.get(pressure, :source, :none),
        source_name: Keyword.get(pressure, :name, "level"),
        sampled_at: nil,
        unread: nil,
        psi: Keyword.get(pressure, :dir, "/proc/pressure"),
        psi_files: files,
        # F-648: free memory, the host's own, read beside the stall times on Linux.
        meminfo: Keyword.get(pressure, :meminfo, meminfo_default(pressure)),
        every: Keyword.get(pressure, :interval, 2_000),
        pressure: Pressure.new(Keyword.take(pressure, Keyword.keys(Pressure.defaults()))),
        entries: [],
        # F-675: the last `landing_run` landing grants here since the last heavy grant, newest
        # first, as `{id, decided_at}`, read from the rows at the start: each heavy run's streak.
        landings: Table.landings(db, host, landing_run),
        landing_run: landing_run,
        rot: %{},
        seq: 0,
        monitored: MapSet.new(),
        unknown_bound: unknown_bound,
        # The leases whose owner's fixed answer was logged, so it is logged once (F-442).
        fixed: MapSet.new(),
        pool: pool,
        # Each pool host a placement found away, to the ms of that mark (F-394).
        away: %{},
        # Each `{host, run}` refused there, to the ms of that refusal (F-891).
        refusals: %{},
        # A stop's drain has begun (F-340): nothing queues.
        draining: false,
        # F-810: the `:serve` timer, armed once after a serve skipped by a busy store.
        serve_timer: nil,
        # F-941: what the last pass decided by (`Scheduler.Mark`), nil when a check must pass;
        # the timer of its edge; the ms a check may skip; an owner's read failed in this check.
        mark: nil,
        edge_timer: nil,
        # F-969: each queued request's reason at the last pass, for `said/3`.
        said: %{},
        heal: heal,
        silent: false,
        unasked: false,
        # F-860: the timer that brings a check a busy store skipped (`Queued.again/4`).
        again: nil,
        again_after: Keyword.get(opts, :again_after, 5_000),
        # After a restart every unreleased row is read again by the reclaimer.
        reclaim: MapSet.new(Table.unreleased(db), & &1.id),
        place_grace: place_grace,
        place_keeps: place_keeps,
        # F-668: each live lander row's holder, `%{pid, ref, gone}`; the lander whose own call
        # is answered now, so its grant is that reply and no message.
        landers: %{},
        hold_grace: hold_grace,
        vm: Landers.vm(),
        quiet: nil
      }

      s = Enum.reduce(Landers.live(db), s, &reload/2)
      if s.source != :none, do: send(self(), :pressure)
      if s.interval, do: Process.send_after(self(), :tick, s.interval)
      {:ok, s, {:continue, :check}}
    end
  end

  @impl true
  # A busy store skips the start's check (F-810): `:tick` runs it again.
  def handle_continue(:check, s),
    do: {:noreply, __MODULE__ |> Skip.tick(s, &check/1) |> checked() |> started()}

  # `TrackerCue.tla`'s Started: the last start may have died after a row's write and before its
  # cue, so one cue with no ids, after this start's own writes, says to read every row.
  defp started(s) do
    s.notify.(%{topic: "scheduler:#{s.host}"})
    s
  end

  # F-756: a busy store skips only the serve. Under `Skip.call/2` it put the drain back and
  # answered `store_busy`, and the drain's child, which does not ask again, left the queue
  # closed until the next stop and start.
  @impl true
  def handle_call(:reopen, _from, s),
    do: {:reply, {:ok, :open}, Skip.tick(__MODULE__, %{s | draining: false}, &serve/1)}

  def handle_call(request, from, state) do
    # A read takes no write lock, so its answer never says the store is busy.
    if read?(request),
      do: handle_request(request, from, state),
      else: Skip.call(state, fn -> handle_request(request, from, state) end)
  end

  defp read?(request) when request in [:leases, :held_hosts, :pressure, :waiting], do: true
  defp read?({:lease, _id}), do: true
  defp read?({:view, _filter}), do: true
  defp read?({:open_runs, _module}), do: true
  defp read?(_request), do: false

  defp handle_request({:request, req, pid, {asked, by}}, _from, s) do
    case checked(req, s) do
      # A lander's row outlives its caller, so its ask is never refused `caller_gone`.
      {:ok, %{lander: _} = req} ->
        lander_ask(s, Map.put(req, :asked_at, asked_at(req, s)), pid)

      {:ok, req} ->
        req = Map.merge(req, %{asked_at: asked_at(req, s), unread: unread(pid, asked)})

        if caller_gone?(pid, by),
          do: {:reply, gone(req), s},
          else: receive_request(s, req, pid)

      refused ->
        {:reply, refused, s}
    end
  end

  # `Schedule.tla`'s DrainStarts: one step refuses every queued request, so none is left for
  # the listener's stop to cut.
  # A lander row stays queued through a stop (`Lander.tla`'s NeverLost): it is not granted until
  # the reopen or the restart.
  defp handle_request(:drain, _from, s) do
    queued = Enum.reject(s.entries, &is_map_key(&1, :lander))
    # Each refusal is told once its row is written, so a busy store keeps those already made.
    case steps(%{s | draining: true}, queued, &refuse_queued(&2, &1, :stopping, nil)) do
      {:ok, s} -> {:reply, {:ok, %{refused: length(queued)}}, s}
      {:busy, s} -> {:reply, {:unknown, :store_busy}, s}
    end
  end

  # `Lander.tla`'s Attach: the caller holds the row from now, and the queue is served (F-668's
  # new-9), so a lander that exits and attaches again is granted at an attach.
  defp handle_request({:attach, id, pid}, _from, s) do
    case Landers.get(s.db, id) do
      %{state: state} when state in ["queued", "granted"] ->
        Landers.set(s.db, id, holder: Landers.pid_text(pid), vm: s.vm)
        answer(served(%{hold(s, id, pid) | quiet: id}), id, true)

      _none_or_ended ->
        {:reply, {:refused, {:no_lander, id}}, s}
    end
  end

  defp handle_request({:cancel, id}, _from, s) do
    case Landers.get(s.db, id) do
      %{state: state} = row when state in ["queued", "granted"] ->
        {:reply, {:ok, :canceled}, served(finish(s, row, :canceled))}

      _none_or_ended ->
        {:reply, {:refused, {:no_lander, id}}, s}
    end
  end

  defp handle_request({:release, lease, outcome}, _from, s) do
    with true <- outcome in [:landed, :red, :bisected],
         %{} = row <- Landers.leased(s.db, lease) do
      {:reply, {:ok, :released}, served(finish(s, row, outcome))}
    else
      false -> {:reply, {:refused, {:bad, :outcome}}, s}
      nil -> {:reply, {:refused, {:no_lease, lease}}, s}
    end
  end

  defp handle_request(:leases, _from, s),
    do: {:reply, Table.all(s.db), s}

  defp handle_request({:lease, id}, _from, s) do
    case Table.get(s.db, id) do
      nil -> {:reply, {:refused, {:no_lease, id}}, s}
      row -> {:reply, {:ok, row}, s}
    end
  end

  # Pool.tla's Refuse with `why` away: the mark is read by the next grant (`place/5`).
  defp handle_request({:away, id}, _from, s) do
    case Table.get(s.db, id) do
      nil ->
        {:reply, {:refused, {:no_lease, id}}, s}

      %{host: host} when is_binary(host) and host != "" ->
        {:reply, {:ok, host}, %{s | away: Map.put(s.away, host, now(s))}}

      _ ->
        {:reply, {:refused, {:not_pool, id}}, s}
    end
  end

  # Pool.tla's Refuse with `why` pair.
  defp handle_request({:bar, id}, _from, s) do
    case Table.get(s.db, id) do
      nil ->
        {:reply, {:refused, {:no_lease, id}}, s}

      %{host: host} when host in [nil, ""] ->
        {:reply, {:refused, {:not_pool, id}}, s}

      %{run: run} when run in [nil, ""] ->
        {:reply, {:refused, {:no_run, id}}, s}

      %{host: host, run: run} ->
        {:reply, {:ok, host}, %{s | refusals: Map.put(s.refusals, {host, run}, now(s))}}
    end
  end

  # Pool.tla's Hold: the row, and with `end` each lease's mark, in one transaction that the
  # grant's own transaction is ordered with.
  # F-624: any host it leases for; only a remote pool host's leases are read for the end mark.
  defp handle_request({:hold, host, why, {end_work, own}, by}, _from, s) do
    act = "hold of host #{host} (#{inspect(why)})"

    cond do
      not leases_for?(s, host) ->
        log_unchanged(act, by, "no such host")
        {:reply, {:refused, {:unknown_host, host}}, s}

      end_work and host not in pool_hosts(s) ->
        log_unchanged(act, by, "the work of this host cannot be asked to end")
        {:reply, {:refused, {:no_end, host}}, s}

      own == true and host != s.host ->
        log_unchanged(act, by, "only this Scheduler's own host has own leases")
        {:reply, {:refused, {:no_own, host}}, s}

      true ->
        case Table.hold(s.db, host, why, now(s), {end_work, own}, by) do
          {:held, ids} ->
            what = if end_work, do: "held, and its work is asked to end", else: "held"
            log_act(act, by, what <> own_said(own))
            Enum.each(ids, &announce(s, &1))
            drained(s, host)
            paused(s, host)
            # F-904: a request that waited for this host waits for it no more.
            {:reply, {:ok, :held}, served(s)}

          # F-1052: the requests that wait are weighed by the new option at once.
          {:changed, before} ->
            log_act(act, by, "held#{own_said(own)}; before, #{held_since(before)}")
            paused(s, host)
            {:reply, {:ok, :changed}, served(s)}

          :already_held ->
            row = Enum.find(Table.held_hosts(s.db), &(&1.host == host))
            log_unchanged(act, by, "already #{held_since(row)}")
            {:reply, {:ok, :already_held}, s}
        end
    end
  end

  # Pool.tla's Release and HostQuiet.tla's: the queue is served at once, as a request may wait for
  # the host. A host no config names any more is released too, so an old hold can be taken away.
  defp handle_request({:release_host, host, by}, _from, s) do
    t = now(s)
    windows = windows_now(s, t)
    lifted? = is_map_key(lifts(s), host)
    act = "release of host #{host}"

    case {Table.release_hold(s.db, host, windows[host], t), windows} do
      {:not_held, %{^host => nil}} ->
        log_unchanged(act, by, "not held, and its quiet window never ends")
        {:reply, {:refused, {:endless, host}}, s}

      {:not_held, windows} when not is_map_key(windows, host) ->
        log_unchanged(act, by, "neither held nor in a quiet window")
        {:reply, {:ok, :not_held}, s}

      {held, windows} ->
        paused(s, host)

        {answer, window} =
          case windows do
            %{^host => nil} ->
              {{:quiet, nil}, ["its quiet window never ends, so no work goes there"]}

            %{^host => until} ->
              {{:lifted, until}, ["its quiet window is lifted until #{utc(until)}"]}

            _no_window ->
              {:released, []}
          end

        case held do
          {:released, hold} ->
            log_act(act, by, Enum.join(["was #{held_since(hold)}" | window], "; "))

          :not_held when lifted? ->
            log_unchanged(act, by, Enum.join(["not held" | window], "; "))

          :not_held ->
            log_act(act, by, Enum.join(["was not held" | window], "; "))
        end

        {:reply, {:ok, answer}, served(s)}
    end
  end

  # HostQuiet.tla's Resume. The queue is served: a request that waited may have no member left.
  defp handle_request({:resume_quiet, host, by}, _from, s) do
    t = now(s)
    act = "resume of the quiet window of host #{host}"

    case {windows_now(s, t), lifts(s)} do
      {%{^host => until}, %{^host => _}} ->
        Table.unlift(s.db, host, t)
        paused(s, host)
        again = "the quiet window of host #{host} applies again,"
        log_act(again, by, if(until, do: "until #{utc(until)}", else: "with no end"))
        {:reply, {:ok, {:quiet, until}}, served(s)}

      _not_lifted ->
        known? = leases_for?(s, host)

        log_unchanged(
          act,
          by,
          if(known?, do: "its window is not lifted", else: "no such host")
        )

        {:reply, {:refused, if(known?, do: :not_lifted, else: {:unknown_host, host})}, s}
    end
  end

  defp handle_request({:open, host, ms}, _from, s) do
    t = now(s)

    answer =
      case {leases_for?(s, host), holds(s)} do
        {false, _holds} ->
          {:refused, {:unknown_host, host}}

        {true, %{^host => why}} ->
          {:refused, {:held, why}}

        _not_held ->
          with({:quiet, _} = quiet <- quiet_during(s, host, t, t + ms), do: {:refused, quiet})
      end

    {:reply, answer || :ok, s}
  end

  defp handle_request(:held_hosts, _from, s) do
    t = now(s)
    rows = Enum.map(Table.held_hosts(s.db), &Map.merge(&1, drain_of(s, &1.host)))
    held = Enum.map(rows, & &1.host)
    lifts = Map.new(Table.lifts(s.db, t), &{&1.host, &1})

    quiet =
      for {host, until} <- windows_now(s, t), host not in held do
        row = %{host: host, end_work: false, own: false, state: nil, open: nil}

        case lifts do
          %{^host => l} -> Map.merge(row, %{why: :lifted, since: l.at, until: l.until})
          _not_lifted -> Map.merge(row, %{why: :quiet, since: nil, until: until})
        end
      end

    {:reply, {:ok, rows ++ quiet}, s}
  end

  defp handle_request(:pressure, _from, s) do
    source = with {:level, _} <- s.source, do: s.source_name
    reply = %{level: s.pressure.level, reading: s.pressure.reading, source: source}

    # Another host's pressure is not sampled (F-292): its entry says so, never a level read.
    other = %{
      level: :ok,
      reading: nil,
      source: :none,
      at: nil,
      unread: :not_sampled,
      shares: nil,
      aged: nil,
      free: nil
    }

    hosts = Map.new(s.hosts, &{&1, other})

    {:reply,
     Map.merge(reply, %{
       at: s.sampled_at,
       unread: s.unread,
       shares: s.pressure.shares,
       aged: %{level: s.pressure.rest.level, reading: s.pressure.rest.reading},
       free: s.pressure.free,
       hosts: hosts
     }), s}
  end

  defp handle_request(:waiting, _from, s) do
    waiting =
      for e <- s.entries,
          {r, _} <- e.req.units,
          reduce: for({k, _} <- s.capacity, is_binary(k), into: %{}, do: {k, 0}) do
        acc -> Map.update(acc, r, 1, &(&1 + 1))
      end

    {:reply, waiting, s}
  end

  # F-729: the view weighs the queue as one pass does (`weigh/1`) and asks `Queue.why_not/6`
  # with the grant's own gates, so its reasons are the ones the grant decides by.
  defp handle_request({:view, {f, limit}}, _from, s) do
    beats = beats(s) |> listed()
    hold_rows = Map.new(Table.held_hosts(s.db), &{&1.host, &1})
    r = reading(s, %{beats: beats, hold_rows: Map.values(hold_rows), lifts: lifts(s)})
    w = shown(s, r)
    {w, %{held: held, t: t} = p} = lend(w, weigh(w))
    rows = r.leases
    quiet = quiet_now(w, t)
    lifted = Map.take(r.lifts, Map.keys(windows_now(s, t)))
    out = %{held: r.holds, holds: hold_rows, quiet: quiet, lifted: lifted}

    leases = for row <- rows, line = lease_line(s, row, t), shown?(line, f), do: line

    queue =
      for e <- Enum.sort_by(s.entries, &{Queue.rank(&1.req.class), &1.asked_at, &1.seq}),
          line = wait_line(s, e, t, held_by(w, e, p)),
          shown?(line, f),
          do: line

    hosts =
      for line <-
            local_lines(s, held, out, p.landing) ++ pool_lines(s, beats, rows, out, t),
          f[:host] in [nil, line.host],
          do: line

    {:reply,
     {:ok,
      %{
        at: t,
        hosts: hosts,
        leases: Enum.take(leases, limit),
        waiting: Enum.take(queue, limit),
        left: %{leases: max(length(leases) - limit, 0), waiting: max(length(queue) - limit, 0)}
      }}, s}
  end

  defp handle_request({:said, id}, _from, s), do: {:reply, {:ok, s.said[id]}, s}

  defp handle_request({:open_runs, module}, _from, s) do
    queued = for %{req: req} <- s.entries, do: {req.id, req.module, req.holder, :queued}

    held =
      for row <- Table.unreleased(s.db),
          row.lost_at == nil or Pool.own?(row),
          do: {row.request_id, row.module, row.holder, :held}

    open =
      for {id, of, {kind, key}, state} <- queued ++ held,
          kind in ["run", "job", "host_run"] and module in [nil, of],
          do: %{id: id, module: of, state: state, caller: if(kind == "run", do: key)}

    ended = if module, do: Table.run_ended(s.db, module)
    {:reply, {:ok, %{open: open, ended: ended}}, s}
  end

  @impl true
  # F-299: on a busy host cues come faster than a check ends, each asking every lease's owner.
  # One check asks each owner afresh, and a cue is sent after the write it tells of, so it
  # answers every cue queued before it. Only the cues are taken: requests keep their order.
  def handle_cast(:check, s) do
    Queued.take({:"$gen_cast", :check})
    {:noreply, __MODULE__ |> Skip.tick(s, &check/1) |> checked()}
  end

  @impl true
  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, s.interval)
    s = Skip.tick(__MODULE__, s, &check/1)
    # An owed deadline or DOWN goes again, unless this tick met the busy store (F-810).
    {:noreply, if(Skip.count(s).streak == 0, do: Skip.repay(s), else: s)}
  end

  def handle_info(:pressure, s) do
    Process.send_after(self(), :pressure, s.every)
    before = s.pressure.level
    gates = Pressure.gates(s.pressure)

    s =
      case sample(s) do
        {:ok, sample} ->
          t = now(s)
          %{s | pressure: Pressure.step(s.pressure, sample, t), sampled_at: t, unread: nil}

        {:unknown, reason} ->
          %{s | unread: reason}

        other ->
          %{s | unread: other}
      end

    s = read_free(s)
    if s.pressure.level != before, do: cue_level(s)

    # A heavy run's own level or free memory may change while the level stays (F-648).
    if Pressure.gates(s.pressure) != gates,
      do: {:noreply, Skip.tick(__MODULE__, s, &serve/1)},
      else: {:noreply, s}
  end

  # A deadline and a DOWN come once, so a busy store keeps them owed (F-810, `Skip.owe/4`) and
  # `:tick` sends them again. The refused row's insert is their first write and its tell comes
  # after it, so a run that met the busy store changed nothing; a second run after one that
  # ran finds no entry and does nothing. The serve after them is a tick of its own.
  def handle_info({:deadline, seq} = deadline, s) do
    case Enum.find(s.entries, &(&1.seq == seq)) do
      nil -> {:noreply, repaid(s, deadline)}
      e -> {:noreply, s |> owing(deadline, &expire(&1, e)) |> served(deadline)}
    end
  end

  # The caller died while it waited: its request is refused, so a row says so, and its place
  # in the queue frees; under a place key its place is kept (F-607).
  def handle_info({:DOWN, ref, :process, _, _} = down, s) do
    case {Enum.find(s.entries, &(&1.ref == ref)), Enum.find(s.landers, &(elem(&1, 1).ref == ref))} do
      {nil, nil} -> {:noreply, repaid(s, down)}
      {nil, {id, _}} -> {:noreply, holder_died(s, id)}
      {e, _} -> {:noreply, s |> owing(down, &died(&1, e)) |> served(down)}
    end
  end

  # F-668: a lander row's hold or grace may have run out (`due/1`).
  def handle_info(:serve, s), do: {:noreply, served(%{s | serve_timer: nil})}

  # F-941, `PassSkip.tla`'s Edge: a time at which an answer changes though no fact does.
  def handle_info(:edge, s), do: {:noreply, served(%{s | edge_timer: nil})}

  def handle_info(:landers, s), do: {:noreply, Skip.tick(__MODULE__, s, &due_served/1)}

  # `Schedule.tla`'s Receive (F-306): a call read once its caller stopped waiting, its bound
  # passed while the call sat in the mailbox or its process died, was already answered
  # `unknown` or by nothing. Granting it would hold a seat nobody uses until the next check,
  # so it is refused here and writes no row: no one reads this reply, and a row would say a
  # refusal that no caller was told. The bound is on this VM's monotonic clock, which the
  # caller read too; a caller on another node has its own, so its bound is not read here.
  defp caller_gone?(pid, by) when node(pid) == node(),
    do: mono() >= by or not Process.alive?(pid)

  defp caller_gone?(_pid, _by), do: false

  # `RemoteRun.tla`'s `WaitFromRead` (F-874): the part of its wait a request spent unread. A
  # caller on another node has its own clock, so its wait runs from the read.
  defp unread(pid, asked) when node(pid) == node(), do: max(mono() - asked, 0)
  defp unread(_pid, _asked), do: 0

  defp gone(req) do
    meta = %{class: req.class, module: req.module, account: req.account, reason: :caller_gone}
    :telemetry.execute([:coding_agent_framework, :scheduler, :refusal], %{count: 1}, meta)
    {:refused, :caller_gone}
  end

  # Receive: the lease this id already has; else a refusal decided now; else queued, and the
  # queue served, so a request that fits now is granted in the same step.
  defp receive_request(s, req, pid) do
    queued = Enum.find(s.entries, &(&1.req.id == req.id))
    req = took(s, req)
    # F-765: read once, so the bound and the take see the same place.
    row = kept_place(s, req)

    cond do
      lease = Table.lease(s.db, req.id) ->
        {:reply, {:ok, lease}, s}

      queued ->
        Process.demonitor(queued.ref, [:flush])
        e = %{queued | pid: pid, ref: Process.monitor(pid)}
        s = %{s | entries: Enum.map(s.entries, &if(&1.seq == e.seq, do: e, else: &1))}
        {:reply, {:queued, queued(s, e)}, s}

      # F-452, `Schedule.tla`'s Accepts: after its lease is looked up, before anything else.
      not taken?(req) ->
        refused(s, req, :place_unknown, nil)
        {:reply, {:refused, {:place_unknown, nil}}, s}

      refusal = refusal(s, req, row) ->
        {reason, retry_at} = refusal
        refused(s, req, reason, retry_at)
        {:reply, {:refused, refusal}, s}

      # F-874: its wait passed before this read, though its caller waits on.
      match?({left, _why} when left <= 0, wait(s, req)) ->
        {_left, why} = wait(s, req)
        why = own_held(s, req) || why
        at = now(s)
        refused(s, req, why, at)
        {:reply, {:refused, {why, at}}, s}

      # F-635, `Pool.tla`'s Ask: before a kept place is taken, so a refusal takes none.
      why = unplaced(s, req) ->
        refused(s, req, why, nil)
        {:reply, {:refused, why}, s}

      true ->
        asked = req.asked_at
        {req, s} = take_place(s, req, row)
        seq = s.seq + 1
        {wait, why} = wait(s, req)
        Process.send_after(self(), {:deadline, seq}, wait)
        # No requester yet: a grant in this step is this reply, not a message as well.
        e = %{seq: seq, req: req, asked_at: req.asked_at, due: mono() + wait, why: why}
        e = Map.put(e, :since, since(s, req, asked))
        e = Map.put(e, :deadline, now(s) + wait)
        e = Map.merge(e, %{pid: nil, ref: nil})
        s = serve(%{s | seq: seq, entries: s.entries ++ [e]})

        case Table.lease(s.db, req.id) do
          nil when req.now ->
            s = drop(s, e)

            whys = whys(shown(s, reading(s, %{}, [req])), req)
            reasons = for {name, why} <- whys, do: {name, why || :others_first}

            refused(s, req, {:no_member, reasons}, nil)
            {:reply, {:refused, {:no_member, reasons}}, s}

          nil ->
            # The entry as the serve left it: it may keep when it was first held back (F-904).
            e = Enum.find(s.entries, &(&1.seq == seq))
            e = %{e | pid: pid, ref: Process.monitor(pid)}
            s = %{s | entries: Enum.map(s.entries, &if(&1.seq == seq, do: e, else: &1))}
            {:reply, {:queued, queued(s, e)}, s}

          lease ->
            {:reply, {:ok, lease}, s}
        end
    end
  end

  # F-668, `Lander.tla`'s Ask, Reask and ReaskBusy: one durable row per lander id. An ask again
  # while queued keeps the first ask's time and stores the members sent, and the caller holds
  # the row; while granted it is refused, so one batch is one lease. An ended id asks anew.
  defp lander_ask(s, %{lander: id} = req, pid) do
    case Landers.get(s.db, id) do
      %{state: "granted", lease: lease} ->
        {:reply, {:refused, {:lander_busy, lease}}, s}

      %{state: "queued"} ->
        Landers.set(s.db, id, members: req.members, holder: Landers.pid_text(pid), vm: s.vm)
        answer(served(%{hold(s, id, pid) | quiet: id}), id, false)

      _none_or_ended ->
        case first_ask(s, req) do
          nil ->
            {:reply, {:refused, {:no_lander, req.from}}, s}

          at ->
            row = %{
              id: id,
              ins: Landers.next_ins(s.db),
              state: "queued",
              asked_at: at,
              front: false,
              lease: nil,
              grants: 0,
              granted_at: nil,
              hold_ms: req.hold_ms,
              members: req.members,
              outcome: nil,
              from_id: req.from,
              holder: Landers.pid_text(pid),
              vm: s.vm,
              request: req
            }

            Landers.put(s.db, row)
            s = hold(s, id, pid) |> enqueue(Landers.get(s.db, id))
            answer(served(%{s | quiet: id}), id, false)
        end
    end
  end

  # `Lander.tla`'s Ask: a bisect child takes its parent's first ask's time, its parent's row
  # live or ended (F-668's new-4); a `from` with no row is no time.
  defp first_ask(_s, %{from: nil, asked_at: at}), do: at

  defp first_ask(s, %{from: from}) do
    with %{asked_at: at} <- Landers.get(s.db, from), do: at
  end

  # The answer to a lander's own call: its grant, made in this call, is this reply alone.
  defp answer(s, id, attach) do
    s = %{s | quiet: nil}
    row = Landers.get(s.db, id)

    case row.state do
      "granted" ->
        {:reply, {:ok, {:granted, grant_info(s, row)}}, s}

      "queued" ->
        e = Enum.find(s.entries, &(&1[:lander] == id))
        queued = %{place: position(s, e), row: row}

        {:reply,
         {:ok, {:queued, if(attach, do: Map.put(queued, :members, row.members), else: queued)}},
         s}
    end
  end

  defp grant_info(s, row) do
    lease = Table.get(s.db, row.lease)

    %{
      lease: row.lease,
      host: lease.host || row.request.host,
      granted_at: lease.decided_at,
      hold_until: row.granted_at + row.hold_ms
    }
  end

  # `Lander.tla`'s Restart: the rows stay, and each holder is read from its process again
  # (`Landers.holder/2`, F-668's new-2), never from a monitor this process no longer has.
  defp reload(row, s) do
    s = hold(s, row.id, Landers.holder(row, s.vm))

    case row.state do
      "queued" -> enqueue(s, row)
      "granted" -> lander_granted(%{s | reclaim: MapSet.delete(s.reclaim, row.lease)}, row, false)
    end
  end

  # A queued row's entry: ordered by its place 1, its first ask and its insert order
  # (`Queue`), with no deadline, no requester to tell and no monitor of its own.
  defp enqueue(s, row) do
    seq = s.seq + 1
    req = estimated(Map.put(row.request, :id, Landers.request_id(row)), s)
    req = Map.put(req, :asked_at, row.asked_at)
    e = %{seq: seq, req: req, asked_at: row.asked_at, lander: row.id, front: row.front}
    e = Map.merge(e, %{ins: row.ins, pid: nil, ref: nil, due: nil, deadline: nil, why: nil})
    %{s | seq: seq, entries: s.entries ++ [e]}
  end

  # The row's holder in memory: its pid and monitor while it lives, and since when a granted
  # row's holder was read dead (`Lander.tla`'s `gone`, the grace's clock, gone at a restart).
  defp hold(s, id, pid) do
    old = Map.get(s.landers, id, %{ref: nil, gone: nil})
    if old.ref, do: Process.demonitor(old.ref, [:flush])

    h =
      if pid != nil and not gone?(pid),
        do: %{pid: pid, ref: Process.monitor(pid), gone: nil},
        else: %{pid: nil, ref: nil, gone: old.gone}

    %{s | landers: Map.put(s.landers, id, h)}
  end

  defp holder?(s, id),
    do: match?(%{pid: pid} when pid != nil, s.landers[id]) and not gone?(s.landers[id].pid)

  # `Lander.tla`'s Waits: a lander row is granted only while its holder lives (F-668's new-1),
  # and not in a stop's drain.
  defp waits?(s, %{lander: id}), do: not s.draining and holder?(s, id)
  defp waits?(_s, _e), do: true

  # The holder's process ended. A queued row keeps its place; a granted one starts its grace.
  defp holder_died(s, id) do
    s = %{s | landers: Map.update!(s.landers, id, &%{&1 | pid: nil, ref: nil})}
    if Enum.any?(s.entries, &(&1[:lander] == id)), do: s, else: grace(s, id)
  end

  defp grace(s, id) do
    case s.landers[id] do
      %{pid: nil, gone: nil} = h ->
        Process.send_after(self(), :landers, s.hold_grace)
        %{s | landers: Map.put(s.landers, id, %{h | gone: now(s)})}

      _live_or_counting ->
        s
    end
  end

  # A granted row: its holder told, unless this is its own call's reply or a restart's reload,
  # and its hold's timer.
  defp lander_granted(s, row, tell) do
    h = s.landers[row.id]
    if tell and h.pid, do: send(h.pid, {:lander, row.id, {:granted, grant_info(s, row)}})
    Process.send_after(self(), :landers, max(row.granted_at + row.hold_ms - now(s), 0))
    if h.pid, do: s, else: grace(s, row.id)
  end

  # `Lander.tla`'s Expire and Return, read from the rows at each check and each timer: a lease
  # held `hold_ms` from its first grant (F-668's new-5) is released `hold_expired`, its holder
  # told; a granted row whose holder was dead for the grace goes back to place 1.
  #
  # Each row is a step (F-810): its one transaction, then its tells and its memory. A busy store
  # stops the pass there, and the rows before it stay as they were written and told.
  defp due(s, landers) do
    t = now(s)
    granted = for %{state: "granted"} = row <- landers, do: row

    steps(s, granted, fn row, s ->
      gone = s.landers[row.id].gone

      cond do
        t >= row.granted_at + row.hold_ms -> finish(s, row, :hold_expired)
        gone != nil and t - gone >= s.hold_grace and not holder?(s, row.id) -> back(s, row)
        true -> s
      end
    end)
  end

  defp back(s, row) do
    released =
      lander_step(s, fn ->
        released = Table.release(s.db, row.lease, "hold_grace", now(s))
        Landers.set(s.db, row.id, state: "queued", lease: nil, front: true)
        released
      end)

    if released == :released, do: announce(s, row.lease)
    s = %{s | landers: Map.update!(s.landers, row.id, &%{&1 | gone: nil})}
    enqueue(s, %{row | state: "queued", lease: nil, front: true})
  end

  # One of `Lander.tla`'s steps is one transaction, as `Table.grant/6` writes a lease and its
  # lander row (F-671): a lease released with its row still `granted` would free the slot for a
  # second lander before the first was told (F-810). A busy store refuses its `BEGIN
  # IMMEDIATE`, before any write; once it began, the transaction holds the write lock.
  defp lander_step(s, write), do: Store.transaction(s.db, write)

  # `Lander.tla`'s Cancel, Release and Expire: the row ends with its outcome, kept for show, and
  # its lease, when it holds one, is released under the outcome's name.
  defp finish(s, row, outcome) do
    released =
      lander_step(s, fn ->
        released =
          row.lease && Table.release(s.db, row.lease, Atom.to_string(outcome), now(s))

        Landers.set(s.db, row.id, state: "ended", lease: nil, outcome: outcome)
        released
      end)

    if released == :released, do: announce(s, row.lease)
    {h, landers} = Map.pop(s.landers, row.id)
    if h.ref, do: Process.demonitor(h.ref, [:flush])

    if outcome == :hold_expired and h.pid != nil and not gone?(h.pid),
      do: send(h.pid, {:lander, row.id, {:released, :hold_expired}})

    s = %{s | landers: landers}

    case Enum.find(s.entries, &(&1[:lander] == row.id)) do
      nil -> s
      e -> drop(s, e)
    end
  end

  # The deadline is the class's, or the caller's own wait when that ends first; both run from
  # the ask, so what a request spent unread is gone (F-874).
  defp wait(s, req) do
    class_wait = by_class(s.max_wait, req.class)

    if is_integer(req.wait) and req.wait < class_wait,
      do: {req.wait - req.unread, :caller_gone},
      else: {class_wait - req.unread, :deadline}
  end

  # A queued answer says why it waits when a hold or pressure bars its class, and a pool request why each
  # member does not take it (F-635), so a caller can show it.
  defp queued(s, e) do
    w = shown(s, reading(s))
    barred = own_held(w, e.req) || veto(w, e, landing?(w, w.read.leases))
    taken = if Map.get(e.req, :kept, 0) > 0, do: %{at: e.asked_at, kept: e.req.kept}
    members = if e.req.host == :pool, do: pool_whys(w, e)
    %{id: e.req.id, position: position(s, e), barred: barred, taken: taken, members: members}
  end

  defp pool_whys(w, e) do
    {whys, _wait} = weighed(w, e, read(w), now(w))
    whys
  end

  # F-412, `Schedule.tla`'s `Place`: a request asked again after a stop carries its first
  # ask's time, so it keeps its place among its module's requests and its age; never later
  # than now.
  defp asked_at(%{first: first}, s) when is_integer(first), do: min(first, now(s))
  defp asked_at(_req, s), do: now(s)

  # F-451, `Schedule.tla`'s Ask in shape "Place": a new request under a place key its unit's
  # ended wait kept (its module and class, SameUnit, F-607), within the grace, takes that
  # wait's first ask time and its count, one more, and the place goes, so one ended wait's
  # place is kept once (`PlaceOnce`). Its deadline still runs from this ask: the caller chose
  # to wait again. The place is the ended wait's row (F-607), so a restart keeps it
  # (RestartKeepsPlace), and the row's compare-and-set takes it once.
  # F-452, `Schedule.tla`'s Reask and Ordered: the take is written in the ended wait's row
  # (`taken_by`), so a restart keeps it, and a request whose id took a place is ordered by that
  # row, whether or not it carried `taken`. A request that took none takes a place only when
  # its time is earlier than the request's own (TakenIsRow): a request asked again whose first
  # ask came before the place's would else be ordered by a time that is not its row's.
  defp take_place(s, %{took: %{at: at, kept: kept}} = req, _row),
    do: {Map.merge(req, %{asked_at: at, kept: kept}), s}

  defp take_place(s, %{place: key} = req, row) when is_binary(key) do
    req = Map.put(req, :kept, 0)

    case row do
      %{id: id, asked_at: first, kept: kept} ->
        # A row's place is taken once: one taken already is no place.
        case Table.take(s.db, id, req.id) do
          :taken ->
            announce(s, id)
            {%{req | asked_at: first, kept: (kept || 0) + 1}, s}

          :already ->
            {req, s}
        end

      nil ->
        {req, s}
    end
  end

  defp take_place(s, req, _row), do: {req, s}

  # F-765: the kept place `take_place/3` takes for a request that took none under its id: its
  # unit's latest row under the key, kept within the grace, first asked before this request,
  # and not taken. Nil when there is none. The bound reads this same row (`refusal/3`).
  defp kept_place(_s, %{took: %{}}), do: nil

  defp kept_place(s, %{place: key} = req) when is_binary(key) do
    since = now(s) - s.place_grace

    case Table.place(s.db, req.module, req.class, key) do
      %{taken_by: nil, decided_at: at, asked_at: first} = row
      when at > since and first < req.asked_at ->
        row

      _taken_past_later_or_none ->
        nil
    end
  end

  defp kept_place(_s, _req), do: nil

  # F-452: the place a request under a place key took, as its id's row says: that row's time
  # and count plus one, or nil. Read once per request, the row is what it is ordered by.
  defp took(s, %{place: key} = req) when is_binary(key) do
    took =
      case Table.taken(s.db, req.id) do
        nil -> nil
        row -> %{at: row.asked_at, kept: (row.kept || 0) + 1}
      end

    Map.put(req, :took, took)
  end

  defp took(_s, req), do: req

  # `Schedule.tla`'s Accepts: a carried `taken` must be the row's place, so a forged or stale
  # time, or a place another id took, is refused by name. Carrying none is accepted: the row
  # orders the request (`take_place/3`). Only a request under a place key carries one.
  defp taken?(req), do: req[:taken] == nil or req[:taken] == req[:took]

  # F-451, `Schedule.tla`'s Expire: a request under a place key whose wait ended, at its own
  # wait, its class's or its caller's death (F-607), keeps its first ask's time under the key
  # for the grace, while its count is under `place_keeps` (`KeepsBounded`), and its requester
  # is told until when. The place is its refused row, which names the key (F-607).
  defp keep_place(s, e, reason) do
    t = now(s)
    refused(s, e.req, reason, t, e.req.place)
    tell(e, {:refused, {reason, t, %{place: e.req.place, until: t + s.place_grace}}})
    drop(s, e)
  end

  # A caller that died while queued (F-607, `Schedule.tla`'s Expire on `gone`): a builder
  # stopped it to merge its trunk, and asks again under the same key.
  defp died(s, e) do
    if keeps?(s, e),
      do: keep_place(s, e, :caller_gone),
      else: refuse_queued(s, e, :caller_gone, now(s))
  end

  # Pressure refuses nothing here: a request it bars queues and keeps its place (F-276).
  defp refusal(s, req, row) do
    waiting = Enum.count(s.entries, &(&1.req.class == req.class))

    cond do
      # A stop drains (F-340): nothing queues or is granted anew.
      s.draining ->
        {:stopping, nil}

      spent = spent(s, req) ->
        {:allowance, spent}

      waiting >= by_class(s.bound, req.class) and not holds_place?(s, req, row) ->
        {:queue_full, now(s)}

      true ->
        nil
    end
  end

  # F-765, `Schedule.tla`'s KeptPasses: a full queue does not refuse a request that waited
  # already. A wait that ends frees its spot, another request may fill it, and the ask again
  # must not lose its kept place for that. So the place this ask takes passes the bound, and
  # so does the place its id took, for that id's current ask alone (PastBoundKept): a stop's
  # `stopping` leaves it current, and any other refusal of the id ends it. Each place key adds
  # one entry at most, so the queue holds `queue_bound` plus its waiting keys (QueueBounded).
  defp holds_place?(s, %{took: %{}} = req, _row), do: not Table.ended?(s.db, req.id)
  defp holds_place?(_s, _req, row), do: row != nil

  # A queued request at its deadline: the caller's is `caller_gone`; the class's names the
  # pressure that bars it then, so the caller can say why it waited, or else `deadline`.
  # A request under a place key whose wait ends, its caller's or its class's, keeps its place
  # (F-451, F-452) while its count is under `place_keeps`. One a hold keeps waiting names the hold,
  # whichever wait ended (F-1052).
  defp expire(s, e) do
    case own_held(s, e.req) do
      nil -> expired(s, e)
      held -> if keeps?(s, e), do: keep_place(s, e, held), else: refuse_queued(s, e, held, now(s))
    end
  end

  defp expired(s, %{why: :caller_gone} = e) do
    if keeps?(s, e),
      do: keep_place(s, e, :caller_gone),
      else: refuse_queued(s, e, :caller_gone, now(s))
  end

  defp expired(s, e) do
    cond do
      veto = veto(s, e, landing?(s, Table.unreleased(s.db))) ->
        refuse_queued(s, e, veto, now(s) + window(s))

      keeps?(s, e) ->
        keep_place(s, e, :deadline)

      true ->
        refuse_queued(s, e, :deadline, now(s))
    end
  end

  defp keeps?(s, e), do: is_binary(e.req[:place]) and Map.get(e.req, :kept, 0) < s.place_keeps

  # Grants while the queue's next request fits; first refuses a queued request whose account
  # has no room left, whose deadline has passed, or whose caller has died, though its timer or
  # monitor has not been read yet: none of them is ever granted.
  # Each grant and refusal is a step whose write comes before its tell (F-469): a busy store
  # stops the serve there and keeps every step before it, so a told entry is never queued again.
  defp serve(s), do: pass(s, reading(s))

  # One pass, by one reading `r` for every request (F-941): a refusal changes only the entries,
  # and a grant reads again. No mark stands until the pass has decided (`settle/3`).
  defp pass(s, r) do
    with {:ok, s} <- steps(%{s | mark: nil}, s.entries, &expire_spent(&1, &2, r.rooms)),
         {:ok, s} <- steps(s, s.entries, &expire_gone/2),
         {:ok, s} <- no_members(s, r) do
      serve_next(reestimate(s, r), r)
    else
      {:busy, s} -> s
    end
  end

  defp serve_next(s, r) do
    w = seat(s, r)
    p = weigh(w)

    # A loan only when nothing is granted without one (F-1101).
    {w, %{held: held, t: t} = p, next} =
      with :none <- next(w, p) do
        {w, p} = lend(w, p)
        {w, p, if(w.lend, do: next(w, p), else: :none)}
      else
        grant -> {w, p, grant}
      end

    case next do
      :none ->
        settle(s, w, p)

      {:grant, e, reserved} ->
        # `Schedule.tla`'s Insert reads InReserve before the grant: with the leases held now. The
        # lease row keeps the mark (`in_reserve`, F-672), so the streak skips it, live and when
        # read from the rows at a start.
        e =
          if Reserve.kept?(e.req, held, s.capacity),
            do: %{e | req: Map.put(e.req, :in_reserve, true)},
            else: e

        case Skip.write(__MODULE__, s, fn -> grant(s, w, e, reserved, t) end) do
          {:ok, {:ok, lease}} -> serve(granted(s, e, lease))
          # The transaction read something else than this pass: no mark.
          {:ok, {:full, _}} -> %{settle(s, w, p) | mark: nil}
          {:busy, s} -> s
        end
    end
  end

  defp next(w, %{held: held, t: t, turn: turn, waiting: waiting, why: why}),
    do: Queue.next(waiting, w.rot, held, w.capacity, why, t, w.age, turn)

  # F-1101, `Schedule.tla`'s MayLend: the seat with the kept units open for loans, weighed again,
  # or both as they are when nothing may be lent.
  defp lend(%{landing_reserve: %{lend: _}} = w, p) do
    if served_waits(w) do
      {w, p}
    else
      w = %{w | lend: true, entries: Enum.map(w.entries, &loaned(&1, w, p))}
      {w, weigh(w)}
    end
  end

  defp lend(w, p), do: {w, p}

  # A heavy request of this host that fits no ordinary unit, checked as a loan. A pool request is
  # by `on_member/3`.
  defp loaned(%{req: %{host: host, lendable: true} = req} = e, %{host: host} = w, p) do
    with {:full, _} <- Queue.why_not(e, p.waiting, p.held, w.capacity, p.why, p.turn),
         %{} = loan <- Reserve.loan(req, w.landing_reserve),
         do: %{e | req: Map.merge(req, %{check: loan, lent: true})},
         else: (_ -> e)
  end

  defp loaned(e, _w, _p), do: e

  # The id of a request the kept units serve that waits for one here, or nil (F-1101, ServedWaits):
  # a pool request does where the workstation may take it.
  defp served_waits(%{landing_reserve: %{resource: r} = keep} = w) do
    member = if w.pool && w.pool.workstation, do: w.pool.workstation.units, else: %{}

    Enum.find_value(w.entries, fn %{req: req} = e ->
      takes? = is_map_key(req.units, r) or (req.host == :pool and is_map_key(member, r))
      if req.class in Reserve.served(keep) and takes? and waits?(w, e), do: req.id
    end)
  end

  # F-1101: why request `req`, which its units `check` keep out, is refused a kept unit, or nil when
  # the loans have no part in it.
  defp kept_why(%{landing_reserve: %{lend: _} = keep} = w, req, check, leases, held, reserved) do
    loan = Reserve.loan(%{class: req.class, check: check}, keep)
    lent = for %{lent: true} = l <- leases, do: l.id

    cond do
      loan != nil and Queue.fits?(loan, held, %{}, w.capacity) ->
        id = served_waits(w)
        if req[:lendable], do: id && {:waits, id}, else: :long

      req.class in Reserve.served(keep) and lent != [] ->
        left = Table.units(Enum.reject(leases, &(&1.id in lent)), w.capacity, kept_for(w))
        if Queue.fits?(check, left, reserved, w.capacity), do: {:lent, lent}

      true ->
        nil
    end
  end

  defp kept_why(_w, _req, _check, _leases, _held, _reserved), do: nil

  # Every fact of others and every row a pass decides by, each read once for all the requests
  # that wait (F-941), beside those being `asked` now. `known` holds what the caller read
  # already. `whole` is false when no mark may be kept from it: a read got no answer, or a lease
  # outlasts its estimate, whose time so far is an estimate that grows (`Short.estimate/3`).
  defp reading(s, known \\ %{}, asked \\ []) do
    t = now(s)
    reqs = asked ++ Enum.map(s.entries, & &1.req)
    pool? = Enum.any?(reqs, &(&1.host == :pool))
    leases = known[:leases] || Table.unreleased(s.db)
    beats = if pool?, do: known[:beats] || beats(s), else: []
    links = if Enum.any?(reqs, &match?(%{local: %{}}, &1)), do: links(s), else: []
    rows = known[:hold_rows] || if(reqs != [], do: Table.held_hosts(s.db), else: [])
    lifts = known[:lifts] || if(pool?, do: lifts(s), else: %{})
    histories = if pool?, do: histories(s, reqs, leases), else: %{}
    accounts = for %{account: account} when account != nil <- reqs, uniq: true, do: account
    rooms = Map.new(accounts, &{&1, room(s, &1)})
    times = Map.new(estimated_keys(s, reqs), &{&1, Table.times(s.db, &1, Short.keep())})
    whole? = Enum.any?(reqs, &match?(%{host: :pool, needs: %{whole: true}}, &1))
    last = if whole?, do: Map.new(s.pool.hosts, &{&1, Table.last_on(s.db, &1)}), else: %{}

    silent =
      :unread in [beats, links] or :unread in Map.values(histories) or
        :unread in Map.values(rooms)

    grows = Enum.any?(times, fn {_key, rows} -> Enum.any?(rows, &outlasts?(&1, t)) end)

    %{
      t: t,
      whole: not silent and not grows,
      leases: leases,
      beats: listed(beats),
      links: listed(links),
      holds: holds(rows),
      own_hold: own_hold(rows, s.host),
      lifts: lifts,
      histories: Map.new(histories, fn {key, rows} -> {key, listed(rows)} end),
      rooms: rooms,
      times: times,
      last: last
    }
  end

  # What a pass decides by, whole: the facts read and the process's own. It is the mark's value.
  defp facts(s, r), do: r |> Map.drop([:t, :whole]) |> Map.put(:own, own_facts(s))

  # The pressure counts by its gates: a sample that moves none of them decides nothing else.
  defp own_facts(s), do: s |> Map.take(@own) |> Map.update!(:pressure, &Pressure.gates/1)

  # The state a pass decides on: the options, the process's own facts, the reading `r` and its
  # time. It has no store and no function that reads, so a pass cannot decide by what its mark
  # does not hold (`PassSkip.tla`'s OwnUnnamed). One fact stays outside: whether a caller or a
  # lander's holder lives (`gone?/1`), whose end has its own message, `:DOWN`.
  # An entry a hold keeps out (`own_held/2`) is not in it, so it reserves no units and its turn
  # keeps no landing out (`HostQuiet.tla`'s HeldTurn).
  defp seat(s, r) do
    pool = s.pool && Map.drop(s.pool, [:beats, :links, :history])

    s
    |> Map.take(@declared)
    |> Map.merge(own_facts(s))
    |> Map.merge(%{pool: pool, clock: fn -> r.t end, read: r, lend: false})
    |> then(fn w -> %{w | entries: Enum.reject(w.entries, &own_held(w, &1.req))} end)
    |> with_turn(r.leases, r.holds)
  end

  # `Pool.tla`'s Kept (F-969): the seat with the whole run that has its turn and the host kept for
  # it, or nil, by the `leases` and `holds` given. A request whose own units do not fit cannot get
  # a host, so it keeps none, nor does one answered at once, which never waits.
  defp with_turn(w, leases, holds) do
    w = Map.put(w, :whole_turn, nil)
    t = now(w)

    case for(e <- w.entries, whole?(e), t >= e.asked_at + w.pool.whole_after, do: e) do
      [] ->
        w

      past ->
        held = Table.units(leases, w.capacity, kept_for(w))
        quiet = quiet_now(w, t)

        requests =
          for %{req: req} <- Enum.sort_by(past, &{&1.asked_at, &1.seq}),
              reserved = Queue.reserved(w.entries, req.class, held, w.capacity, turn(w)),
              Queue.fits?(Map.get(req, :check, req.units), held, reserved, w.capacity) do
            {beats, read} = {w.read.beats, {leases, holds}}
            stays = stays(w, req, beats, read, t, quiet)
            why = &(stays.(&1, 1) || Place.why_not(req.needs, &1))
            members = remote(w, req, beats, read, t, quiet)
            %{id: req.id, whys: for(m <- members, do: {m.name, why.(m)})}
          end

        %{w | whole_turn: Turn.of(requests, leases, w.read.last, t)}
    end
  end

  defp whole?(%{req: %{host: :pool, needs: %{whole: true}, now: false}}), do: true
  defp whole?(_e), do: false

  # The same with the pressure's reading, which the reason a caller is shown names.
  defp shown(s, r), do: %{seat(s, r) | pressure: s.pressure}

  defp read(%{read: r} = w),
    do: {r.beats, r.leases, r.holds, Table.units(r.leases, w.capacity, kept_for(w)), r.histories}

  # The queue weighed on the seat `w`: the grant's and the view's (F-729), so the two never
  # judge it apart. The grant's transaction reads the leases again.
  defp weigh(w) do
    {_beats, leases, _holds, held, _histories} = read = read(w)
    t = now(w)
    landing = landing?(w, leases)
    turn = turn(w)
    why = &why(w, &1, read, t, {landing, turn})
    waiting = Enum.filter(w.entries, &waits?(w, &1))
    %{held: held, t: t, turn: turn, waiting: waiting, why: why, landing: landing, read: read}
  end

  # The gates' reason that holds queued entry `e`, nil when none does (F-729). A pool request is
  # vetoed by its host's own beat, inside `members/6`, and by this host's pressure only for this
  # host as a member (F-370, F-619): it is held while no member takes it, `{:members, whys}`
  # with each member's `Pool.Place.why_not/2`, which `Pool.Place.rank/3` filters by, so
  # `place/6` finds a member exactly when one reason is nil. This host's room counts the units
  # the higher classes hold, as `Queue.next/8` reads them for the request's class.
  defp why(s, %{req: %{host: :pool}} = e, read, t, {_, turn}) do
    {whys, _wait} = weighed(s, e, read, t, turn)
    if Enum.all?(whys, fn {_, why} -> why != nil end), do: {:members, whys}
  end

  defp why(s, e, {_, _, holds, _, _}, _t, {landing, _turn}),
    do: veto(s, e, landing) || named_held(s, e.req, holds)

  # F-1003, `HostQuiet.tla`'s `Open`: a request that names another host is not granted there while
  # the operator holds it. Only a pool member has a quiet window, and no request names one so. This
  # host's own leases are `own_held/2`'s.
  defp named_held(%{host: host}, %{host: host}, _holds), do: nil

  defp named_held(_s, %{host: host}, %{} = holds),
    do: with(%{^host => why} <- holds, do: {:held, why}, else: (_ -> nil))

  # F-1052, `HostQuiet.tla`'s `OwnHeld`: a hold with `own: true` keeps a new lease of this host of
  # these classes waiting, `{:held, why}`; nil when none does. A pass has the hold in its reading;
  # outside one its row is read.
  @own_held [:delegate, :heavy]

  defp own_held(%{host: host} = s, %{host: host, class: class}) when class in @own_held do
    why =
      case s do
        %{read: %{own_hold: why}} -> why
        _no_reading -> own_hold(Table.held_hosts(s.db), host)
      end

    why && {:held, why}
  end

  defp own_held(_s, _req), do: nil

  # Each member's reason for entry `e`, a free one's `{:slower, faster, until}` while `e` waits for
  # a faster host, and that wait or nil (F-904, `Pool.tla`'s HeldBack).
  defp weighed(s, %{req: req} = e, {beats, leases, holds, held, history}, t, turn \\ nil) do
    reserved = Queue.reserved(s.entries, req.class, held, s.capacity, turn)
    members = members(s, req, beats, {leases, holds}, t, {held, reserved})
    wait = faster(s, e, members, beats, {leases, holds, history}, t)

    whys =
      for m <- members do
        why = why_not(s, req, m)
        {m.name, if(why == nil and wait != nil, do: {:slower, wait.host, wait.until}, else: why)}
      end

    {whys, wait}
  end

  # A member's reason. A whole run's own on the host kept for it says so (F-969), as does one that
  # waits for its share there (F-1030).
  defp why_not(%{whole_turn: turn}, %{id: id} = req, %{name: name} = m) do
    case {Place.why_not(req.needs, m), turn} do
      {:full, %{id: ^id, host: ^name, landing: true}} -> {:full, :kept_landing}
      {:full, %{id: ^id, host: ^name}} -> {:full, :kept}
      {:full, _turn} when is_map_key(m, :needs) and not m.needs.whole -> {:full, :share}
      {why, _turn} -> why
    end
  end

  # The faster host `e` waits for (`Pool.Faster.wait/7`), or nil: a whole run with its turn waits
  # for none, as its host stands empty for it (F-969). Only its own times count: a key
  # with none on the free host or on the full one waits for nothing. Nor is the workstation waited
  # for, whatever the history holds: its room is its units, which no lease's end is read for.
  defp faster(_s, %{req: %{now: now, key: key}}, _members, _beats, _read, _t)
       when now or key == nil,
       do: nil

  defp faster(%{whole_turn: %{id: id}}, %{req: %{id: id}}, _members, _beats, _read, _t), do: nil

  defp faster(s, %{req: req} = e, members, beats, {leases, holds, histories}, t) do
    history = Map.get(histories, req.key, [])
    times = Place.times(history)

    full =
      for m <- members,
          m.name != s.host and times[m.name] != nil,
          Place.why_not(req.needs, m) == :full,
          do: m

    with [_ | _] <- full,
         [{best, _estimate} | others] <- ranked(s, req, members, history),
         # `Pool.tla`'s FreeWsTaken (F-891).
         false <- best == s.host and from_other_host?(req),
         # `Pool.tla`'s PassedOverIsGranted (F-1035).
         false <- pressed?(s) and List.keymember?(others, s.host, 0),
         free when free != nil <- times[best] do
      beats = Map.new(beats, &{&1.host, &1})
      request = %{needs: taken(req, full), times: times, hosts: Enum.map(full, & &1.name)}
      ahead = ahead(s, e, beats, {leases, holds, histories}, t)
      leases = expected(s, leases, histories, t)
      takes? = &Place.takes?(&1, declared(s, Pool.host(beats[&2], &3)))
      wait = Faster.wait(request, free, ahead, leases, takes?, t, e[:held_since] || t)
      wait && Map.put(wait, :ahead, ahead != [])
    else
      _nothing_to_wait_for -> nil
    end
  end

  # The pool requests served before `e`, as `Pool.Faster` reads them. The units are not read:
  # `:full` and nil are the remote members' answers alone here.
  defp ahead(s, e, beats, {leases, holds, histories}, t) do
    entries = Enum.filter(s.entries, &(&1.req.host == :pool))
    quiet = quiet_now(s, t)

    for %{req: req} <- Queue.ahead(entries, e, s.rot, t, s.age) do
      none = fn _req -> [] end

      open =
        for m <- offered(s, req, Map.values(beats), {leases, holds}, t, quiet, none),
            Place.why_not(req.needs, m) in [nil, :full],
            do: m

      times = Place.times(Map.get(histories, req.key, []))
      %{needs: taken(req, open), times: times, hosts: Enum.map(open, & &1.name)}
    end
  end

  # Each pool host's unreleased leases with their expected ends, by their own keys' times there.
  defp expected(s, leases, histories, t) do
    for host <- s.pool.hosts, into: %{} do
      {host,
       for %{host: ^host} = l <- leases do
         rows = Map.get(histories, l.key, [])
         Faster.expect(l, for(%{host: ^host, duration: d} <- rows, do: d), t)
       end}
    end
  end

  # The end of a pass that grants nothing more. A request held back for the first time keeps
  # when (F-904), as its bound runs from then and never again; one its units hold is not held
  # back. The mark is the value this pass decided by (F-941), and one timer brings the next
  # decision at its edge.
  defp settle(s, w, p) do
    if s.edge_timer, do: Process.cancel_timer(s.edge_timer)
    said = Map.new(s.entries, &{&1.req.id, held_by(w, &1, p)})

    held =
      for %{req: %{host: :pool}} = e <- p.waiting,
          {_whys, %{} = wait} <- [weighed(w, e, p.read, p.t, p.turn)],
          match?({:members, _}, said[e.req.id]),
          into: %{},
          do: {e.seq, wait}

    entries =
      for e <- s.entries,
          do: if(is_map_key(held, e.seq), do: Map.put_new(e, :held_since, p.t), else: e)

    s = %{s | entries: entries, refusals: refusals(s, w.read.beats, p.t)}
    edge = Mark.edge(Enum.map(Map.values(held), & &1.again) ++ edges(w, p.t), p.t)
    s = %{s | said: said}

    timer =
      if edge, do: Process.send_after(self(), :edge, min(max(edge - p.t, 1), @edge_max))

    # A request ahead of one held back is placed from the time of the pass on, so `again` names
    # not every time at which the wait may end: no mark, and the next check decides again.
    drifts = Enum.any?(Map.values(held), & &1.ahead)

    mark =
      if w.read.whole and not s.silent and not drifts,
        do: Mark.keep(facts(s, w.read), said, edge, s.heal && mono() + s.heal)

    %{s | edge_timer: timer, mark: mark}
  end

  # The times known ahead at which an answer changes though no fact does (F-941): a beat goes
  # late, a quiet window starts or ends, a request goes first in its class by its age, and a
  # heavy run waited half its class's wait and the cpu line stops holding it (F-648), and a whole
  # run's turn begins or a host with no lease shows load that is not the pool's (F-969). A lease
  # that outlasts its estimate needs none: a reading then is not `whole`. A deadline has a timer
  # of its own, as a lander's hold does.
  defp edges(w, t) do
    late = Enum.map(w.read.beats, & &1.late_at)

    ages =
      for %{req: %{class: class}, asked_at: at} <- w.entries,
          wait <- [w.age, if(class == :heavy, do: aged_after(w))],
          wait != nil,
          do: at + wait

    turns = for %{asked_at: at} = e <- w.entries, whole?(e), do: at + w.pool.whole_after
    outside = for {_host, %{ended: at}} <- w.read.last, at != nil, do: at + Turn.outside()

    late ++ ages ++ turns ++ outside ++ marks(w) ++ quiet_edges(w, t)
  end

  # When a mark or a bar ends by time alone (F-891, `Pool.tla`'s `WsMarkEnds`): on this host, which
  # has no beat, and a bar on a host that does not beat again.
  defp marks(%{host: ws, pool: %{interval: interval, lost: lost}} = w) do
    bars =
      for {{host, _run}, at} <- w.refusals, do: at + if(host == ws, do: interval, else: lost)

    for(at <- List.wrap(w.away[ws]), do: at + interval) ++ bars
  end

  defp marks(_w), do: []

  # The bars that still hold. One on a host that does not beat again goes once that host's leases
  # would be released.
  defp refusals(%{pool: nil} = s, _beats, _t), do: s.refusals

  defp refusals(%{host: ws, pool: pool} = s, beats, t) do
    beat_at = Map.new(beats, &{&1.host, &1.beat_at})

    Map.filter(s.refusals, fn
      {{^ws, _run}, at} -> t < at + pool.interval
      {{host, _run}, at} -> t < at + pool.lost and Map.get(beat_at, host, at) <= at
    end)
  end

  # A lift ends with its window, or before it when the config made the window longer.
  defp quiet_edges(%{pool: %{quiet: quiet, time_zone_database: db}} = w, t) do
    ends = Map.values(windows_now(w, t)) ++ Map.values(w.read.lifts)
    ends ++ for({_host, windows} <- quiet, do: Quiet.starts(windows, t, db))
  end

  defp quiet_edges(_w, _t), do: []

  # A lease still held past its estimate, whose time so far counts (`Short.estimate/3`).
  defp outlasts?(%{released_at: nil, estimate: e, decided_at: at}, t) when is_integer(e),
    do: t - at > e

  defp outlasts?(_row, _t), do: false

  # Pool.tla's Grant and GrantWs: the beats read just before, then one transaction that reads
  # the leases and the units they hold, ranks the members by the pass's history (F-904) and
  # writes the lease on the first, with its host; its id is the fence.
  defp grant(s, w, %{req: %{host: :pool} = req} = e, reserved, t),
    do:
      Table.grant_pool(s.db, req, s.capacity, reserved, t, kept_for(s), fn leases, held ->
        {holds, histories} = {holds(s), w.read.histories}
        read = {leases, holds, histories}
        place(with_turn(w, leases, holds), e, w.read.beats, read, t, {held, reserved})
      end)

  # A lander row's grant is written in the lease's own transaction (`Lander.tla`'s Grant).
  defp grant(s, _w, %{lander: id, req: req}, reserved, t) do
    also = &Landers.grant(s.db, id, &1.id, t)
    Table.grant(s.db, req, s.capacity, reserved, t, kept_for(s), also)
  end

  defp grant(s, _w, %{req: req}, reserved, t),
    do: Table.grant(s.db, req, s.capacity, reserved, t, kept_for(s))

  # The classes the kept units serve (F-970), read once for the check and the count alike.
  defp kept_for(s), do: Reserve.served(s.landing_reserve)

  # The first member `Pool.Place.rank/3` gives among `members/6`, or nil, as when the request
  # waits for a faster one (F-904). Answers the lease's host, units and holder.
  defp place(s, %{req: req} = e, beats, {leases, holds, histories} = read, t, room) do
    members = members(s, req, beats, {leases, holds}, t, room)

    case ranked(s, req, members, Map.get(histories, req.key, [])) do
      [] ->
        nil

      [{name, _estimate} | _] ->
        req = %{req | needs: taken(req, Enum.filter(members, &(&1.name == name)))}

        if !faster(s, e, members, beats, read, t),
          do: Map.put(on(s, req, name, room), :needs, req.needs)
    end
  end

  # What the request takes on the first of `members`: its needs, or what `offered/7` gave it there.
  defp taken(req, members), do: List.first(members, %{})[:needs] || req.needs

  # F-959, `Pool.tla`'s WsIsLast: a whole run takes the workstation, however fast, only when no
  # remote member can take it now, since every landing here waits for its end. So does a run whose
  # wrapper is on another host (F-891), any run while this host is under pressure (F-1035,
  # PressedIsLast), and one that would take it by a loan (F-1101).
  defp ranked(s, req, members, history) do
    ranked = Place.rank(req.needs, members, history)

    if match?(%{whole: true}, req.needs) or from_other_host?(req) or pressed?(s) or
         Enum.any?(members, & &1[:lent]),
       do: Enum.sort_by(ranked, fn {name, _estimate} -> name == s.host end),
       else: ranked
  end

  defp from_other_host?(req), do: is_map(req.local)

  defp pressed?(s), do: s.pressure.level != :ok

  defp on(%{host: host} = s, req, host, room), do: on_member(s, req, room)

  # `Pool.tla`'s OwnIsHome (F-891): on its own host the wrapper holds the lease, not the job.
  defp on(_s, %{local: %{host: host, holder: holder}} = req, host, _room),
    do: %{host: host, units: req.units, holder: holder}

  defp on(_s, req, name, _room), do: %{host: name, units: req.units, holder: req.holder}

  # Every member, the pool hosts and this host when it is one (F-619), each marked `out` where
  # the grant passes it over before `Pool.Place.why_not/2` reads its fit and room (F-635): held
  # (F-465, the rows read in the grant's transaction), in a quiet window that holds `t` (F-621,
  # `HostQuiet.tla`'s `Open`), with no fresh beat or marked away, one that refused the request's
  # run (F-891), or holding a lease of that run (F-399) or, alone, its copy (F-400, F-402).
  defp members(s, req, beats, {leases, holds}, t, room) do
    quiet = quiet_now(s, t)
    own = own(s, req)
    ws = &held_member(member(s, &1, leases, own, room, quiet), holds)
    offered(s, req, beats, {leases, holds}, t, quiet, ws)
  end

  # The pool hosts, and this host as `ws` reads it for a request. For one that accepts a share
  # (F-1030, `Pool.tla`'s WholeHere and ShareDue), each with what it takes there, `needs`: the
  # whole host while it may close it and it is free, its share once that is due, else nothing
  # yet. It is due when no pool host can be had whole, or past its bound when another has the turn.
  defp offered(s, %{needs: %{share: nil}} = req, beats, read, t, quiet, ws),
    do: remote(s, req, beats, read, t, quiet) ++ ws.(req)

  defp offered(s, req, beats, {leases, _holds} = read, t, quiet, ws) do
    remote = remote(s, req, beats, read, t, quiet)
    stays = stays(s, req, beats, read, t, quiet)
    on = Enum.group_by(leases, & &1.host)
    open? = &Turn.open?(&1.name, Place.why_not(req.needs, &1), on, s.read.last, t)
    due? = not Enum.any?(remote, &(stays.(&1, 1) == nil and open?.(&1))) or passed?(s, req, t)
    share = Place.share(req.needs)

    # The whole workstation is taken only while two pool hosts take runs.
    here = Enum.zip_with(ws.(req), ws.(%{req | needs: share}), &{&1, &2, 2})

    for {whole, shared, least} <- Enum.map(remote, &{&1, &1, 1}) ++ here do
      stays = stays.(whole, least)

      cond do
        stays == nil and Place.why_not(req.needs, whole) == nil ->
          Map.put(whole, :needs, req.needs)

        due? ->
          Map.put(shared, :needs, share)

        stays == nil ->
          whole

        true ->
          Map.put_new(whole, :out, stays)
      end
    end
  end

  # `Pool.tla`'s Closable: why a member stays open to the other runs, or nil when `req` may close
  # it, with at least so many other pool hosts that take runs. One with no share may close any.
  defp stays(_s, %{needs: %{share: nil}}, _beats, _read, _t, _quiet),
    do: fn _m, _least -> nil end

  defp stays(s, req, beats, {leases, _holds} = read, t, quiet) do
    # The members as any run finds them: not out for this run's own lease, copy or link.
    any = Map.merge(req, %{class: nil, run: nil, copy: nil, local: nil})
    takers = s |> remote(any, beats, read, t, quiet) |> Turn.takers(leases, s.read.last, t)

    waiting =
      for %{req: %{host: :pool} = other} <- s.entries,
          other.id != req.id,
          do: Place.share(other.needs)

    &Turn.stays(&1, takers, waiting, &2)
  end

  # Whether the request waited past its bound while another one has the turn (F-969).
  defp passed?(%{whole_turn: %{id: turn}} = s, %{id: id}, t) when turn != id,
    do: Enum.any?(s.entries, &(&1.req.id == id and t >= &1.asked_at + s.pool.whole_after))

  defp passed?(_s, _req, _t), do: false

  defp remote(s, req, beats, {leases, holds}, t, quiet) do
    for m <- Pool.members(beats, leases, s.pool.hosts, t, s.away, own(s, req)) do
      m = declared(s, m)

      cond do
        Map.has_key?(holds, m.name) -> Map.put(m, :out, {:held, holds[m.name]})
        Map.has_key?(quiet, m.name) -> Map.put(m, :out, {:quiet, quiet[m.name]})
        unlinked?(s, req, m) -> Map.put_new(m, :out, :no_link)
        kept?(s.whole_turn, req, m) -> Map.put_new(m, :out, {:kept, s.whole_turn.id})
        true -> m
      end
    end
  end

  # `Pool.tla`'s OwnNeedsLink (F-891): the wrapper on its own host would not hear of the grant.
  defp unlinked?(s, %{local: %{host: host}}, %{name: host}), do: host not in s.read.links
  defp unlinked?(_s, _req, _m), do: false

  # `Pool.tla`'s KeptFrom (F-969): the host is kept for another request. A landing goes there.
  defp kept?(nil, _req, _m), do: false
  defp kept?(_turn, %{class: :landing}, _m), do: false
  defp kept?(%{id: id, host: host}, req, m), do: host == m.name and id != req.id

  # What a pool host's entry declares, beside its beat.
  defp declared(s, m),
    do: Map.merge(m, %{has: Map.get(s.pool.has, m.name, []), runs: s.pool.runs[m.name]})

  defp own(s, req) do
    refused = for {{host, run}, at} <- s.refusals, run == req[:run], into: %{}, do: {host, at}
    req |> Map.take([:run, :copy, :alone]) |> Map.put(:refused, refused)
  end

  # F-624 (`RemotePlace.tla`'s `NoPlaceOnHeld`): an operator's hold on this host passes it over
  # as a hold passes over a remote member, ahead of its quiet window and its room.
  defp held_member(members, holds) do
    for m <- members do
      if Map.has_key?(holds, m.name), do: Map.put(m, :out, {:held, holds[m.name]}), else: m
    end
  end

  # Pool.tla's GrantWs: this host, for a request whose wrapper can run it here (`local:`), or
  # one of another host's wrapper where the entry lets it (WsAsked), while its units fit beside
  # every lease held here and the units the higher classes hold, and its pressure does not bar
  # the request's class. It is out for the pool's `interval:` after a start here had no reply, and
  # for a run that it refused (F-891).
  defp member(%{pool: %{workstation: nil}}, _req, _leases, _own, _room, _quiet), do: []

  defp member(s, req, leases, own, {held, reserved} = room, quiet) do
    ws = s.pool.workstation

    cond do
      Map.has_key?(quiet, s.host) ->
        [%{name: s.host, has: ws.has, out: {:quiet, quiet[s.host]}}]

      not (is_tuple(req.local) or (from_other_host?(req) and ws[:other_hosts] == true)) ->
        [%{name: s.host, has: ws.has, out: {:lacks, [:local]}}]

      true ->
        placed = on_member(s, req, room)

        veto = if bars?(s, %{req | host: s.host}), do: [barred(s)]
        member = Pool.member(s.host, ws, veto, leases, own)
        member = if placed[:lent], do: Map.put(member, :lent, true), else: member

        since? = &(&1 != nil and now(s) < &1 + s.pool.interval)

        out =
          cond do
            since?.(s.away[s.host]) -> :no_reply
            since?.(own.refused[s.host]) -> :refused
            Queue.fits?(placed.check, held, reserved, s.capacity) -> nil
            why = ws_full(s, req, placed, leases, room) -> {:full, why}
            true -> :full
          end

        if out, do: [Map.put_new(member, :out, out)], else: [member]
    end
  end

  # A whole run takes every unit, so no loan is in its way alone.
  defp ws_full(_s, %{needs: %{whole: true}}, _placed, _leases, _room), do: nil

  defp ws_full(s, req, placed, leases, {held, reserved}) do
    req = %{class: req.class, lendable: placed[:lendable]}
    kept_why(s, req, placed.check, leases, held, reserved)
  end

  # F-635, `Pool.tla`'s NoMember: at each pass a waiting pool request that no member can take
  # before its deadline is refused, its row written before its requester is told, and so is one
  # that names a held host (F-1003). One being received has no requester yet: its ask was read
  # just before (`receive_request/3`).
  defp no_members(s, r) do
    case for(e <- s.entries, e.req.host != s.host and e.pid != nil, do: e) do
      [] ->
        {:ok, s}

      waiting ->
        steps(s, waiting, fn e, s ->
          case never(seat(s, r), e.req, e.deadline) do
            nil ->
              s

            _by_the_gates ->
              why = never(shown(s, r), e.req, e.deadline)
              refused(s, e.req, why, nil)
              tell(e, {:refused, why})
              drop(s, e)
          end
        end)
    end
  end

  # Why a request cannot be granted before `deadline`, as it is refused, or nil when it may be.
  defp never(w, %{host: :pool} = req, deadline) do
    whys = no_member(w, req, deadline)
    whys && {:no_member, whys}
  end

  defp never(w, req, deadline) do
    why = named_held(w, req, w.read.holds)
    if why != nil and Place.final?(why, deadline), do: why
  end

  # Each member's reason, or nil when one takes the request or may before `deadline`; for a
  # request answered at once (F-894), nil only when one takes it.
  defp no_member(w, req, deadline) do
    whys = whys(w, req)
    out? = &(&1 != nil and (req.now or Place.final?(&1, deadline)))
    if Enum.all?(whys, fn {_, why} -> out?.(why) end), do: whys
  end

  # The same for a request being received, which is no entry yet.
  defp unplaced(%{host: host}, %{host: host}), do: nil

  defp unplaced(s, req) do
    deadline = now(s) + elem(wait(s, req), 0)
    never(shown(s, reading(s, %{}, [req])), req, deadline)
  end

  # Each member's name and `Pool.Place.why_not/2`'s reason, nil for one that takes it.
  defp whys(w, req) do
    {beats, leases, holds, held, _histories} = read(w)
    reserved = Queue.reserved(w.entries, req.class, held, w.capacity)

    for m <- members(w, req, beats, {leases, holds}, now(w), {held, reserved}),
        do: {m.name, why_not(w, req, m)}
  end

  # A grant on this host takes its member's units over the request's own, under the holder the
  # wrapper runs it by, or its job's when the wrapper is on another host (`Pool.tla`'s WsIsAJob).
  # F-747: it is estimated as a local run is (`short_estimated/2`), so its
  # `check` names the long runs' share only when it is long, and its row keeps the estimate.
  #
  # F-959, `Pool.tla`'s WsNeeds: a whole run takes every unit of what the member's units name, so
  # it is alone among the leases that take one. It is checked by those units, not by the share
  # of a kept resource (`Short`, `Reserve`), which is never all of it.
  #
  # F-1101: where the seat lends and its units fit no ordinary one, it is checked as a loan.
  defp on_member(%{read: %{times: times}} = s, req, {held, reserved}) do
    whole? = match?(%{whole: true}, req.needs)
    member = s.pool.workstation.units
    # The ask's own `check`, made before a member was known, does not name the member's units.
    units =
      Map.merge(req.units, if(whole?, do: Map.take(s.capacity, Map.keys(member)), else: member))

    rows = Map.get(times, req[:key], [])
    placed = short_estimated(%{Map.delete(req, :check) | units: units}, s, rows)

    check =
      if whole?,
        do: units,
        else: Reserve.check(Map.get(placed, :check, units), req.class, s.landing_reserve)

    holder = if from_other_host?(req), do: req.holder, else: req.local

    placed =
      %{host: s.host, units: units, holder: holder, check: check}
      |> Map.merge(Map.take(placed, [:estimate, :short, :lent, :lendable]))

    with true <- s.lend and not whole? and placed[:lendable] == true,
         false <- Queue.fits?(check, held, reserved, s.capacity),
         %{} = loan <- Reserve.loan(%{class: req.class, check: check}, s.landing_reserve),
         do: %{placed | check: loan, lent: true},
         else: (_ -> placed)
  end

  # F-1022: one line for each act on a host's hold or window. The reason and the name come from
  # the caller, so they are inspected: no text of theirs starts a second line.
  defp log_act(act, by, what), do: Logger.info("caf: #{act} by #{name(by)}: #{what}")

  defp log_unchanged(act, by, why),
    do: log_act(act, by, "nothing changed: #{why}")

  defp held_since(%{why: why, since: since, held_by: by}),
    do: "held since #{utc(since)} by #{name(by)} (#{inspect(why)})"

  defp own_said(true), do: ", with this host's own delegates and heavy runs"
  defp own_said(_not_own), do: ""

  defp name(nil), do: "a caller with no name"
  defp name(by), do: inspect(by)

  defp utc(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # Each held host's name to the why its hold row gives.
  defp holds(%{db: db}), do: holds(Table.held_hosts(db))
  defp holds(rows), do: Map.new(rows, &{&1.host, &1.why})

  # The why of a hold on `host` with `own: true`, or nil.
  defp own_hold(rows, host), do: Enum.find_value(rows, &(&1.host == host and &1.own and &1.why))

  # Each host whose quiet window is lifted now, to when the lift ends (F-1003).
  defp lifts(s), do: Map.new(Table.lifts(s.db, now(s)), &{&1.host, &1.until})

  # The members kept out by their quiet window at `t` (F-621), each to when it takes work again
  # (F-635): in a window that is not lifted (F-1003). Read on each grant, never kept.
  defp quiet_now(w, t), do: Map.drop(windows_now(w, t), Map.keys(w.read.lifts))

  # The members in a quiet window at `t`, lifted or not, each to when it ends.
  defp windows_now(%{pool: %{quiet: quiet, time_zone_database: db}}, t) do
    for {name, windows} <- quiet,
        Quiet.quiet?(windows, t, db),
        into: %{},
        do: {name, Quiet.until(windows, t, db)}
  end

  defp windows_now(_s, _t), do: %{}

  # A lift covers the time up to its end; a window counts from there on.
  defp quiet_during(%{pool: %{quiet: quiet, time_zone_database: db}} = s, host, from, to),
    do: Quiet.during(Map.get(quiet, host, []), Map.get(lifts(s), host, from), to, db)

  defp quiet_during(_s, _host, _from, _to), do: nil

  defp pool_hosts(s), do: if(s.pool, do: s.pool.hosts, else: [])
  defp leases_for?(s, host), do: host in [s.host | s.hosts ++ pool_hosts(s)]

  # F-1003: a hold, a release, a lift or a resume names no lease, so its cue names the host.
  defp paused(s, host), do: s.notify.(%{topic: "scheduler:#{s.host}", host: host, ids: []})

  # What cannot be read counts as nothing: no beat is no fresh host, no history no estimate. A
  # pass by it keeps no mark (F-941), so the next check reads again.
  defp beats(%{pool: nil}), do: []
  defp beats(s), do: answered(s.pool.beats.())

  # The hosts whose link is up (F-891).
  defp links(%{pool: nil}), do: []
  defp links(s), do: answered(s.pool.links.())

  defp answered(rows) when is_list(rows), do: rows
  defp answered(_no_answer), do: :unread

  defp listed(:unread), do: []
  defp listed(rows), do: rows

  # The history of each key a pool pass may read, a waiting request's and a pool lease's, each
  # read once (F-904): the `Scheduler` answers nobody while it reads.
  defp histories(s, reqs, leases) do
    asked = for %{host: :pool, key: key} <- reqs, do: key
    held = for %{host: host, key: key} <- leases, host in s.pool.hosts, do: key

    for key <- Enum.uniq(asked ++ held), key != nil, into: %{}, do: {key, history(s, key)}
  end

  # The workstation's rows are its own leases', never the app's (`Table.own_times/4`).
  defp history(s, key) do
    with rows when is_list(rows) <- answered(s.pool.history.(key)),
         do: Enum.reject(rows, &(&1.host == s.host)) ++ own_history(s, key)
  end

  defp own_history(%{pool: %{workstation: nil}}, _key), do: []

  defp own_history(s, key),
    do:
      for(
        ms <- Table.own_times(s.db, key, s.host, Short.keep()),
        do: %{host: s.host, duration: ms}
      )

  # Pool.tla's Expire and ReleaseLost: a lease on a pool host whose beat expired is marked lost
  # and keeps its room; once the host has been expired for the pool's `lost` bound it is
  # released `host_lost`. Its holder's end, read as for any lease, releases it before that.
  # LostJob.tla's Clear (F-913): a good beat of the host clears the mark, so a job that ran on
  # through a short outage is not lost again at its next failed read.
  # The rows are the check's own (F-941): each write asks again whether the lease still stands.
  defp lose(%{pool: nil} = s, _leases, _beats), do: {:ok, s}

  defp lose(s, leases, beats) do
    t = now(s)

    case Enum.filter(leases, & &1.host) do
      [] ->
        {:ok, s}

      pool ->
        {lose, clear, release} = Pool.lost(listed(beats), pool, t, s.pool.lost)

        lost = fn l, s ->
          if Table.lose(s.db, l.id, t) == :lost do
            announce(s, l.id)
            if Pool.own?(l), do: waits(l)
          end

          s
        end

        cleared = fn l, s ->
          if Table.clear_lost(s.db, l.id) == :cleared, do: announce(s, l.id)
          s
        end

        with {:ok, s} <- steps(s, lose, lost),
             {:ok, s} <- steps(s, clear, cleared) do
          steps(s, release, fn l, s ->
            released(s, Table.release(s.db, l.id, "host_lost", t), l.id)
            forget(s, l.id)
          end)
        end
    end
  end

  # F-891: nothing here ends such a lease, so a person is told what does.
  defp waits(l) do
    Logger.warning(
      "caf: the scheduler keeps lease #{l.id} of #{l.module}: its command runs on #{l.host}, " <>
        "which is silent. That host's word or its removal frees it"
    )
  end

  # A lander row has no deadline and no account's refusal: it ends only by its own steps.
  defp expire_spent(%{lander: _}, s, _rooms), do: s

  defp expire_spent(e, s, rooms) do
    case rooms[e.req.account] do
      {:spent, retry_at} -> refuse_queued(s, e, :allowance, retry_at)
      _room_or_unread -> s
    end
  end

  # `Schedule.tla`'s Insert reads the caller before it grants: the deadline the request
  # carries against the clock, and whether its process lives. The request being received has
  # no requester yet: its caller was read at the receipt (`caller_gone?/2`), though a slow
  # step (a loaded host's SQLite) may have taken longer than its wait since.
  defp expire_gone(%{pid: nil}, s), do: s

  defp expire_gone(e, s) do
    cond do
      mono() >= e.due -> expire(s, e)
      gone?(e.pid) -> died(s, e)
      true -> s
    end
  end

  defp granted(s, e, lease) do
    s = drop(s, e) |> passed(e.req.class, lease)
    tell(e, {:ok, lease})
    meta = %{class: e.req.class, module: e.req.module, account: e.req[:account], lease: lease.id}
    :telemetry.execute([:coding_agent_framework, :scheduler, :grant], %{wait: lease.waited}, meta)
    announce(s, lease.id)
    # `Schedule.tla`'s LoanTakesNoTurn (F-1101).
    s = if lease.lent, do: s, else: %{s | rot: Map.put(s.rot, e.req.class, e.req.module)}

    # A lander's lease ends by its row's steps alone, never by an owner's answer.
    case e do
      %{lander: id} -> lander_granted(s, Landers.get(s.db, id), s.quiet != id)
      _ -> %{s | monitored: MapSet.put(s.monitored, lease.id)}
    end
  end

  # F-668 and F-675, `Schedule.tla`'s Insert: a landing granted on this host is kept, the last
  # `landing_run` of them, as its row says them; a heavy run's grant ends every streak. Only a
  # grant on this host counts (F-661): one the pool placed elsewhere takes no unit here.
  # A landing granted in the kept units (F-672, its row's `in_reserve`) passed no heavy run.
  defp passed(s, :landing, lease) do
    if here?(s, lease) and lease.in_reserve != true do
      landings = [{lease.id, lease.decided_at} | s.landings]
      %{s | landings: Enum.take(landings, s.landing_run)}
    else
      s
    end
  end

  # A loan (F-1101) takes no place from a run that waits, so its streak stays.
  defp passed(s, :heavy, %{lent: true}), do: s
  defp passed(s, :heavy, _lease), do: %{s | landings: []}
  defp passed(s, _class, _lease), do: s

  # F-675, `Schedule.tla`'s `seen`: where a request's streak starts. One asked now comes after
  # every lease written, so only a later landing passes it, by id. One that carries an earlier
  # first ask (its `first:`, or a kept place's) waited since then, through a restart or a stop
  # too, so a landing granted at that ms or after passes it: a tie counts, so the turn comes no
  # later than `landing_run` grants.
  defp since(s, req, asked) do
    if is_integer(req[:first]) or req.asked_at != asked do
      {:at, req.asked_at}
    else
      {:id, with([{id, _at} | _] <- s.landings, do: id, else: (_ -> 0))}
    end
  end

  # A heavy run's streak: the kept landing grants that came after its first ask.
  defp streak(s, e), do: Enum.count(s.landings, &after?(&1, e.since))

  defp after?({id, _at}, {:id, since}), do: id > since
  defp after?({_id, at}, {:at, since}), do: at >= since

  defp refuse_queued(s, e, reason, retry_at) do
    refused(s, e.req, reason, retry_at)
    tell(e, {:refused, {reason, retry_at}})
    drop(s, e)
  end

  # The one more answer a queued request is owed: one message to its requester.
  defp tell(%{pid: nil}, _answer), do: :ok
  defp tell(e, answer), do: send(e.pid, {:lease, e.req.id, answer})

  defp refused(s, req, reason, retry_at, place \\ nil)
       when reason in @reasons or
              (is_tuple(reason) and elem(reason, 0) in [:pressure, :memory, :no_member, :held]) do
    row = Table.refuse(s.db, req, reason, retry_at, now(s), place)
    meta = %{class: req.class, module: req.module, account: req[:account], reason: kind(reason)}
    :telemetry.execute([:coding_agent_framework, :scheduler, :refusal], %{count: 1}, meta)
    announce(s, row.id)
    row
  end

  defp steps(s, items, step), do: Skip.steps(__MODULE__, s, items, step)

  defp drop(s, e) do
    if e.ref, do: Process.demonitor(e.ref, [:flush])
    %{s | entries: Enum.reject(s.entries, &(&1.seq == e.seq))}
  end

  defp heavies(s), do: for(e <- s.entries, e.req.class == :heavy, e.req.host == s.host, do: e)

  # A heavy run's turn (F-668, `Schedule.tla`'s TurnDue): the oldest heavy run waiting on this
  # host once a heavy run waiting here has a streak of `landing_run`. No landing is granted
  # until it is.
  defp turn(s) do
    waiting = heavies(s)

    if Enum.any?(waiting, &(streak(s, &1) >= s.landing_run)),
      do: Enum.min_by(waiting, &{&1.asked_at, &1.seq}).seq
  end

  # A landing holds a lease on this host: the pool placed it on no other host (F-661,
  # `Schedule.tla`'s `LandingHere`), and its units name no other host's.
  defp landing?(s, leases) do
    Enum.any?(leases, fn row ->
      to_string(row.class) == "landing" and here?(s, row) and
        Enum.all?(Map.keys(row.units || %{}), &(not String.contains?(&1, "@")))
    end)
  end

  # A lease on this host: a local grant has no host, and a pool grant names the member.
  defp here?(s, lease), do: lease.host in [nil, s.host]

  # F-648: a heavy run that waited half its class's wait is held to the level the lines other
  # than cpu's set. It is an edge of the pass (`edges/2`), as nothing else may serve then.
  defp aged?(s, e), do: e.req.class == :heavy and now(s) - e.asked_at >= aged_after(s)

  defp aged_after(s), do: div(by_class(s.max_wait, :heavy), 2)

  # F-860: the cues are taken, so a check a busy store skipped arms one more after
  # `again_after:`. Without `interval:` only a later cue would bring it, and a lease whose
  # holder is gone would stay held until then.
  defp checked(s) do
    if s.unasked or Skip.count(s).streak > 0,
      do: %{s | again: Queued.again(:busy, s.again, {:"$gen_cast", :check}, s.again_after)},
      else: s
  end

  # The monitor and the reclaimer: each lease's owner is asked whether its work ended. A
  # reclaimed row that is live is monitored from then on; an unknown answer decides nothing.
  # The unreleased rows are read once for the whole check, not once per lease (F-299), and once
  # for the pass after it (F-941) unless the check itself wrote something.
  defp check(s) do
    writes = Table.writes(s.db)
    leases = Table.unreleased(s.db)
    landers = Landers.live(s.db)
    rows = Map.new(leases, &{&1.id, &1})
    s = %{s | reclaim: unmonitored(s, rows, landers), silent: false, unasked: false}
    beats = if Enum.any?(leases, & &1.host), do: beats(s)

    with {:ok, s} <- asked(s, rows),
         {:ok, s} <- lose(s, leases, beats),
         {:ok, s} <- due(s, landers) do
      known = if Table.writes(s.db) == writes, do: %{leases: leases, beats: beats}, else: %{}
      looked(s, known)
    else
      {:busy, s} -> %{s | mark: nil}
    end
  end

  # `PassSkip.tla`'s Decide (F-941): the queue is served only when what a pass would decide by
  # is not what the last one did, when its edge has come, or at the heal's bound.
  defp looked(%{entries: []} = s, _known), do: s

  defp looked(s, known) do
    r = reading(s, known)

    case Mark.verdict(s.mark, facts(s, r), r.t, mono()) do
      :skip when r.whole and not s.silent -> s
      :heal when r.whole and not s.silent -> healed(s, r)
      _passes -> served_by(s, &pass(&1, r))
    end
  end

  # A full pass that nothing asked for. What it changes, a check missed: a fact or a time that
  # the mark does not name, so it is said once, at the change.
  defp healed(%{mark: before} = s, r) do
    lapsed = for e <- s.entries, lapsed?(e), do: e.req.id
    s = served_by(s, &pass(&1, r))
    left = Map.take(before.said, Enum.map(s.entries, & &1.req.id))
    said = if s.mark, do: s.mark.said, else: left

    case Mark.missed(before.said, said, lapsed) do
      [] -> :ok
      missed -> Logger.warning("caf: the scheduler's checks missed: #{Enum.join(missed, "; ")}")
    end

    s
  end

  defp lapsed?(%{pid: nil}), do: false
  defp lapsed?(e), do: mono() >= e.due or gone?(e.pid)

  defp due_served(s) do
    case due(s, Landers.live(s.db)) do
      {:ok, s} -> served(s)
      {:busy, s} -> s
    end
  end

  # The serve after an owed message waits for its repay, so one message meets a held store once.
  defp served(s, message), do: if(message in Skip.owed(s), do: s, else: served(s))

  # F-810: a serve after a committed write is a guard of its own, so a grant that meets the busy
  # store gives back only the serve: the write's answer and state stand. A skipped serve arms the
  # `:serve` timer, once, so a queued request waits for no unrelated event.
  defp served(s), do: served_by(s, &serve/1)

  defp served_by(s, work) do
    skipped = Skip.count(s).skipped
    s = Skip.tick(__MODULE__, %{s | mark: nil}, work)

    if Skip.count(s).skipped > skipped and s.serve_timer == nil,
      do: %{s | serve_timer: Process.send_after(self(), :serve, @serve_again)},
      else: s
  end

  defp owing(s, message, work), do: Skip.owe(__MODULE__, s, message, work)

  # A message sent again whose work was done another way since: it is no longer owed.
  defp repaid(s, message),
    do: if(message in Skip.owed(s), do: owing(s, message, & &1), else: s)

  # F-706, `Schedule.tla`'s Reclaim at any step: the sweep asks about every unreleased row this
  # run does not monitor, not only the rows of its start. A busy store met after a grant's
  # commit puts the state back to before the call or tick (`Store.Skip`), so a lease can be
  # written and handed to its holder on an ask again with no monitor in memory. Read from
  # memory alone, it stayed until the next restart. A lander's lease ends by its row's steps
  # alone, so it is left out, as at the start (`reload/2`).
  defp unmonitored(s, rows, landers) do
    landers = for %{state: "granted", lease: id} <- landers, into: MapSet.new(), do: id

    for id <- Map.keys(rows),
        not MapSet.member?(s.monitored, id) and not MapSet.member?(landers, id),
        into: s.reclaim,
        do: id
  end

  # `OwnersAsked.tla`'s check (F-944): each kind that holds a lease is asked once, for all its
  # keys, and its leases are then acted on, before the next kind is asked. A kind with no lease
  # and a kind with no owner are not asked. A row not among the unreleased ones was released:
  # it is forgotten.
  defp asked(s, rows) do
    ids = MapSet.union(s.reclaim, s.monitored)
    s = Enum.reduce(ids, s, &if(rows[&1], do: &2, else: forget(&2, &1)))

    kinds =
      for id <- Enum.sort(ids),
          %{holder: {kind, _}} = row <- [rows[id]],
          is_map_key(s.holders, kind),
          do: {kind, row}

    kinds
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce_while({:ok, s}, fn {kind, rows}, {:ok, s} ->
      case ask_kind(s, s.holders[kind], rows) do
        {:ok, s} -> {:cont, {:ok, s}}
        {:busy, s} -> {:halt, {:busy, s}}
      end
    end)
  end

  # The owner's own file may be busy, for all its keys: its leases stay as they are, and the
  # other kinds are asked all the same. Each lease acted on is a step: when the `Scheduler`'s
  # store turns busy the check stops, the leases acted on before stay so, and the answers left
  # are dropped, since a key may hold another lease by the next check.
  defp ask_kind(s, owner, rows) do
    keys = rows |> Enum.map(&elem(&1.holder, 1)) |> Enum.uniq()

    case Skip.write(__MODULE__, s, fn -> owner.(keys) end) do
      {:ok, answers} -> steps(s, rows, &answered(&2, &1, answer(answers, elem(&1.holder, 1))))
      {:busy, s} -> {:ok, %{s | silent: true, unasked: true}}
    end
  end

  # A key the owner left out was not read: its work never counts as ended.
  defp answer(%{} = answers, key), do: Map.get(answers, key, {:unknown, {:read, :left_out}})
  defp answer({:unknown, _} = none, _key), do: none

  defp answered(s, %{id: id}, :ended) do
    by = if MapSet.member?(s.reclaim, id), do: "reclaim", else: "monitor"
    released(s, Table.release(s.db, id, by, now(s)), id)
    forget(s, id)
  end

  # `Schedule.tla`'s ReadLive: a known answer ends the line of unknown ones.
  defp answered(s, %{id: id} = row, :live) do
    if row.unknown_since, do: unknown_since(s, id, nil)
    %{forget(s, id) | monitored: MapSet.put(s.monitored, id)}
  end

  defp answered(s, %{id: id} = row, {:unknown, reason}) do
    if failed_read?(reason),
      do: unknown(%{s | silent: true}, id, row.unknown_since),
      else: fixed(s, id, reason)
  end

  # `Schedule.tla`'s AskUnknown and GoneByBound (F-442): an unknown answer decides nothing until
  # the line of them about this lease has lasted the bound; then its holder counts as gone. The
  # line's first time is in the row, so a restart, as at every deploy, does not start it again.
  defp unknown(s, id, nil) do
    unknown_since(s, id, now(s))
    s
  end

  defp unknown(s, id, since) do
    t = now(s)

    if s.unknown_bound != nil and t - since >= s.unknown_bound do
      released(s, Table.release(s.db, id, "holder_gone", t), id)
      forget(s, id)
    else
      s
    end
  end

  # Only an owner's read that failed, which may succeed next time, counts toward the bound
  # (F-442). A fixed answer, as a key of another host after its name changed in the config, or
  # a key not in the owner's form, would stay unknown while the work runs: it decides nothing.
  defp failed_read?(:ps), do: true
  defp failed_read?(:timeout), do: true
  defp failed_read?({:read, _}), do: true
  defp failed_read?({:timeout, _}), do: true
  defp failed_read?(_fixed), do: false

  defp fixed(s, id, reason) do
    if MapSet.member?(s.fixed, id) do
      s
    else
      Logger.warning("caf: the scheduler keeps lease #{id}: its owner answers #{inspect(reason)}")
      %{s | fixed: MapSet.put(s.fixed, id)}
    end
  end

  defp forget(s, id) do
    %{
      s
      | reclaim: MapSet.delete(s.reclaim, id),
        monitored: MapSet.delete(s.monitored, id),
        fixed: MapSet.delete(s.fixed, id)
    }
  end

  # A request's own checks: a known class, units of declared resources, a holder; its units
  # then resolved on its host.
  defp checked(%{id: id, class: class, module: m, units: units, holder: {kind, _}} = req, s)
       when is_binary(id) and is_binary(m) and is_map(units) and is_binary(kind) do
    # A pool request may take no unit beside its host's room (F-370).
    cond do
      class not in Queue.classes() ->
        {:refused, {:bad, :class}}

      (units == %{} and req[:where] != :pool) or
          not Enum.all?(Map.keys(units), &(is_binary(&1) and not (&1 =~ "@"))) ->
        {:refused, {:bad, :units}}

      not Enum.all?(Map.values(units), &(is_integer(&1) and &1 > 0)) ->
        {:refused, {:bad, :units}}

      not (req[:wait] == nil or (is_integer(req[:wait]) and req[:wait] > 0)) ->
        {:refused, {:bad, :wait}}

      not (req[:first] == nil or is_integer(req[:first])) ->
        {:refused, {:bad, :first}}

      not (req[:place] == nil or (is_binary(req[:place]) and byte_size(req[:place]) in 1..64)) ->
        {:refused, {:bad, :place}}

      not taken_shape?(req) ->
        {:refused, {:bad, :taken}}

      not (req[:key] == nil or is_binary(req[:key])) ->
        {:refused, {:bad, :key}}

      not (req[:bound] == nil or (is_integer(req[:bound]) and req[:bound] > 0)) ->
        {:refused, {:bad, :bound}}

      bad = is_map_key(req, :lander) && lander_bad(req) ->
        {:refused, {:bad, bad}}

      true ->
        with {:ok, host} <- host_of(req, s),
             {:ok, units} <- resolve(units, host, s),
             {:ok, req} <- pool_fields(req, host, s) do
          req = req |> Map.put_new(:account, nil) |> Map.put_new(:wait, nil) |> lander_fields()
          {:ok, estimated(%{req | units: units} |> Map.put(:host, host), s)}
        end
    end
  end

  defp checked(_req, _s), do: {:refused, {:bad, :request}}

  # F-668: a lander's id, members, hold and parent, each in its bounds, on a landing that a
  # host, never the pool, takes. Nil when all are; the defaults are set here.
  defp lander_bad(req) do
    hold = Map.get(req, :hold_ms, @hold_ms)
    from = req[:from]

    cond do
      req.class != :landing or not id?(req.lander) -> :lander
      req[:where] == :pool -> :where
      not (is_list(req[:members]) and length(req.members) in 1..64) -> :members
      not Enum.all?(req.members, &is_binary/1) -> :members
      not (is_integer(hold) and hold in 1..@hold_max) -> :hold_ms
      not (from == nil or id?(from)) -> :from
      true -> nil
    end
  end

  defp id?(id), do: is_binary(id) and byte_size(id) in 1..64

  defp lander_fields(%{lander: _} = req),
    do: req |> Map.put_new(:hold_ms, @hold_ms) |> Map.put_new(:from, nil)

  defp lander_fields(req), do: req

  # A place taken (F-452) is a time and a count of at least 1, and only under a place key.
  defp taken_shape?(%{taken: nil}), do: true
  defp taken_shape?(req) when not is_map_key(req, :taken), do: true

  defp taken_shape?(%{taken: %{at: at, kept: kept}, place: key})
       when is_integer(at) and is_integer(kept) and kept > 0 and is_binary(key),
       do: true

  defp taken_shape?(_req), do: false

  # ShortSlot.tla's Ask: a request that takes the kept resource is estimated here, by its key's
  # times on this host and its declared bound (`Short.estimate/3`), else none (long); a long
  # one is checked by the long runs' share too (`Short.check/2`).
  # A request of a class the kept units do not serve is checked by the other classes' share of
  # the kept resource too (F-672, F-970, `Reserve.check/3`).
  defp estimated(req, s), do: estimated(req, s, Table.times(s.db, req[:key], Short.keep()))

  defp estimated(req, s, rows) do
    req = short_estimated(req, s, rows)

    case s.landing_reserve do
      nil ->
        req

      keep ->
        Map.put(req, :check, Reserve.check(Map.get(req, :check, req.units), req.class, keep))
    end
  end

  #
  # F-1101: the one estimate says too whether a heavy run is short enough for a loan
  # (`lendable`). A run found long stays so while it waits, by either bound.
  defp short_estimated(req, s, rows) do
    {short, lend} = {s.short, lending(s)}
    short? = short != nil and is_map_key(req.units, short.resource)
    lend? = lend != nil and req.class == :heavy and is_map_key(req.units, lend.resource)

    if short? or lend? do
      estimate = Short.estimate(req[:bound], rows, now(s))
      under? = &(req[&1] != false and Short.short?(&2, estimate))
      req = Map.put(req, :estimate, estimate)

      req =
        if lend?,
          do: Map.merge(req, %{lendable: under?.(:lendable, lend.lend), lent: false}),
          else: req

      req = if short?, do: Map.put(req, :short, under?.(:short, short)), else: req
      if short?, do: Map.put(req, :check, Short.check(req, short)), else: req
    else
      req
    end
  end

  defp lending(%{landing_reserve: %{lend: _} = keep}), do: keep
  defp lending(_s), do: nil

  # The keys whose leases' times a pass estimates by: a request waiting as short (`reestimate/2`),
  # and a pool request that this host as a member would take a kept unit for (`on_member/3`).
  defp estimated_keys(%{pool: pool} = s, reqs) do
    units = if pool && pool.workstation, do: pool.workstation.units, else: %{}
    kept = for %{resource: r} <- [s.short, lending(s)], do: r
    member? = Enum.any?(kept, &is_map_key(units, &1))

    for req <- reqs,
        req[:key] != nil,
        short?(req) or (member? and req.host == :pool),
        uniq: true,
        do: req.key
  end

  # ShortSlot.tla's Overrun reads the queue too: before each grant a queued request taken as
  # short is estimated again, so once a lease of its key passed its estimate it waits as long,
  # and several asks of a key that queued together are not each a wrong guess. Only short
  # ones: a long request never turns short while it waits.
  defp reestimate(s, r) do
    entries =
      for %{req: req} = e <- s.entries do
        if short?(req),
          do: %{e | req: estimated(req, s, Map.get(r.times, req[:key], []))},
          else: e
      end

    %{s | entries: entries}
  end

  # Taken as short by a bound: `short:`'s, or a loan's (F-1101).
  defp short?(req), do: req[:short] == true or req[:lendable] == true

  defp unknown_bound(nil), do: {:ok, nil}
  defp unknown_bound(ms) when is_integer(ms) and ms > 0, do: {:ok, ms}
  defp unknown_bound(_bad), do: {:stop, {:bad, :unknown_bound}}

  defp heal(nil), do: {:ok, nil}
  defp heal(ms) when is_integer(ms) and ms >= 0, do: {:ok, ms}
  defp heal(_bad), do: {:stop, {:bad, :heal}}

  # F-1027: a name of no pressure file, or a path from nowhere, would be a figure never read.
  defp stall_files(files) when is_map(files) do
    ok? = fn {file, path} ->
      file in [:cpu, :memory, :io] and is_binary(path) and Path.type(path) == :absolute
    end

    if Enum.all?(files, ok?), do: {:ok, files}, else: {:stop, {:bad, :pressure}}
  end

  defp stall_files(_bad), do: {:stop, {:bad, :pressure}}

  # A grace of 0 would keep a place nobody can take; `place_keeps: 0` turns keeping off.
  defp place_grace(ms) when is_integer(ms) and ms > 0, do: {:ok, ms}
  defp place_grace(_bad), do: {:stop, {:bad, :place_grace}}

  defp place_keeps(n) when is_integer(n) and n >= 0, do: {:ok, n}
  defp place_keeps(_bad), do: {:stop, {:bad, :place_keeps}}

  # F-668: `hold_grace:` (ms) and `landing_run:` (grants), each a positive integer.
  defp positive(opts, key, default) do
    case Keyword.get(opts, key, default) do
      n when is_integer(n) and n > 0 -> {:ok, n}
      _bad -> {:stop, {:bad, key}}
    end
  end

  # The kept slot (F-438): checked against the declared capacities.
  defp short(opts, capacity) do
    case Short.new(opts, capacity) do
      :bad -> {:stop, {:bad, :short}}
      ok -> ok
    end
  end

  # The slots kept for landings (F-672): checked against the declared capacities and `short:`.
  defp landing_reserve(opts, capacity, short) do
    case Reserve.new(opts, capacity, short) do
      :bad -> {:stop, {:bad, :landing_reserve}}
      ok -> ok
    end
  end

  # A pool host takes only pool requests, and the pool takes none of a named host's slots, so
  # the two never count one host twice (F-370).
  defp host_of(%{where: :pool}, %{pool: nil}), do: {:refused, :no_pool}
  defp host_of(%{where: :pool}, _s), do: {:ok, :pool}

  defp host_of(%{where: %{host: host}}, s) when is_binary(host) do
    if s.pool && host in s.pool.hosts, do: {:refused, {:pool_host, host}}, else: {:ok, host}
  end

  defp host_of(%{where: _}, _s), do: {:refused, {:bad, :where}}
  defp host_of(_req, s), do: {:ok, s.host}

  # A pool request's needs (`Pool.Place.needs/1`, F-369's shape), its run's history key, and
  # its run's name (F-399), its copy's key (F-400) and whether it is alone (F-402).
  defp pool_fields(req, :pool, s) do
    {run, copy, alone} = {req[:run], req[:copy], Map.get(req, :alone, false)}
    local = req[:local]

    case {Place.needs(req[:needs]), req[:key]} do
      {:bad, _} ->
        {:refused, {:bad, :needs}}

      {{:bad, :share}, _} ->
        {:refused, {:bad, :share}}

      {{:ok, _}, key} when not (is_nil(key) or is_binary(key)) ->
        {:refused, {:bad, :key}}

      {{:ok, needs}, key} ->
        cond do
          not name?(run) ->
            {:refused, {:bad, :run}}

          not name?(copy) ->
            {:refused, {:bad, :copy}}

          not is_boolean(alone) ->
            {:refused, {:bad, :alone}}

          not local?(local, s) ->
            {:refused, {:bad, :local}}

          not is_boolean(Map.get(req, :now, false)) ->
            {:refused, {:bad, :now}}

          true ->
            fields = %{needs: needs, key: key, run: run, copy: copy, alone: alone, local: local}
            {:ok, req |> Map.put_new(:now, false) |> Map.merge(fields)}
        end
    end
  end

  defp pool_fields(%{now: true}, _host, _s), do: {:refused, {:bad, :now}}
  defp pool_fields(req, _host, _s), do: {:ok, Map.put(req, :now, false)}

  # The holder on this host (F-619), or a pool host with the holder there (F-891), whose lease its
  # host's silence never releases (`Pool.own?/1`).
  defp local?(nil, _s), do: true
  defp local?({kind, key}, _s), do: is_binary(kind) and is_binary(key)

  defp local?(%{host: host, holder: {_, key}} = local, s),
    do:
      map_size(local) == 2 and name?(host) and host not in [nil, s.host] and is_binary(key) and
        Pool.own?(local)

  defp local?(_local, _s), do: false

  defp name?(name), do: is_nil(name) or (is_binary(name) and name != "")

  # HostSlots.tla's grant reads and takes only its own host's slot. On this host a unit is
  # the resource of its name. On another a resource declared per host is that host's, and
  # the rest (a seat, a lock) are shared; a request there that would take nothing of that
  # host's is refused, so it never falls back on this host's slot.
  # A pool request's units are the shared ones beside its host's room (a landing's lock): a
  # name declared per host is a host's slot, which the pool does not take.
  defp resolve(units, :pool, s) do
    case Enum.find(
           Map.keys(units),
           &(MapSet.member?(s.per_host, &1) or not is_map_key(s.capacity, &1))
         ) do
      nil -> {:ok, units}
      bad -> {:refused, {:unknown_resource, bad}}
    end
  end

  defp resolve(units, host, %{host: host} = s) do
    case Enum.find(Map.keys(units), &(not Map.has_key?(s.capacity, &1))) do
      nil -> {:ok, units}
      bad -> {:refused, {:unknown_resource, bad}}
    end
  end

  defp resolve(units, host, s) do
    resolved =
      Enum.map(units, fn {r, n} ->
        if MapSet.member?(s.per_host, r), do: {key({r, host}), n, {r, host}}, else: {r, n, r}
      end)

    cond do
      missing = Enum.find(resolved, fn {k, _, _} -> not Map.has_key?(s.capacity, k) end) ->
        {:refused, {:unknown_resource, elem(missing, 2)}}

      not Enum.any?(resolved, &match?({_, _, {_, ^host}}, &1)) ->
        {:refused, {:unknown_host, host}}

      true ->
        {:ok, Map.new(resolved, fn {k, n, _} -> {k, n} end)}
    end
  end

  # A caller on this node that has died; the monitor tells of any other.
  defp gone?(pid) when node(pid) == node(), do: not Process.alive?(pid)
  defp gone?(_pid), do: false

  # F-729: what holds entry `e`, as the pass the grant makes reads it. A lander row the grant
  # skips (`waits?/2`) is held by its gone holder, or by a stop's drain.
  defp held_by(s, e, p) do
    held = own_held(s, e.req)

    cond do
      held -> held
      waits?(s, e) -> queue_why(s, e, p)
      s.draining -> :stopping
      true -> :no_holder
    end
  end

  # The grant's own reason, a loan's where the units kept for landings have a part in it (F-1101).
  # A pool request's is its member's (`ws_full/5`).
  defp queue_why(s, e, p) do
    %{req: req} = e = if s.lend, do: loaned(e, s, p), else: e

    with {:full, keys} <- Queue.why_not(e, p.waiting, p.held, s.capacity, p.why, p.turn) do
      check = Map.get(req, :check, req.units)
      reserved = Queue.reserved(p.waiting, req.class, p.held, s.capacity, p.turn)
      leases = s.read.leases
      why = req.host == s.host && kept_why(s, req, check, leases, p.held, reserved)
      {:full, why || keys}
    end
  end

  defp wait_line(s, %{req: req} = e, t, why) do
    to =
      cond do
        req.host != :pool -> [req.host]
        s.pool.workstation -> s.pool.hosts ++ [s.host]
        true -> s.pool.hosts
      end

    %{
      id: req.id,
      class: req.class,
      owner: req.module,
      place: req[:place],
      age: t - e.asked_at,
      to: to,
      why: why
    }
  end

  defp lease_line(s, row, t) do
    %{
      fence: row.id,
      request: row.request_id,
      run: row.run,
      class: class(row.class),
      owner: row.module,
      holder: row.holder,
      pid: pid(row.holder),
      host: lease_host(s, row),
      units: row.units,
      age: t - row.decided_at,
      lost_at: row.lost_at,
      end_asked: row.end_asked,
      lent: row.lent == true,
      waits_for: if(row.lost_at && Pool.own?(row), do: {:host, row.host})
    }
  end

  # F-982: a class a later build wrote is shown by its text; its lease holds its units as any.
  defp class(text),
    do: Enum.find(Queue.classes(), {:unknown, text}, &(Atom.to_string(&1) == text))

  # A run's holder key is its wrapper's `"<pid> <start>"` (`Runs.Plug`).
  defp pid({"run", key}) do
    case Integer.parse(key) do
      {pid, " " <> _start} -> pid
      _ -> nil
    end
  end

  defp pid(_holder), do: nil

  # A local grant names no host: its units name another host's (`key/1`), or it is this host's.
  defp lease_host(s, %{host: nil, units: units}),
    do: Enum.find_value(Map.keys(units || %{}), s.host, &unit_host/1)

  defp lease_host(_s, row), do: row.host

  defp unit_host(key) do
    case String.split(key, "@", parts: 2) do
      [_name, host] -> host
      [_name] -> nil
    end
  end

  defp shown?(line, f) do
    f[:class] in [nil, line.class] and f[:owner] in [nil, line.owner] and
      (f[:host] == nil or f[:host] in Map.get(line, :to, [line[:host]]))
  end

  # This host and each host a resource names: their declared units and what the leases take.
  defp local_lines(s, held, out, landing) do
    vetoes =
      for class <- Queue.classes(),
          veto = Pressure.veto(s.pressure, class, aged: false, landing: landing),
          into: %{},
          do: {class, veto}

    for host <- [s.host | s.hosts] do
      units =
        for {key, n} <- s.capacity,
            is_binary(key),
            (unit_host(key) || s.host) == host,
            into: %{},
            do: {key, %{declared: n, taken: Map.get(held, key, 0)}}

      line =
        Map.merge(paused_line(host, out), %{host: host, state: state(host, out), units: units})

      if host == s.host,
        do: Map.merge(line, %{pressure: pressure_line(s), vetoes: vetoes}),
        else: line
    end
  end

  defp pressure_line(s),
    do: %{level: s.pressure.level, reading: s.pressure.reading, free: s.pressure.free}

  # Each pool host as the grant reads its beat (`Scheduler.Pool.members/6`).
  defp pool_lines(%{pool: nil}, _beats, _rows, _out, _t), do: []

  defp pool_lines(s, beats, rows, out, t) do
    by_host = Map.new(beats, &{&1.host, &1})

    for m <- Pool.members(beats, rows, s.pool.hosts, t, s.away) do
      beat = by_host[m.name]

      state =
        cond do
          m[:out] == nil -> state(m.name, out)
          beat == nil or t >= beat.expires_at -> held_or(m.name, out, :lost)
          true -> held_or(m.name, out, :away)
        end

      Map.merge(paused_line(m.name, out), %{
        host: m.name,
        state: state,
        has: Map.get(s.pool.has, m.name, []),
        veto: m[:veto],
        room: Map.take(m, [:cores, :mem, :free_cores, :free_mem, :granted])
      })
    end
  end

  defp paused_line(host, out),
    do: %{
      held: out.held[host],
      held_by: out.holds[host][:held_by],
      held_since: out.holds[host][:since],
      own: out.holds[host][:own] == true,
      quiet: out.quiet[host],
      lifted: out.lifted[host]
    }

  defp state(host, out),
    do: held_or(host, out, if(is_map_key(out.lifted, host), do: :lifted, else: :ready))

  defp held_or(host, out, state) do
    cond do
      Map.has_key?(out.held, host) -> :held
      Map.has_key?(out.quiet, host) -> :quiet
      true -> state
    end
  end

  # Pressure is read on this host alone: another host's is taken as `ok` (F-292), and its
  # runs are bounded by its slots.
  defp bars?(%{host: host} = s, %{host: host, class: class}),
    do: Pressure.bars?(s.pressure.level, class)

  defp bars?(_s, _req), do: false

  # What holds queued entry `e` on this host now (F-648): its class's level, or a heavy run's
  # own once it waited half its wait, then free memory for a heavy run; `landing` says a
  # landing holds a lease here. Another host's request is held by neither.
  defp veto(%{host: host} = s, %{req: %{host: host, class: class}} = e, landing),
    do: Pressure.veto(s.pressure, class, aged: aged?(s, e), landing: landing)

  defp veto(_s, _e, _landing), do: nil

  defp cue_level(s),
    do: s.notify.(%{topic: "scheduler:#{s.host}", pressure: s.pressure.level, ids: []})

  # Free memory is read beside each sample where a path is set; one not read changes nothing.
  defp read_free(%{meminfo: nil} = s), do: s

  defp read_free(s) do
    case Pressure.meminfo(s.meminfo) do
      {:ok, m} -> %{s | pressure: Pressure.free(s.pressure, m, now(s))}
      {:unknown, reason} -> %{s | unread: s.unread || reason}
    end
  end

  defp meminfo_default(pressure),
    do: if(Keyword.get(pressure, :source, :none) == :psi, do: "/proc/meminfo")

  # The declared capacities by key, and the names declared per host. `{name, host}` of this
  # host is its plain name.
  defp capacity(resources, host) when is_map(resources) do
    keyed =
      Enum.map(resources, fn
        {{r, ^host}, n} -> {r, n, nil}
        {{r, h}, n} -> {{r, h}, n, r}
        {r, n} -> {r, n, nil}
      end)

    keys = Enum.map(keyed, fn {k, _, _} -> k end)

    if Enum.all?(keyed, fn {k, n, _} -> is_integer(n) and n >= 0 and key?(k) end) and
         length(Enum.uniq(Enum.map(keys, &key/1))) == length(keys) do
      per_host = MapSet.new(for {_, _, r} <- keyed, r, do: r)
      {:ok, {Map.new(keyed, fn {k, n, _} -> {key(k), n} end), per_host}}
    else
      {:stop, {:bad, :resources}}
    end
  end

  defp capacity(_resources, _host), do: {:stop, {:bad, :resources}}

  # The pool (F-370): its hosts' names, the reads of their beats and of a key's history, and
  # the bound past which an expired host's leases are released.
  defp pool(nil), do: {:ok, nil}

  defp pool(opts) when is_list(opts) or is_map(opts) do
    defaults = %{
      links: fn -> [] end,
      history: fn _ -> [] end,
      lost: @lost,
      interval: @beat_interval,
      has: %{},
      runs: %{},
      workstation: nil,
      quiet: %{},
      time_zone_database: nil,
      whole_after: @whole_after
    }

    p = Map.merge(defaults, Map.new(opts))

    keys = [
      :hosts,
      :beats,
      :links,
      :history,
      :lost,
      :interval,
      :has,
      :runs,
      :workstation,
      :quiet,
      :time_zone_database,
      :whole_after
    ]

    if is_list(p[:hosts]) and Enum.all?(p.hosts, &key?/1) and is_function(p[:beats], 0) and
         is_function(p.links, 0) and
         is_function(p.history, 1) and is_integer(p.lost) and p.lost > 0 and
         is_integer(p.interval) and p.interval > 0 and has?(p.has) and
         runs?(p.runs) and member?(p.workstation) and is_map(p.quiet) and
         is_atom(p.time_zone_database) and is_integer(p.whole_after) and p.whole_after > 0,
       do: {:ok, Map.take(p, keys)},
       else: {:stop, {:bad, :pool}}
  end

  defp pool(_opts), do: {:stop, {:bad, :pool}}

  # F-621: each member's windows, by the zone database given, and an `interval:`: nothing cues a
  # window's end, so the tick grants a request that waited only on it, should the edge's timer not
  # (`HostQuiet.tla`'s `WakeAfterWindow`, `Break_HostQuiet_NoTick`).
  defp quiet(nil, _host, _interval), do: :ok

  defp quiet(pool, host, interval) do
    members = pool.hosts ++ if(pool.workstation, do: [host], else: [])

    Enum.find_value(pool.quiet, :ok, fn {name, windows} ->
      why =
        cond do
          name not in members -> :not_member
          (bad = Quiet.check(windows, pool.time_zone_database)) != :ok -> elem(bad, 1)
          windows != [] and interval == nil -> :no_interval
          true -> nil
        end

      if why, do: {:stop, {:bad, :quiet, {name, why}}}
    end)
  end

  # This host as a member (F-619): what it offers a run, and the units a grant here takes.
  defp member?(nil), do: true

  defp member?(%{os: os, cores: cores, mem: mem, has: has, units: units} = ws),
    do:
      os in ["linux", "darwin"] and is_boolean(Map.get(ws, :other_hosts, false)) and
        is_integer(cores) and cores > 0 and is_integer(mem) and
        mem >= 0 and Place.labels?(has) and is_map(units) and map_size(units) > 0 and
        Enum.all?(units, fn {r, n} -> key?(r) and is_integer(n) and n > 0 end)

  defp member?(_ws), do: false

  # The member's units are this host's resources, by their plain names.
  defp member_units(%{workstation: %{units: units}}, capacity) do
    if Enum.all?(Map.keys(units), &is_map_key(capacity, &1)),
      do: :ok,
      else: {:stop, {:bad, :pool}}
  end

  defp member_units(_pool, _capacity), do: :ok

  # Each pool host's labels (F-613), by its name.
  defp has?(has),
    do:
      is_map(has) and
        Enum.all?(has, fn {name, labels} -> key?(name) and Place.labels?(labels) end)

  # F-820: each pool host's most runs at once, a positive integer.
  defp runs?(runs),
    do:
      is_map(runs) and Enum.all?(runs, fn {name, n} -> key?(name) and is_integer(n) and n > 0 end)

  # The other hosts it leases for: those of a `{name, host}` resource, checked by `capacity/2`.
  defp hosts(resources, host),
    do: Enum.uniq(for {{_, h}, _} <- resources, h != host, do: h)

  defp key?({r, h}), do: key?(r) and key?(h)
  defp key?(name), do: is_binary(name) and name != "" and not (name =~ "@")

  @doc """
  A resource's key as a lease row's `units` names it: a name as it is, another host's
  resource `{name, host}` as `"<name>@<host>"`.

      iex> CodingAgentFramework.Scheduler.key({"slot", "mac"})
      "slot@mac"
      iex> CodingAgentFramework.Scheduler.key("seat")
      "seat"
  """
  @spec key(String.t() | {String.t(), String.t()}) :: String.t()
  def key({name, host}), do: name <> "@" <> host
  def key(name) when is_binary(name), do: name

  defp spent(_s, %{account: nil}), do: nil

  defp spent(s, %{account: account}) do
    with {:spent, retry_at} <- room(s, account), do: retry_at, else: (_room_or_unread -> nil)
  end

  defp room(s, account) do
    case s.allowance.(account) do
      {:spent, retry_at} -> {:spent, retry_at}
      :room -> :room
      _no_answer -> :unread
    end
  end

  defp position(s, e), do: Queue.position(s.entries, e, s.rot, now(s), s.age)

  defp sample(%{source: :psi, psi: dir, psi_files: files}), do: Pressure.psi(dir, files)
  defp sample(%{source: {:level, read}}), do: with({:ok, n} <- read.(), do: {:ok, {:level, n}})

  defp window(s), do: s.pressure.opts[:window]

  # A pressure refusal names the level and the reading that set it, so a row says what was read.
  defp barred(s), do: {:pressure, s.pressure.level, s.pressure.reading}

  defp kind({:pressure, _level, _reading}), do: :pressure
  defp kind({:no_member, _reasons}), do: :no_member
  defp kind({:held, _why}), do: :held
  defp kind({:memory, _reading}), do: :memory
  defp kind(reason), do: reason

  defp by_class(%{} = map, class), do: Map.fetch!(map, class)
  defp by_class(n, _class), do: n

  # Cued as every other write of a lease is: a level's cue names no row, so nothing else would
  # show it (F-905).
  defp unknown_since(s, id, at) do
    Table.unknown(s.db, id, at)
    announce(s, id)
  end

  defp announce(s, id), do: s.notify.(%{topic: "scheduler:#{s.host}", ids: [id]})

  # A release that this call made is announced; one that leaves a held pool host no lease says
  # it drained (F-716).
  defp released(s, :released, id) do
    announce(s, id)
    with %{host: host} when is_binary(host) <- Table.get(s.db, id), do: drained(s, host)
    :ok
  end

  defp released(_s, :already, _id), do: :ok

  # `Pool.tla`'s Drained, said once: at the hold of a host with no lease, or at the release of
  # its last one. A held pool host is granted nothing, so no lease comes between.
  defp drained(s, host) do
    held = Enum.any?(Table.held_hosts(s.db), &(&1.host == host))

    if held and drain_of(s, host).state == :drained,
      do: s.notify.(%{topic: "scheduler:#{s.host}", drained: host, ids: []})
  end

  # Only a remote pool host is said drained: this host takes its own work while held, and the
  # leases of a host a resource names are not counted by host.
  defp drain_of(%{pool: %{hosts: hosts}} = s, host) do
    if host in hosts do
      case Table.open_on(s.db, host) do
        0 -> %{state: :drained, open: 0}
        n -> %{state: :draining, open: n}
      end
    else
      %{state: nil, open: nil}
    end
  end

  defp drain_of(_s, _host), do: %{state: nil, open: nil}

  defp now(s), do: s.clock.()

  # A queued request's deadline lives only in this process, so a step of the OS clock does not
  # move it; its timer is on the same time.
  defp mono, do: System.monotonic_time(:millisecond)
end
