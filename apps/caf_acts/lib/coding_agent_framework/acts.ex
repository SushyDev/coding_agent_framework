defmodule CodingAgentFramework.Acts do
  @moduledoc """
  One ledger of acts (`docs/design.md`, "The parts"; `model/tla/Claim.tla`): an actor's act on
  a target's state, written before it acts, once per state, settled after, closed as
  interrupted when a restart cut it, with a cue. An agent's fix, the operator's act and a
  recovery take their claim here; a start takes a row with no state (each call is an act of its
  own), settled by its answer (`answered/4`); a raised error is a record. The fault ledger is
  `faults/2` and the same cue.

  One process owns the table (`CodingAgentFramework.Acts.Table`) and writes it; the embedding
  app's supervision tree starts it. Each answer is `{:ok, …}`, `{:refused, reason}` or, when
  the call itself ends without an answer, `{:unknown, reason}`. Nothing retries or waits.

  **A row's status** is one of `skipped` (a state seen and not acted on, which a claim sets
  aside: `Recoveries`' sample too old), `claimed` (written before the act), `acted` (the act ran;
  its outcome waits for a later reading), `settled` (with an `outcome`: `recovered`, `failed`,
  `unknown`, `verified` or `not_verified`) and `interrupted` (a restart cut it before its act;
  never acted on). A settled or interrupted row is never reopened, and its state stays claimed:
  a second claim is refused `{:already_claimed, by}`, a claim of an open one `{:claimed, by}`.
  Only a claim with `over:` takes such a row over (`claim/6`).
  But a caller whose act was refused before it acted may settle its row with `free: true`
  (F-231, `Claim.tla`'s Free): settled `failed` or `not_verified` with no act's time, it has
  nothing to repeat or guard, so a later claim of its state is taken, and the old row stays as
  a record, its state moved into its detail as `state`. A refusal that waits on a person
  (`Recoveries`' `repeating`) keeps its state, so the next sample does not act and ask again.
  An end is the one act that takes a settled row of its state over (`claim/6`'s `over:`,
  F-631): a stop that ran but was not confirmed must not leave a delegate that nothing ends.

  **A restart** opens the table with a new `start_id` (made once per framework start by the
  embedding app): every row still `claimed` that another start wrote is closed `interrupted`.
  A caller that restarts within one start closes its own with `interrupt/2`, and the claims it
  held for a person (a healer taking a person's act, F-192).

  **Cues.** After each write it calls `notify` with `%{topic: "acts:<host>:<instance>", ids:
  ids}`, the topic of the `Tracker`'s source made from `Acts.Table.meta/0`.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> alias CodingAgentFramework.Acts
      iex> {:ok, acts} = Acts.start_link(db: Path.join(dir, "acts.db"), start_id: "s1",
      ...>   host: "laptop", instance: "a")
      iex> {:ok, id} = Acts.claim(acts, "app-main", "app-fix", %{epoch: 1}, :interrupt)
      iex> Acts.claim(acts, "operator", "app-fix", %{epoch: 1}, :resume)
      {:refused, {:claimed, "app-main"}}
      iex> Acts.settle(acts, id, :verified)
      {:ok, :verified}
      iex> Acts.claim(acts, "operator", "app-fix", %{epoch: 1}, :resume)
      {:refused, {:already_claimed, "app-main"}}
  """

  use GenServer

  alias CodingAgentFramework.Store.Skip
  alias CodingAgentFramework.Acts.Table
  alias CodingAgentFramework.Store

  require Logger

  @timeout 5_000
  # How soon the cut of an earlier start's claims goes on after a busy store (F-810).
  @cut 5_000
  @open ~w(claimed acted)
  # Every status a row can have: a new one is added here.
  @statuses ~w(claimed acted settled interrupted skipped)a
  @outcomes ~w(recovered failed unknown verified not_verified)a
  # The outcomes the fault ledger shows, beside every interrupted row.
  @faults ~w(failed unknown not_verified)
  # What a caller may set on its row, beside the status and outcome.
  @fields ~w(reason answer detail)a

  @type id :: integer
  @type answer(ok) :: {:ok, ok} | {:refused, term} | {:unknown, term}

  @doc """
  Starts the writer. Options: `db` (the SQLite file), `start_id`, `host` and `instance` (its
  cue's topic), and optionally `notify`, `clock` (a function answering the time in ms) and
  `claims` (the file of the claims table `Acts` replaced, whose rows it takes, F-126). Opening
  takes the rows of the replaced tables, then closes the rows of other starts still `claimed`.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `acts:<host>:<instance>`.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(acts:*:*)

  @doc """
  Claims `target` in `state` for `act` by `actor`: writes its row `claimed` before the act.
  Refused `{:claimed, by}` while another claim of that state is open, and `{:already_claimed,
  by}` once one has ended, but for one settled with `free: true` (`settle/5`, F-231), whose
  state is free again. A `skipped` row of the state is set aside as a record, its state moved
  into its detail as `state`, and the claim is a row of its own. So every claim has a greater id
  than each row before it (`ActsCut.tla`), which `interrupt/3`'s `upto:` stands on.
  Option `detail:` is written on the row with the claim, so a reader knows the act's kind
  before it runs: the operator's forced end, `%{force: true}` (F-172). Option `healer:` names
  the process that takes a person's act for them (F-192): it is written in the detail as
  `healer`, beside a map `detail:`, so that process's restart closes the claim it cut
  (`interrupt/2`).

  Option `over:` takes an ended row of the state over, so an end always has a way out (F-631,
  `StopClaim.tla`'s Over): `:unverified`, a row of the same act settled `not_verified` or
  `unknown` (an end that acted but could not confirm its stop) or `interrupted`; `:settled`, any
  settled or interrupted row (the operator's forced end). That row stays as a record, its state
  moved into its detail as `state`, and the claim is taken. An open row still refuses
  `{:claimed, by}`. The act of an `interrupted` row may still run beside the claim that took it
  over (F-952). So `over:` is for an act that does nothing a second time, as an end that names
  the process it ends (`Sessions.stop/3`'s `run:`).

  Option `caller_deadline:` (wall-clock ms on this process's `clock:`, F-828, `Menu.tla`'s
  ActsClaim): a claim this process reads at or past it answers `{:refused, :caller_gone}` and
  writes nothing, since its caller may have given up on it already. A caller whose call ended
  unknown reads its row back by its state (`rows/3`).

      Acts.claim(acts, "sam", "app-main", "absent_main:app-main:7", :resume,
        healer: "absent_mains:laptop")
      #=> {:ok, 12}

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> alias CodingAgentFramework.Acts
      iex> {:ok, acts} = Acts.start_link(db: Path.join(dir, "over.db"), start_id: "s1",
      ...>   host: "laptop", instance: "a")
      iex> {:ok, id} = Acts.claim(acts, "app-main", "app-unit", %{offset: 9}, :end)
      iex> Acts.settle(acts, id, :not_verified, acted: true)
      {:ok, :not_verified}
      iex> Acts.claim(acts, "app-main", "app-unit", %{offset: 9}, :end)
      {:refused, {:already_claimed, "app-main"}}
      iex> {:ok, _} = Acts.claim(acts, "app-main", "app-unit", %{offset: 9}, :end,
      ...>   over: :unverified)
  """
  @spec claim(GenServer.server(), String.t(), String.t(), term, atom | String.t(), keyword) ::
          answer(id)
  def claim(acts, actor, target, state, act, opts \\ []) do
    row = row(actor, target, state, act)
    over = Keyword.get(opts, :over)

    detail =
      case {opts[:detail], opts[:healer]} do
        {d, nil} -> d
        {d, healer} when is_map(d) or is_nil(d) -> Map.put(d || %{}, :healer, healer)
      end

    row = if detail, do: Map.put(row, :detail, Store.text(detail)), else: row

    deadline = Keyword.get(opts, :caller_deadline)

    cond do
      over not in [nil, :unverified, :settled] -> {:refused, {:bad, :over}}
      not (is_nil(deadline) or is_integer(deadline)) -> {:refused, {:bad, :caller_deadline}}
      true -> call(acts, {:claim, row, over, deadline}, opts)
    end
  end

  @doc """
  A fix under its claim (F-569, `Team.tla`'s ClaimTaken, `DelegateClaim.tla`): the one way
  every path acts on a target's state, a parent's tool and a person's answer in the inbox
  alike. It reads the state with `by.state`, checks it with `by.check` (a fix the state
  refuses takes no claim, F-149), claims it for `act` by `actor`, acts with `by.fix`, and
  settles the claim by the state read after: `verified` when the act answered ok and the state
  moved, or no longer reads (a waiting start its leave refused), else `not_verified`. A refused act acted on nothing, so its state is freed
  (`settle/5`'s `free: true`, F-231). A read with no answer claims nothing; it is written as
  an act of its own, outcome `unknown`, so the ledger shows the call (F-269's new-2).

  `by` holds three functions: `state` (no argument; `{:ok, state}`), `check` (the state; `:ok`
  or the answer to give instead) and `fix` (the state; the act's answer). `opts` go to
  `claim/6` (`detail:`, and an end's `over:`), but for `claimed:`, a function given the claim's
  id once it is taken and before the act (F-709, `Later.tla`'s Claim): an agent's `end` answers
  then, and its outcome comes as a message. Answers `{:ok, %{done: done, claim: id, settled: settled}}` for the
  act's `{:ok, done}`, else the answer of the step that stopped: a refused claim is
  `{:refused, {:claimed, by}}` or `{:refused, {:already_claimed, by}}`.

      Acts.fix(acts, "app-main", "app-unit-review", "end", %{
        state: fn -> Delegates.fix_state(delegates, "app-main", "app-unit-review") end,
        check: &Delegates.fix_check(:end, &1),
        fix: &Delegates.fix(delegates, "app-main", "app-unit-review", :end, &1)
      })
      #=> {:ok, %{done: :stopped, claim: 12, settled: {:ok, :not_verified}}}
  """
  @spec fix(GenServer.server(), String.t(), String.t(), atom | String.t(), map, keyword) ::
          answer(map) | term
  def fix(acts, actor, target, act, by, opts \\ []) do
    {claimed, opts} = Keyword.pop(opts, :claimed, fn _id -> :ok end)

    with {:ok, state} <- read(acts, actor, target, act, by.state.()),
         :ok <- by.check.(state),
         {:ok, claim} <- claim(acts, actor, target, state, act, opts) do
      claimed.(claim)
      outcome = by.fix.(state)

      verdict =
        case {outcome, by.state.()} do
          {{:ok, _}, {:ok, read}} when read != state -> :verified
          {{:ok, _}, {:refused, _gone}} -> :verified
          _ -> :not_verified
        end

      acted = not match?({:refused, _}, outcome)
      settled = settle(acts, claim, verdict, answer: outcome, acted: acted, free: not acted)

      case outcome do
        {:ok, done} -> {:ok, %{done: done, claim: claim, settled: settled}}
        other -> other
      end
    end
  end

  defp read(acts, actor, target, act, {:unknown, why} = unknown) do
    record(acts, actor, target, act, :unknown, reason: why, detail: %{step: "state"})
    unknown
  end

  defp read(_acts, _actor, _target, _act, read), do: read

  @doc """
  Writes a state seen and not acted on as `skipped`, with `reason`: a later claim of the state
  sets this row aside (`claim/6`).
  A `skipped` row of the state takes the new reason; any other is refused as `claim/6` is.
  """
  @spec skip(GenServer.server(), String.t(), String.t(), term, atom | String.t(), term, keyword) ::
          answer(id)
  def skip(acts, actor, target, state, act, reason, opts \\ []),
    do: call(acts, {:skip, row(actor, target, state, act), Store.text(reason)}, opts)

  @doc """
  The act ran and its outcome waits for a later reading: a `claimed` row becomes `acted`, with
  `fields` (`reason`, `answer`, `detail`). Refused `{:not_claimed, status}` otherwise.

  A `detail` merges into the claim's and never writes over it (F-192's new-1), so what the
  claim recorded (its symptom's key, the healer taking a person's act) stays on the row beside
  what the act answered: both are read as maps, the claim's keys kept, and a detail that is no
  map is the map's `text`.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> alias CodingAgentFramework.Acts
      iex> {:ok, acts} = Acts.start_link(db: Path.join(dir, "acted.db"), start_id: "s1",
      ...>   host: "laptop", instance: "a")
      iex> {:ok, id} = Acts.claim(acts, "healer:ws", "alpha", "k1", :end, detail: %{symptom: "k1"})
      iex> Acts.acted(acts, id, answer: "sent", detail: %{group: 7, symptom: "other"})
      {:ok, :acted}
      iex> {:ok, %{detail: detail}} = Acts.get(acts, id)
      iex> detail
      ~s({"group":7,"symptom":"k1"})
  """
  @spec acted(GenServer.server(), id, keyword, keyword) :: answer(:acted)
  def acted(acts, id, fields \\ [], opts \\ []), do: call(acts, {:acted, id, dump(fields)}, opts)

  @doc """
  Sets `key` of an open row's detail to `value`, or removes it when `value` is nil (F-589): what
  the act waits on now, kept on its row while it waits, such as a move's resume waiting out a
  loaded scope. The other keys stay. A write that changes nothing makes no write and no cue.
  Answers `{:ok, :noted}`; refused `{:not_open, status}` for an ended row, `:unknown_act` for
  none.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> alias CodingAgentFramework.Acts
      iex> {:ok, acts} = Acts.start_link(db: Path.join(dir, "note.db"), start_id: "s1",
      ...>   host: "laptop", instance: "a")
      iex> {:ok, id} = Acts.claim(acts, "operator", "app-main", 1, :move, detail: %{to: "work"})
      iex> Acts.note(acts, id, :waits_on, %{scope_loaded: "caf-0a1b2c3d4e5f-app-main"})
      {:ok, :noted}
      iex> {:ok, %{detail: detail}} = Acts.get(acts, id)
      iex> detail
      ~s({"to":"work","waits_on":{"scope_loaded":"caf-0a1b2c3d4e5f-app-main"}})
      iex> Acts.note(acts, id, :waits_on, nil)
      {:ok, :noted}
      iex> {:ok, %{detail: detail}} = Acts.get(acts, id)
      iex> detail
      ~s({"to":"work"})
  """
  @spec note(GenServer.server(), id, atom | String.t(), term, keyword) :: answer(:noted)
  def note(acts, id, key, value, opts \\ []),
    do: call(acts, {:note, id, to_string(key), value}, opts)

  @doc """
  Ends an open row (`claimed` or `acted`) with `outcome`, one of #{inspect(@outcomes)}, and
  `fields` (`reason`, `answer`, `detail`; `acted: true` stamps the act's time on a row that had
  none). Refused `{:not_open, status}` for an ended row, `:unknown_act` for none.

  `free: true` (F-231, `Claim.tla`'s Free) is a caller's word that its act was refused before it
  acted: a row settled `failed` or `not_verified` with no act's time then leaves its state
  free, so the next claim of that state is taken. The row stays as a record, its state moved
  into its detail as `state`. Without it, as for a row a person must look at first, the state
  stays claimed; a row with an act's time keeps it whatever is asked.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> alias CodingAgentFramework.Acts
      iex> {:ok, acts} = Acts.start_link(db: Path.join(dir, "free.db"), start_id: "s1",
      ...>   host: "laptop", instance: "a")
      iex> {:ok, id} = Acts.claim(acts, "operator", "app-api", %{report: "queued"}, :stop)
      iex> Acts.settle(acts, id, :not_verified, answer: {:refused, :queued}, free: true)
      {:ok, :not_verified}
      iex> {:ok, _} = Acts.claim(acts, "operator", "app-api", %{report: "queued"}, :stop)
  """
  @spec settle(GenServer.server(), id, atom, keyword, keyword) :: answer(atom)
  def settle(acts, id, outcome, fields \\ [], opts \\ []) when outcome in @outcomes do
    acted = Keyword.get(fields, :acted, false)
    free = Keyword.get(fields, :free, false) == true and outcome in [:failed, :not_verified]
    call(acts, {:settle, id, outcome, dump(fields), acted, free}, opts)
  end

  @doc """
  Settles open row `id` by the answer of the act it claimed, one rule for every part: `{:ok,
  _}` is `verified`; `{:refused, reason}` is `failed`, with the reason and no act's time (a
  refusal acts on nothing); `{:unknown, reason}` is `unknown`, with the reason, since the act
  may have run. `settle/5`'s answer.

      Acts.answered(acts, id, Sessions.start(sessions, "reviewer", account, launch))
      #=> {:ok, :verified}
  """
  @spec answered(GenServer.server(), id, term, keyword) :: answer(atom)
  def answered(acts, id, answer, opts \\ [])
  def answered(acts, id, {:ok, _}, opts), do: settle(acts, id, :verified, [acted: true], opts)

  def answered(acts, id, {:refused, why}, opts),
    do: settle(acts, id, :failed, [reason: why], opts)

  def answered(acts, id, {:unknown, why}, opts),
    do: settle(acts, id, :unknown, [reason: why, acted: true], opts)

  def answered(acts, id, other, opts),
    do: settle(acts, id, :unknown, [reason: {:answer, other}, acted: true], opts)

  @doc """
  Writes an act that takes no claim, already settled: a raised error, or a fact a reader found
  (a person's typed input, F-194). `fields` as `settle/5`'s. Option `state:` keys it, so a fact
  read again after a restart is written once: a second record of `target` in that state is
  refused as `claim/6`'s is, `{:already_claimed, by}`.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> alias CodingAgentFramework.Acts
      iex> {:ok, acts} = Acts.start_link(db: Path.join(dir, "fact.db"), start_id: "s1",
      ...>   host: "laptop", instance: "a")
      iex> {:ok, _} = Acts.record(acts, "person", "app-main", :typed, :verified, [], state: "t:7")
      iex> Acts.record(acts, "person", "app-main", :typed, :verified, [], state: "t:7")
      {:refused, {:already_claimed, "person"}}
  """
  @spec record(
          GenServer.server(),
          String.t(),
          String.t(),
          atom | String.t(),
          atom,
          keyword,
          keyword
        ) ::
          answer(id)
  def record(acts, actor, target, act, outcome, fields \\ [], opts \\ [])
      when outcome in @outcomes,
      do:
        call(acts, {:record, row(actor, target, opts[:state], act), outcome, dump(fields)}, opts)

  @doc """
  Closes the rows still `claimed` that `actor`'s calls held as `interrupted`: its own, and a
  person's that names it as the healer taking the act (`claim/6`'s `healer:`). The actor
  restarted, and the calls that held them are gone. Answers their ids.

  Option `upto:` takes only ids up to it (F-949, `ActsCut.tla`). An actor that may claim before
  its cut is taken reads `newest/2` first, at its start. A cut tried again later, as after a
  busy store, then leaves the claims it made since.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> alias CodingAgentFramework.Acts
      iex> {:ok, acts} = Acts.start_link(db: Path.join(dir, "cut.db"), start_id: "s1",
      ...>   host: "laptop", instance: "a")
      iex> {:ok, own} = Acts.claim(acts, "healer:ws", "alpha", 1, :resume)
      iex> {:ok, sams} = Acts.claim(acts, "sam", "beta", 1, :resume, healer: "healer:ws")
      iex> {:ok, _other} = Acts.claim(acts, "sam", "gamma", 1, :resume, healer: "other:ws")
      iex> {:ok, upto} = Acts.newest(acts)
      iex> {:ok, _live} = Acts.claim(acts, "healer:ws", "delta", 1, :resume)
      iex> Acts.interrupt(acts, "healer:ws", upto: upto) == {:ok, [own, sams]}
      true
  """
  @spec interrupt(GenServer.server(), String.t(), keyword) :: answer([id])
  def interrupt(acts, actor, opts \\ []),
    do: call(acts, {:interrupt, actor, Keyword.get(opts, :upto)}, opts)

  @doc "The newest row's id, 0 with no row: a read, so it does not wait for the write lock."
  @spec newest(GenServer.server(), keyword) :: answer(id)
  def newest(acts, opts \\ []), do: call(acts, :newest, opts)

  @doc """
  A person clears the ended rows with these ids that wait for one: each takes `cleared_at`, once.
  Answers the ids it cleared. Option `at:` (ms) is the clear's time when the person cleared it
  elsewhere first (a healer copying a `remedy` prompt's answer onto its own row, F-183); by
  default it is now.
  """
  @spec clear(GenServer.server(), [id], keyword) :: answer([id])
  def clear(acts, ids, opts \\ []), do: call(acts, {:clear, ids, Keyword.get(opts, :at)}, opts)

  @doc """
  The allow once acts since `since` (ms) whose grant has no end yet (`Table.unended/2`, F-1020):
  what a `Refusals` that starts again must still end.
  """
  @spec unended(GenServer.server(), integer, keyword) :: answer([map])
  def unended(acts, since, opts \\ []), do: call(acts, {:unended, since}, opts)

  @doc "Row `id`, or `{:refused, :unknown_act}`."
  @spec get(GenServer.server(), id, keyword) :: answer(map)
  def get(acts, id, opts \\ []), do: call(acts, {:get, id}, opts)

  @doc """
  The rows whose columns equal `filter`'s values (a list is any of them, nil is NULL), oldest
  first: `rows(acts, actor: "operator", status: ["claimed", "acted"])`. `since: at` keeps the
  rows claimed, acted, ended or cleared at `at` or later, so a reader of a ledger that keeps
  every row reads what changed in its window, not every row (F-126's new-5).
  """
  @spec rows(GenServer.server(), keyword, keyword) :: answer([map])
  def rows(acts, filter \\ [], opts \\ []), do: call(acts, {:rows, filter, false}, opts)

  @doc """
  The id of the newest row within `filter` (as `rows/3`'s) that settled and whose act ran
  (`acted_at` set), or nil for none. An interrupt's state names it (`Team.tla`'s FixActs): a
  claim still under way is not one, nor one let go with no act, nor one a restart cut, since
  its act may have gone (`Claim.tla`'s NoActOnCutOffClaim). Answers as `rows/3` otherwise.

      Acts.newest_acted(acts, target: "app-epic", act: "interrupt")
      #=> {:ok, 31}
  """
  @spec newest_acted(GenServer.server(), keyword, keyword) :: answer(id | nil)
  def newest_acted(acts, filter, opts \\ []) do
    with {:ok, rows} <- rows(acts, Keyword.put(filter, :status, "settled"), opts) do
      {:ok, rows |> Enum.filter(& &1.acted_at) |> Enum.map(& &1.id) |> Enum.max(fn -> nil end)}
    end
  end

  @doc """
  The fault ledger: the rows within `filter` that went wrong, each a fault (`fault?/1`), oldest
  first. A row a person cleared stays in it, with `cleared_at`.
  """
  @spec faults(GenServer.server(), keyword, keyword) :: answer([map])
  def faults(acts, filter \\ [], opts \\ []), do: call(acts, {:rows, filter, true}, opts)

  @doc """
  Whether a row is a fault: interrupted, or settled `failed`, `unknown` or `not_verified`.

      iex> CodingAgentFramework.Acts.fault?(%{status: "settled", outcome: "unknown"})
      true
      iex> CodingAgentFramework.Acts.fault?(%{status: "settled", outcome: "recovered"})
      false
  """
  @spec fault?(map) :: boolean
  def fault?(%{status: "interrupted"}), do: true
  def fault?(%{status: "settled", outcome: outcome}), do: outcome in @faults
  def fault?(_), do: false

  defp claim(s, row, over) do
    # One process writes the table, so nothing claims the state between the row set aside and
    # the second insert. A busy store at that insert leaves the state free, with no claim.
    with {:refused, held} = refused <- insert(s, row, "claimed", nil, "NOTHING") do
      if set_aside(s, row, held, over) == [],
        do: refused,
        else: insert(s, row, "claimed", nil, "NOTHING")
    end
  end

  # `ActsCut.tla`'s ClaimSkipped (F-949): a skipped row is no claim, whoever wrote it.
  defp set_aside(s, row, {:skipped, _}, _over),
    do: aside(s, "target = ?1 AND state = ?2 AND status = 'skipped'", [row.target, row.state])

  defp set_aside(s, row, {:already_claimed, _}, over) when over != nil, do: over(s, row, over)
  defp set_aside(_s, _row, _held, _over), do: []

  defp row(actor, target, state, act),
    do: %{actor: actor, target: target, state: Store.text(state), act: Store.text(act)}

  defp dump(fields), do: for({k, v} <- fields, k in @fields, do: {k, Store.text(v)})

  defp call(acts, request, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    GenServer.call(acts, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_acts}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @timeout)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    start_id = Keyword.fetch!(opts, :start_id)
    clock = Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end)

    with {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)) do
      Table.take_recoveries(db)
      Table.take_claims(db, opts[:claims])

      topic = "acts:#{Keyword.fetch!(opts, :host)}:#{Keyword.fetch!(opts, :instance)}"

      {:ok,
       %{
         db: db,
         start_id: start_id,
         clock: clock,
         topic: topic,
         notify: Keyword.get(opts, :notify, fn _ -> :ok end)
       }, {:continue, :cut}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  # Only a row another start wrote is cut off: this start's rows are live, so the cut is right
  # after this start's calls too (F-810). It runs after `init`, so a busy store fails no start; it
  # leaves the cut to the `:cut` timer, and until then an earlier start's claim still reads
  # `claimed`.
  @impl true
  def handle_continue(:cut, s), do: {:noreply, cut(s)}

  @impl true
  def handle_info(:cut, s), do: {:noreply, cut(s)}

  # Any other message is logged and kept out, as GenServer's default did before `:cut`.
  def handle_info(message, s) do
    Logger.error("Acts received an unexpected message: #{inspect(message)}")
    {:noreply, s}
  end

  defp cut(s) do
    cut = fn ->
      Store.query(
        s.db,
        "UPDATE acts SET status = 'interrupted', ended_at = ?2 " <>
          "WHERE status = 'claimed' AND start_id != ?1",
        [s.start_id, s.clock.()]
      )
    end

    case Skip.write(__MODULE__, s, cut) do
      {:ok, _} -> s
      {:busy, s} -> tap(s, fn _ -> Process.send_after(self(), :cut, @cut) end)
    end
  end

  @impl true
  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  # F-828: a claim read past its caller's deadline writes nothing (`Menu.tla`'s ActsClaim).
  defp handle_request({:claim, row, over, deadline}, _from, s) do
    if is_integer(deadline) and now(s) >= deadline,
      do: {:reply, {:refused, :caller_gone}, s},
      else: {:reply, claim(s, row, over), s}
  end

  defp handle_request({:skip, row, reason}, _from, s) do
    again = "UPDATE SET reason = excluded.reason WHERE acts.status = 'skipped'"
    {:reply, insert(s, row, "skipped", reason, again), s}
  end

  defp handle_request({:acted, id, fields}, _from, s) do
    reply =
      case fetch(s.db, id) do
        nil ->
          {:refused, :unknown_act}

        %{status: "claimed"} = row ->
          fields = Keyword.replace_lazy(fields, :detail, &merged(row.detail, &1))
          write(s, id, [status: "acted", acted_at: now(s)] ++ fields)
          {:ok, :acted}

        %{status: status} ->
          {:refused, {:not_claimed, status_name(status)}}
      end

    {:reply, reply, s}
  end

  defp handle_request({:settle, id, outcome, fields, acted, free}, _from, s) do
    reply =
      case fetch(s.db, id) do
        nil ->
          {:refused, :unknown_act}

        %{status: status} = row when status in @open ->
          at = now(s)
          stamp = if acted and is_nil(row.acted_at), do: [acted_at: at], else: []
          end_fields = [status: "settled", outcome: Atom.to_string(outcome), ended_at: at]
          write(s, id, end_fields ++ stamp ++ fields)
          if free and not acted, do: free(s, id)
          {:ok, outcome}

        %{status: status} ->
          {:refused, {:not_open, status_name(status)}}
      end

    {:reply, reply, s}
  end

  defp handle_request({:note, id, key, value}, _from, s) do
    reply =
      case fetch(s.db, id) do
        nil ->
          {:refused, :unknown_act}

        %{status: status} = row when status in @open ->
          noted = noted(row.detail, key, value)
          if noted != row.detail, do: write(s, id, detail: noted)
          {:ok, :noted}

        %{status: status} ->
          {:refused, {:not_open, status_name(status)}}
      end

    {:reply, reply, s}
  end

  defp handle_request({:record, row, outcome, fields}, _from, s) do
    at = now(s)

    base = [
      status: "settled",
      outcome: Atom.to_string(outcome),
      start_id: s.start_id,
      claimed_at: at,
      acted_at: at,
      ended_at: at
    ]

    # A row with no state never conflicts; one with a state is written once (`record/7`).
    case Store.insert(
           s.db,
           "acts",
           Map.to_list(row) ++ base ++ fields,
           "ON CONFLICT (target, state) DO NOTHING RETURNING id"
         ) do
      [[id]] ->
        cue(s, [id])
        {:reply, {:ok, id}, s}

      [] ->
        [%{status: held, actor: by}] =
          Table.select(s.db, "target = ?1 AND state = ?2", [row.target, row.state])

        {:reply, {:refused, {if(held in @open, do: :claimed, else: :already_claimed), by}}, s}
    end
  end

  defp handle_request(:newest, _from, s) do
    [[id]] = Store.query(s.db, "SELECT COALESCE(MAX(id), 0) FROM acts", [])
    {:reply, {:ok, id}, s}
  end

  defp handle_request({:interrupt, actor, upto}, _from, s) do
    ids =
      for [id] <-
            Store.query(
              s.db,
              "UPDATE acts SET status = 'interrupted', ended_at = ?2 " <>
                "WHERE status = 'claimed' AND id <= COALESCE(?3, id) AND (actor = ?1 OR " <>
                "CASE WHEN json_valid(detail) THEN json_extract(detail, '$.healer') END = ?1) " <>
                "RETURNING id",
              [actor, now(s), upto]
            ),
          do: id

    if ids != [], do: cue(s, ids)
    {:reply, {:ok, Enum.sort(ids)}, s}
  end

  defp handle_request({:clear, [], _at}, _from, s), do: {:reply, {:ok, []}, s}

  defp handle_request({:clear, ids, at}, _from, s) do
    ids =
      for [id] <-
            Store.query(
              s.db,
              "UPDATE acts SET cleared_at = ?1 WHERE cleared_at IS NULL " <>
                "AND status IN ('settled', 'interrupted') " <>
                "AND id IN (#{Store.marks(length(ids), 2)}) RETURNING id",
              [at || now(s) | ids]
            ),
          do: id

    if ids != [], do: cue(s, ids)
    {:reply, {:ok, Enum.sort(ids)}, s}
  end

  defp handle_request({:get, id}, _from, s) do
    {:reply, if(row = fetch(s.db, id), do: {:ok, row}, else: {:refused, :unknown_act}), s}
  end

  defp handle_request({:unended, since}, _from, s),
    do: {:reply, {:ok, Table.unended(s.db, since)}, s}

  defp handle_request({:rows, filter, faults}, _from, s) do
    reply =
      case Keyword.keys(filter) -- [:since | Table.columns()] do
        [] ->
          {where, args} = Table.where(filter)
          rows = Table.select(s.db, where, args)
          {:ok, if(faults, do: Enum.filter(rows, &fault?/1), else: rows)}

        [k | _] ->
          {:refused, {:no_column, k}}
      end

    {:reply, reply, s}
  end

  # The row first, then its claim decided by the unique index: a conflict does `conflict`, and
  # one that writes no row answers who holds the state.
  defp insert(s, row, status, reason, conflict) do
    fields =
      Map.to_list(row) ++
        [start_id: s.start_id, status: status, reason: reason, claimed_at: now(s)]

    case Store.insert(
           s.db,
           "acts",
           fields,
           "ON CONFLICT (target, state) DO #{conflict} RETURNING id"
         ) do
      [[id]] ->
        cue(s, [id])
        {:ok, id}

      [] ->
        [%{status: held, actor: by}] =
          Table.select(s.db, "target = ?1 AND state = ?2", [row.target, row.state])

        {:refused, {held(held), by}}
    end
  end

  # `Claim.tla`'s Free (F-231): a row settled failed or not_verified with no act's time acted
  # on nothing, so it has nothing to repeat or guard. It stays as a record, its state moved into
  # its detail (`state`), and the state takes the next claim.
  defp free(s, id) do
    aside(
      s,
      "id = ?1 AND status = 'settled' AND outcome IN ('failed', 'not_verified') " <>
        "AND acted_at IS NULL",
      [id]
    )
  end

  # `claim/6`'s `over:` (F-631, `StopClaim.tla`'s Over): the settled or cut row of the state
  # that a later end takes over (F-952). Answers the ids set aside.
  defp over(s, row, :unverified) do
    aside(
      s,
      "target = ?1 AND state = ?2 AND act = ?3 AND (status = 'interrupted' " <>
        "OR (status = 'settled' AND outcome IN ('not_verified', 'unknown')))",
      [row.target, row.state, row.act]
    )
  end

  defp over(s, row, :settled) do
    where = "target = ?1 AND state = ?2 AND status IN ('settled', 'interrupted')"
    aside(s, where, [row.target, row.state])
  end

  # A row's state moved into its detail: the row stays as a record, and its state is free.
  defp aside(s, where, args) do
    object =
      "CASE WHEN detail IS NULL THEN '{}' " <>
        "WHEN json_valid(detail) AND json_type(detail) = 'object' THEN detail " <>
        "ELSE json_object('text', detail) END"

    ids =
      for [id] <-
            Store.query(
              s.db,
              "UPDATE acts SET detail = json_set(#{object}, '$.state', state), state = NULL " <>
                "WHERE state IS NOT NULL AND #{where} RETURNING id",
              args
            ),
          do: id

    if ids != [], do: cue(s, ids)
    ids
  end

  # The act's detail into the claim's, the claim's keys kept (`acted/4`).
  defp merged(nil, detail), do: detail
  defp merged(claimed, nil), do: claimed
  defp merged(claimed, detail), do: Store.text(Map.merge(object(detail), object(claimed)))

  defp object(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = map} -> map
      _not_a_map -> %{"text" => text}
    end
  end

  defp object(other), do: %{"text" => other}

  # One key of a detail set or removed (`note/5`); a removal that finds no key keeps the text.
  defp noted(nil, _key, nil), do: nil

  defp noted(detail, key, nil) do
    map = object(detail)
    if Map.has_key?(map, key), do: Store.text(Map.delete(map, key)), else: detail
  end

  defp noted(nil, key, value), do: Store.text(%{key => value})
  defp noted(detail, key, value), do: Store.text(Map.put(object(detail), key, value))

  defp write(s, id, fields) do
    Store.update(s.db, "acts", id, fields)
    cue(s, [id])
  end

  defp fetch(db, id), do: List.first(Table.select(db, "id = ?1", [id]))

  # A refusal's status. One that a later build wrote is `{:unknown, text}` (F-982).
  defp status_name(text),
    do: Enum.find(@statuses, {:unknown, text}, &(Atom.to_string(&1) == text))

  defp held("skipped"), do: :skipped
  defp held(status) when status in @open, do: :claimed
  defp held(_ended), do: :already_claimed

  defp cue(s, ids), do: s.notify.(%{topic: s.topic, ids: ids})

  defp now(s), do: s.clock.()
end
