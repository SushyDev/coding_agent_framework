defmodule CodingAgentFramework.Deploy.BuildTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Deploy.Folder

  doctest CodingAgentFramework.Deploy.Build
  doctest CodingAgentFramework.Deploy.Folder
  doctest CodingAgentFramework.Deploy.Service

  test "a node whose agents have no scope is refused in the node's service, and there alone" do
    alias CodingAgentFramework.Deploy.Service
    file = Path.join(test_dir(), "cgroup")
    own = "0::/user.slice/user-450.slice/user@450.service/app.slice/"

    for {unit, answer} <- [
          {"caf-node.service", {:refused, {:bad, :scope, {:in_service, "caf-node.service"}}}},
          {"other-caf-node.service", :ok},
          {"caf-1-alpha.scope", :ok}
        ] do
      File.write!(file, own <> unit <> "\n")
      assert Service.agents_leave(:none, file) == answer
      assert Service.agents_leave(:systemd_user, file) == :ok
    end
  end

  test "the hello of a release makes it good, and clears `failed` if that names it" do
    home = test_dir()
    [a, b] = for x <- ["a", "b"], do: String.duplicate(x, 40)
    for x <- [a, b], do: File.mkdir_p!(Path.join([home, "node/releases", x]))
    failed = Path.join(home, "node/failed")
    File.write!(failed, b <> "\n")

    assert Folder.heard(home, a) == :ok
    assert File.read!(failed) == b <> "\n"
    for _ <- 1..2, do: assert(Folder.heard(home, b) == :ok)
    refute File.exists?(failed)
    for x <- [a, b], do: assert(File.exists?(Path.join([home, "node/releases", x, "good"])))
    assert Folder.heard(home, "abc") == {:refused, {:bad, :commit}}
  end
end
