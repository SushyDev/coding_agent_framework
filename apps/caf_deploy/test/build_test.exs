defmodule CodingAgentFramework.Deploy.BuildTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Deploy.Folder

  doctest CodingAgentFramework.Deploy.Build
  doctest CodingAgentFramework.Deploy.Folder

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
