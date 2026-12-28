defmodule CodingAgentFramework.Home.OwnerTest do
  # F-467: a tree runs as its declared user, on a home that user owns. The test VM runs as the
  # user devenv's `id` names, so a config naming that user starts and one naming another does
  # not. A home of another user is `/`, which root owns on every host the tests run on.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Config
  alias CodingAgentFramework.Home.Owner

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

    assert Owner.check(c) ==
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
      assert {:ok, %{name: _, uid: _}} = Owner.check(c)
      start_supervised!({CodingAgentFramework, c})
      assert File.exists?(Path.join(home, "caf.db"))
      stop_supervised!({CodingAgentFramework, c.instance})
    end
  end

  # F-1002: an `id` that notes each run, then runs the real one.
  defp counted_id(dir) do
    path = Path.join(dir, "id")
    count = Path.join(dir, "id-runs")

    File.write!(
      path,
      ~s(#!#{program!(:sh)}\necho run >> '#{count}'\nexec #{program!(:id)} "$@"\n)
    )

    File.chmod!(path, 0o755)
    {path, count}
  end

  defp runs(count), do: count |> File.read!() |> String.split("\n", trim: true) |> length()

  defp with_id(c, id), do: %{c | programs: Map.put(c.programs, :id, id)}

  test "F-1002: a start runs id once, on a home made by its lock", ctx do
    {id, count} = counted_id(ctx.dir)
    c = config(ctx.dir, Path.join(ctx.dir, "new"), []) |> with_id(id)
    start_supervised!({CodingAgentFramework, c})
    assert runs(count) == 1
    stop_supervised!({CodingAgentFramework, c.instance})
  end

  test "F-1002: a home made by another user between the two checks is still refused", ctx do
    home = Path.join(ctx.dir, "home")
    c = config(ctx.dir, home, [])
    user = user()
    assert {:ok, %{name: ^user} = who} = Owner.check(c)

    # Between the checks the home appears as a link, or as a folder another user owns (`/`).
    File.ln_s!("/", home)
    assert Owner.check_made(c, who) == {:refused, {:home_is_link, home}}
    assert Owner.check_made(%{c | home: "/"}, who) == {:refused, {:not_caf_user, owned_by_root()}}
  end

  # The start's bound is 30 s, `Owner.bound/0`. This test passes a short one of its own.
  @subject_bound 300

  test "F-1002: an id with no answer within its bound is unknown, nothing written or held",
       ctx do
    assert Owner.bound() == 30_000
    # No count here: at a bound this short, a busy host may end the stand-in before it writes.
    id = Path.join(ctx.dir, "id")
    File.write!(id, "#!#{program!(:sh)}\nexec #{program!(:sleep)} 120\n")
    File.chmod!(id, 0o755)
    home = Path.join(ctx.dir, "home")
    File.mkdir_p!(home)
    c = config(ctx.dir, home, []) |> with_id(id)

    assert Owner.check(c, @subject_bound) == {:unknown, {:id, {:timeout, @subject_bound}}}
    assert files(home) == []

    # Nothing is held: with the real `id`, the same instance starts on the home.
    c = with_id(c, program!(:id))
    start_supervised!({CodingAgentFramework, c})
    stop_supervised!({CodingAgentFramework, c.instance})
  end

  defp owned_by_root, do: %{running_as: user(), expected: user(), home_owner: "root"}
end
