defmodule CodingAgentFramework.TurnCopyMeasureTest do
  # How a real `Transcripts` starts on, and copies, a file of 500,000 turns an earlier build keyed
  # by account, half of them doubles, while another connection writes (F-892). It prints the
  # times and asserts none: a loaded host stalls any step, whatever its size.
  # Not a gate: `mix test --only measure test/turn_copy_measure_test.exs`.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Store, TestHost, Transcripts}

  @moduletag :measure
  @moduletag timeout: 1_800_000

  @rows 500_000
  @before Path.join(__DIR__, "../../caf_turn_costs/test/fixtures/keyed_by_account.sql")

  test "the start, each step and the whole copy at 500,000 rows" do
    path = Path.join(TestHost.test_dir(), "large.db")
    {:ok, db} = Store.open(path, File.read!(@before) <> "CREATE TABLE other (a INTEGER);")
    fill(db, @rows)
    Store.query(db, "PRAGMA wal_checkpoint(TRUNCATE)", [])

    IO.puts(
      "\nfile: #{div(File.stat!(path).size, 1_000_000)} MB, load #{TestHost.read_load!().load}"
    )

    me = self()

    opts = [
      programs: TestHost.programs(),
      accounts: ["a"],
      db: path,
      notify: &send(me, {:cue, &1})
    ]

    # Each transaction of the part, from its call to its return.
    collector = spawn_link(fn -> collect(nil, []) end)
    :erlang.trace_pattern({Store, :transaction, 3}, [{:_, [], [{:return_trace}]}], [])

    :erlang.trace(self(), true, [:call, :monotonic_timestamp, :set_on_spawn, {:tracer, collector}])

    began = now()
    {:ok, t} = Transcripts.start_link(opts)
    IO.puts("Transcripts started: #{now() - began} ms")
    :erlang.trace(self(), false, [:all])

    {waits, answers} = contend(db, t, [], [])
    IO.puts("the whole copy, from the start: #{now() - began} ms")
    ref = :erlang.trace_delivered(t)
    receive do: ({:trace_delivered, ^t, ^ref} -> :ok)
    send(collector, {:done, self()})
    held = receive do: ({:held, held} -> held)

    report("steps, their wait for the lock counted", held)
    report("another writer's waits for the lock", waits)
    report("the part's answers to a call", answers)
    assert [[div(@rows, 2)]] == Store.query(db, "SELECT count(*) FROM turn_costs", [])
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp collect(began, held) do
    receive do
      {:done, pid} ->
        send(pid, {:held, held})

      {:trace_ts, _, :call, _, at} ->
        collect(at, held)

      {:trace_ts, _, :return_from, _, _, at} ->
        collect(nil, [System.convert_time_unit(at - began, :nanosecond, :millisecond) | held])
    end
  end

  defp contend(db, t, waits, answers) do
    receive do
      {:cue, cue} when cue == %{topic: "turn_costs:test"} -> {waits, answers}
    after
      20 ->
        asked = now()

        waited =
          Store.transaction(db, fn ->
            waited = now() - asked
            Store.query(db, "INSERT INTO other VALUES (1)", [])
            waited
          end)

        asked = now()
        _ = Transcripts.rows(t, "a")
        contend(db, t, [waited | waits], [now() - asked | answers])
    end
  end

  defp report(what, ms) do
    sorted = Enum.sort(ms)
    at = &Enum.at(sorted, trunc(length(sorted) * &1))

    IO.puts(
      "#{what}: #{length(ms)}, median #{at.(0.5)} ms, 99 % #{at.(0.99)} ms, longest " <>
        "#{List.last(sorted)} ms, over 250 ms: #{Enum.count(ms, &(&1 > 250))}"
    )
  end

  # `n` rows, the second half the first's again under another account, each turn with one tool.
  # The ids are as long as Claude Code's.
  defp fill(db, n) do
    half = div(n, 2)
    session = "printf('%08x-0000-4000-8000-%012x', (i * 7919) % 3000, (i * 7919) % 3000)"

    each =
      "WITH RECURSIVE c(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM c WHERE i < #{half - 1}) "

    for account <- ["a", "b"] do
      Store.query(
        db,
        each <>
          "INSERT INTO turn_costs (host, account, session_id, message_id, at, model, input, " <>
          "output, cache_read, cache_write, chain, cause_kind, tools, agent, project, branch, " <>
          "worktree, partial, written_at) SELECT 'ws', '#{account}', #{session}, " <>
          "'msg_' || printf('%024x', i * 2654435761 % 2147483648 * 2147483648 + i), " <>
          "1790000000000 + i * 100, 'claude-opus-5-5', 12, 400, 90000, 2000, " <>
          "#{session}, 'message', '[\"Bash\"]', 'agent-' || (i % 3000), 'p' || (i % 6), " <>
          "'unit/u-' || (i % 3000), '/work/agents/agent-' || (i % 3000), 0, 1 FROM c",
        []
      )

      Store.query(
        db,
        "INSERT INTO turn_tools SELECT host, account, session_id, message_id, " <>
          "'toolu_' || substr(message_id, 5), 'Bash', 900 FROM turn_costs WHERE account = ?1",
        [account]
      )
    end
  end
end
