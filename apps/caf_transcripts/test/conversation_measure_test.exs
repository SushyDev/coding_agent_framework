defmodule CodingAgentFramework.ConversationMeasureTest do
  # How much an opened conversation costs (F-453): a session with 60 subagent files, about
  # 100 MB in all, opened with `subagents: true` and read forward until nothing is new, as an
  # app that shows a chat does. The host's tail, head and wc are stand-ins that note each start.
  # Not a gate: `mix test --only measure apps/caf_transcripts/test/conversation_measure_test.exs`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Transcripts

  @moduletag :measure
  @moduletag timeout: 600_000

  @files 60
  @lines 200
  @filler 8_000

  defp line(uuid, text),
    do: JSON.encode!(%{type: "user", uuid: uuid, message: %{content: text}}) <> "\n"

  # A stand-in for `name` that notes its start in `log`, then runs the real program.
  defp counting(dir, name, log) do
    path = Path.join(dir, Atom.to_string(name))

    File.write!(path, """
    #!#{program!(:sh)}
    printf '#{name}\\n' >> "#{log}"
    exec #{program!(name)} "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  test "an opened conversation's calls, program starts and wall time" do
    dir = test_dir()
    log = Path.join(dir, "starts.log")
    stand_ins = Map.new([:tail, :head, :wc], &{&1, counting(dir, &1, log)})
    opts = [programs: programs(host(), stand_ins), accounts: ["a"], db: Path.join(dir, "t.db")]
    {:ok, t} = Transcripts.start_link(opts)

    path = Path.join(dir, "s1.jsonl")
    File.write!(path, Enum.map_join(1..2_000, &line("m#{&1}", "main #{&1}")))
    subagents = Path.join([dir, "s1", "subagents"])
    File.mkdir_p!(subagents)
    filler = String.duplicate("z", @filler)

    for f <- 1..@files do
      file = Path.join(subagents, "agent-a#{f}.jsonl")
      File.write!(file, Enum.map_join(1..@lines, &line("a#{f}-#{&1}", "#{&1} " <> filler)))
    end

    bytes =
      for f <- File.ls!(subagents),
          reduce: 0,
          do: (n -> n + File.stat!(Path.join(subagents, f)).size)

    File.write!(log, "")

    {micros, calls} =
      :timer.tc(fn ->
        {:ok, %{next: next}} =
          Transcripts.conversation(t, path, subagents: true, timeout: 600_000)

        forward(t, path, next, 1)
      end)

    starts = log |> File.read!() |> String.split() |> Enum.frequencies()

    IO.puts(
      "F-453 measure: #{@files} subagent files, #{div(bytes, 1_000_000)} MB; " <>
        "#{calls} calls, starts #{inspect(starts)}, #{div(micros, 1000)} ms"
    )
  end

  # Reads forward until a read answers nothing new; the number of calls.
  defp forward(t, path, from, calls) when calls < 2_000 do
    case Transcripts.conversation(t, path, subagents: true, from: from, timeout: 600_000) do
      {:ok, %{entries: [], next: ^from}} -> calls + 1
      {:ok, %{next: next}} -> forward(t, path, next, calls + 1)
    end
  end
end
