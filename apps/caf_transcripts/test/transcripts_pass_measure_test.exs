defmodule CodingAgentFramework.TranscriptsPassMeasureTest do
  # How long a read of every known session takes (F-743): 1200 sessions, 25 with a subagent's
  # file, all read once, then passes with no file changed and a pass with 25 that grew. It uses
  # only `Transcripts.read/3`, so the same file measures the reader before and after.
  # Not a gate: `mix test --only measure test/transcripts_pass_measure_test.exs`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Transcripts

  @moduletag :measure
  @moduletag timeout: 3_600_000

  @sessions 1200
  @grown 25

  defp line(n, k),
    do: JSON.encode!(%{type: "user", promptId: "p#{n}-#{k}", message: %{content: "go"}}) <> "\n"

  defp ms(fun) do
    {us, result} = :timer.tc(fun)
    {div(us, 1000), result}
  end

  test "a pass over 1200 sessions" do
    dir = test_dir()

    sessions =
      for n <- 1..@sessions do
        path = Path.join(dir, "s#{n}.jsonl")
        File.write!(path, Enum.map(1..8, &line(n, &1)))

        if n <= @grown do
          sub = Path.join([dir, "s#{n}", "subagents"])
          File.mkdir_p!(sub)
          File.write!(Path.join(sub, "agent-g1.meta.json"), ~s({"toolUseId":"t1"}\n))
          File.write!(Path.join(sub, "agent-g1.jsonl"), line(n, 0))
        end

        {"work", "s#{n}", path}
      end

    t =
      start_supervised!(
        {Transcripts, programs: programs(), accounts: ["work"], db: Path.join(dir, "t.db")}
      )

    long = [timeout: 3_000_000]
    {first, {:ok, %{failed: []}}} = ms(fn -> Transcripts.read(t, sessions, long) end)

    idle =
      for _ <- 1..3 do
        {took, {:ok, %{failed: []}}} = ms(fn -> Transcripts.read(t, :known, long) end)
        took
      end

    for n <- 1..@grown, do: File.write!(Path.join(dir, "s#{n}.jsonl"), line(n, 9), [:append])
    {grown, {:ok, %{failed: []}}} = ms(fn -> Transcripts.read(t, :known, long) end)

    # Is a named read slow by its own file, or by the reader's queue? One unchanged session of
    # 20 MB beside a small one, each read alone, and the small one sent behind a pass.
    big = Path.join(dir, "big.jsonl")
    chunk = IO.iodata_to_binary(Enum.map(1..1000, &line(0, &1)))
    File.write!(big, List.duplicate(chunk, div(20_000_000, byte_size(chunk))))
    bigs = [{"work", "big", big}]
    {:ok, %{failed: []}} = Transcripts.read(t, bigs, long)
    small = [hd(sessions)]
    alone = median(fn -> Transcripts.read(t, small, long) end)
    big_read = median(fn -> Transcripts.read(t, bigs, long) end)
    text = median(fn -> Transcripts.text(t, "work", "big", 0, long) end)
    behind = behind_pass(t, small, long)
    %{load: load} = read_load!()

    IO.puts(
      "F-743 measure at load #{load}: first read #{first} ms; pass, none changed: " <>
        "#{Enum.join(idle, ", ")} ms; pass, #{@grown} grown: #{grown} ms; " <>
        "named read alone #{alone} ms, of 20 MB unchanged #{big_read} ms, " <>
        "text of 20 MB #{text} ms, behind a pass #{behind} ms"
    )
  end

  # F-898: one sizing run over many subagents' files, which is where its list cost most.
  for each <- [4, 20] do
    test "a pass over 200 sessions with #{each} subagent files each" do
      dir = test_dir()

      sessions =
        for n <- 1..200 do
          path = Path.join(dir, "s#{n}.jsonl")
          File.write!(path, line(n, 1))
          sub = Path.join([dir, "s#{n}", "subagents"])
          File.mkdir_p!(sub)

          for a <- 1..div(unquote(each), 2) do
            File.write!(Path.join(sub, "agent-g#{a}.meta.json"), ~s({"toolUseId":"t#{a}"}\n))
            File.write!(Path.join(sub, "agent-g#{a}.jsonl"), line(n, a))
          end

          {"work", "s#{n}", path}
        end

      t =
        start_supervised!(
          {Transcripts, programs: programs(), accounts: ["work"], db: Path.join(dir, "t.db")}
        )

      {:ok, %{failed: []}} = Transcripts.read(t, sessions, timeout: 3_000_000)

      for run <- 1..3 do
        idle = median(fn -> Transcripts.read(t, :known, timeout: 3_000_000) end)
        %{load: load} = read_load!()
        files = 200 * unquote(each)
        IO.puts("F-898 measure at load #{load}: #{files} files, run #{run}: pass #{idle} ms")
      end
    end
  end

  # The median of five runs of a read that answers `{:ok, _}`.
  defp median(read) do
    runs =
      for _ <- 1..5 do
        {took, {:ok, _}} = ms(read)
        took
      end

    Enum.at(Enum.sort(runs), 2)
  end

  # A named read queued right behind a pass: the reader is held, the pass's call and then the
  # read's are in its mailbox in that order, and the time is from its release to the answer.
  defp behind_pass(t, small, long) do
    :ok = :sys.suspend(t)
    pass = Task.async(fn -> Transcripts.read(t, :known, long) end)
    queued(t, 1)
    read = Task.async(fn -> {Transcripts.read(t, small, long), now()} end)
    queued(t, 2)
    released = now()
    :ok = :sys.resume(t)
    {:ok, _} = Task.await(pass, scaled(3_000_000))
    {{:ok, _}, answered} = Task.await(read, scaled(3_000_000))
    answered - released
  end

  defp now, do: System.monotonic_time(:millisecond)

  # Waits, at most about 5 s, until the reader's mailbox holds `n` calls.
  defp queued(t, n, tries \\ 5000) do
    {:message_queue_len, len} = Process.info(t, :message_queue_len)

    cond do
      len >= n ->
        :ok

      tries == 0 ->
        flunk("the reader's mailbox never held #{n} calls")

      true ->
        receive do
        after
          1 -> queued(t, n, tries - 1)
        end
    end
  end
end
