defmodule CodingAgentFramework.TranscriptsLiveTest do
  # F-819: each timed pass of the reader reads the sessions its `live:` function names (and,
  # since F-845, the settling ones; `transcripts_tick_test.exs`). So a session is read after a
  # start, a resume, a move and a restart with no message sent and no read asked for. Here the
  # live list is the test's own; the app's is `Sessions.Agents.live_sessions/2`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.Transcripts

  defp prompt(id),
    do: JSON.encode!(%{type: "user", promptId: id, message: %{content: "go"}}) <> "\n"

  setup do
    dir = test_dir()
    me = self()
    # What the live function answers: the list the test set last, or a raise.
    list = start_supervised!({Agent, fn -> {:ok, []} end})

    live = fn ->
      case Agent.get(list, & &1, 5_000) do
        {:raise, text} -> raise text
        answer -> answer
      end
    end

    opts = [
      programs: programs(host()),
      accounts: ["work", "next"],
      db: Path.join(dir, "t.db"),
      notify: &send(me, {:cue, &1}),
      read_mark: &send(me, {:mark, &1}),
      interval: 50
    ]

    start = fn extra -> start_supervised!({Transcripts, opts ++ extra}) end
    topic = &"transcripts:#{host().name}:#{&1}"
    %{dir: dir, list: list, live: live, start: start, topic: topic}
  end

  defp set(list, answer), do: Agent.update(list, fn _ -> answer end, 5_000)

  # A whole pass after now: a pass under way may have asked for the list before it changed, so
  # its end is passed over, and the next pass's end is waited on.
  defp passes(topic) do
    flush_marks()
    assert_receive {:mark, %{topic: ^topic}}
    assert_receive {:mark, %{topic: ^topic}}
  end

  defp flush_marks do
    receive do
      {:mark, _} -> flush_marks()
    after
      0 -> :ok
    end
  end

  # The next cue naming rows of `account`'s topic: its reader wrote them.
  defp written(topic) do
    assert_receive {:cue, %{topic: ^topic, ids: [_ | _]}}
    :ok
  end

  test "a start: the live session is read, with no message and no read asked for", ctx do
    path = Path.join(ctx.dir, "s1.jsonl")
    File.write!(path, prompt("p1"))
    set(ctx.list, {:ok, [{"work", "s1", path}]})
    t = ctx.start.(live: ctx.live)

    written(ctx.topic.("work"))

    assert {:ok, %{path: ^path, prompts: [%{prompt_id: "p1"}]}} =
             Transcripts.session(t, "work", "s1")
  end

  test "a resume on another account is a new key, read at the next pass", ctx do
    path = Path.join(ctx.dir, "s1.jsonl")
    File.write!(path, prompt("p1"))
    set(ctx.list, {:ok, [{"work", "s1", path}]})
    t = ctx.start.(live: ctx.live)
    written(ctx.topic.("work"))

    # The resume takes the session up in account `next`, whose own file holds it.
    resumed = Path.join(ctx.dir, "next-s1.jsonl")
    File.write!(resumed, prompt("p1") <> prompt("p2"))
    set(ctx.list, {:ok, [{"next", "s1", resumed}]})

    written(ctx.topic.("next"))
    assert {:ok, %{path: ^resumed, prompts: prompts}} = Transcripts.session(t, "next", "s1")
    assert Enum.map(prompts, & &1.prompt_id) == ["p1", "p2"]
  end

  test "a move to another account and session is read at the next pass", ctx do
    path = Path.join(ctx.dir, "s1.jsonl")
    File.write!(path, prompt("p1"))
    set(ctx.list, {:ok, [{"work", "s1", path}]})
    t = ctx.start.(live: ctx.live)
    written(ctx.topic.("work"))

    moved = Path.join(ctx.dir, "s1-new.jsonl")
    File.write!(moved, prompt("p3"))
    set(ctx.list, {:ok, [{"next", "s1-new", moved}]})

    written(ctx.topic.("next"))
    assert {:ok, %{prompts: [%{prompt_id: "p3"}]}} = Transcripts.session(t, "next", "s1-new")
  end

  test "a restart reads a live session the reader before it never read", ctx do
    path = Path.join(ctx.dir, "s2.jsonl")
    File.write!(path, prompt("p2"))
    # The reader before the restart had no live list: it never read the session.
    t = ctx.start.([])
    passes(ctx.topic.("work"))
    assert Transcripts.session(t, "work", "s2") == {:refused, :unknown_session}
    :ok = stop_supervised(Transcripts)

    set(ctx.list, {:ok, [{"work", "s2", path}]})
    t = ctx.start.(live: ctx.live)

    written(ctx.topic.("work"))
    assert {:ok, %{prompts: [%{prompt_id: "p2"}]}} = Transcripts.session(t, "work", "s2")
  end

  test "a live session whose file comes later has no row until then, and then the right one",
       ctx do
    path = Path.join(ctx.dir, "s4.jsonl")
    set(ctx.list, {:ok, [{"work", "s4", path}]})
    t = ctx.start.(live: ctx.live)

    # No row, no fault, no failure: as before its start.
    passes(ctx.topic.("work"))
    assert Transcripts.session(t, "work", "s4") == {:refused, :unknown_session}
    refute_received {:cue, %{topic: "transcripts:" <> _, ids: [_ | _]}}

    File.write!(path, prompt("p4"))
    written(ctx.topic.("work"))

    assert {:ok, %{problem: nil, path: ^path, prompts: [%{prompt_id: "p4"}]}} =
             Transcripts.session(t, "work", "s4")
  end

  test "a live function that fails never ends the reader: it is logged once each way", ctx do
    path = Path.join(ctx.dir, "s5.jsonl")
    File.write!(path, prompt("p5"))
    known = Path.join(ctx.dir, "s6.jsonl")
    File.write!(known, prompt("p6"))
    why = "no agent rows #{System.unique_integer([:positive])}"
    set(ctx.list, {:raise, why})

    log =
      capture_log(fn ->
        t = ctx.start.(live: ctx.live)
        # A session a read by name made known settles: no pass ends it while the list fails.
        assert {:ok, _} = Transcripts.read(t, [{"work", "s6", known}])
        # The read's own cue, so the next wait is the pass's.
        written(ctx.topic.("work"))
        passes(ctx.topic.("work"))
        File.write!(known, prompt("p7"), [:append])
        written(ctx.topic.("work"))
        passes(ctx.topic.("work"))
        assert Process.alive?(t)
        assert Transcripts.session(t, "work", "s5") == {:refused, :unknown_session}

        set(ctx.list, {:ok, [{"work", "s5", path}]})
        written(ctx.topic.("work"))
        assert {:ok, %{prompts: [%{prompt_id: "p5"}]}} = Transcripts.session(t, "work", "s5")
        passes(ctx.topic.("work"))
      end)

    lines = log |> String.split("\n") |> Enum.filter(&(&1 =~ why))
    assert [failing, again] = lines, log
    assert failing =~ "cannot read the live sessions"
    assert again =~ "read the live sessions again"
  end
end
