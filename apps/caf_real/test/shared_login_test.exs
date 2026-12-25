defmodule CodingAgentFramework.Real.SharedLoginTest do
  # Whether two config folders can use one login (`docs/build-notes/F-891.md`, D). Only a person
  # runs it, with a spare login made for it:
  #
  #     CAF_SPARE_LOGIN=<config folder> mix test --only shared_login
  #
  # Every other run of the suite leaves it out, `mix test.real` too. It spends the login.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{SharedLogin, TestHost}

  @moduletag :shared_login
  @moduletag timeout: 1_200_000

  unless System.get_env("CAF_SPARE_LOGIN"),
    do: @moduletag(skip: "set CAF_SPARE_LOGIN to a folder with a login to spend")

  if reason = SharedLogin.skip(), do: @moduletag(skip: reason)

  test "one login in two folders: what each renewal does to the other" do
    spare = System.fetch_env!("CAF_SPARE_LOGIN")
    # The refusal names why, before anything is touched.
    assert :ok = SharedLogin.spare(spare)
    found = SharedLogin.run(spare, TestHost.test_dir(), System.fetch_env!("CAF_CLAUDE"))
    IO.puts("\none login in two folders: #{inspect(found, pretty: true)}")

    # Without these the steps after them say nothing. The others are what is measured.
    assert found.both == {:answered, :answered}
    assert found.first_renewed == {:answered, :renewed}
  end
end
