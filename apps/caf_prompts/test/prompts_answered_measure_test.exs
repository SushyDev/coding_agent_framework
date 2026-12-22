defmodule CodingAgentFramework.PromptsAnsweredMeasureTest do
  # How long the inbox's reads take as its ledger grows (F-785): prompts that all closed, spread
  # over 40 agents, each with its `opened`, `answer` and `closed` facts, and as many facts of
  # other parts. The same calls measure the inbox before and after.
  # Not a gate: `mix test --only measure test/prompts_answered_measure_test.exs`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Intake, Mailbox, Prompts, Sessions, Store, Watch}

  @moduletag :measure
  @moduletag timeout: 3_600_000

  @agents 40
  @long [timeout: 3_000_000]

  defp ms(fun) do
    {us, result} = :timer.tc(fun)
    {Float.round(us / 1000, 1), result}
  end

  # Times of one call, asked five times: the least and the middle.
  defp times(fun) do
    all = for(_ <- 1..5, {took, {:ok, _}} = ms(fun), do: took) |> Enum.sort()
    "min #{hd(all)} ms, median #{Enum.at(all, 2)} ms"
  end

  defp fill(db, prompts) do
    sql = """
    WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < ?1 * 4 - 1),
    p(i, k, id, agent) AS (SELECT i, i % 4, 'ask:' || (i / 4), 'agent-' || (i / 4 % #{@agents}) FROM n)
    INSERT INTO acts (actor, target, state, act, start_id, status, outcome, detail, claimed_at)
    SELECT CASE k WHEN 1 THEN 'sam' WHEN 3 THEN 'part:test' ELSE 'prompts:test' END, agent,
      CASE k WHEN 0 THEN 'opened:test:' || id WHEN 2 THEN 'closed:test:' || id END,
      CASE k WHEN 0 THEN 'opened' WHEN 1 THEN 'answer' WHEN 2 THEN 'closed' ELSE 'step' END,
      's0', 'settled', 'verified',
      json_object('prompt', id, 'kind', 'ask', 'agent', agent, 'choice', 'yes', 'opened_at', i,
        'text', CASE k WHEN 0 THEN hex(zeroblob(500)) ELSE '' END), i
    FROM p
    """

    Store.query(db, sql, [prompts])
  end

  for prompts <- [1_000, 5_000, 25_000] do
    test "#{prompts} closed prompts" do
      dir = test_dir()
      db = Path.join(dir, "caf.db")
      {:ok, _} = Intake.Table.open(db)
      {:ok, _} = Sessions.Agents.open(db, "test")
      {:ok, _} = Mailbox.Table.open(db)
      {:ok, _} = Watch.Table.open(db)
      {:ok, adb} = Acts.Table.open(db)
      fill(adb, unquote(prompts))
      acts = start_supervised!({Acts, db: db, start_id: "s1", host: "test", instance: "t"})
      me = self()

      # No prompt is open, so no owner but the ledger is asked.
      opts =
        [host: "test", intake: me, sessions: me, mailbox: me, watch: me, acts: acts] ++
          for key <- ~w(intake_db sessions_db mailbox_db watch_db acts_db)a, do: {key, db}

      {start, {:ok, inbox}} = ms(fn -> Prompts.start_link(opts) end)
      {first, {:ok, []}} = ms(fn -> Prompts.read(inbox, [], @long) end)

      # A page's read of the open prompts, asked while another caller's `answered/3` runs.
      page = Task.async(fn -> ms(fn -> Prompts.answered(inbox, [limit: 200], @long) end) end)
      behind = Task.async(fn -> ms(fn -> Prompts.read(inbox, [], @long) end) end)
      {together, _} = Task.await(page, 3_000_000)
      {waited, _} = Task.await(behind, 3_000_000)

      IO.puts("""

      #{unquote(prompts)} closed prompts, #{unquote(prompts) * 4} facts:
        start #{start} ms, the start's own read #{first} ms
        read/2: #{times(fn -> Prompts.read(inbox, [], @long) end)}
        answered limit 50: #{times(fn -> Prompts.answered(inbox, [limit: 50], @long) end)}
        answered limit 200: #{times(fn -> Prompts.answered(inbox, [limit: 200], @long) end)}
        together: answered limit 200 #{together} ms, a read/2 beside it #{waited} ms
      """)
    end
  end
end
