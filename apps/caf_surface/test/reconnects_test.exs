defmodule CodingAgentFramework.ReconnectsTest do
  @moduledoc """
  `Reconnects` (F-720, F-720b, `Reconnect.tla`): at its start each live interactive agent is
  due once, under a claim of its own start, and is tried at most two at a time, the least
  recently tried first. A refusal that typed nothing keeps it due after a rest; any other
  answer settles the claim and is never tried again by that start. What `Acts` does not take
  is written again at the interval. A start closes the claims its previous start left open.
  The tries' answers here are the test's, as `Mailbox.reconnect_mcp/4` gives them for `:all`
  (`MailboxReconnectTest` reads them from the screen): each try sends the test its name and
  waits for the answer to give.

  Written from F-720's tests (8dccad6a).
  """
  use ExUnit.Case, async: true

  defmodule BusyActs do
    @moduledoc """
    `Acts` as a busy store answers it: each request whose tag is in `busy` is answered
    `{:unknown, :store_busy}` and announced to `to` as `{:busy, tag}`; the rest go to `real`.
    """
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))
    def busy(proxy, tags), do: GenServer.call(proxy, {__MODULE__, tags})

    @impl true
    def init(s), do: {:ok, s}

    @impl true
    def handle_call({__MODULE__, tags}, _from, s), do: {:reply, :ok, %{s | busy: tags}}

    def handle_call(request, _from, s) do
      tag = elem(request, 0)

      if tag in s.busy do
        send(s.to, {:busy, tag})
        {:reply, {:unknown, :store_busy}, s}
      else
        {:reply, GenServer.call(s.real, request), s}
      end
    end
  end

  import CodingAgentFramework.TestHost, only: [await: 1, scaled: 1, test_dir: 0]
  @subject_bound 500
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Acts, Reconnects}

  @actor "reconnects:laptop"

  setup do
    db = Path.join(test_dir(), "acts.db")
    acts = start_supervised!({Acts, db: db, start_id: "s1", host: "laptop", instance: "a"})
    live = start_supervised!({Agent, fn -> ["app-a", "app-b"] end})
    %{acts: acts, live: live}
  end

  # A try sends the test its name and its own pid, and answers what the test sends back.
  defp start(ctx, id \\ Reconnects, opts \\ []) do
    me = self()

    reconnect = fn name ->
      send(me, {:try, name, self()})

      receive do
        {:answer, :raise} -> raise "a try's own error"
        {:answer, answer} -> answer
      after
        # Past every wait of a test, so only the test ends a try.
        600_000 -> {:unknown, :test_gave_no_answer}
      end
    end

    spec =
      {
        Reconnects,
        [
          live: fn -> Agent.get(ctx.live, & &1) end,
          reconnect: reconnect,
          acts: ctx.acts,
          actor: @actor,
          # Past every test's end: only a cue tries again here.
          interval: 600_000
        ] ++ opts
      }

    start_supervised!(Supervisor.child_spec(spec, id: id))
  end

  defp tried(name), do: assert_receive({:try, ^name, _}, scaled(10_000))
  defp answer({:try, _, pid}, answer), do: send(pid, {:answer, answer})

  defp rows(ctx, target), do: Acts.rows(ctx.acts, actor: @actor, target: target)

  defp settled(ctx, target, outcome) do
    case rows(ctx, target) do
      {:ok, [%{status: "settled", outcome: ^outcome} = row]} -> {:ok, row}
      other -> {:not_yet, other}
    end
  end

  # Every try has ended and its answer is read: what is due then.
  defp idle(reconnects) do
    case Reconnects.due(reconnects) do
      {:ok, %{trying: []} = due} -> {:ok, due}
      other -> {:not_yet, other}
    end
  end

  test "a connected client is left alone: none_needed settles verified, and is not tried again",
       ctx do
    Agent.update(ctx.live, fn _ -> ["app-a"] end)
    reconnects = start(ctx)
    answer(tried("app-a"), {:ok, %{done: :none_needed}})

    assert {:ok, %{acted_at: at, answer: answer}} =
             await(fn -> settled(ctx, "app-a", "verified") end)

    assert is_integer(at) and answer =~ "none_needed"
    assert {:ok, %{due: due}} = await(fn -> idle(reconnects) end)
    assert due == %{}

    Reconnects.cue(reconnects, %{topic: "sessions:laptop"})
    assert {:ok, %{due: %{}, trying: []}} = Reconnects.due(reconnects)
    refute_received {:try, _, _}
  end

  test "a failed client comes back verified; servers still not connected settle failed", ctx do
    start(ctx)
    answer(tried("app-a"), {:ok, %{done: :reconnected}})
    answer(tried("app-b"), {:ok, %{done: :failed, connected: 1, of: 2}})

    assert {:ok, _} = await(fn -> settled(ctx, "app-a", "verified") end)

    assert {:ok, %{reason: reason, acted_at: at}} =
             await(fn -> settled(ctx, "app-b", "failed") end)

    assert reason =~ "not_connected" and is_integer(at)
  end

  test "a release with no wording settles unknown_command once, with no try again", ctx do
    Agent.update(ctx.live, fn _ -> ["app-a"] end)
    reconnects = start(ctx)
    answer(tried("app-a"), {:refused, {:unknown_command, "/mcp reconnect"}})

    assert {:ok, %{reason: reason, acted_at: nil}} =
             await(fn -> settled(ctx, "app-a", "failed") end)

    assert reason =~ "unknown_command"
    assert {:ok, %{due: %{}}} = await(fn -> idle(reconnects) end)

    Reconnects.cue(reconnects, %{topic: "intake:laptop:s1:waiters"})
    assert {:ok, %{due: %{}, trying: []}} = Reconnects.due(reconnects)
    refute_received {:try, _, _}
  end

  test "a running turn or a draft keeps it due; after its rest the next idle turn takes it",
       ctx do
    Agent.update(ctx.live, fn _ -> ["app-a"] end)
    reconnects = start(ctx, Reconnects, interval: 50, rest: 200)
    answer(tried("app-a"), {:refused, {:turn, :running}})

    # The interval after its rest tries it again, its claim still open. Each look is taken
    # while a try waits on the test, so no try can start between them.
    try = tried("app-a")
    still_due(ctx, reconnects)
    answer(try, {:refused, {:screen, %{state: :idle, box: "half a thought"}}})

    try = tried("app-a")
    still_due(ctx, reconnects)
    answer(try, {:ok, %{done: :reconnected}})
    assert {:ok, _} = await(fn -> settled(ctx, "app-a", "verified") end)
  end

  test "cues during the rest try nothing", ctx do
    Agent.update(ctx.live, fn _ -> ["app-a"] end)
    reconnects = start(ctx)
    answer(tried("app-a"), {:refused, {:turn, :running}})
    assert {:ok, _} = await(fn -> idle(reconnects) end)

    for topic <- ~w(sessions:laptop intake:laptop:s1:waiters sessions:laptop),
        do: Reconnects.cue(reconnects, %{topic: topic})

    # The cues are cast before this call, so a try they started would be in `trying`.
    assert {:ok, %{due: %{"app-a" => _}, trying: []}} = Reconnects.due(reconnects)
    refute_received {:try, _, _}
  end

  # Without the least recently tried first, the slot each refusal frees goes back to app-a or
  # app-b, the first names, and app-c is never reached. No bound frees a slot meanwhile.
  test "two agents in long turns, with a cue after every answer, hold up no third", ctx do
    Agent.update(ctx.live, fn _ -> ["app-a", "app-b", "app-c"] end)
    reconnects = start(ctx, Reconnects, rest: 0, bound: 600_000)
    a = tried("app-a")
    b = tried("app-b")

    for try <- [a, b] do
      answer(try, {:refused, {:turn, :running}})
      Reconnects.cue(reconnects, %{topic: "sessions:laptop"})
    end

    tried("app-c")
  end

  test "the start's step waits while Acts is busy, then claims and tries", ctx do
    acts = start_supervised!({BusyActs, real: ctx.acts, to: self(), busy: [:interrupt]})

    log =
      capture_log(fn ->
        start(ctx, Reconnects, acts: acts, interval: 50)
        # Asked again at the interval, and only the first wait is logged.
        assert_receive {:busy, :interrupt}, scaled(10_000)
        assert_receive {:busy, :interrupt}, scaled(10_000)
        refute_received {:try, _, _}
        BusyActs.busy(acts, [])
        tried("app-a")
        tried("app-b")
      end)

    assert [_] = Regex.scan(~r/the start's step waits/, log)
  end

  test "a claim refused as busy is taken later and tried", ctx do
    Agent.update(ctx.live, fn _ -> ["app-a"] end)
    acts = start_supervised!({BusyActs, real: ctx.acts, to: self(), busy: [:claim]})
    start(ctx, Reconnects, acts: acts, interval: 50)
    assert_receive {:busy, :claim}, scaled(10_000)
    refute_received {:try, _, _}

    BusyActs.busy(acts, [])
    tried("app-a")
    assert {:ok, [%{status: "claimed"}]} = rows(ctx, "app-a")
  end

  test "a settle refused as busy is written later, with no second try", ctx do
    Agent.update(ctx.live, fn _ -> ["app-a"] end)
    acts = start_supervised!({BusyActs, real: ctx.acts, to: self(), busy: []})
    reconnects = start(ctx, Reconnects, acts: acts, interval: 50)
    try = tried("app-a")

    BusyActs.busy(acts, [:settle])
    answer(try, {:ok, %{done: :reconnected}})
    assert_receive {:busy, :settle}, scaled(10_000)
    assert_receive {:busy, :settle}, scaled(10_000)
    assert {:ok, %{due: %{}, trying: []}} = Reconnects.due(reconnects)
    assert {:ok, [%{status: "claimed"}]} = rows(ctx, "app-a")

    BusyActs.busy(acts, [])
    assert {:ok, _} = await(fn -> settled(ctx, "app-a", "verified") end)
    refute_received {:try, _, _}
  end

  test "an unknown result is not typed again by the start", ctx do
    Agent.update(ctx.live, fn _ -> ["app-a"] end)
    reconnects = start(ctx)
    answer(tried("app-a"), {:unknown, {:no_result, nil}})
    assert {:ok, _} = await(fn -> settled(ctx, "app-a", "unknown") end)

    Reconnects.cue(reconnects, %{topic: "sessions:laptop"})
    assert {:ok, %{due: %{}, trying: []}} = Reconnects.due(reconnects)
    refute_received {:try, _, _}
  end

  test "the third agent waits while two are tried, and goes when one ends", ctx do
    Agent.update(ctx.live, fn _ -> ["app-a", "app-b", "app-c"] end)
    reconnects = start(ctx)
    first = tried("app-a")
    tried("app-b")

    # The two were started in one step, so the third would show in `trying` with them.
    assert {:ok, %{due: due, trying: trying}} = Reconnects.due(reconnects)
    assert Enum.sort(trying) == ["app-a", "app-b"]
    assert Map.has_key?(due, "app-c")
    refute_received {:try, "app-c", _}

    answer(first, {:ok, %{done: :none_needed}})
    tried("app-c")
  end

  test "a try that crashes or runs past its bound is unknown, and the part lives on", ctx do
    {reconnects, log} =
      with_log(fn ->
        reconnects = start(ctx, Reconnects, bound: @subject_bound)
        answer(tried("app-a"), :raise)
        # app-b's try never answers: the bound kills it.
        tried("app-b")
        assert {:ok, _} = await(fn -> settled(ctx, "app-a", "unknown") end)
        reconnects
      end)

    assert log =~ "the try for app-a ended"
    assert {:ok, %{reason: reason}} = await(fn -> settled(ctx, "app-b", "unknown") end)
    assert reason =~ "bound"
    assert {:ok, %{due: %{}, trying: []}} = await(fn -> idle(reconnects) end)
    assert Process.alive?(reconnects)
  end

  test "an agent that ends while due is settled not live and not tried again", ctx do
    reconnects = start(ctx)
    answer(tried("app-a"), {:refused, {:screen, %{state: :running}}})
    answer(tried("app-b"), {:ok, %{done: :reconnected}})
    assert {:ok, _} = await(fn -> idle(reconnects) end)

    Agent.update(ctx.live, fn _ -> ["app-b"] end)
    Reconnects.cue(reconnects, %{topic: "sessions:laptop"})
    assert {:ok, %{reason: reason}} = await(fn -> settled(ctx, "app-a", "failed") end)
    assert reason =~ "not_live"
    refute_received {:try, _, _}
  end

  test "a start closes the claim the previous start left open, and claims again", ctx do
    start(ctx, :first)
    answer(tried("app-a"), {:refused, {:turn, :running}})
    answer(tried("app-b"), {:refused, {:turn, :running}})
    assert {:ok, [%{status: "claimed"}]} = await(fn -> claimed(ctx, "app-a") end)

    # The listener's restart stops the part with it; the next start finds the claims open.
    :ok = stop_supervised(:first)
    start(ctx, :second)
    a = tried("app-a")
    tried("app-b")
    assert {:ok, [%{status: "interrupted"}, %{status: "claimed"}]} = rows(ctx, "app-a")
    answer(a, {:ok, %{done: :reconnected}})

    assert {:ok, _} =
             await(fn ->
               case rows(ctx, "app-a") do
                 {:ok, [%{status: "interrupted"}, %{outcome: "verified"}]} = ok -> ok
                 other -> {:not_yet, other}
               end
             end)
  end

  defp still_due(ctx, reconnects) do
    assert {:ok, [%{status: "claimed"}]} = rows(ctx, "app-a")
    assert {:ok, %{due: %{"app-a" => _}}} = Reconnects.due(reconnects)
  end

  defp claimed(ctx, target) do
    case rows(ctx, target) do
      {:ok, [%{status: "claimed"}]} = ok -> ok
      other -> {:not_yet, other}
    end
  end

  defp live_reads(reads) do
    receive do
      {:live, names} -> live_reads(reads ++ [names])
    after
      0 -> reads
    end
  end

  # F-860 (`CueMerge.tla`): the cues queued before a pass are that one pass, and it reads the
  # live agents as they are at the last cue. Each read of `live:` tells the test what it read.
  test "a thousand queued cues are one pass, which reads the last cue's live agents", ctx do
    me = self()
    Agent.update(ctx.live, fn _ -> [] end)

    live = fn ->
      names = Agent.get(ctx.live, & &1)
      send(me, {:live, names})
      names
    end

    reconnects = start(ctx, Reconnects, live: live)
    assert {:ok, _} = await(fn -> idle(reconnects) end)
    live_reads([])

    :sys.suspend(reconnects)
    for _ <- 1..999, do: Reconnects.cue(reconnects, %{topic: "sessions:laptop"})
    Agent.update(ctx.live, fn _ -> ["app-z"] end)
    Reconnects.cue(reconnects, %{topic: "sessions:laptop"})
    :sys.resume(reconnects)

    # The call waits behind the queued cues, so their one pass is done once it answers.
    assert {:ok, _} = Reconnects.due(reconnects)
    assert live_reads([]) == [["app-z"]]
  end
end
