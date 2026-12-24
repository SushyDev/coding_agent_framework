defmodule CodingAgentFramework.AccountCheckTest do
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.AccountCheck

  alias CodingAgentFramework.AccountCheck

  # F-849: an app's check, as its callback answers it.
  defmodule App do
    @behaviour CodingAgentFramework.AccountCheck

    @impl true
    def check(%{account: account} = request, opts, part) do
      send(opts[:test], {:asked, request, part.(:logins)})
      if account in opts[:signed], do: :ok, else: {:refused, "lacks a feature"}
    end
  end

  test "the tree's function asks the module with the config's options and the live lookup" do
    check = AccountCheck.function({App, test: self(), signed: ["work"]}, fn _ -> :live end)
    request = %{account: "work", config_dir: "/a", agent: "main", act: :move, program: %{}}

    assert check.(request) == :ok
    assert_received {:asked, ^request, :live}
    assert check.(%{request | account: "side"}) == {:refused, "lacks a feature"}
    assert AccountCheck.implemented?(App)
  end
end
