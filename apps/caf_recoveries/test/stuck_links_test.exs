defmodule CodingAgentFramework.StuckLinksTest do
  # The detector of a stuck link on a real `Watch`. The test says what each link's status is.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{StuckLinks, Watch}

  doctest StuckLinks

  setup do
    db = Path.join(test_dir(), "watch.db")
    remedies = Map.take(Watch.default_remedies(), ["stuck_link"])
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
    rows = for {host, link} <- links, do: %{host: Atom.to_string(host), link: link}
    Agent.update(ctx.links, fn _ -> {:ok, rows} end)
  end

  defp link(state, taken, node \\ "n1"), do: {:ok, %{state: state, node: node, taken: taken}}
  defp stuck(n), do: link({:stuck, n, {:unknown_kind, "news"}}, n - 1)

  defp symptoms(ctx) do
    {:ok, rows} = Watch.read(ctx.watch, kind: "stuck_link")
    for r <- rows, do: {r.state, r.status}
  end

  test "a stuck link is one symptom, with the fact it is stuck at", ctx do
    state = "stuck_link:mac:n1:7"
    answer = {:ok, %{stuck: [state], waiting: []}}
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
      assert says(ctx, mac: between) == {:ok, %{stuck: [], waiting: waiting}}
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
end
