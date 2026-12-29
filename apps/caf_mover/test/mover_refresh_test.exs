defmodule CodingAgentFramework.MoverRefreshTest.RefreshSessions do
  @moduledoc false
  # Plays `Sessions` for a refresh's stop (F-788). Its own read is `SessionsRefreshStopTest`'s,
  # and `MoverSetup`'s `Sessions` has no `Inlet`, so here each refresh stop takes the next of the
  # test's plans: `:move` (the default) asks it as a move's stop, which ends the idle stand-in
  # the same way; `{:answer, a}` answers `a` and does nothing; `{:hold, test}` tells the test
  # `{:stop_held, self()}`, then answers `{:unknown, :stand_in}` at `:go`, nothing done. Each
  # resume is counted, and takes the next of the resume plans: `:pass` (the default) or
  # `{:answer, a}`. A begin goes to the real `Sessions`, and takes the next of the begin plans:
  # `{:tell, test}` sends the test its answer as `{:begin_answer, answer}`. Every other call
  # goes to the real `Sessions`.
  use GenServer

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call(
        {{:stop, name, :refresh, force, by, run, within}, steps},
        _from,
        {sessions, plans} = s
      ) do
    Agent.update(plans, &%{&1 | stops: &1.stops + 1})

    reply =
      case CodingAgentFramework.MoverRefreshTest.next(plans, :stop, :move) do
        :move ->
          GenServer.call(sessions, {{:stop, name, :move, force, by, run, within}, steps}, 60_000)

        {:answer, answer} ->
          answer

        {:hold, test} ->
          send(test, {:stop_held, self()})

          receive do
            :go -> {:unknown, :stand_in}
          after
            30_000 -> {:unknown, :no_go}
          end
      end

    {:reply, reply, s}
  end

  def handle_call({{:start, _, _, _, _, _}, _} = request, _from, {sessions, plans} = s) do
    Agent.update(plans, &%{&1 | resumes: &1.resumes + 1})

    case CodingAgentFramework.MoverRefreshTest.next(plans, :resume, :pass) do
      :pass -> {:reply, GenServer.call(sessions, request, 60_000), s}
      {:answer, answer} -> {:reply, answer, s}
    end
  end

  def handle_call({:begin_move, _, _} = request, _from, {sessions, plans} = s) do
    # The host may keep the store busy by its load alone. That begin wrote nothing, and its act waits
    # for a deadline by the played clock, so it is asked once more. A test that plans it gets it as is.
    answer =
      case {CodingAgentFramework.MoverRefreshTest.next(plans, :begin, :pass),
            GenServer.call(sessions, request, 60_000)} do
        {:pass, {:unknown, :store_busy}} ->
          GenServer.call(sessions, request, 60_000)

        {:pass, answer} ->
          answer

        {{:tell, test}, answer} ->
          send(test, {:begin_answer, answer})
          answer
      end

    {:reply, answer, s}
  end

  def handle_call(request, _from, {sessions, _plans} = s),
    do: {:reply, GenServer.call(sessions, request, 60_000), s}
end

defmodule CodingAgentFramework.MoverRefreshTest.RefreshActs do
  @moduledoc false
  # Plays `Acts` met busy (F-790): each settle takes the next of the test's settle plans,
  # `:pass` (the default) or `:busy`, which answers `{:unknown, :store_busy}` with nothing
  # written, as `Store.Skip.call/2` does; `{:busy, test}` also sends the test
  # `{:settle_busy, id}`. Every other call goes to the real `Acts`.
  use GenServer

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:settle, id, _, _, _, _} = request, _from, {acts, plans} = s) do
    case CodingAgentFramework.MoverRefreshTest.next(plans, :settle, :pass) do
      :pass ->
        {:reply, GenServer.call(acts, request, 60_000), s}

      :busy ->
        {:reply, {:unknown, :store_busy}, s}

      {:busy, test} ->
        send(test, {:settle_busy, id})
        {:reply, {:unknown, :store_busy}, s}
    end
  end

  def handle_call(request, _from, {acts, _plans} = s),
    do: {:reply, GenServer.call(acts, request, 60_000), s}
end

defmodule CodingAgentFramework.MoverRefreshTest do
  @moduledoc """
  `Mover.refresh/5` against `model/tla/Move.tla`'s Refresh (F-788), over `MoverSetup`'s real
  `Sessions`, `Mailbox`, `Acts`, dtach and tmux and the interactive stand-in. The app's launch
  and `facts:` are the test's: the launch names the program it was asked for, and the new
  process reports what the test sets. Each test names the `Move.tla` action or property.
  """
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Acts, Mailbox, Mover, MoverSetup, Registry, Sessions}
  alias CodingAgentFramework.{ScopeStandIn, Store, WaiterStandIn, Waits}
  alias CodingAgentFramework.Handover.Facts
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Transcripts

  @new %{release: "2.1.330", model: "claude-m-2"}

  setup {MoverSetup, :mover}

  setup ctx do
    plans = %{stop: [], launch: [], resume: [], resumes: 0, asked: [], settle: [], begin: []}
    plans = Map.put(plans, :stops, 0)
    plans = Map.put(plans, :facts, {:current, @new})
    plans = start_supervised!(Supervisor.child_spec({Agent, fn -> plans end}, id: :plans))
    sessions = start_supervised!({__MODULE__.RefreshSessions, {ctx.sessions, plans}})
    GenServer.stop(Process.get(:mover), :shutdown)

    # The app's `usable:`: an account the test flags is refused, as the app would.
    flags = start_supervised!(Supervisor.child_spec({Agent, fn -> [] end}, id: :flags))

    usable = fn a ->
      if a in Agent.get(flags, & &1),
        do: {:refused, {:app, "flagged #{a}"}},
        else: Accounts.ready(ctx.accounts, a)
    end

    acts = start_supervised!({__MODULE__.RefreshActs, {ctx.acts, plans}})
    opts = ctx.mover_opts |> Keyword.put(:sessions, sessions) |> Keyword.put(:acts, acts)
    opts = Keyword.put(opts, :usable, usable)
    MoverSetup.restart(%{ctx | mover_opts: opts})
    MoverSetup.set_launch(ctx, &launch(ctx.dir, plans, &1, &2))

    {:ok, account} = Accounts.ready(ctx.accounts, "work")
    launch = MoverSetup.interactive(ctx.dir)
    {:ok, %{pid: pid, session_id: sid}} = Sessions.start(ctx.sessions, "main", account, launch)
    {:ok, transcript} = Transcripts.path(ctx.dirs["work"], ctx.dir, sid)
    File.write!(transcript, ~s({"type":"user","message":{"content":"go"}}\n))

    # The new process reports what the test sets, each read a new drawing; the old one nothing.
    MoverSetup.set_facts(ctx, fn row ->
      case Agent.get(plans, & &1.facts) do
        _set when row.pid == pid -> {:not_read, :old_process}
        {:current, facts} -> {:current, Map.put(facts, :drawn, "#{System.unique_integer()}")}
        not_read -> not_read
      end
    end)

    {:ok, mover_opts: opts, plans: plans, flags: flags, old: pid, sid: sid, before: row(ctx)}
  end

  @doc false
  def next(plans, key, default) do
    Agent.get_and_update(plans, fn p ->
      case p[key] do
        [plan | rest] -> {plan, %{p | key => rest}}
        _none -> {default, p}
      end
    end)
  end

  # The app's launch: it records the program it was asked for and takes the test's next plan.
  defp launch(dir, plans, row, opts) do
    Agent.update(plans, &%{&1 | asked: &1.asked ++ [opts[:program]]})

    case next(plans, :launch, :as_asked) do
      :as_asked ->
        named = Map.take(opts[:program], [:release, :model])
        {:ok, MoverSetup.interactive(dir) ++ [program: named]}

      :ignored ->
        MoverSetup.launch(dir, row)

      # The app's check found the old path gone at a resume: it names that, as the surface does.
      :gone_as_asked ->
        named = opts[:program] |> Map.take([:release, :model]) |> Map.put(:gone, opts[:gone])
        {:ok, MoverSetup.interactive(dir) ++ [program: named]}

      {:answer, answer} ->
        answer

      {:hold, test} ->
        send(test, {:launch_held, self()})

        receive do
          :go -> {:unknown, :no_go}
        after
          30_000 -> {:unknown, :no_go}
        end
    end
  end

  # RefreshAsked, RefreshRead, RefreshLaunch, Verified (RefreshDoneIsWanted).
  test "an idle main session is stopped, resumed on the new program, and verified", ctx do
    assert {:ok, %{act: act, to: @new, from: from}} = refresh()
    assert from == Map.take(ctx.before, [:release, :model])
    assert {:refused, {:moving, _}} = refresh()

    assert {:ok, %{outcome: "verified", detail: detail}} = ended(ctx, act)
    assert %{"to" => %{"release" => "2.1.330", "model" => "claude-m-2"}} = JSON.decode!(detail)
    assert {:ok, row} = row_when(ctx, &(&1.move == nil))
    assert %{status: "running", account: "work", session_id: sid, move_program: nil} = row
    assert sid == ctx.sid and row.pid != ctx.old
    refute alive?(ctx.old)
    assert asked(ctx) == [@new]
  end

  # F-1016: a refresh never cuts the session's background work for the settle of its scope, and
  # once the program ended it waits for a scope that is not empty, whatever its deadline.
  @tag scope: true
  test "a refresh is refused over background work, and waits for the old scope to be empty",
       ctx do
    before = ScopeStandIn.reads(ctx.dir)
    File.write!(ScopeStandIn.left(ctx.dir), "")
    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "shell")
    dir = Path.join(ctx.dirs["work"], "sessions")

    says = fn text ->
      fn ->
        files =
          for file <- File.ls!(dir), {:ok, read} <- [File.read(Path.join(dir, file))], do: read

        if Enum.any?(files, &(&1 =~ ~s("status": "#{text}"))), do: {:ok, text}
      end
    end

    assert {:ok, _} = await(says.("shell"))
    assert {:ok, %{act: refused}} = refresh()
    assert {:ok, %{outcome: "failed"}} = ended(ctx, refused)
    assert alive?(ctx.old)
    assert ScopeStandIn.reads(ctx.dir) == before

    assert {:ok, :sent} = MoverSetup.type(ctx, "main", "idle")
    assert {:ok, _} = await(says.("idle"))
    # The refused act is settled before its row is free.
    assert {:ok, _} = row_when(ctx, &(&1.move == nil))
    assert {:ok, %{act: act}} = refresh()
    reads = fn -> if ScopeStandIn.reads(ctx.dir) != before, do: {:ok, :read} end
    assert {:ok, :read} = await(reads, scaled(20_000))
    Agent.update(ctx.clock, &(&1 + 6_000))
    assert {:ok, _} = row_when(ctx, &(&1.reason == "left"))
    Agent.update(ctx.clock, &(&1 + 120_000))
    Mover.cue(Process.get(:mover), %{topic: "sessions"})
    state_of(Process.get(:mover))
    assert %{status: "stopping", move: "stopping"} = row(ctx)
    scope? = &match?([%{"kind" => "scope"}], (Agents.move(&1).waits || %{})["blockers"])
    assert {:ok, _} = row_when(ctx, scope?)

    File.rm!(ScopeStandIn.left(ctx.dir))
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
  end

  # F-790: a settle that meets the busy store leaves the row as it is, and the next step,
  # reading it again, settles the act before the row is cleared.
  test "an act the busy store kept unsettled is settled by the next step", ctx do
    plan(ctx, :settle, [:busy])
    assert {:ok, %{act: act}} = refresh()

    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert {:ok, row} = row_when(ctx, &(&1.move == nil))
    assert %{status: "running", session_id: sid} = row
    assert sid == ctx.sid and row.pid != ctx.old
    assert Agent.get(ctx.plans, & &1.settle) == []
    assert asked(ctx) == [@new]
  end

  # `Move.tla`'s BeginLost and Swept (new-6): `Sessions`' store is held through the begin, and
  # the sweep's first settle meets the busy store too. The act stays open with no move on the
  # row; past the begin's deadline the sweep tries the settle, and a later wake, the store free,
  # settles it as not begun. The main runs on untouched, under the same `Mover`.
  test "a begin and a settle that met the busy store end the act as not begun", ctx do
    mover = mover()
    plan(ctx, :begin, [{:tell, self()}])
    plan(ctx, :settle, [{:busy, self()}])
    {:ok, held} = await(fn -> Store.hold(ctx.mover_opts[:sessions_db]) end)
    assert {:ok, %{act: act}} = refresh()
    assert_receive {:begin_answer, {:unknown, _}}, scaled(20_000)
    assert {:ok, %{status: "acted"}} = Acts.get(ctx.acts, act)
    assert %{move: nil} = row(ctx)

    Agent.update(ctx.clock, &(&1 + 300_001))
    send(mover, :deadline)
    assert_receive {:settle_busy, ^act}, scaled(10_000)
    assert {:ok, %{status: "acted"}} = Acts.get(ctx.acts, act)

    :ok = Store.let_go(held)
    send(mover, :deadline)
    assert {:ok, %{outcome: "failed", reason: "not_begun"}} = ended(ctx, act)
    assert %{move: nil, status: "running", account: "work", pid: pid, session_id: sid} = row(ctx)
    assert pid == ctx.old and sid == ctx.sid and alive?(ctx.old)
    assert mover() == mover and Process.alive?(mover)
    assert asked(ctx) == []
  end

  # The sweep reads the row through a call to `Sessions`, so `Move.tla`'s BeginLands is one
  # step: a begin `Sessions` took before its deadline waits on the held store (its `write_move`
  # on the stack) while the clock passes the deadline and the sweep runs. The sweep's read waits
  # behind the begin, finds its move once the store is let go, and leaves the act to the
  # refresh. The store's wait is 2 s (`Store.busy_bound/0`), so all of it comes within that.
  test "a begin taken before its deadline and written after it is not swept", ctx do
    plan(ctx, :begin, [{:tell, self()}])
    # `hold/1` waits for nobody, and a part of this test may be writing at that moment.
    {:ok, held} = await(fn -> Store.hold(ctx.mover_opts[:sessions_db]) end)
    assert {:ok, %{act: act}} = refresh()
    assert {:ok, _} = await(fn -> if writing_move?(ctx.sessions), do: {:ok, :writing} end)

    Agent.update(ctx.clock, &(&1 + 300_001))
    send(mover(), :deadline)
    stand_in = Keyword.fetch!(ctx.mover_opts, :sessions)
    assert {:ok, _} = await(fn -> if read_queued?(stand_in), do: {:ok, :queued} end)

    :ok = Store.let_go(held)
    assert_receive {:begin_answer, {:ok, %{move_act: ^act}}}, scaled(10_000)
    assert {:ok, %{outcome: outcome, reason: reason}} = ended(ctx, act)
    refute outcome == "failed" and reason == "not_begun"
  end

  defp writing_move?(sessions) do
    {:current_stacktrace, stack} = Process.info(sessions, :current_stacktrace)
    Enum.any?(stack, &match?({Sessions, :write_move, 3, _}, &1))
  end

  defp read_queued?(stand_in) do
    {:messages, messages} = Process.info(stand_in, :messages)
    Enum.any?(messages, &match?({:"$gen_call", _, {:move_act, "main"}}, &1))
  end

  # An account move settles before it clears its row too (new-6): its settle that met the busy
  # store keeps the row, so the sweep at the begin's deadline finds its move there, and the next
  # step settles it verified.
  test "an account move whose settle met the busy store ends verified, never not begun", ctx do
    plan(ctx, :launch, [:ignored])
    plan(ctx, :settle, [{:busy, self()}])
    assert {:ok, %{act: act}} = Mover.move(mover(), "operator", "main", to: "spare")
    assert_receive {:settle_busy, ^act}, scaled(60_000)

    Agent.update(ctx.clock, &(&1 + 60_001))
    send(mover(), :deadline)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert {:ok, row} = row_when(ctx, &(&1.move == nil))
    assert %{status: "running", account: "spare", session_id: sid} = row
    assert sid == ctx.sid
  end

  test "a refused stop whose settle met the busy store is settled when read again", ctx do
    refused = {:answer, {:refused, {:box, {:text, "draft"}}}}
    plan(ctx, :stop, [refused, refused])
    plan(ctx, :settle, [:busy])
    assert {:ok, %{act: act}} = refresh()

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert ["unbegun", _] = JSON.decode!(reason)
    assert {:ok, %{pid: pid}} = row_when(ctx, &(&1.move == nil))
    assert pid == ctx.old and alive?(ctx.old)
    assert Agent.get(ctx.plans, & &1.stop) == []
  end

  test "a refresh that cannot be one is refused with nothing begun", ctx do
    same = Map.take(ctx.before, [:release, :model])
    assert {:refused, {:same_program, ^same}} = refresh(same)
    assert {:refused, {:bad, :program}} = refresh(%{release: "2.1.330"})
    assert {:refused, :no_session} = Mover.refresh(mover(), "handover", "other", @new)

    assert {:refused, {:bad, {:opts, [:force]}}} =
             Mover.refresh(mover(), "handover", "main", @new, force: true)

    assert {:ok, []} = Acts.rows(ctx.acts, act: "refresh")
    assert %{move: nil, status: "running"} = row(ctx)
  end

  # Handover.tla's OneActPerAttempt: the queue's key is the act's state, so the act is found
  # by it, and a claim of a key another act holds begins nothing.
  test "a refresh under the queue's key claims that state, and is found by it", ctx do
    key = "handover:main:2.1.330:claude-m-2:1"
    {:ok, _} = Acts.claim(ctx.acts, "other", "main", key <> "-held", :refresh)

    assert {:refused, {:claimed, "other"}} = refresh(@new, key: key <> "-held")
    assert %{move: nil, status: "running"} = row(ctx)
    assert {:refused, {:bad, {:opts, [:key]}}} = refresh(@new, key: "")

    assert {:ok, %{act: act}} = refresh(@new, key: key)
    assert {:ok, [%{id: ^act, act: "refresh"}]} = Acts.rows(ctx.acts, state: key)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
  end

  # The queue reads why a refresh was held from the act, not from the display names.
  test "a refused stop answers its blockers, each by its kind", ctx do
    plan(ctx, :stop, [{:answer, {:refused, {:box, {:text, "draft"}}}}])
    assert {:ok, %{act: act}} = refresh()

    assert {:ok, %{outcome: "failed", answer: answer}} = ended(ctx, act)
    refused = ~s({:box, {:text, "draft"}})
    assert JSON.decode!(answer) == %{"blockers" => [%{"kind" => "draft", "refused" => refused}]}
  end

  # F-849, Move.tla's PickRefused (Break SameAccountUnchecked): a refresh on its own account
  # asks the app's check too, since the restart can lose the feature. A no fails the act with
  # nothing begun, and the process runs on untouched.
  test "a refresh the app's account check refuses on its own account begins nothing", ctx do
    test = self()

    check = fn request ->
      send(test, {:checked, request})
      {:refused, "lacks a feature"}
    end

    GenServer.stop(mover(), :shutdown)
    MoverSetup.restart(%{ctx | mover_opts: Keyword.put(ctx.mover_opts, :account_check, check)})

    assert {:ok, %{act: act}} = refresh()
    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["check", "work", ["app", "lacks a feature"]]
    assert %{move: nil, status: "running", pid: pid} = row(ctx)
    assert pid == ctx.old and alive?(ctx.old)
    assert asked(ctx) == []
    assert_received {:checked, %{account: "work", act: :refresh, program: @new, agent: "main"}}
  end

  # RefreshRead refused: the act names what held it in the drain's words, and the row runs on.
  test "a refused stop leaves the session running, and the act names the refusal", ctx do
    plan(ctx, :stop, [{:answer, {:refused, {:box, {:text, "draft"}}}}])
    assert {:ok, %{act: act}} = refresh()

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    refusal = ~s(the stop's last refusal {:box, {:text, "draft"}})
    assert JSON.decode!(reason) == ["unbegun", [refusal]]
    # The act settles before the row is cleared, so the row is waited on.
    assert {:ok, row} = row_when(ctx, &(&1.move == nil))
    assert %{move_program: nil, status: "running", pid: pid} = row
    assert pid == ctx.old and alive?(ctx.old)
    assert asked(ctx) == []
  end

  # RefreshLaunch's failed start, RefreshBack (RefreshFailsKnown, BackIsOld): a launch that does
  # not name what it starts is refused before anything starts.
  test "a launch that does not name the new program goes back to the old one", ctx do
    plan(ctx, :launch, [:ignored])
    assert {:ok, %{act: act}} = refresh()

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", "{:launch, :program_ignored}"]
    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert row.pid != ctx.old and row.session_id == ctx.sid
    assert [@new, old] = asked(ctx)
    assert old == old_program(ctx.before)
  end

  # F-915: a refresh to a refused model begins nothing. One away from it has no old model to go
  # back to, so the way back runs the old release with the new model, and the act says so.
  test "a refused model is no refresh's target, and no way back's", ctx do
    old = ctx.before.model
    GenServer.stop(mover(), :shutdown)
    opts = Keyword.put(ctx.mover_opts, :refused_models, [old, "fable"])
    MoverSetup.restart(%{ctx | mover_opts: opts})

    assert refresh(%{@new | model: "claude-fable-5-2"}) ==
             {:refused, {:model_refused, "claude-fable-5-2"}}

    assert %{move: nil, status: "running", pid: pid} = row(ctx)
    assert pid == ctx.old

    # The way back's launch, as the app makes it: with the model it was asked for.
    named = %{release: ctx.before.release, model: @new.model}
    launch = Keyword.put(MoverSetup.interactive(ctx.dir), :model, @new.model)
    plan(ctx, :launch, [:ignored, {:answer, {:ok, launch ++ [program: named]}}])
    assert {:ok, %{act: act}} = refresh()
    assert {:ok, %{outcome: "failed", reason: reason, answer: answer}} = ended(ctx, act)

    assert JSON.decode!(reason) ==
             ["back", "{:launch, :program_ignored}", ["model_refused", old]]

    assert JSON.decode!(answer) ==
             %{"release" => ctx.before.release, "model" => @new.model, "model_refused" => old}

    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert row.model == @new.model and row.session_id == ctx.sid
    assert [@new, back] = asked(ctx)
    assert back == %{old_program(ctx.before) | model: @new.model}
  end

  # F-1054: the row's old model is stored, so the way back runs the one that replaces it, named.
  test "a replaced model is no refresh's target, and a way back runs the new one", ctx do
    {old, new} = {ctx.before.model, "claude-opus-5-6"}
    replacing(ctx, %{old => new, "claude-m-1" => "claude-m-2"})

    assert refresh(%{@new | model: "claude-m-1"}) ==
             {:refused, {:model_replaced, "claude-m-1", "claude-m-2"}}

    assert %{move: nil, status: "running", pid: pid} = row(ctx)
    assert pid == ctx.old

    named = %{release: ctx.before.release, model: new}
    launch = Keyword.put(MoverSetup.interactive(ctx.dir), :model, new)
    plan(ctx, :launch, [:ignored, {:answer, {:ok, launch ++ [program: named]}}])
    assert {:ok, %{act: act}} = refresh()
    assert {:ok, %{outcome: "failed", reason: reason, answer: answer}} = ended(ctx, act)

    assert JSON.decode!(reason) ==
             ["back", "{:launch, :program_ignored}", ["model_replaced", old, new]]

    assert JSON.decode!(answer) == %{"release" => ctx.before.release, "model" => new}
    assert {:ok, %{model: ^new}} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert [@new, back] = asked(ctx)
    assert back == %{old_program(ctx.before) | model: new}
  end

  test "a restart of a session on a replaced model launches the new one, and names both", ctx do
    own = Map.take(ctx.before, [:release, :model])
    new = %{own | model: "claude-opus-5-6"}
    replacing(ctx, %{own.model => new.model})
    # The app's launch, with the model it was asked for.
    launch = Keyword.put(MoverSetup.interactive(ctx.dir), :model, new.model)
    plan(ctx, :launch, [{:answer, {:ok, launch ++ [program: new]}}])
    set_facts(ctx, {:current, new})
    assert {:ok, %{act: act, from: ^own, to: ^new}} = refresh(own, restart: true)
    assert {:ok, %{outcome: "verified", answer: answer}} = ended(ctx, act)
    assert JSON.decode!(answer) == %{"release" => own.release, "model" => new.model}
    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert row.model == new.model and asked(ctx) == [new]
  end

  defp replacing(ctx, replaced) do
    GenServer.stop(mover(), :shutdown)

    MoverSetup.restart(%{
      ctx
      | mover_opts: Keyword.put(ctx.mover_opts, :replaced_models, replaced)
    })
  end

  # RefreshBack's failure: no third try, the row left resumable (MoveLeavesResumable).
  test "a way back that fails too leaves the row stopped with its session, naming both", ctx do
    plan(ctx, :launch, [{:answer, {:refused, :no_release}}, {:answer, {:refused, :gone}}])
    assert {:ok, %{act: act}} = refresh()

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["down", ":no_release", "gone"]
    assert {:ok, row} = row_when(ctx, &(&1.move == nil))
    assert %{status: "stopped", account: "work", session_id: sid} = row
    assert sid == ctx.sid
    refute alive?(ctx.old)
  end

  # BackProgram (BackIsOld): the old path, kept on the row before the stop, is asked for, and
  # the act answers what came up.
  test "a way back on the old program answers the release and model that came up", ctx do
    plan(ctx, :launch, [:ignored])
    assert {:ok, %{act: act}} = refresh()

    assert {:ok, %{outcome: "failed", reason: reason, answer: answer}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", "{:launch, :program_ignored}"]
    assert JSON.decode!(answer) == %{"release" => ctx.before.release, "model" => ctx.before.model}
    assert [@new, %{claude: claude}] = asked(ctx)
    assert is_binary(claude) and claude == ctx.before.claude
  end

  # BackProgram, OldGone (GoneNeverDown): the launch found the old program gone, so the
  # instance's own binary comes up with the old model, home, and the act says why.
  test "a way back whose old program is gone comes home on another release, saying why", ctx do
    named = %{release: "2.1.330", model: ctx.before.model, gone: {:reports, "2.1.330"}}
    gone = {:answer, {:ok, MoverSetup.interactive(ctx.dir) ++ [program: named]}}
    plan(ctx, :launch, [:ignored, gone])
    assert {:ok, %{act: act}} = refresh()

    assert {:ok, %{outcome: "failed", reason: reason, answer: answer}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", "{:launch, :program_ignored}"]

    assert JSON.decode!(answer) ==
             %{
               "release" => "2.1.330",
               "model" => ctx.before.model,
               "gone" => ["reports", "2.1.330"]
             }

    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert %{account: "work", session_id: sid} = row
    assert sid == ctx.sid
  end

  # The race at BackProgram: the old path read there, then gone before its resume ran. The
  # refused resume counts as gone, the instance's binary is launched, and the row is not down.
  test "an old path that vanishes before its resume comes home on the instance's binary", ctx do
    vanished = Path.join(ctx.dir, "vanished-claude")
    old = Map.take(ctx.before, [:release, :model])
    launch = Keyword.put(MoverSetup.interactive(ctx.dir), :claude, vanished)
    plan(ctx, :launch, [:ignored, {:answer, {:ok, launch ++ [program: old]}}, :gone_as_asked])
    plan(ctx, :resume, [{:answer, {:refused, {:exited, 127}}}])
    assert {:ok, %{act: act}} = refresh()

    assert {:ok, %{outcome: "failed", reason: reason, answer: answer}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", "{:launch, :program_ignored}"]
    assert %{"gone" => ["vanished", ^vanished]} = JSON.decode!(answer)
    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert row.session_id == ctx.sid
    assert length(asked(ctx)) == 3
  end

  # The forward launch's own check is read at the call: a program it cannot start is refused
  # before anything is claimed or stopped.
  test "a refresh to a program the launch cannot start is refused with nothing begun", ctx do
    GenServer.stop(mover(), :shutdown)
    not_installed = fn _program -> {:refused, {:not_installed, "2.1.330"}} end
    MoverSetup.restart(%{ctx | mover_opts: Keyword.put(ctx.mover_opts, :programs, not_installed)})

    assert {:refused, {:not_installed, "2.1.330"}} = refresh()
    assert {:ok, []} = Acts.rows(ctx.acts, act: "refresh")
    assert %{move: nil, status: "running", pid: pid} = row(ctx)
    assert pid == ctx.old
  end

  # RefreshRead after a restart: a read cut by the restart is read again, and launched once.
  test "a restart while the stop is asked reads again, and launches once", ctx do
    plan(ctx, :stop, [{:hold, self()}])
    assert {:ok, %{act: act}} = refresh()
    assert_receive {:stop_held, holder}, scaled(15_000)

    Process.exit(mover(), :kill)
    send(holder, :go)
    assert %{move: "stopping", status: "running"} = row(ctx)
    MoverSetup.restart(ctx)

    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert asked(ctx) == [@new]
  end

  # Verified after a restart: the new process is read again, never launched again.
  test "a restart while it verifies reads the new process again, and launches once", ctx do
    set_facts(ctx, {:not_read, :line})
    assert {:ok, %{act: act}} = refresh()
    assert {:ok, new} = row_when(ctx, &(&1.move == "verifying" and &1.status == "running"))
    assert {:refused, :refresh} = Mover.cancel(mover(), "operator", "main")

    Process.exit(mover(), :kill)
    MoverSetup.restart(ctx)
    set_facts(ctx, {:current, @new})

    assert {:ok, %{outcome: "verified"}} = ended(ctx, act, scaled(20_000))
    assert {:ok, %{pid: pid}} = row_when(ctx, &(&1.move == nil))
    assert pid == new.pid
    assert asked(ctx) == [@new]
  end

  # RefreshBack after a restart: a way back cut before its resume is asked again, since the row
  # is free and `Sessions` starts nothing for a call past its caller deadline.
  test "a restart on the way back resumes the old program, once", ctx do
    plan(ctx, :launch, [:ignored, {:hold, self()}])
    assert {:ok, %{act: act}} = refresh()
    assert_receive {:launch_held, _hook}, scaled(15_000)
    assert %{move: "returning"} = returning = row(ctx)
    assert Agents.free?(returning)

    Process.exit(mover(), :kill)
    MoverSetup.restart(ctx)

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", "{:launch, :program_ignored}"]
    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert row.session_id == ctx.sid
    old = old_program(ctx.before)
    assert asked(ctx) == [@new, old, old]
  end

  # RefreshBack is not bounded by time: a framework stopped in `returning` before its first
  # resume, and started after the deadline, still asks the old program once.
  test "a restart past the deadline with nothing asked still resumes the old program", ctx do
    plan(ctx, :launch, [:ignored, {:hold, self()}])
    assert {:ok, %{act: act}} = refresh()
    assert_receive {:launch_held, _hook}, scaled(15_000)
    assert %{move: "returning", move_deadline: deadline} = row(ctx)

    Process.exit(mover(), :kill)
    Agent.update(ctx.clock, fn _ -> deadline + 1 end)
    MoverSetup.restart(ctx)

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", "{:launch, :program_ignored}"]
    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert row.session_id == ctx.sid
    old = old_program(ctx.before)
    assert asked(ctx) == [@new, old, old]
  end

  # Wrong, RefreshKill, RefreshBack: a report of another release is wrong. The process is ended
  # only by the safe read, refused while its turn runs, the row naming the turn, and asked
  # again at a cue once it ended.
  test "a new process that reports another release is stopped on its safe read, then goes back",
       ctx do
    set_facts(ctx, {:current, %{release: "2.1.322", model: "claude-m-2"}})
    busy = {:answer, {:refused, {:not_idle, "busy"}}}
    plan(ctx, :stop, [:move | List.duplicate(busy, 100)])
    assert {:ok, %{act: act}} = refresh()

    assert {:ok, held} = row_when(ctx, &(&1.move == "verifying" and blockers(&1) != []))
    assert [%{"kind" => "turn", "status" => "busy"}] = blockers(held)
    assert alive?(held.pid)
    assert {:ok, %{status: "acted"}} = Acts.get(ctx.acts, act)

    plan(ctx, :stop, [])
    Mover.cue(mover(), %{topic: "registry:test"})

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    # A map's keys are inspected in no fixed order, so each part is matched alone.
    assert ["back", "{:verify, {:wrong, %{" <> wrong] = JSON.decode!(reason)
    assert wrong =~ ~s(release: "2.1.322") and wrong =~ ~s(model: "claude-m-2")
    refute alive?(held.pid)
    assert {:ok, back} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert back.session_id == ctx.sid
    assert [@new, _old] = asked(ctx)
  end

  # F-827, RefreshKill: an idle wrong process gives no cue, so a refused stop of it is asked
  # again by the Mover's own timer, the row naming the refusal meanwhile.
  test "a wrong new process whose stop is refused unread is asked again with no cue", ctx do
    set_facts(ctx, {:current, %{release: "2.1.322", model: "claude-m-2"}})
    unread = {:answer, {:refused, {:unread, :no_inlet}}}
    plan(ctx, :stop, [:move | List.duplicate(unread, 100)])
    assert {:ok, %{act: act}} = refresh()

    # Every stop is refused until the test has read the process, since the timer, or a cue of the
    # real `Registry`, may ask again at any moment (F-919).
    assert {:ok, held} = row_when(ctx, &(&1.move == "verifying" and blockers(&1) != []))
    assert [%{"kind" => "stop", "refused" => "{:unread, :no_inlet}"}] = blockers(held)
    assert alive?(held.pid)
    asked = Agent.get_and_update(ctx.plans, &{&1.stops, %{&1 | stop: []}})

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert ["back", "{:verify, {:wrong, %{" <> _] = JSON.decode!(reason)
    refute alive?(held.pid)

    # One stop ended it: the next one asked, or one already counted whose answer was not yet taken.
    assert Agent.get(ctx.plans, & &1.stops) in [asked, asked + 1]
  end

  # VerifyBoundPasses: no report by the bound is wrong too.
  test "a new process that reports nothing by the verify bound goes back", ctx do
    set_facts(ctx, {:not_read, :line})
    assert {:ok, %{act: act}} = refresh()
    assert {:ok, _} = row_when(ctx, &(&1.move == "verifying" and &1.status == "running"))

    Agent.update(ctx.clock, &(&1 + 120_001))
    Mover.cue(mover(), %{topic: "registry:test"})

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", "{:verify, {:not_reported, 120000}}"]
    assert {:ok, _} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
  end

  # LineDrawn, BaseRead, Report (JudgedOnOwnReport, F-899): the status file outlives the old
  # process, so the first drawing the new one's row shows is the old one's, a read of the real
  # `Registry` stamping it as found just now. It is the base, and the next one is the report.
  test "a new process is judged by its own drawing, never by the old one's", ctx do
    draw(ctx, "m-1", 90_000)
    registry_facts(ctx)
    assert {:ok, %{act: act}} = refresh()
    assert {:ok, :base} = based(ctx, act)

    draw(ctx, "claude-m-2", 700)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert {:ok, %{pid: pid}} = row_when(ctx, &(&1.move == nil))
    assert pid != ctx.old and asked(ctx) == [@new]
  end

  # Report: the same drawing read again is no report, and one that differs only in its
  # `total_duration_ms` is: an idle session's drawings differ in that alone.
  test "an equal drawing is no report, and one later by its duration alone is", ctx do
    draw(ctx, "claude-m-2", 700)
    registry_facts(ctx)
    assert {:ok, %{act: act}} = refresh()
    assert {:ok, :base} = based(ctx, act)

    draw(ctx, "claude-m-2", 700)
    read_again(ctx)
    read_again(ctx)
    assert {:ok, %{status: "acted"}} = Acts.get(ctx.acts, act)
    assert %{move: "verifying"} = row(ctx)

    draw(ctx, "claude-m-2", 10_700)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
  end

  # VerifyBoundPasses: a process that never draws leaves the old drawing there, which is none.
  test "a new process that draws nothing goes back by the bound, with its reason", ctx do
    draw(ctx, "m-1", 90_000)
    registry_facts(ctx)
    assert {:ok, %{act: act}} = refresh()
    assert {:ok, :base} = based(ctx, act)

    Agent.update(ctx.clock, &(&1 + 120_001))
    Mover.cue(mover(), %{topic: "registry:test"})
    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", "{:verify, {:not_reported, 120000}}"]
  end

  # Restart (F-899): the old drawing names the wanted program too, and it is no proof
  # (DoneOnOwnReport). The row names its model by a word, the report by its id.
  test "a restart keeps the program, and only its new process's report ends it", ctx do
    own = Map.take(ctx.before, [:release, :model])
    draw(ctx, "claude-opus-5-5", 90_000)
    registry_facts(ctx, own.release)
    assert {:ok, %{act: act, from: ^own, to: ^own, restart: true}} = refresh(own, restart: true)
    assert {:ok, :base} = based(ctx, act)
    assert %{program: %{"restart" => true}} = Agents.move(row(ctx))

    draw(ctx, "claude-opus-5-5", 90_000)
    read_again(ctx)
    read_again(ctx)
    assert {:ok, %{status: "acted"}} = Acts.get(ctx.acts, act)

    draw(ctx, "claude-opus-5-5", 700)
    assert {:ok, %{outcome: "verified", detail: detail, answer: answer}} = ended(ctx, act)
    assert %{"restart" => true} = JSON.decode!(detail)
    assert JSON.decode!(answer) == %{"release" => own.release, "model" => "claude-opus-5-5"}
    assert {:ok, row} = row_when(ctx, &(&1.move == nil))
    assert %{status: "running", account: "work", session_id: sid, move_program: nil} = row
    assert sid == ctx.sid and row.pid != ctx.old and Map.take(row, [:release, :model]) == own
    assert asked(ctx) == [own]
  end

  # RestartKeepsModel: another model than the row's full id is named, and nothing goes back.
  test "a restart that comes up on another model is done, and names both", ctx do
    old = %{release: ctx.before.release, model: "claude-opus-5-5"}
    # A switch confirmed with the full id puts it on the row.
    assert {:ok, _} = Sessions.switched(ctx.sessions, "main", ctx.old, {:model, old.model})
    set_facts(ctx, {:current, %{old | model: "claude-sonnet-5-5"}})
    assert {:ok, %{act: act}} = refresh(old, restart: true)
    assert {:ok, %{outcome: "verified", answer: answer}} = ended(ctx, act)
    both = %{"wanted" => "claude-opus-5-5", "reported" => "claude-sonnet-5-5"}
    assert JSON.decode!(answer) == %{"release" => old.release, "model" => both}
    assert {:ok, %{pid: pid}} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert pid != ctx.old and asked(ctx) == [old]
  end

  # Right: another release is wrong for a restart too, and the way back starts the program again.
  test "a restart that comes up on another release goes back", ctx do
    own = Map.take(ctx.before, [:release, :model])
    set_facts(ctx, {:current, %{own | release: "2.1.330"}})
    assert {:ok, %{act: act}} = refresh(own, restart: true)
    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert ["back", "{:verify, {:wrong, %{" <> _] = JSON.decode!(reason)
    assert [^own, _old] = asked(ctx)
  end

  # RefreshRead, a restart's too: a draft in the input box refuses it, and nothing is lost.
  test "a restart over half-typed text is refused, and the session runs on", ctx do
    plan(ctx, :stop, [{:answer, {:refused, {:box, {:text, "draft"}}}}])
    own = Map.take(ctx.before, [:release, :model])
    assert {:ok, %{act: act}} = refresh(own, restart: true)
    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert ["unbegun", _] = JSON.decode!(reason)
    assert {:ok, %{pid: pid}} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert pid == ctx.old and alive?(ctx.old)
  end

  # F-895: a held wait is a row under the agent's name, so it does not stop a restart, and its
  # wake reaches the new process.
  @tag take_bound: scaled(60_000)
  test "a main that holds a wait is restarted, and its new process gets the wake once", ctx do
    says = start_supervised!(Supervisor.child_spec({Agent, fn -> :open end}, id: :says))

    kind = %{
      take: fn %{"thing" => name} -> {:ok, name} end,
      read: fn marks -> Map.new(marks, fn {key, _} -> {key, Agent.get(says, & &1)} end) end,
      cues: ["things"]
    }

    # As the surface wires it.
    opts = [
      db: ctx.mover_opts[:sessions_db],
      host: "test",
      kinds: %{"thing" => kind},
      tell: &Mailbox.notify(ctx.mailbox, &1, &2, key: &3, mode: :now),
      ended: fn _names -> {:ok, []} end
    ]

    waits = start_supervised!({Waits, opts})
    ask = %{on: %{"thing" => "t1"}, timeout: 3_600_000}
    assert {:ok, {:held, %{id: id}}} = Waits.ask(waits, "main", ask)

    own = Map.take(ctx.before, [:release, :model])
    set_facts(ctx, {:current, own})
    assert {:ok, %{act: act}} = refresh(own, restart: true)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert {:ok, %{pid: pid}} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert pid != ctx.old
    refute alive?(ctx.old)
    assert {:ok, [%{id: ^id}]} = Waits.list(waits, "main")

    {:ok, mail} = Mailbox.Table.open(ctx.mover_opts[:sessions_db])
    wakes = fn -> Enum.filter(Mailbox.Table.rows(mail), &(&1.to_agent == "main")) end
    assert wakes.() == []
    Agent.update(says, fn _ -> {:ended, "t1 ended"} end)
    Waits.cue(waits, %{topic: "things"})
    assert {:ok, wake} = await(fn -> with [wake] <- wakes.(), do: {:ok, wake} end)

    # The new process's turn ends, and its waiter takes the wake.
    settings = Path.join(ctx.dirs["work"], "framework/agents/main.settings.json")
    turn = WaiterStandIn.turn_end(settings, ctx.sid, transcript(ctx, "work"), :idle)
    assert {2, text} = Task.await(turn, scaled(10_000))
    assert text =~ "t1 ended"

    taken = fn ->
      Mailbox.cue(ctx.mailbox, %{topic: "transcripts:test:work", ids: []})
      with [%{status: "delivered"} = row] <- wakes.(), do: {:ok, row}
    end

    assert {:ok, %{id: row, again: 0}} = await(taken, scaled(20_000))
    assert row == wake.id

    # Neither a later read nor a new start of the part wakes it again.
    :ok = stop_supervised(Waits)
    waits = start_supervised!({Waits, opts})
    assert {:ok, []} = Waits.list(waits, "main")
    assert [%{id: ^row}] = wakes.()
    lines = ctx |> transcript("work") |> File.read!() |> String.split("\n")
    assert Enum.count(lines, &(&1 =~ ~s("type":"user") and &1 =~ "t1 ended")) == 1
  end

  # A restart of the framework while it verifies: the base is on the row, so the act goes on.
  test "a restart goes on after the framework restarts, from the base on its row", ctx do
    own = Map.take(ctx.before, [:release, :model])
    draw(ctx, own.model, 90_000)
    registry_facts(ctx, own.release)
    assert {:ok, %{act: act}} = refresh(own, restart: true)
    assert {:ok, :base} = based(ctx, act)

    Process.exit(mover(), :kill)
    draw(ctx, own.model, 700)
    MoverSetup.restart(ctx)
    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert asked(ctx) == [own]
  end

  test "a restart to anything but the row's own program and account is refused", ctx do
    own = Map.take(ctx.before, [:release, :model, :account])
    same = Map.take(own, [:release, :model])
    assert {:refused, {:not_a_restart, ^own}} = refresh(@new, restart: true)
    assert {:refused, {:not_a_restart, ^own}} = refresh(same, restart: true, account: "spare")
    assert {:refused, {:bad, :restart}} = refresh(same, restart: "yes")
    assert {:refused, {:same_program, ^same}} = refresh(same, restart: false)
    assert {:ok, []} = Acts.rows(ctx.acts, act: "refresh")
  end

  # A report names the full id, so a refresh to a word would stop the session only to go back.
  test "a refresh to a model's word is refused with nothing begun", ctx do
    assert {:refused, {:model_word, "opus"}} = refresh(%{@new | model: "opus"})
    assert {:refused, {:model_word, "sonnet"}} = refresh(%{@new | model: "sonnet"})
    assert {:ok, []} = Acts.rows(ctx.acts, act: "refresh")
    assert %{move: nil, status: "running", pid: pid} = row(ctx)
    assert pid == ctx.old and asked(ctx) == []
  end

  # RefreshDies: the new process ends by itself while it verifies, a failed start.
  test "a new process that dies while it verifies goes back", ctx do
    set_facts(ctx, {:not_read, :line})
    assert {:ok, %{act: act}} = refresh()
    assert {:ok, new} = row_when(ctx, &(&1.move == "verifying" and &1.status == "running"))

    assert {:ok, %{status: 0}} = kill(new.pid, "-KILL")

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", "{:launch, :not_running}"]
    assert {:ok, back} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert back.pid != new.pid
  end

  # F-573 on a refresh: a resume refused while the scope stays loaded is asked again up to the
  # launch's own deadline (5 min here), not the verify bound (2 min) each round writes with
  # `verifying`, and then the way back follows.
  test "a scope that stays loaded goes back at the launch's first deadline", ctx do
    loaded = {:answer, {:refused, {:scope_loaded, "caf-main.scope"}}}
    plan(ctx, :resume, List.duplicate(loaded, 100))
    assert {:ok, %{act: act}} = refresh()
    assert {:ok, _} = resumes(ctx, 1)

    # Past a verify bound, short of the first deadline: the next round goes on waiting.
    Agent.update(ctx.clock, &(&1 + 200_000))
    n = Agent.get(ctx.plans, & &1.resumes)
    assert {:ok, _} = resumes(ctx, n + 1)
    assert {:ok, _} = row_when(ctx, &(&1.move == "stopping"))

    Agent.update(ctx.clock, &(&1 + 101_000))
    assert {:ok, row} = row_when(ctx, &(&1.move == "returning"))
    first = ~s({:unknown_past_deadline, {:scope_loaded, "caf-main.scope"}})
    assert Agents.move(row).program["why"] == first

    plan(ctx, :resume, [])
    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", first]
    assert {:ok, _} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
  end

  defp resumes(ctx, n),
    do: await(fn -> if Agent.get(ctx.plans, & &1.resumes) >= n, do: {:ok, n} end, scaled(30_000))

  defp blockers(row), do: ((Agents.move(row) || %{})[:waits] || %{})["blockers"] || []

  # Switch, CopiedTo, RefreshLaunch, Verified: the conversation goes to the target whole, and
  # the same session runs there on the new program.
  test "a switch copies the conversation to the other account and verifies it there", ctx do
    assert {:ok, %{act: act, from: from, to: to}} = refresh(@new, account: "spare")
    assert from == Map.put(Map.take(ctx.before, [:release, :model]), :account, "work")
    assert to == Map.put(@new, :account, "spare")

    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert {:ok, row} = row_when(ctx, &(&1.move == nil))
    assert %{status: "running", account: "spare", session_id: sid} = row
    assert sid == ctx.sid and row.pid != ctx.old
    assert File.read!(transcript(ctx, "spare")) == File.read!(transcript(ctx, "work"))
  end

  # CopiedTo after a restart: the copy is marked on the row before the launch, so a restart
  # launches without a second copy, and one process runs, verified.
  test "a restart after the switch's copy launches once more and copies nothing again", ctx do
    plan(ctx, :launch, [{:hold, self()}])
    assert {:ok, %{act: act}} = refresh(@new, account: "spare")
    assert_receive {:launch_held, _hook}, scaled(15_000)
    assert %{move: "stopping"} = held = row(ctx)
    assert Agents.move(held).program["copied"] == true
    copied = Transcripts.Copy.copied_at(transcript(ctx, "spare"))
    assert is_integer(copied)

    Process.exit(mover(), :kill)
    MoverSetup.restart(ctx)

    assert {:ok, %{outcome: "verified"}} = ended(ctx, act)
    assert {:ok, row} = row_when(ctx, &(&1.move == nil))
    assert %{status: "running", account: "spare", session_id: sid} = row
    assert sid == ctx.sid and row.pid != ctx.old
    refute alive?(ctx.old)
    assert Transcripts.Copy.copied_at(transcript(ctx, "spare")) == copied
    assert asked(ctx) == [@new, @new]
  end

  # VerifyBoundPasses on the target (a login that fails there reports nothing), CopiedBack:
  # the main is back on its own account, the same session, its conversation whole.
  test "a switch whose target reports nothing by the verify bound goes back whole", ctx do
    whole = File.read!(transcript(ctx, "work"))
    set_facts(ctx, {:not_read, :line})
    assert {:ok, %{act: act}} = refresh(@new, account: "spare")
    on_target = &(&1.move == "verifying" and &1.status == "running" and &1.account == "spare")
    assert {:ok, _} = row_when(ctx, on_target)

    Agent.update(ctx.clock, &(&1 + 120_001))
    Mover.cue(mover(), %{topic: "registry:test"})

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["back", "{:verify, {:not_reported, 120000}}"]
    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert %{account: "work", session_id: sid} = row
    assert sid == ctx.sid
    assert String.starts_with?(File.read!(transcript(ctx, "work")), whole)
    assert asked(ctx) == [@new, old_program(ctx.before)]
  end

  # RefreshBack's failure after a switch: the row is left stopped on its own account, where
  # its transcript is, and the act names both failures.
  test "a switch whose way back fails too leaves the row stopped on its own account", ctx do
    plan(ctx, :launch, [{:answer, {:refused, :no_release}}, {:answer, {:refused, :gone}}])
    assert {:ok, %{act: act}} = refresh(@new, account: "spare")

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert JSON.decode!(reason) == ["down", ":no_release", "gone"]
    assert {:ok, row} = row_when(ctx, &(&1.move == nil))
    assert %{status: "stopped", account: "work", session_id: sid} = row
    assert sid == ctx.sid
    refute alive?(ctx.old)
  end

  # PickRefused: a target the app does not take refuses the switch before its stop.
  test "a switch to an account that is not usable is refused with nothing touched", ctx do
    flag(ctx, "spare")
    assert {:ok, %{act: act}} = refresh(@new, account: "spare")

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert ["pick", ["account", "spare", ["app", "flagged spare"]]] = JSON.decode!(reason)
    assert %{move: nil, account: "work", pid: pid} = row(ctx)
    assert pid == ctx.old and alive?(ctx.old)
    assert asked(ctx) == []
  end

  # F-831, PickRefused: a target that has not trusted the agent's folder refuses the switch
  # before its stop, as a target that is not usable does.
  test "a switch to an account that has not trusted the folder is refused with nothing touched",
       ctx do
    File.write!(Path.join(ctx.dirs["spare"], ".claude.json"), ~s({"projects":{}}))
    assert {:ok, %{act: act}} = refresh(@new, account: "spare")

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert ["trust", "spare", ["not_trusted", _cwd]] = JSON.decode!(reason)
    assert %{move: nil, account: "work", pid: pid} = row(ctx)
    assert pid == ctx.old and alive?(ctx.old)
    assert asked(ctx) == []
  end

  # RefreshLaunch's target read again: flagged after the stop, the old account takes it back.
  test "a target flagged between the stop and the resume goes back to the old account", ctx do
    plan(ctx, :stop, [{:hold, self()}])
    assert {:ok, %{act: act}} = refresh(@new, account: "spare")
    assert_receive {:stop_held, holder}, scaled(15_000)
    flag(ctx, "spare")
    send(holder, :go)

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert ["back", why] = JSON.decode!(reason)
    assert why =~ "flagged spare"
    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert %{account: "work", session_id: sid} = row
    assert sid == ctx.sid
    assert asked(ctx) == [old_program(ctx.before)]
  end

  # Wrong, RefreshKill, CopiedBack (ConversationWhole): a login that fails after the resume
  # shows as another report; what the new process wrote comes back to the old account.
  test "a wrong process on the target is stopped, and what it wrote comes back", ctx do
    set_facts(ctx, {:not_read, :line})
    assert {:ok, %{act: act}} = refresh(@new, account: "spare")
    on_target = &(&1.move == "verifying" and &1.status == "running" and &1.account == "spare")
    assert {:ok, _} = row_when(ctx, on_target)
    append(ctx, "spare", ~s({"type":"user","message":{"content":"on spare"}}\n))
    set_facts(ctx, {:current, %{release: "2.1.322", model: "m-1"}})

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert ["back", why] = JSON.decode!(reason)
    assert why =~ ":wrong"
    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert %{account: "work", session_id: sid} = row
    assert sid == ctx.sid
    assert File.read!(transcript(ctx, "work")) =~ "on spare"
    assert File.read!(transcript(ctx, "work")) == File.read!(transcript(ctx, "spare"))
  end

  # A retry (Move.tla's Retry, NoOwnTurnLost): a target holding turns of its own is not copied
  # over. The copy is refused, naming it, and the session runs on where it was.
  test "a switch to a target with turns of its own is refused at the copy", ctx do
    own = File.read!(transcript(ctx, "work")) <> ~s({"type":"user","message":{"content":"own"}}\n)
    append(ctx, "spare", own)
    assert {:ok, %{act: act}} = refresh(@new, account: "spare")

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert ["back", why] = JSON.decode!(reason)
    assert why =~ "not_prefix" and why =~ ":ahead"
    assert {:ok, row} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert %{account: "work", session_id: sid} = row
    assert sid == ctx.sid
    assert File.read!(transcript(ctx, "spare")) == own
    refute File.read!(transcript(ctx, "work")) =~ "own"
    assert asked(ctx) == [old_program(ctx.before)]
  end

  # CopiedBack refused (CopiesOnlyGrow): an old transcript that is not the start of the
  # target's is not replaced; what stays on the target is named in the act's reason.
  test "a copy back onto a transcript that is not its start replaces nothing and names it",
       ctx do
    set_facts(ctx, {:not_read, :line})
    assert {:ok, %{act: act}} = refresh(@new, account: "spare")
    on_target = &(&1.move == "verifying" and &1.status == "running" and &1.account == "spare")
    assert {:ok, _} = row_when(ctx, on_target)
    append(ctx, "spare", ~s({"type":"user","message":{"content":"one"}}\n))
    append(ctx, "spare", ~s({"type":"user","message":{"content":"two"}}\n))
    append(ctx, "work", ~s({"type":"user","message":{"content":"apart"}}\n))
    old = File.read!(transcript(ctx, "work"))
    set_facts(ctx, {:current, %{release: "2.1.322", model: "m-1"}})

    assert {:ok, %{outcome: "failed", reason: reason}} = ended(ctx, act)
    assert ["back", _why, ["turns", turns]] = JSON.decode!(reason)
    assert turns =~ "spare" and turns =~ "not_prefix"
    assert {:ok, %{account: "work"}} = row_when(ctx, &(&1.move == nil and &1.status == "running"))
    assert File.read!(transcript(ctx, "work")) == old
    assert File.read!(transcript(ctx, "spare")) =~ "two"
  end

  defp refresh(program \\ @new, opts \\ []),
    do: Mover.refresh(mover(), "handover", "main", program, opts)

  # The session's status file as `Accounts.prepare/3`'s command writes it: the input's bytes,
  # in the 2.1.322 shape (F-356), under the session's id.
  defp draw(ctx, model, duration) do
    input = %{
      session_id: ctx.sid,
      model: %{id: model, display_name: model},
      cost: %{total_cost_usd: 0, total_duration_ms: duration}
    }

    dir = Path.join([ctx.dirs["work"], "framework", "status"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, ctx.sid <> ".json"), JSON.encode!(input))
  end

  # The `Mover`'s `facts:` as the surface makes it, over the real `Registry`'s rows; the
  # stand-in's session file names no release, so the wanted one is added. Each read is told.
  defp registry_facts(ctx, release \\ @new.release) do
    test = self()

    MoverSetup.set_facts(ctx, fn row ->
      {:ok, %{rows: files}} = Registry.rows(ctx.registry, row.account)
      file = Sessions.Turn.file(row, files)
      send(test, :facts_read)
      Facts.reported(file && Map.put(file, :version, release))
    end)
  end

  # The `Registry` read again, and then a whole step of the `Mover` over what it found.
  defp read_again(ctx) do
    {:ok, _} = Registry.read(ctx.registry)
    flush()
    Mover.cue(mover(), %{topic: "registry:test"})
    assert_receive :facts_read, scaled(20_000)
  end

  defp flush do
    receive do
      :facts_read -> flush()
    after
      0 -> :ok
    end
  end

  # The new process's first drawing read, its digest on the row, or how the act ended instead.
  defp based(ctx, act) do
    await(
      fn ->
        case {Agents.move(row(ctx)), Acts.get(ctx.acts, act)} do
          {%{program: %{"drawn" => _}}, _} -> {:ok, :base}
          {_, {:ok, %{status: "settled"} = act}} -> {:ok, {act.outcome, act.reason}}
          open -> {:open, Map.take(row(ctx) || %{}, [:status, :move, :move_waits]), open}
        end
      end,
      scaled(20_000)
    )
  end

  defp flag(ctx, account), do: Agent.update(ctx.flags, &[account | &1])

  defp transcript(ctx, account) do
    {:ok, path} = Transcripts.path(ctx.dirs[account], ctx.dir, ctx.sid)
    path
  end

  defp append(ctx, account, text) do
    path = transcript(ctx, account)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text, [:append])
  end

  defp mover, do: Process.get(:mover)

  defp plan(ctx, key, plans), do: Agent.update(ctx.plans, &%{&1 | key => plans})

  defp set_facts(ctx, answer), do: Agent.update(ctx.plans, &%{&1 | facts: answer})

  defp asked(ctx), do: Agent.get(ctx.plans, & &1.asked)

  # The program the way back asks for: the row's release and model, its effort when it has one,
  # and the path its last start ran.
  defp old_program(row) do
    old = Map.take(row, [:release, :model])
    old = if row.effort, do: Map.put(old, :effort, row.effort), else: old
    Map.put(old, :claude, row.claude)
  end

  defp row(ctx), do: Agents.get(ctx.agents, "main")

  defp row_when(ctx, ready?) do
    await(
      fn ->
        row = row(ctx)
        if row && ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(20_000)
    )
  end

  defp ended(ctx, act, timeout \\ scaled(20_000)) do
    await(
      fn ->
        case Acts.get(ctx.acts, act) do
          {:ok, %{status: "settled"}} = settled -> settled
          open -> {:open, open}
        end
      end,
      timeout
    )
  end
end
