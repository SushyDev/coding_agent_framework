defmodule CodingAgentFramework.Delegates.SettleTimeTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Delegates.SettleTime

  doctest SettleTime

  test "a call within a counted call counts for itself alone, also after a raise" do
    SettleTime.start()

    SettleTime.timed(:served, fn ->
      SettleTime.timed(:usage, fn -> spin(20_000) end)
      catch_error(SettleTime.timed(:store_write, fn -> raise "busy" end))
    end)

    tally = SettleTime.finish()
    assert %{{:after, :usage} => {usage, 1}, {:after, :served} => {served, 1}} = tally.parts
    assert %{{:after, :store_write} => {_, 1}} = tally.parts
    assert usage >= 20_000
    assert usage + served <= tally.total
  end

  test "outside a settle a call is timed and nothing is kept" do
    assert {:ok, ms} = SettleTime.timed(:usage, fn -> :ok end)
    assert is_integer(ms)
    assert SettleTime.look(1, fn -> :ok end) == :ok
    assert SettleTime.step(:idle, "app-fix", fn -> :ok end) == :ok
    assert SettleTime.finish() == nil
  end

  # Work of this process that takes `us` microseconds.
  defp spin(us), do: work(System.monotonic_time(:microsecond) + us)

  defp work(ends), do: if(System.monotonic_time(:microsecond) < ends, do: work(ends), else: :ok)
end
