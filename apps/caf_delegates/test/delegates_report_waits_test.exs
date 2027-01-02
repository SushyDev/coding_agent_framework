defmodule CodingAgentFramework.DelegatesReportWaitsTest do
  @moduledoc """
  The app's word that the report of an interactive delegate's running turn may wait (F-1104,
  `ReportWaits.tla`). The setup, `CodingAgentFramework.DelegatesInteractiveSetup`, says what is real
  and what is a stand-in. The tests of a headless delegate are in `CodingAgentFramework.DelegatesTest`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.DelegatesInteractiveSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Delegates
  alias CodingAgentFramework.Delegates.Table
  alias CodingAgentFramework.{Mailbox, SessionsSetup}

  setup {SessionsSetup, :sessions}
  setup {CodingAgentFramework.DelegatesInteractiveSetup, :interactive}

  setup ctx do
    {id, sid} = idle_delegate(ctx, "unit/one")
    row = Table.get(ctx.dtable, id)
    path = transcript_path(ctx, sid)
    {:ok, mtable} = Mailbox.Table.open(ctx.dopts[:db])
    now = Agent.get(ctx.clock, & &1)
    more = %{id: id, sid: sid, name: row.name, brief: row.brief_uuid, path: path}
    {:ok, Map.merge(more, %{mtable: mtable, now: now, until: now + 7_200_000})}
  end

  test "makes the report news until then, over a restart", ctx do
    shell!(ctx, ctx.sid, "busy")
    rewrite(ctx, [took(ctx, -1_000)])
    assert {:ok, :waits} = says(ctx)
    ctx = restart_with(ctx, ctx.dopts)
    ends(ctx, [reply("m1", "Queued the run.")])
    until = ctx.until
    assert %{wake: 2, news_until: ^until, text: "Queued the run."} = report(ctx)
  end

  # `Break_ReportWaits_Outlives`: the next turn is the one that a message of the parent's began.
  test "counts for no later turn", ctx do
    shell!(ctx, ctx.sid, "busy")
    rewrite(ctx, [took(ctx, -1_000)])
    assert {:ok, :waits} = says(ctx)
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", ctx.name, "It is red.")
    :ok = Mailbox.Table.update(ctx.mtable, m, status: "delivered", delivered_at: ctx.now + 1_000)
    %{uuid: mu} = Mailbox.Table.get(ctx.mtable, m)
    red = at(user("It is red.\n\n[delivery #{mu}]"), ctx, 1_000)
    ends(ctx, [reply("m1", "Queued the run."), red, reply("m2", "Fixed it.")])
    assert %{wake: 2, text: "Queued the run."} = report(ctx)
    assert %{wake: 1, news_until: nil, text: "Fixed it."} = report(ctx, mu)
  end

  # `Break_ReportWaits_Backdated`: a turn that was over when the word was said.
  test "counts for no earlier turn", ctx do
    shell!(ctx, ctx.sid, "busy")
    earlier = [took(ctx, -2_000), reply("m1", "Built.")]
    rewrite(ctx, earlier ++ [at(user("And now?"), ctx, -1_000)])
    assert {:ok, :waits} = says(ctx)
    ends(ctx, [reply("m2", "Yes.")])
    assert %{wake: 1, news_until: nil, text: "Built."} = report(ctx)
  end

  test "counts for no turn whose start is not known, and for none with an API error", ctx do
    shell!(ctx, ctx.sid, "busy")
    rewrite(ctx, [took(ctx, -1_000)])
    assert {:ok, :waits} = says(ctx)
    error = Map.put(reply("m2", "API Error: 529"), "isApiErrorMessage", true)
    error = put_in(error, ["message", "stop_reason"], "stop_sequence")
    ends(ctx, [reply("m1", "Half of it."), error])
    assert %{wake: 1, news_until: nil, text: "Half of it."} = report(ctx)
  end

  test "is refused while no turn runs", ctx do
    assert {:refused, :no_turn} = says(ctx)
    shell!(ctx, ctx.sid, "shell")
    assert {:refused, :no_turn} = says(ctx)
  end

  test "taken back makes the waiting report due", ctx do
    shell!(ctx, ctx.sid, "busy")
    rewrite(ctx, [took(ctx, -1_000)])
    assert {:ok, :waits} = says(ctx)
    ends(ctx, [reply("m1", "Queued the run.")])
    assert %{id: id, wake: 2} = report(ctx)
    assert {:ok, {:due, [^id]}} = Delegates.report_wakes(ctx.delegates, ctx.name)
    assert %{wake: 1} = report(ctx)
  end

  defp says(ctx), do: Delegates.report_waits(ctx.delegates, ctx.name, ctx.until)

  # The line that took the brief, `ms` from the test's clock.
  defp took(ctx, ms), do: at(user("Look.\n\n[delivery #{ctx.brief}]"), ctx, ms)

  defp at(line, ctx, ms) do
    at = DateTime.from_unix!(ctx.now + ms, :millisecond)
    Map.put(line, "timestamp", DateTime.to_iso8601(at))
  end

  # The setup's line has no time, so the transcript is written again.
  defp rewrite(ctx, entries) do
    File.rm!(ctx.path)
    lines(ctx.path, entries)
  end

  defp ends(ctx, entries) do
    lines(ctx.path, entries)
    shell!(ctx, ctx.sid, "idle", %{}, "busy")
  end

  defp report(ctx, uuid \\ nil) do
    {:ok, row} =
      await(
        fn ->
          cue_read(ctx)
          state_of(ctx.delegates)
          with %{} = row <- Mailbox.Table.answer(ctx.mtable, uuid || ctx.brief), do: {:ok, row}
        end,
        scaled(10_000)
      )

    row
  end
end
