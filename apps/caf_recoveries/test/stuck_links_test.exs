defmodule CodingAgentFramework.StuckLinksTest do
  # The detector of a stuck link on a real `Watch`. The test says what each link's status is.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{StuckLinks, Watch}

  doctest StuckLinks

  setup do
    db = Path.join(test_dir(), "watch.db")
    remedies = Map.take(Watch.default_remedies(), ["stuck_link", "host_down"])
    me = self()
    notify = fn cue -> with {:cue, _} <- send(me, {:cue, cue}), do: :ok end
    watch = start_supervised!({Watch, db: db, remedies: remedies, notify: notify})
    links = start_supervised!({Agent, fn -> {:ok, []} end})
    ctx = %{watch: watch, links: links, again_after: 60_000}
    Map.put(ctx, :detector, start(ctx))
  end

  defp start(ctx) do
    read = fn -> Agent.get(ctx.links, & &1) end
    given = [read: read, watch: ctx.watch, clock: fn -> 7_000 end, again_after: ctx.again_after]
    start_supervised!({StuckLinks, given}, id: make_ref())
  end

  # What each link says from now on, and what the detector answers of it.
  defp says(ctx, links) do
    set(ctx, links)
    StuckLinks.check(ctx.detector)
  end

  defp set(ctx, links) do
    rows =
      for {host, link} <- links do
        # `{:at, state}` is a host whose processes are not up.
        {state, link} =
          case link do
            {:at, state} -> {state, nil}
            link -> {:running, link}
          end

        %{host: Atom.to_string(host), state: state, link: link}
      end

    Agent.update(ctx.links, fn _ -> {:ok, rows} end)
  end

  defp link(state, taken, node \\ "n1"), do: {:ok, %{state: state, node: node, taken: taken}}
  defp stuck(n), do: link({:stuck, n, {:unknown_kind, "news"}}, n - 1)

  defp symptoms(ctx) do
    {:ok, rows} = Watch.read(ctx.watch, kind: "stuck_link")
    for r <- rows, do: {r.state, r.status}
  end

  test "a stuck link whose host a person removed is stuck no more", ctx do
    state = "stuck_link:mac:n1:7"
    assert {:ok, %{stuck: [^state]}} = says(ctx, mac: stuck(7))
    assert says(ctx, mac: link(:down, 6)) == {:ok, %{down: [], stuck: [], waiting: [state]}}
    assert says(ctx, mac: link(:removed, 6)) == {:ok, %{down: [], stuck: [], waiting: []}}
    assert [{^state, status}] = symptoms(ctx)
    assert status != "open"
  end

  test "a stuck link is one symptom, with the fact it is stuck at", ctx do
    state = "stuck_link:mac:n1:7"
    answer = {:ok, %{down: [], stuck: [state], waiting: []}}
    assert says(ctx, mac: stuck(7), pi: link(:up, 3)) == answer
    assert says(ctx, mac: stuck(7), pi: link(:up, 3)) == answer

    assert {:ok, [%{target: "host:mac", since: 7_000, status: "open", evidence: evidence}]} =
             Watch.read(ctx.watch, kind: "stuck_link")

    assert %{"host" => "mac", "node" => "n1", "n" => 7, "reason" => reason} =
             JSON.decode!(evidence)

    assert reason == ~s({:unknown_kind, "news"})
  end

  # `Watch` never opens a state again, so one that passed too soon would be hidden for good.
  test "it stays while a new connection tries the fact again, also over a restart", ctx do
    says(ctx, mac: stuck(7))
    open = [{"stuck_link:mac:n1:7", "open"}]

    for between <- [link(:down, 6), link(:greeting, 6), link(:up, 6), nil] do
      waiting = ["stuck_link:mac:n1:7"]
      assert says(ctx, mac: between) == {:ok, %{down: [], stuck: [], waiting: waiting}}
      assert symptoms(ctx) == open
    end

    ctx = %{ctx | detector: start(ctx)}
    assert {:ok, _} = says(ctx, mac: link(:up, 6))
    assert symptoms(ctx) == open
  end

  for {name, now} <- [
        {"the link went past the fact", [mac: {:ok, %{state: :down, node: "n1", taken: 7}}]},
        {"the node has another store", [mac: {:ok, %{state: :up, node: "n2", taken: 0}}]},
        {"the host has no node any more", []}
      ] do
    test "it passes once #{name}", ctx do
      says(ctx, mac: stuck(7), pi: stuck(7))
      assert {:ok, _} = says(ctx, unquote(Macro.escape(now)) ++ [pi: stuck(7)])

      assert symptoms(ctx) ==
               [{"stuck_link:mac:n1:7", "passed"}, {"stuck_link:pi:n1:7", "open"}]
    end
  end

  test "a lost store that can't be taken is one too", ctx do
    says(ctx, mac: link({:stuck, :lost, :bad_answer}, 9))
    says(ctx, mac: link(:down, 9))
    assert symptoms(ctx) == [{"stuck_link:mac:n1:lost", "open"}]
    says(ctx, mac: link(:up, 0, "n2"))
    assert symptoms(ctx) == [{"stuck_link:mac:n1:lost", "passed"}]
  end

  test "a link that did not answer leaves its symptom", ctx do
    says(ctx, mac: stuck(7))
    timeout = {:unknown, {:timeout, 5_000}}
    assert says(ctx, mac: timeout, pi: stuck(2)) == {:unknown, {:unread, ["mac"]}}
    assert symptoms(ctx) == [{"stuck_link:mac:n1:7", "open"}, {"stuck_link:pi:n1:2", "open"}]
  end

  # The last cue came when the link was up and had not yet taken the fact, or did not answer.
  for {name, last} <- [
        {"is up", {:ok, %{state: :up, node: "n1", taken: 6}}},
        {"did not answer", {:unknown, {:timeout, 5_000}}}
      ] do
    test "a symptom whose link #{name} passes with no other cue", ctx do
      says(ctx, mac: stuck(7))
      ctx = %{ctx | detector: start(%{ctx | again_after: 1})}
      set(ctx, mac: unquote(Macro.escape(last)))
      StuckLinks.cue(ctx.detector)
      # Answered once that cue's check has run.
      StuckLinks.check(ctx.detector)
      assert symptoms(ctx) == [{"stuck_link:mac:n1:7", "open"}]

      set(ctx, mac: link(:up, 7))
      passed(ctx)
    end
  end

  defp passed(ctx) do
    assert_receive {:cue, _}, scaled(5_000)
    unless symptoms(ctx) == [{"stuck_link:mac:n1:7", "passed"}], do: passed(ctx)
  end

  # `host_down` (F-958, HostDown.tla).
  defp ended(at, last \\ {:link, :sqlite}), do: {:at, {:ended, last, at}}

  defp downs(ctx) do
    {:ok, rows} = Watch.read(ctx.watch, kind: "host_down")
    for r <- rows, do: {r.state, r.status}
  end

  test "a host that is down is one symptom for each end, with a name that is cut", ctx do
    long = Module.concat([String.duplicate("Long", 50)])
    one = {:ok, %{down: ["host_down:mac:5"], stuck: [], waiting: []}}
    assert says(ctx, mac: ended(5, {:link, long}), pi: link(:up, 3)) == one
    assert says(ctx, mac: ended(5, {:link, long}), pi: link(:up, 3)) == one

    # Another detector, as after a restart, finds the same row.
    ctx = %{ctx | detector: start(ctx)}
    assert says(ctx, mac: ended(5, {:link, long}), pi: link(:up, 3)) == one

    assert {:ok, [%{target: "host:mac", since: 5, status: "open", evidence: evidence}]} =
             Watch.read(ctx.watch, kind: "host_down")

    assert %{"host" => "mac", "last" => "link, Long" <> _ = last} = JSON.decode!(evidence)
    assert String.length(last) == String.length("link, ") + 100

    says(ctx, mac: ended(6, :not_known), pi: link(:up, 3))
    assert downs(ctx) == [{"host_down:mac:5", "passed"}, {"host_down:mac:6", "open"}]
  end

  test "it passes once the host runs or has no node, and not while it starts", ctx do
    says(ctx, mac: ended(5), pi: ended(5))

    assert says(ctx, mac: {:at, :starting}, pi: ended(5)) ==
             {:ok, %{down: ["host_down:pi:5"], stuck: [], waiting: ["host_down:mac:5"]}}

    assert downs(ctx) == [{"host_down:mac:5", "open"}, {"host_down:pi:5", "open"}]
    says(ctx, mac: link(:down, 0), pi: ended(5))
    assert downs(ctx) == [{"host_down:mac:5", "passed"}, {"host_down:pi:5", "open"}]
    says(ctx, mac: link(:down, 0))
    assert downs(ctx) == [{"host_down:mac:5", "passed"}, {"host_down:pi:5", "passed"}]
  end

  # The one cue of an end comes while nothing can be written, and no other cue follows.
  test "an end whose first write was refused is written by a later check", ctx do
    name = :"watch_#{System.unique_integer([:positive])}"
    set(ctx, mac: ended(5))
    late = start(%{ctx | watch: name, again_after: 1})
    assert {:refused, _} = StuckLinks.check(late)
    me = self()
    notify = fn cue -> with {:cue, _} <- send(me, {:cue, cue}), do: :ok end
    given = [db: Path.join(test_dir(), "late.db"), name: name, notify: notify]
    given = [remedies: Watch.default_remedies()] ++ given
    start_supervised!({Watch, given}, id: :late)
    assert_receive {:cue, _}, scaled(5_000)
    assert downs(%{watch: name}) == [{"host_down:mac:5", "open"}]
  end

  # A list that lacks `stuck_link` refuses that symptom, and the person is asked all the same.
  test "a stuck link that can't be written holds up no host that is down", ctx do
    given = [db: Path.join(test_dir(), "own.db")]
    given = [remedies: Map.take(Watch.default_remedies(), ["host_down"])] ++ given
    ctx = %{ctx | watch: start_supervised!({Watch, given}, id: :own)}
    ctx = %{ctx | detector: start(ctx)}
    assert says(ctx, linux: stuck(7), mac: ended(5)) == {:refused, {:unknown_kind, "stuck_link"}}
    assert downs(ctx) == [{"host_down:mac:5", "open"}]
  end
end
