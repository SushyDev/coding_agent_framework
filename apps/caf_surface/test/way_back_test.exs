defmodule CodingAgentFramework.WayBackTest do
  # A refresh's way back (F-788, `Move.tla`'s BackProgram and BackIsOld): the old path runs
  # again only while it still reports the old release; else the instance's own binary runs, with
  # the old model and effort, and the program named back says why. Real files and real runs of
  # small programs that print a release as Claude Code does.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Host

  setup do
    dir = Path.join(test_dir(), "way-back-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    host = Host.local("ws", program!(:kill))
    old = release!(dir, "old-claude", "2.1.322")
    installed = release!(dir, "claude", "2.1.330")
    want = %{release: "2.1.322", model: "m-1", effort: "high", claude: old}
    %{dir: dir, host: host, old: old, installed: installed, want: want}
  end

  test "the old path runs again while it reports the old release", ctx do
    assert CodingAgentFramework.back_program(ctx.host, ctx.installed, ctx.want, nil) ==
             [
               claude: ctx.old,
               model: "m-1",
               effort: "high",
               program: %{release: "2.1.322", model: "m-1"}
             ]
  end

  test "an old path gone runs the instance's binary, with the old model, and says why", ctx do
    File.rm!(ctx.old)

    assert [claude: installed, model: "m-1", effort: "high", program: program] =
             CodingAgentFramework.back_program(ctx.host, ctx.installed, ctx.want, nil)

    assert installed == ctx.installed
    assert %{release: "2.1.330", model: "m-1", gone: {:unread, _why}} = program

    no_path = %{ctx.want | claude: nil}

    assert [claude: ^installed, model: "m-1", effort: "high", program: %{gone: :no_path}] =
             CodingAgentFramework.back_program(ctx.host, ctx.installed, no_path, nil)
  end

  # A link that led to the old release and now leads to the new one: the path is there and runs,
  # but its release decides.
  test "an old path that now reports the new release is gone, by its release", ctx do
    link = Path.join(ctx.dir, "linked-claude")
    File.ln_s!(ctx.installed, link)
    want = %{ctx.want | claude: link}

    assert [claude: installed, model: "m-1", effort: "high", program: program] =
             CodingAgentFramework.back_program(ctx.host, ctx.installed, want, nil)

    assert installed == ctx.installed
    assert program == %{release: "2.1.330", model: "m-1", gone: {:reports, "2.1.330"}}
  end

  test "a path a resume found vanished is gone without a read", ctx do
    gone = {:vanished, ctx.old}

    assert [claude: installed, model: "m-1", effort: "high", program: program] =
             CodingAgentFramework.back_program(ctx.host, ctx.installed, ctx.want, gone)

    assert installed == ctx.installed
    assert program == %{release: "2.1.330", model: "m-1", gone: gone}
  end

  # A program that prints `release` for `--version`, as Claude Code does.
  defp release!(dir, name, release) do
    path = Path.join(dir, name)
    File.write!(path, "#!#{program!(:sh)}\necho '#{release} (Claude Code)'\n")
    File.chmod!(path, 0o755)
    path
  end
end
