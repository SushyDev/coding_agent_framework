defmodule CodingAgentFramework.CheckModelTest do
  # The kept passes of `bin/check-model`. Each test copies the script into a small repository of
  # its own, with its own cache and a stand-in for TLC. The stand-in notes each check it is asked
  # for, and first runs the bash lines a test gave it for that check. One test reads the real
  # specs with the parser of the real TLC.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Shell

  @root Path.expand("../../..", __DIR__)
  @parser Path.join(Path.dirname(System.get_env("CAF_TLC", "/none")), "tlasany")

  # Top uses Mid, and Mid uses Low. Other uses none of them.
  @files %{
    "devenv.lock" => "lock\n",
    "devenv.yaml" => "yaml\n",
    "model/tla/Top.tla" => "---- MODULE Top ----\nEXTENDS Naturals, Mid\n====\n",
    "model/tla/Mid.tla" => "---- MODULE Mid ----\nL == INSTANCE Low WITH a <- 1\n====\n",
    "model/tla/Low.tla" => "---- MODULE Low ----\n====\n",
    "model/tla/Other.tla" => "---- MODULE Other ----\n====\n",
    "model/tla/Break_Top_Bug.cfg" => "SPECIFICATION Spec\n",
    "model/tla/Other_One.cfg" => "SPECIFICATION Spec\n",
    "model/tla/Top_One.cfg" => "SPECIFICATION Spec\n",
    "model/tla/Top_Two.cfg" => "SPECIFICATION Spec\n",
    "model/tla/slow/Break_Top_Deep.cfg" => "SPECIFICATION Spec\n",
    "model/tla/slow/Top_Big.cfg" => "SPECIFICATION Spec\n"
  }
  @parses ~w(parse.slow.Break_Top_Deep parse.slow.Top_Big)
  @all ~w(Break_Top_Bug Other_One Top_One Top_Two) ++ @parses
  @of_top ~w(Break_Top_Bug Top_One Top_Two) ++ @parses

  @tlc ~S"""
  tree=${0%/*}; kind=""
  while (($#)); do
    if [[ $1 == -simulate ]]; then kind=parse.; fi
    if [[ $1 == -config ]]; then name=${2%.cfg}; fi
    spec=$1
    shift
  done
  if [[ ! -f $spec ]]; then echo "Error: no source file $spec"; exit 150; fi
  name=$kind${name//\//.}
  echo "$name" >>"$tree/calls"
  if [[ -f "$tree/on/$name" ]]; then . "$tree/on/$name"; fi
  echo "42 states generated, 7 distinct states found, 0 states left on queue."
  echo "The depth of the complete state graph search is 5."
  if [[ -z $kind && $name == *Break_* ]]; then echo "Error: Invariant Safe is violated."; exit 12; fi
  """

  setup do
    dir = test_dir()
    %{tree: tree(dir, "tree"), cache: Path.join(dir, "cache")}
  end

  defp tree(dir, name) do
    tree = Path.join(dir, name)
    for {path, text} <- @files, do: write(tree, path, text)
    write(tree, "bin/check-model", File.read!(Path.join(@root, "bin/check-model")))
    write(tree, "tlc", "#!#{program!(:bash)}\n" <> @tlc)
    File.chmod!(Path.join(tree, "tlc"), 0o755)
    File.mkdir_p!(Path.join(tree, "on"))
    tree
  end

  defp write(tree, path, text) do
    path = Path.join(tree, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp append(tree, path, text \\ "\n"), do: File.write!(Path.join(tree, path), text, [:append])

  # Runs the script: its exit status, its output, and the checks the stand-in was asked for. The
  # script's pid is in `pid`, for the stand-in to signal.
  defp check(%{tree: tree, cache: cache}, args, env \\ []) do
    File.write!(Path.join(tree, "calls"), "")

    env =
      ["XDG_CACHE_HOME=#{cache}", "CAF_TLC=#{tree}/tlc", "TLC_WORKERS=1"] ++
        env ++
        [program!(:bash), "-c", ~S(echo $$ >"$0/pid"; exec "$BASH" "$0/bin/check-model" "$@")]

    {:ok, %{status: status, output: output}} =
      Shell.run(host(), program!(:env), env ++ [tree | args], timeout: scaled(30_000))

    calls = tree |> Path.join("calls") |> File.read!() |> String.split()
    {status, output, calls}
  end

  defp passes(cache), do: Path.wildcard(Path.join(cache, "caf/model-passes/*"), match_dot: true)

  test "an unchanged configuration is not checked again, and says what its check printed", ctx do
    assert {0, first, @all} = check(ctx, [])
    assert first =~ "== summary: 6 of 6 configurations run, 6 passed, 0 failed\n"

    assert {0, kept, []} = check(ctx, ["--skip-passed"])

    assert kept =~
             "== summary: 6 of 6 configurations: 0 run, 6 kept, 0 passed, 0 failed\n"

    assert [_, broken] = Regex.run(~r/^== Break_Top_Bug \(Top\.tla\)\n((?:   .*\n)+)/m, kept)
    assert broken =~ "   42 states generated, 7 distinct states found; depth 5; "
    assert broken =~ ", 1 workers\n"
    assert broken =~ "   Error: Invariant Safe is violated.\n"
    assert broken =~ ~r/^   ok \(passed at no commit, \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\)$/m
  end

  test "a slow Break_ is parsed with the spec it breaks", ctx do
    assert {0, output, @all} = check(ctx, [])
    assert output =~ "== parse slow/Break_Top_Deep.cfg (Top.tla)\n   ok\n"
  end

  test "without the option everything is checked", ctx do
    assert {0, _, @all} = check(ctx, [])
    assert {0, output, @all} = check(ctx, ["all"])
    refute output =~ "kept"
  end

  test "a run that was cut goes on where it stopped", ctx do
    cut = ~S"""
    kill -TERM "$(<"$tree/pid")"
    """

    write(ctx.tree, "on/Top_One", cut)
    assert {143, output, ~w(Break_Top_Bug Other_One Top_One)} = check(ctx, ["--skip-passed"])
    assert output =~ "CUT SHORT: 4 configurations were not run"

    File.rename!(Path.join(ctx.tree, "on/Top_One"), Path.join(ctx.tree, "on/Top_Two"))
    assert {143, output, ~w(Top_One Top_Two)} = check(ctx, ["--skip-passed"])
    assert output =~ "== summary: 3 of 6 configurations: 1 run, 2 kept, 1 passed, 0 failed\n"
    assert output =~ "CUT SHORT: 3 configurations were not run"

    File.rm!(Path.join(ctx.tree, "on/Top_Two"))
    assert {0, _, ["Top_Two" | @parses]} = check(ctx, ["--skip-passed"])
  end

  for {path, again} <- [
        {"model/tla/Top_One.cfg", ["Top_One"]},
        {"model/tla/slow/Top_Big.cfg", ["parse.slow.Top_Big"]},
        {"model/tla/Top.tla", @of_top},
        {"model/tla/Low.tla", @of_top},
        {"model/tla/Other.tla", ["Other_One"]},
        {"bin/check-model", @all},
        {"devenv.lock", @all},
        {"devenv.yaml", @all},
        {"tlc", @all}
      ] do
    test "a change to #{path} checks again what rests on it, and nothing else", ctx do
      assert {0, _, @all} = check(ctx, [])
      append(ctx.tree, unquote(path))
      assert {0, _, unquote(again)} = check(ctx, ["--skip-passed"])
      assert {0, _, []} = check(ctx, ["--skip-passed"])
    end
  end

  test "a failure removes the pass of the same inputs, and only that", ctx do
    assert {0, _, @all} = check(ctx, [])
    write(ctx.tree, "on/Top_One", "echo 'Error: Deadlock reached.'; exit 11\n")
    assert {1, output, @all} = check(ctx, [])
    assert output =~ "   FAILED: Top_One\n"

    File.rm!(Path.join(ctx.tree, "on/Top_One"))
    assert {0, _, ["Top_One"]} = check(ctx, ["--skip-passed"])
  end

  for path <- ["model/tla/Top_One.cfg", "model/tla/Low.tla", "bin/check-model"] do
    test "a change to #{path} during its check saves no pass, before or after the change", ctx do
      path = Path.join(ctx.tree, unquote(path))
      before = File.read!(path)
      write(ctx.tree, "on/Top_One", ~s(echo >>"#{path}"\n))
      assert {0, output, ["Top_One"]} = check(ctx, ["--skip-passed", "Top_One"])
      assert output =~ "its pass is not saved: an input changed during the check"
      assert passes(ctx.cache) == []

      File.rm!(Path.join(ctx.tree, "on/Top_One"))
      File.write!(path, before)
      assert {0, _, ["Top_One"]} = check(ctx, ["--skip-passed", "Top_One"])
    end
  end

  test "once the script changed, a run of the old one saves nothing more", ctx do
    write(ctx.tree, "on/Top_One", ~s(echo >>"#{ctx.tree}/bin/check-model"\n))
    assert {0, _, ~w(Top_One Top_Two Break_Top_Bug)} = check(ctx, ["Top"])
    assert passes(ctx.cache) == []
  end

  test "a parse is no check: the same configuration run as a slow one is checked", ctx do
    assert {0, _, @all} = check(ctx, [])
    assert {0, _, ~w(slow.Break_Top_Deep slow.Top_Big)} = check(ctx, ["--skip-passed", "slow"])
    assert {0, _, []} = check(ctx, ["--skip-passed", "slow"])
  end

  test "a kept pass that was over 30 s and not judged says so", ctx do
    # A clock that goes on 40 s at each look.
    write(ctx.tree, "clock/date", """
    #!#{program!(:bash)}
    if [[ $1 != +%s ]]; then PATH=${PATH#*:}; exec date "$@"; fi
    at=$(($(<"$0.at") + 40)); echo "$at" | tee "$0.at"
    """)

    write(ctx.tree, "clock/date.at", "0\n")
    File.chmod!(Path.join(ctx.tree, "clock/date"), 0o755)
    clock = "CAF_TOOLS_PATH=#{ctx.tree}/clock:#{System.fetch_env!("CAF_TOOLS_PATH")}"

    assert {0, _, ["Top_One"]} = check(ctx, ["Top_One"], [clock])
    assert {0, output, []} = check(ctx, ["--skip-passed", "Top_One"])
    assert output =~ "; 40 s at load"
    assert output =~ "   over 30 s on 1 workers, not every core: not judged\n"
  end

  test "a pass is removed 30 days after its check, and one cut in its writing is none", ctx do
    assert {0, _, ["Top_One"]} = check(ctx, ["Top_One"])
    [pass] = passes(ctx.cache)
    day = 24 * 60 * 60

    File.touch!(pass, System.os_time(:second) - 29 * day)
    assert {0, _, []} = check(ctx, ["--skip-passed", "Top_One"])

    File.touch!(pass, System.os_time(:second) - 31 * day)
    assert {0, _, ["Top_One"]} = check(ctx, ["--skip-passed", "Top_One"])

    File.write!(pass, "   42 states generated\n")
    assert {0, _, ["Top_One"]} = check(ctx, ["--skip-passed", "Top_One"])
  end

  test "with no place to write, everything is checked and the summary says why, once", ctx do
    File.write!(ctx.cache, "a file, not a folder")

    for _ <- 1..2 do
      assert {0, output, @all} = check(ctx, ["--skip-passed"])
      assert [_, _] = String.split(output, "no pass was read or saved: #{ctx.cache}/caf")
    end
  end

  test "a place that goes away during the run fails no check, and is said once", ctx do
    passes = Path.join(ctx.cache, "caf/model-passes")
    write(ctx.tree, "on/Top_One", ~s(rm -r "#{passes}"; echo >"#{passes}"\n))
    assert {0, output, @all} = check(ctx, ["--skip-passed"])
    assert [_, _] = String.split(output, "passes were not saved: #{passes} could not be written")
  end

  test "two runs at once share one place", ctx do
    trees = [ctx.tree, tree(Path.dirname(ctx.tree), "second")]

    # One path for the stand-in, as two worktrees have one TLC.
    runs =
      for tree <- trees do
        Task.async(fn -> check(%{ctx | tree: tree}, [], ["CAF_TLC=#{ctx.tree}/tlc"]) end)
      end

    assert [{0, _, _}, {0, _, _}] = Task.await_many(runs, scaled(40_000))
    assert length(passes(ctx.cache)) == length(@all)

    for tree <- trees do
      assert {0, _, []} =
               check(%{ctx | tree: tree}, ["--skip-passed"], ["CAF_TLC=#{ctx.tree}/tlc"])
    end
  end

  test "the option goes before one name, and not with --list", ctx do
    assert {2, output, []} = check(ctx, ["--skip-passed", "Top", "Other"])
    assert output =~ "one name a run, and these were left over: Other"
    assert {2, output, []} = check(ctx, ["--skip-passed", "--list", "Top"])
    assert output =~ "--list checks nothing"
  end

  # A module the script does not see is a wrong pass, so its way down is compared with the files
  # the parser says it read, for every spec.
  unless File.exists?(@parser), do: @tag(skip: "no TLA+ parser: #{@parser}")

  test "the script finds every module that TLC's parser reads" do
    specs = Path.join(@root, "model/tla")
    script = File.read!(Path.join(@root, "bin/check-model"))

    functions =
      for name <- ["modules_of", "modules_below"] do
        [function] = Regex.run(~r/^#{name}\(\) \{\n.*?^\}\n/ms, script)
        function
      end

    each = ~S"""
    set -euo pipefail
    export PATH="$CAF_TOOLS_PATH"
    specs=$0
    for file in "$specs"/*.tla; do
      spec=$(basename "$file" .tla)
      echo "$spec" $(modules_below "$spec")
    done
    """

    {:ok, %{status: 0, output: found}} =
      Shell.run(host(), program!(:bash), ["-c", Enum.join(functions) <> each, specs],
        timeout: scaled(30_000)
      )

    found =
      for line <- String.split(found, "\n", trim: true), into: %{} do
        [spec | modules] = String.split(line)
        {spec, Enum.sort(modules)}
      end

    names = for spec <- Map.keys(found), do: spec <> ".tla"

    {:ok, %{status: 0, output: read}} =
      Shell.run(host(), @parser, names, cd: specs, timeout: scaled(60_000))

    read =
      for part <- tl(String.split(read, "****** SANY")), into: %{} do
        files = Regex.scan(~r/^Parsing file #{Regex.escape(specs)}\/(\w+)\.tla/m, part)
        modules = for [_, module] <- files, do: module
        {hd(modules), Enum.sort(modules)}
      end

    assert map_size(read) > 100
    assert found == read
  end
end
