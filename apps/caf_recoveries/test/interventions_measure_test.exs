defmodule CodingAgentFramework.InterventionsMeasureTest do
  # What one check of `Interventions` costs (F-870) at a live host's counts: 1,250 ended agents
  # and 40 others, all interactive, over 3 accounts, each with a transcript row. It times the
  # check through `check/2` and counts the calls `Transcripts` takes meanwhile, by a trace of
  # what its process receives: the first check after a start, checks with nothing new, and
  # checks after one transcript grew by an interrupt.
  # Not a gate: `mix test --only measure apps/caf_recoveries/test/interventions_measure_test.exs`.
  use ExUnit.Case, async: false

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Intake, Interventions, Sessions, Store, Transcripts}
  alias CodingAgentFramework.Transcripts.Fold

  @moduletag :measure
  @moduletag timeout: 3_600_000

  @ended 1_250
  @others 40
  @accounts ~w(a b c)
  @rounds 3
  # Turns in each transcript: a prompt, a tool call, its result and a reply each. Before F-870
  # one check at 40 turns took minutes, so the note's table is at 10.
  @turns 10

  test "one check at 1,290 agents" do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    acts = start_supervised!({Acts, db: db, start_id: "s1", host: "test", instance: "t"})
    {:ok, table} = Sessions.Table.open(db)
    {:ok, agents} = Sessions.Agents.open(db, "test")
    {:ok, tdb} = Transcripts.Table.open(db)

    text = transcript()
    {:ok, fold} = Fold.take(Fold.new(), text)
    path = &Path.join(dir, "s-#{&1}.jsonl")

    Store.transaction(table, fn -> for n <- 1..(@ended + @others), do: agent(table, n, dir) end)

    puts =
      for {account, i} <- Enum.with_index(@accounts) do
        rows =
          for n <- 1..(@ended + @others), rem(n, 3) == i do
            {"s-#{n}", %{path: path.(n), fold: fold, rewrites: 0, problem: nil}}
          end

        {account, rows}
      end

    Transcripts.Table.write(tdb, "test", puts, 1)
    # Agents that have not ended, whose files grow.
    grown = Enum.take((@ended + 1)..(@ended + @others), @rounds)
    for n <- grown, do: File.write!(path.(n), text)

    transcripts =
      start_supervised!({Transcripts, programs: programs(), accounts: @accounts, db: db})

    owner = start_supervised!({Intake, db: db, host: "test", prune_every: 3_600_000})

    reader =
      start_supervised!(
        {Interventions,
         agents: agents,
         transcripts: transcripts,
         intake: owner,
         intake_db: db,
         mailbox_db: db,
         acts: acts,
         host: "test"}
      )

    IO.puts(
      "\nF-870: #{@ended} ended agents and #{@others} others, a stored fold of " <>
        "#{byte_size(:erlang.term_to_binary(fold))} bytes each"
    )

    # The start's own check runs before or after this call; both are over before the next.
    first = check(reader, transcripts, [])
    report("the first check after a start", [first])
    _ = :sys.get_state(reader, scaled(3_000_000))
    report("nothing new", for(_ <- 1..@rounds, do: check(reader, transcripts, [])))

    report(
      "one transcript grew by an interrupt",
      for n <- grown do
        line = %{
          type: "user",
          uuid: "i-#{n}",
          message: %{content: "[Request interrupted by user]"}
        }

        File.write!(path.(n), JSON.encode!(line) <> "\n", [:append])
        read = [{Enum.at(@accounts, rem(n, 3)), "s-#{n}", path.(n)}]
        {:ok, %{ids: [_]}} = Transcripts.read(transcripts, read)
        check(reader, transcripts, ["interrupt:agent-#{n}:i-#{n}"])
      end
    )
  end

  defp check(reader, transcripts, states) do
    1 = :erlang.trace(transcripts, true, [:receive])
    at = System.monotonic_time(:microsecond)
    assert {:ok, %{recorded: ^states}} = Interventions.check(reader, timeout: 3_000_000)
    us = System.monotonic_time(:microsecond) - at
    :erlang.trace(transcripts, false, [:receive])
    ref = :erlang.trace_delivered(transcripts)
    assert_receive {:trace_delivered, ^transcripts, ^ref}, scaled(5_000)
    {us / 1000, calls(0)}
  end

  defp calls(n) do
    receive do
      {:trace, _pid, :receive, {:"$gen_call", _from, _request}} -> calls(n + 1)
      {:trace, _pid, :receive, _other} -> calls(n)
    after
      0 -> n
    end
  end

  defp report(what, checks) do
    times = checks |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    [low, mid, high] = for i <- [0, div(length(times), 2), -1], do: Enum.at(times, i)
    calls = checks |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    IO.puts(
      "  #{what}: median #{Float.round(mid, 2)} ms (#{Float.round(low, 2)} to " <>
        "#{Float.round(high, 2)}) of #{length(times)}, calls into Transcripts #{inspect(calls)}"
    )
  end

  defp agent(table, n, dir) do
    Store.insert(table, "agents",
      host: "test",
      name: "agent-#{n}",
      kind: "delegate",
      parent: "agent-0",
      project: "app",
      socket: "agent-#{n}",
      account: Enum.at(@accounts, rem(n, 3)),
      role: "parent",
      cwd: dir,
      status: if(n > @ended, do: "running", else: "ended"),
      session_id: "s-#{n}",
      started_at: 1,
      updated_at: 1,
      meta: JSON.encode!(%{"note" => String.duplicate("x", 200)})
    )
  end

  defp transcript do
    for t <- 1..@turns, line <- turn(t), into: "", do: JSON.encode!(line) <> "\n"
  end

  defp turn(t) do
    stamp = "2026-11-21T09:00:00Z"
    use = %{type: "tool_use", id: "tu-#{t}", name: "Read", input: %{file_path: "/src/#{t}"}}
    result = %{type: "tool_result", tool_use_id: "tu-#{t}", content: "ok"}
    text = %{type: "text", text: String.duplicate("work goes on. ", 20)}

    [
      %{type: "user", uuid: "p-#{t}", promptId: "p-#{t}", message: %{content: "go on"}},
      %{type: "assistant", uuid: "a-#{t}", message: %{id: "m-#{t}", content: [use]}},
      %{type: "user", uuid: "r-#{t}", message: %{content: [result]}},
      %{type: "assistant", uuid: "b-#{t}", message: %{id: "n-#{t}", content: [text]}}
    ]
    |> Enum.map(&Map.put(&1, :timestamp, stamp))
  end
end
