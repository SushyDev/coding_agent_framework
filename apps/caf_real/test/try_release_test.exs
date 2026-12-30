defmodule CodingAgentFramework.TryReleaseTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Screen, TryRelease}

  doctest TryRelease

  @script Path.expand("../../../bin/try-claude", __DIR__)

  test "a release with no reading is read by the newest older one, once a trial asks for it" do
    # A patch no release has, so no other test reads it.
    release = "2.1.9998"
    assert Screen.reading(release) == :no_reading
    newest = TryRelease.newest_older(TryRelease.readings(), release)
    assert TryRelease.read!(release) == {:older, newest}
    # Each read makes its patterns anew, so the two are compared as text.
    assert as_text(release) == as_text(newest)
    assert Screen.reading("2.1.9997") == :no_reading
  end

  test "a release with a reading keeps it, and one older than every reading is refused" do
    assert TryRelease.read!("2.1.322") == :own
    assert_raise RuntimeError, ~r/no reading is older/, fn -> TryRelease.read!("0.0.1") end
  end

  if :os.type() == {:unix, :darwin} do
    @tag :tmp_dir
    test "on a Mac bin/try-claude refuses before it runs the program at all", %{tmp_dir: dir} do
      claude = script!(dir, "claude", "touch '#{dir}/ran'")
      assert {out, 2} = try!(dir, "", 0, ["2.1.9996", "--program", claude])
      assert out =~ "no answer: a trial runs on Linux only"
      refute File.exists?(Path.join(dir, "ran"))
    end
  end

  # No Claude Code runs here: `mix` is a stand-in that prints what ExUnit prints.
  @tag :tmp_dir
  @tag skip: :os.type() == {:unix, :darwin} && "a trial runs on Linux only"
  test "bin/try-claude answers pass, fail with each test that differs, or no answer", %{
    tmp_dir: dir
  } do
    claude = script!(dir, "claude", "echo '2.1.9996 (Claude Code)'")

    script!(dir, "mix", """
    echo "try-claude: read by an older one"
    [ "$CAF_CLAUDE $CAF_TRY_RELEASE" = "#{claude} 2.1.9996" ] || exit 9
    cat "#{dir}/output"
    exit $(cat "#{dir}/status")
    """)

    failed = """
      1) test a menu (its box) reads (Some.MenuTest)
         apps/caf_real/test/cli_menu_test.exs:12
         the menu, not in 5000 ms: :unrecognized
         code:  assert {:ok, _} = read(ctx)
         right: {:ok, :idle}
         stacktrace:

      2) test a wait (Some.WaitTest)
         apps/caf_real/test/cli_wait_test.exs:7
         ** (EXIT from #PID<0.1.0>) killed

    Result: 24/26 passed
    """

    assert {out, 0} = try!(dir, "Result: 26 passed\n", 0, ["2.1.9996", "--program", claude])
    assert out =~ "read by an older one\nResult: 26 passed\npass: Claude Code 2.1.9996\n"

    assert {out, 1} = try!(dir, failed, 2, ["2.1.9996", "--program", claude])

    assert out =~
             "differs: apps/caf_real/test/cli_menu_test.exs:12: a menu (its box) reads: " <>
               "the menu, not in 5000 ms: :unrecognized; code:  assert {:ok, _} = read(ctx); " <>
               "right: {:ok, :idle}\n"

    assert out =~ "cli_wait_test.exs:7: a wait: ** (EXIT from #PID<0.1.0>) killed\n"
    assert out =~ "fail: Claude Code 2.1.9996, 2 differ\n"

    assert {out, 2} = try!(dir, "** (CompileError)\n", 1, ["2.1.9996", "--program", claude])
    assert out =~ "no answer: the run ended with exit 1"
    assert {out, 2} = try!(dir, "", 0, ["2.1.9995", "--program", claude])
    assert out =~ "is not 2.1.9995, it says: 2.1.9996 (Claude Code)"
    assert {_usage, 2} = try!(dir, "", 0, ["latest"])
  end

  defp as_text(release), do: inspect(Screen.reading(release), limit: :infinity)

  defp try!(dir, output, status, args) do
    File.write!(Path.join(dir, "output"), output)
    File.write!(Path.join(dir, "status"), "#{status}")
    env = [{"PATH", dir <> ":" <> System.fetch_env!("PATH")}, {"TMPDIR", dir}]
    System.cmd(@script, args, env: env, stderr_to_stdout: true)
  end

  defp script!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    path
  end
end
