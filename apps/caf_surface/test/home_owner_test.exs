defmodule CodingAgentFramework.Home.OwnerTest do
  # F-467: a tree runs as its declared user, on a home that user owns. The test VM runs as the
  # user devenv's `id` names, so a config naming that user starts and one naming another does
  # not. A home of another user is `/`, which root owns on every host the tests run on.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Config

  setup do
    %{dir: test_dir()}
  end

  # A tree without agents (F-201), so the start needs no tmux server, account or tool home.
  defp config(dir, home, changes) do
    programs = Map.drop(programs().paths, [:gh, :ssh, :ssh_keygen])

    fields =
      [
        home: home,
        instance: "owner-#{System.unique_integer([:positive])}",
        programs: programs,
        env: %{path: "/nonexistent"},
        user: user(),
        agents: false,
        interval: 200,
        pressure: calm_pressure(dir)
      ]

    {:ok, c} = Config.new(Keyword.merge(fields, changes))
    c
  end

  defp files(home), do: Path.wildcard(Path.join(home, "**"), match_dot: true)

  test "a start as another user than the config's is refused, and writes nothing", ctx do
    home = Path.join(ctx.dir, "home")
    File.mkdir_p!(home)
    c = config(ctx.dir, home, user: "not-#{user()}")

    assert CodingAgentFramework.start_link(c) ==
             {:refused,
              {:not_caf_user,
               %{running_as: user(), expected: "not-#{user()}", home_owner: user()}}}

    assert files(home) == []

    # The refusal left nothing held: the same instance, as the declared user, starts.
    c = %{c | user: user()}
    start_supervised!({CodingAgentFramework, c})
    assert File.exists?(Path.join(home, "caf.db"))
    stop_supervised!({CodingAgentFramework, c.instance})
  end

  test "a home another user owns is refused", ctx do
    c = config(ctx.dir, "/", [])

    assert CodingAgentFramework.Home.Owner.check(c) ==
             {:refused, {:not_caf_user, owned_by_root()}}

    assert CodingAgentFramework.start_link(c) == {:refused, {:not_caf_user, owned_by_root()}}
    assert File.ls!(ctx.dir) == ["calm-psi"]
  end

  test "a home that is a symbolic link is refused, even to the user's own directory", ctx do
    target = Path.join(ctx.dir, "target")
    File.mkdir_p!(target)
    home = Path.join(ctx.dir, "home")
    File.ln_s!(target, home)
    c = config(ctx.dir, home, [])

    assert CodingAgentFramework.start_link(c) == {:refused, {:home_is_link, home}}
    assert files(target) == []
  end

  test "a missing home under a parent others can write is refused", ctx do
    parent = Path.join(ctx.dir, "open")
    File.mkdir_p!(parent)
    File.chmod!(parent, 0o777)
    home = Path.join([parent, "not-made", "home"])
    c = config(ctx.dir, home, [])

    assert CodingAgentFramework.start_link(c) ==
             {:refused,
              {:home_parent_open, %{parent: parent, owner: File.stat!(ctx.dir).uid, mode: 0o777}}}

    assert files(parent) == []
  end

  test "a config with no user is refused, with no fallback to the running one", ctx do
    home = Path.join(ctx.dir, "home")
    c = config(ctx.dir, home, user: nil)

    assert CodingAgentFramework.start_link(c) ==
             {:refused, {:not_caf_user, %{running_as: user(), expected: nil, home_owner: :none}}}

    refute File.exists?(home)
  end

  test "a config whose programs lack id is refused", ctx do
    c = config(ctx.dir, Path.join(ctx.dir, "home"), [])
    c = %{c | programs: Map.delete(c.programs, :id)}
    assert CodingAgentFramework.start_link(c) == {:refused, {:no_program, :id}}
  end

  test "the declared user starts, on its own home and on one not made yet", ctx do
    for home <- [Path.join(ctx.dir, "made"), Path.join(ctx.dir, "new")] do
      if String.ends_with?(home, "made"), do: File.mkdir_p!(home)
      c = config(ctx.dir, home, [])
      assert CodingAgentFramework.Home.Owner.check(c) == :ok
      start_supervised!({CodingAgentFramework, c})
      assert File.exists?(Path.join(home, "caf.db"))
      stop_supervised!({CodingAgentFramework, c.instance})
    end
  end

  defp owned_by_root, do: %{running_as: user(), expected: user(), home_owner: "root"}
end
