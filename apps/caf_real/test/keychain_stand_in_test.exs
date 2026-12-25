defmodule CodingAgentFramework.KeychainStandInTest do
  # F-884: a session of the CLI tier that runs `security` by name gets the stand-in. It runs in
  # the gates, on every system, and starts no Claude Code: a script takes its place behind the
  # same launch script.
  # Nothing here runs a `security` before it is known to be the stand-in.
  use ExUnit.Case, async: true

  import CodingAgentFramework.CliCase, only: [start_cli_home!: 2]

  alias CodingAgentFramework.{KeychainStandIn, TestHost}

  @missing "The specified item could not be found in the keychain."

  # A home whose launch script runs `body` where Claude Code would run.
  defp home!(body) do
    program = Path.join(TestHost.test_dir(), "program")
    File.write!(program, "#!/bin/sh\n" <> body)
    File.chmod!(program, 0o755)
    start_cli_home!(%{}, program: program)
  end

  defp stand_in(ctx), do: Path.join([ctx.home, "keychain-bin", "security"])

  test "a session's `security` is the stand-in, whatever PATH and HOME its launch gives" do
    ctx = home!("command -v security\n")

    for env <- [[], [{"PATH", "/usr/bin:/bin"}, {"HOME", Path.join(ctx.home, "work")}]] do
      assert {found, 0} = System.cmd(ctx.claude, [], env: env)
      assert String.trim(found) == stand_in(ctx)
    end
  end

  test "it answers as for a missing item, and logs the subcommand alone" do
    ctx = home!(~s([ "$(command -v security\)" = "$STAND_IN" ] || exit 1\nexec security "$@"\n))
    opts = [env: [{"STAND_IN", stand_in(ctx)}], stderr_to_stdout: true]

    for args <- [~w(find-generic-password -a me -w -s item), ~w(add-generic-password -X 5ec4e7)] do
      assert {out, 44} = System.cmd(ctx.claude, args, opts)
      assert out =~ @missing
    end

    assert {_, 44} = System.cmd(ctx.claude, ["5ec4e7"], opts)

    assert File.read!(KeychainStandIn.log(ctx.home)) ==
             "find-generic-password\nadd-generic-password\nother\n"
  end

  test "`security -i` reads its commands to their end, and keeps none" do
    ctx = home!("exit 1\n")
    input = Path.join(ctx.home, "input")
    # More than a pipe holds: a stand-in that did not read it would fail the writer.
    File.write!(input, String.duplicate("add-generic-password -X 5ec4e7\n", 10_000))
    script = ~s({ '#{TestHost.program!(:cat)}' "$1" && echo written >&2; } | "$0" -i)
    args = ["-c", script, stand_in(ctx), input]

    assert {out, 44} = System.cmd(TestHost.program!(:sh), args, stderr_to_stdout: true)
    assert out =~ "written"
    assert out =~ @missing
    refute out =~ "5ec4e7"
    assert File.read!(KeychainStandIn.log(ctx.home)) == "-i\n"
  end

  @mac {:unix, :darwin}

  test "on macOS only a release known to call `security` by name may start" do
    found = Path.join(KeychainStandIn.write!(TestHost.test_dir()), "security")
    at = &"/nix/store/abc-claude-code-#{&1}/bin/claude"
    # A path that names no release, and one outside the store.
    unread = [at.("next"), "/usr/local/bin/claude"]

    for {program, why} <- [
          {at.("2.1.354"), ~r/2\.1\.354 is not known.*on Linux/},
          {at.("9.9.9"), ~r/9\.9\.9 is not known.*on Linux/}
          | Enum.map(unread, &{&1, ~r/cannot be read.*on Linux/})
        ] do
      release = KeychainStandIn.release(program)
      assert_raise RuntimeError, why, fn -> KeychainStandIn.guard!(found, release, @mac) end
      assert :ok = KeychainStandIn.guard!(found, release, {:unix, :linux})
    end

    for release <- [KeychainStandIn.release(at.("2.1.322")), :none],
        os <- [@mac, {:unix, :linux}] do
      assert :ok = KeychainStandIn.guard!(found, release, os)
    end
  end

  test "a link's release is its target's, and the pinned program's can be read" do
    link = Path.join(TestHost.test_dir(), "claude")
    File.ln_s!("/nix/store/abc-claude-code-2.1.322/bin/claude", link)
    assert KeychainStandIn.release(link) == "2.1.322"
    assert KeychainStandIn.release(System.fetch_env!("CAF_CLAUDE")) =~ ~r/^\d+\.\d+\.\d+$/
  end

  test "on macOS a session that would run another `security`, or none, is refused" do
    home = TestHost.test_dir()
    dir = KeychainStandIn.write!(home)
    other = Path.join(home, "other")
    File.mkdir_p!(other)
    File.write!(Path.join(other, "security"), "#!/bin/sh\nexit 1\n")
    File.chmod!(Path.join(other, "security"), 0o755)

    assert :ok = KeychainStandIn.guard!(KeychainStandIn.find("#{dir}:#{other}"), :none, @mac)
    found = KeychainStandIn.find("#{other}:#{dir}")
    assert found == Path.join(other, "security")

    assert_raise RuntimeError, ~r/no session started/, fn ->
      KeychainStandIn.guard!(found, "2.1.322", @mac)
    end

    none = KeychainStandIn.find(Path.join(home, "empty"))
    assert none == nil

    assert_raise RuntimeError, ~r/no session started/, fn ->
      KeychainStandIn.guard!(none, :none, @mac)
    end

    assert :ok = KeychainStandIn.guard!(found, "2.1.322", {:unix, :linux})
  end
end
