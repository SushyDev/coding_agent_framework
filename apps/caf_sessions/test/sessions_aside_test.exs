defmodule CodingAgentFramework.SessionsAsideTest do
  @moduledoc """
  An agent row's `aside` (F-1105, `Aside.tla`), over a real `Sessions`, `Registry`, dtach and tmux,
  with the screen stand-in for Claude Code. `Sessions` runs on the test's clock.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Registry, ScreenStandIn, Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.{Agents, Table, Unread}

  @release "2.1.322"
  @mark %{question: "Say OK.", status: "idle", for: 60_000}

  setup {SessionsSetup, :sessions}

  setup ctx do
    time = {Agent, fn -> System.os_time(:millisecond) end}
    clock = start_supervised!(Supervisor.child_spec(time, id: :clock))
    opts = Keyword.put(ctx.opts, :clock, fn -> Agent.get(clock, & &1) end)
    spec = Supervisor.child_spec({Sessions, opts}, id: :aside, restart: :temporary)
    sessions = start_supervised!(spec)

    claude = ScreenStandIn.write!(ctx.dir, @release, stand_in_idle(), [])
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.delete(:prompt)
    launch = Keyword.put(launch, :claude, claude)
    assert {:ok, %{pid: pid}} = Sessions.start(sessions, "alpha", ctx.account, launch)
    {:ok, clock: clock, spec: spec, sessions: sessions, pid: pid}
  end

  defp row(ctx), do: Table.get(ctx.table, "test", "alpha")
  defp now(ctx), do: Agent.get(ctx.clock, & &1)
  defp pass(ctx, ms), do: Agent.update(ctx.clock, &(&1 + ms))
  defp mark(ctx, mark), do: Sessions.aside(ctx.sessions, "alpha", ctx.pid, mark)

  # The session file says it waits on `waiting_for` since the test's now.
  defp waits!(ctx, waiting_for) do
    path = Path.join([ctx.account.config_dir, "sessions", "#{ctx.pid}.json"])

    {:ok, json} =
      await(fn ->
        with {:ok, bytes} <- File.read(path),
             {:ok, %{"status" => _} = json} <- JSON.decode(bytes),
             do: {:ok, json}
      end)

    says = %{"status" => "waiting", "waitingFor" => waiting_for, "statusUpdatedAt" => now(ctx)}
    File.write!(path <> ".tmp", JSON.encode!(Map.merge(json, says)))
    File.rename!(path <> ".tmp", path)
    {:ok, _} = Registry.read(ctx.registry)
  end

  test "it is set, kept over a restart, counts until its end, and is cleared", ctx do
    assert {:ok, set} = mark(ctx, @mark)
    at = now(ctx)
    until = at + 60_000

    assert %{"question" => "Say OK.", "status" => "idle", "at" => ^at, "until" => ^until} =
             Agents.aside(set, at)

    assert mark(ctx, %{@mark | question: "Other"}) == {:refused, {:aside, "Say OK."}}

    :ok = stop_supervised(:aside)
    ctx = %{ctx | sessions: start_supervised!(ctx.spec)}
    assert Agents.aside(row(ctx), at) == Agents.aside(set, at)

    # Its caller is gone. Past its end it counts no more, and another question may be asked.
    pass(ctx, 60_000)
    assert Agents.aside(row(ctx), now(ctx)) == nil
    assert {:ok, _} = mark(ctx, %{@mark | question: "Other"})
    assert {:ok, %{aside: nil}} = mark(ctx, nil)
    assert {:ok, %{aside: nil}} = mark(ctx, nil)
  end

  test "it is refused where no side question may be asked", ctx do
    assert Sessions.aside(ctx.sessions, "beta", ctx.pid, @mark) == {:refused, :no_session}
    assert Sessions.aside(ctx.sessions, "alpha", ctx.pid + 1, @mark) == {:refused, :replaced}
    assert mark(ctx, %{@mark | question: nil}) == {:refused, {:bad, :question}}
    assert mark(ctx, %{@mark | status: "busy"}) == {:refused, {:bad, :status}}
    assert mark(ctx, %{@mark | for: 0}) == {:refused, {:bad, :for}}
    assert mark(ctx, %{question: "Say OK."}) == {:refused, {:bad, :mark}}

    for {fields, why} <- [
          {[status: "stopping"], {:not_running, "stopping"}},
          {[role: "delegate"], :headless},
          {[move: "draining"], :moving},
          {[end_asked: 1], :ending}
        ] do
      before = Map.take(row(ctx), Keyword.keys(fields))
      Table.update(ctx.table, row(ctx).id, fields)
      assert mark(ctx, @mark) == {:refused, why}
      Table.update(ctx.table, row(ctx).id, Map.to_list(before))
    end

    assert row(ctx).aside == nil
  end

  test "a stop is not refused for it, and is for a person's dialog", ctx do
    {:ok, _} = mark(ctx, @mark)
    stop = fn -> Sessions.stop(ctx.sessions, "alpha", press: ctx.press, for: :move) end

    waits!(ctx, "permission prompt")
    assert stop.() == {:refused, {:not_idle, "waiting"}}
    {:ok, %{rows: files}} = Registry.rows(ctx.registry, row(ctx).account)
    assert Unread.waits(row(ctx), files)

    waits!(ctx, "dialog open")
    pass(ctx, 60_000)
    assert stop.() == {:refused, {:not_idle, "waiting"}}
    # Older than the new field: a person's.
    {:ok, _} = mark(ctx, @mark)
    assert stop.() == {:refused, {:not_idle, "waiting"}}

    waits!(ctx, "dialog open")
    assert {:ok, _} = stop.()
    refute alive?(ctx.pid)
  end
end
