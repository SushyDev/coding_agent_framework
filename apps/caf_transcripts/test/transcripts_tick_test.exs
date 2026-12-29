defmodule CodingAgentFramework.TranscriptsTickTest do
  # F-845 (`model/tla/TranscriptTick.tla`): a timed pass sizes the sessions the live list names,
  # and each one that left it until one whole read after it left found it unchanged, or found no
  # file. No other: an ended session is sized by no pass. The host's wc is wrapped, so each run
  # names the main files it sizes. The read mark, which the reader calls in its own process at
  # the end of each read, hands the test the files sized since the last one: one pass's. The live
  # function tells the test which list it answered, so the test knows the first pass after a
  # change.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Transcripts

  defp prompt(id),
    do: JSON.encode!(%{type: "user", promptId: id, message: %{content: "go"}}) <> "\n"

  setup do
    dir = test_dir()
    me = self()
    sized = Path.join(dir, "sized")
    File.write!(sized, "")

    # Each main file a sizing run names; with `fail` in place, the run sizes nothing, and while
    # `hold` is in place, the run waits.
    wc = Path.join(dir, "wc")

    File.write!(wc, """
    #!#{program!(:sh)}
    for a; do case "$a" in */subagents/*) ;; *.jsonl) printf '%s\\n' "$a" >> #{sized} ;; esac; done
    #{shell_while_file("#{dir}/hold")}
    [ -f #{dir}/fail ] && exit 0
    exec #{program!(:wc)} "$@"
    """)

    File.chmod!(wc, 0o755)

    # The list's version and answer; the function names its version to the test.
    list = start_supervised!({Agent, fn -> {0, {:ok, []}} end})

    live = fn ->
      {version, answer} = Agent.get(list, & &1, 5_000)
      send(me, {:asked, version})

      case answer do
        {:raise, text} -> raise text
        {:run, answer} -> answer.()
        answer -> answer
      end
    end

    mark = fn _mark ->
      paths = sized |> File.read!() |> String.split("\n", trim: true)
      File.write!(sized, "")
      send(me, {:pass, MapSet.new(paths)})
    end

    opts = [
      programs: programs(host(), %{wc: wc}),
      accounts: ["work"],
      db: Path.join(dir, "t.db"),
      read_mark: mark,
      interval: 50
    ]

    paths =
      for n <- 1..3, into: %{} do
        path = Path.join(dir, "s#{n}.jsonl")
        File.write!(path, prompt("p#{n}"))
        {n, path}
      end

    # Temporary, so a test's stop is a restart only when the test starts it again.
    start = fn extra ->
      spec = {Transcripts, opts ++ extra}
      start_supervised!(Supervisor.child_spec(spec, id: make_ref(), restart: :temporary))
    end

    %{dir: dir, list: list, live: live, start: start, paths: paths}
  end

  defp set(ctx, version, sessions),
    do: Agent.update(ctx.list, fn _ -> {version, sessions} end, 5_000)

  defp live(ctx, ns), do: {:ok, for(n <- ns, do: {"work", "s#{n}", ctx.paths[n]})}

  # The files sized by the first pass whose list was version `version`'s, or a later one.
  defp pass(version) do
    receive do
      {:asked, ^version} -> pass_end()
      {:asked, _} -> pass(version)
      {:pass, _} -> pass(version)
    after
      scaled(10_000) -> flunk("no pass asked for list #{version}")
    end
  end

  defp pass_end do
    receive do
      {:pass, paths} -> paths
    after
      scaled(10_000) -> flunk("a pass that asked for its list did not end")
    end
  end

  # The next whole pass. A read by name marks too, before it answers: its files are passed over.
  defp next_pass do
    receive do
      {:asked, _} -> pass_end()
      {:pass, _} -> next_pass()
    after
      scaled(10_000) -> flunk("no next pass")
    end
  end

  defp sized?(paths, ctx, n), do: MapSet.member?(paths, ctx.paths[n])

  # Drops the messages of every pass before now: one that ran before a call answered sent them
  # before its answer, so the next pass asked for is one after the call.
  defp flush_passes do
    receive do
      {:pass, _} -> flush_passes()
      {:asked, _} -> flush_passes()
    after
      0 -> :ok
    end
  end

  # The reader's mailbox holds a call: no tick is queued while a pass runs, so it is the read's.
  defp queued(t) do
    await(fn ->
      case Process.info(t, :message_queue_len) do
        {:message_queue_len, n} when n > 0 -> {:ok, n}
        other -> {:not_yet, other}
      end
    end)
  end

  # Its list names 1 and 2, then 1 alone: 2 is sized once more, by the pass whose list dropped
  # it, which finds it unchanged; then by no pass.
  defp ended(ctx) do
    set(ctx, 1, live(ctx, [1, 2]))
    t = ctx.start.(live: ctx.live)
    first = pass(1)
    assert sized?(first, ctx, 1) and sized?(first, ctx, 2)
    set(ctx, 2, live(ctx, [1]))
    t
  end

  test "an ended session is sized until one unchanged whole read, then by no pass", ctx do
    ended(ctx)
    left = pass(2)
    assert sized?(left, ctx, 1) and sized?(left, ctx, 2)

    for _ <- 1..3 do
      later = next_pass()
      assert sized?(later, ctx, 1)
      refute sized?(later, ctx, 2)
    end
  end

  test "a failed sizing keeps a session settling, and the next whole one ends it", ctx do
    fail = Path.join(ctx.dir, "fail")
    set(ctx, 1, live(ctx, [1, 2]))
    ctx.start.(live: ctx.live)
    assert sized?(pass(1), ctx, 2)

    # Before the list drops 2, so no whole sizing comes between.
    File.write!(fail, "")
    set(ctx, 2, live(ctx, [1]))
    assert sized?(pass(2), ctx, 2)
    assert sized?(next_pass(), ctx, 2)

    # Removed while the list is refused, which settles none: list 4's pass is the first that can.
    CodingAgentFramework.TestLog.capture_log(fn ->
      set(ctx, 3, {:raise, "no rows"})
      assert sized?(pass(3), ctx, 2)
      File.rm!(fail)
      set(ctx, 4, live(ctx, [1]))
      assert sized?(pass(4), ctx, 2)
      refute sized?(next_pass(), ctx, 2)
    end)
  end

  test "a session whose file is gone is sized once more, then by no pass", ctx do
    set(ctx, 1, live(ctx, [1, 2]))
    ctx.start.(live: ctx.live)
    assert sized?(pass(1), ctx, 2)
    File.rm!(ctx.paths[2])
    set(ctx, 2, live(ctx, [1]))
    assert sized?(pass(2), ctx, 2)
    refute sized?(next_pass(), ctx, 2)
    refute sized?(next_pass(), ctx, 2)
  end

  # After a restart every known session settles; while the list is refused, none settles, so
  # an ended session is sized at every pass until a list answers again.
  test "a pass whose list was refused settles none", ctx do
    t = ended(ctx)
    _ = pass(2)
    refute sized?(next_pass(), ctx, 2)
    GenServer.stop(t)

    set(ctx, 3, {:raise, "no rows"})

    CodingAgentFramework.TestLog.capture_log(fn ->
      ctx.start.(live: ctx.live)
      assert sized?(pass(3), ctx, 2)
      assert sized?(next_pass(), ctx, 2)

      set(ctx, 4, live(ctx, [1]))
      assert sized?(pass(4), ctx, 2)
      refute sized?(next_pass(), ctx, 2)
    end)
  end

  test "a restart sizes every known session once, then the live ones", ctx do
    t = ended(ctx)
    _ = pass(2)
    refute sized?(next_pass(), ctx, 2)
    # Session 3 is known by a read by name alone.
    {:ok, _} = Transcripts.read(t, [{"work", "s3", ctx.paths[3]}])
    GenServer.stop(t)

    set(ctx, 3, live(ctx, [1]))
    ctx.start.(live: ctx.live)
    first = pass(3)
    assert Enum.all?(1..3, &sized?(first, ctx, &1))
    later = next_pass()
    assert sized?(later, ctx, 1)
    refute sized?(later, ctx, 2) or sized?(later, ctx, 3)
  end

  test "a read by name that finds a session changed settles it, one unchanged does not", ctx do
    t = ended(ctx)
    _ = pass(2)
    refute sized?(next_pass(), ctx, 2)

    # Unchanged: no pass sizes it.
    {:ok, _} = Transcripts.read(t, [{"work", "s2", ctx.paths[2]}])
    # Every pass before the read sent its marks before the read answered.
    flush_passes()
    refute sized?(next_pass(), ctx, 2)

    # Changed: a pass sizes it once more, then none. The read comes while the list is refused,
    # which settles none, so list 4's pass is the first that can end it.
    CodingAgentFramework.TestLog.capture_log(fn ->
      set(ctx, 3, {:raise, "no rows"})
      refute sized?(pass(3), ctx, 2)
      File.write!(ctx.paths[2], prompt("p9"), [:append])
      {:ok, %{ids: [_]}} = Transcripts.read(t, [{"work", "s2", ctx.paths[2]}])
      set(ctx, 4, live(ctx, [1]))
      assert sized?(pass(4), ctx, 2)
      refute sized?(next_pass(), ctx, 2)
    end)
  end

  test "a resumed session is sized again, and its new lines are read", ctx do
    t = ended(ctx)
    _ = pass(2)
    refute sized?(next_pass(), ctx, 2)

    set(ctx, 3, live(ctx, [1, 2]))
    assert sized?(pass(3), ctx, 2)
    File.write!(ctx.paths[2], prompt("p9"), [:append])

    assert {:ok, _} =
             await(fn ->
               case Transcripts.session(t, "work", "s2") do
                 {:ok, %{prompts: [_, _]}} = ok -> ok
                 other -> {:not_yet, other}
               end
             end)

    assert sized?(next_pass(), ctx, 2)
  end

  # What F-845 leaves: a read of one session still waits for the whole pass in front of it. A
  # pass sizes fewer sessions now, so it holds a read for less time, but it still holds it.
  test "a pass held in its sizing holds a read of one session behind it", ctx do
    hold = Path.join(ctx.dir, "hold")
    t = ended(ctx)
    _ = pass(2)

    # The pass that asks for list 3 puts the hold in place itself, so no earlier pass is held.
    held = fn ->
      File.write!(hold, "")
      live(ctx, [1])
    end

    set(ctx, 3, {:run, held})

    receive do
      {:asked, 3} -> :ok
    after
      scaled(10_000) -> flunk("no pass asked for list 3")
    end

    read = Task.async(fn -> Transcripts.read(t, [{"work", "s3", ctx.paths[3]}]) end)
    queued(t)
    assert Task.yield(read, 0) == nil
    set(ctx, 4, live(ctx, [1]))
    File.rm!(hold)
    assert {:ok, _} = Task.await(read, scaled(10_000))
  end

  test "with no live list, every pass sizes every known session, as before", ctx do
    t = ctx.start.([])
    {:ok, _} = Transcripts.read(t, for(n <- 1..2, do: {"work", "s#{n}", ctx.paths[n]}))
    # The marks of the passes before and of the read itself: a read is served between passes.
    flush_passes()

    for _ <- 1..3 do
      paths =
        receive do
          {:pass, paths} -> paths
        after
          scaled(10_000) -> flunk("no pass")
        end

      assert sized?(paths, ctx, 1) and sized?(paths, ctx, 2)
    end
  end
end
