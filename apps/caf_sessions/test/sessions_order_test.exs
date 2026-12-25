defmodule CodingAgentFramework.SessionsOrderTest do
  @moduledoc """
  F-891 (`StartLink.tla`, rule 2): the order that a start carries out is a key on the agent's row,
  so a start called again for it makes no second process.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.SessionsSetup

  alias CodingAgentFramework.{Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.Table

  setup {SessionsSetup, :sessions}

  test "a start called again for its order is refused by its order while it runs", ctx do
    assert {:ok, %{pid: pid}} = start(ctx, order: "1:4")
    assert start(ctx, order: "1:4") == {:refused, {:order_made, "1:4"}}
    # Another order is not this one's: it meets the agent that runs.
    assert start(ctx, order: "1:5") == {:refused, {:exists, "running"}}
    assert %{pid: ^pid, start_order: "1:4"} = row(ctx)
  end

  test "a start called again for its order makes no second process once the first is over", ctx do
    assert {:ok, _} = start(ctx, order: "1:4")
    # The row is free for a new start, and still names what was done.
    :ok = Table.update(ctx.table, row(ctx).id, status: "refused", reason: "test")
    assert %{start_order: "1:4", started_at: at} = row(ctx)
    assert start(ctx, order: "1:4") == {:refused, {:order_made, "1:4"}}
    assert %{started_at: ^at, status: "refused"} = row(ctx)
  end

  test "a start that is refused before its row is written leaves its order free", ctx do
    assert {:refused, _} = start(ctx, order: "1:4", cwd: "not/absolute")
    assert row(ctx) == nil
    assert {:ok, _} = start(ctx, order: "1:4")
  end

  test "an order that is no key is refused, and a start needs none", ctx do
    for bad <- ["", 4, :a], do: assert(start(ctx, order: bad) == {:refused, {:bad, :order}})
    assert row(ctx) == nil
    assert {:ok, _} = start(ctx, [])
    assert %{start_order: nil} = row(ctx)
  end

  defp start(ctx, more) do
    launch = Keyword.merge(headless(ctx, :on_message), more)
    Sessions.start(ctx.sessions, "d1", ctx.account, launch)
  end

  defp row(ctx), do: Table.get(ctx.table, "test", "d1")
end
