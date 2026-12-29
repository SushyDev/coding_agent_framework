defmodule CodingAgentFramework.RepoActs.SpecTest do
  # A repo's config and an act's argv (F-492), and the two `Shell.run/4` options an act runs
  # with: its folder and its output's bound.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Shell, TestHost}
  alias CodingAgentFramework.RepoActs.Spec

  doctest Spec

  test "a command's folder must be a folder, and its output keeps its tail" do
    host = TestHost.host()
    sh = TestHost.program!(:sh)

    assert Shell.run(host, sh, ["-c", "true"], timeout: TestHost.scaled(1_000), cd: "kb") ==
             {:refused, {:cd, :not_dir}}

    assert Shell.run(host, sh, ["-c", "true"],
             timeout: TestHost.scaled(1_000),
             cd: TestHost.program!(:sh)
           ) ==
             {:refused, {:cd, :not_dir}}

    assert Shell.run(host, sh, ["-c", "printf abcdef"],
             timeout: TestHost.scaled(5_000),
             max_output: 3
           ) ==
             {:ok, %{status: 0, output: "def"}}
  end

  test "a repo out of shape is refused by name" do
    assert Spec.check(%{"kb" => %{}}) |> elem(0) == :refused

    base = %{
      path: "/srv/kb",
      remote_branch: "main",
      timeout: 1,
      wait: 1,
      hold: 1,
      projects: ["app"],
      acts: %{}
    }

    assert Spec.check(%{"kb" => base}) == {:refused, {"kb", :acts}}
    act = %{argv: ["bin/kb", {:arg, "x"}], args: %{}}

    assert Spec.check(%{"kb" => %{base | acts: %{"a" => act}}}) ==
             {:refused, {"kb", {"a", {:undeclared, ["x"]}}}}

    assert Spec.check(%{
             "kb" => %{base | acts: %{"next_number" => %{act | args: %{"x" => :string}}}}
           }) ==
             {:refused, {"kb", {"next_number", :name}}}

    assert Spec.check(%{
             "kb" => %{base | acts: %{"a" => %{act | args: %{"x" => {:path, ["rel"]}}}}}
           }) ==
             {:refused, {"kb", {"a", {"x", {:path, ["rel"]}}}}}

    assert Spec.check(%{"kb" => %{base | acts: %{"a" => %{act | args: %{"x" => :string}}}}}) ==
             :ok

    land = Map.merge(act, %{args: %{"x" => :string}, lands: true})

    assert Spec.check(%{"kb" => %{base | acts: %{"a" => land}}}) ==
             {:refused, {"kb", {"a", :lands}}}

    good = %{base | acts: %{"a" => %{act | args: %{"x" => :string}}}}

    assert Spec.check(%{"kb" => good, "kb2" => %{good | path: "/srv/kb/"}}) ==
             {:refused, {"kb", {:same_path, ["kb", "kb2"]}}}
  end
end
