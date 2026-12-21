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
    %{load: load} = read_load!()

    IO.puts(
      "F-743 measure at load #{load}: first read #{first} ms; pass, none changed: " <>
        "#{Enum.join(idle, ", ")} ms; pass, #{@grown} grown: #{grown} ms"
    )
  end
end
