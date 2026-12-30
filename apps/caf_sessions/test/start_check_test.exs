defmodule CodingAgentFramework.Sessions.StartCheckTest do
  @moduledoc """
  What a headless process's first init says of the hooks and servers its launch passed (F-893),
  on each recorded release and on one that was not.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Sessions.StartCheck
  alias CodingAgentFramework.Store

  doctest StartCheck

  defp read(hook, servers, fold) do
    StartCheck.read(JSON.encode!(%{start_hook: hook, servers: servers}), fold)
  end

  defp fold(ran, listed, release),
    do: %{start_hook: ran, first_init: %{release: release, servers: listed}}

  for release <- ~w(2.1.322 2.1.354 2.1.358) do
    test "on #{release} a hook with no line, or no server listed, fails the start" do
      release = unquote(release)
      assert release in StartCheck.recorded()
      assert read(true, [], fold(true, [], release)) == :ok
      assert read(true, ["a"], fold(false, ["a"], release)) == {:failed, {:hooks_off, release}}

      # One of them listed is enough: what failed of the others is in the fold's start errors.
      assert read(false, ["a", "b"], fold(false, ["b"], release)) == :ok
      assert read(true, ["a"], fold(true, ["x"], release)) == {:failed, {:servers_missing, ["a"]}}
      # A name the fold did not keep may be the one expected.
      assert read(true, ["a/b"], fold(true, ["unknown"], release)) == :ok
      # Nothing was passed, so nothing is expected.
      assert read(false, [], fold(false, [], release)) == :ok
    end
  end

  test "another release, or none read, fails nothing and says what was missing" do
    off = {:hooks_off, "2.1.355"}
    assert read(true, [], fold(false, [], "2.1.355")) == {:unchecked, "2.1.355", off}
    assert read(true, [], fold(true, [], "2.1.355")) == {:unchecked, "2.1.355", nil}
    assert read(true, [], fold(false, [], nil)) == {:unchecked, nil, {:hooks_off, nil}}
    # An older build read the first init.
    assert read(true, ["a"], %{start_hook: nil, first_init: nil}) == {:unchecked, nil, nil}
    assert StartCheck.read("{not json", fold(false, [], "2.1.354")) == :ok
  end

  test "a failure is read back from the row's stored reason" do
    for why <- [{:hooks_off, "2.1.354"}, {:servers_missing, ["a", "b"]}],
        do: assert(StartCheck.failure(Store.text(why)) == why)

    for other <- [nil, "ended", ~s(["scope_unknown","x"])],
        do: assert(StartCheck.failure(other) == nil)
  end
end
