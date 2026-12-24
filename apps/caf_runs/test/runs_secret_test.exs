defmodule CodingAgentFramework.RunsSecretTest do
  # F-878: `Runs.Plug` takes its `secret:` as the one secret or as the app's check, and judges
  # it at the same place: after the address, before the body.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Runs

  test "with one secret, given itself or as a check, answers the same in the same order" do
    check = fn given -> if given == "new-1", do: {:ok, :current}, else: :refused end

    asks = [
      {[secret: "new-1"], 200},
      {[secret: "old-1"], 401},
      {[], 401},
      {[secret: ["new-1", "new-1"]], 401},
      {[secret: "old-1", path: "/other"], 404},
      {[secret: "old-1", method: :get], 405},
      {[secret: "old-1", ip: {10, 0, 0, 1}], 403}
    ]

    for {ask, status} <- asks, secret <- ["new-1", check] do
      assert {ask, call(opts(secret), ask).status} == {ask, status}
    end
  end

  test "asks the check once, after the address and before the body" do
    me = self()

    opts =
      opts(fn given ->
        send(me, {:checked, given})
        :refused
      end)

    for ask <- [[path: "/other"], [method: :get], [ip: {10, 0, 0, 1}]] do
      call(opts, [secret: "old-1"] ++ ask)
      refute_received {:checked, _}
    end

    conn = call(opts, secret: "old-1")
    assert conn.status == 401
    assert_received {:checked, "old-1"}
    refute_received {:checked, _}
    assert {:ok, "follow=x/y", _} = Plug.Conn.read_body(conn)
  end

  test "takes whichever secret the check takes, at each ask" do
    {:ok, open} = Agent.start_link(fn -> true end)

    opts =
      opts(fn _given -> if Agent.get(open, & &1), do: {:ok, :previous}, else: :refused end)

    assert %{status: 200, resp_body: "refused bad_follow -" <> _} = call(opts, secret: "old-1")
    Agent.update(open, fn _ -> false end)
    assert call(opts, secret: "old-1").status == 401
  end

  test "its options show no secret" do
    text = inspect(opts("new-secret-1"), limit: :infinity, structs: false)
    refute text =~ "secret-1", "a secret is shown"
  end

  defp opts(secret) do
    Runs.Plug.init(
      scheduler: fn -> nil end,
      units: fn _, _, _ -> {:ok, %{}} end,
      secret: secret
    )
  end

  # A follow of a malformed run id: refused by name once the secret was taken.
  defp call(opts, ask) do
    conn = Plug.Test.conn(ask[:method] || :post, ask[:path] || "/runs", "follow=x/y")
    headers = for secret <- List.wrap(ask[:secret]), do: {"x-caf-secret", secret}
    conn = %{conn | remote_ip: ask[:ip] || {127, 0, 0, 1}, req_headers: headers}
    Runs.Plug.call(conn, opts)
  end
end
