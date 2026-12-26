defmodule CodingAgentFramework.MixProject do
  use Mix.Project

  # An umbrella: one OTP app per part under apps/ ("The parts" in docs/design.md). Each app
  # declares only the apps and packages it uses. Elixir refuses a module from outside an app's
  # dependency tree; `MIX_ENV=test mix caf.deps` (gate-deps) checks each declaration is direct.
  # The apps are libraries: none starts a process of its own; the host app's supervision tree
  # starts each part.
  def project do
    [apps_path: "apps", version: "0.1.0", deps: [], aliases: aliases()]
  end

  # The end-to-end run against the real Claude Code (F-223): only `caf_real`'s tests, tagged
  # `:real`, which every other run leaves out. The CLI tier (F-507): the pinned Claude Code
  # against a scripted model, the tests tagged `:cli`; one tagged `cli: :known_gap` asserts a
  # reading caf gets wrong today, and runs only with `--include known_gap`.
  def cli, do: [preferred_envs: [test: :test, "test.real": :test, "test.cli": :test]]

  defp aliases,
    do: [test: &test/1, "test.real": ["test --only real"], "test.cli": ["test --only cli:true"]]

  # F-916: a whole suite (no file, folder or filter) runs its apps side by side, through
  # `mix caf.test`, when `CAF_TEST_APPS` says how many at once. Every other run is Mix's own task,
  # as before. The apps' VMs run this alias too, without that variable, so they run Mix's task.
  defp test(args) do
    if System.get_env("CAF_TEST_APPS") && whole_suite?(args) do
      compile(args)
      Mix.Task.run("caf.test", args)
    else
      Mix.Task.run("test", args)
    end
  end

  # The one compile runs in this VM before `caf.test` is loaded, so the runner is this tree's own,
  # also with no `_build` or an older one. Until the task takes TERM over, TERM ends this VM by
  # its default action, so a stop during the compile starts no app. The task counts its bound from
  # this VM's start, and a compile still going at that bound ends the VM here.
  defp compile(args) do
    switches = [force: :boolean, warnings_as_errors: :boolean]
    {opts, _, _} = OptionParser.parse(args, switches: switches)
    words = for {k, true} <- opts, do: "--" <> String.replace(to_string(k), "_", "-")
    :os.set_signal(:sigterm, :default)

    bound =
      with s when is_binary(s) <- System.get_env("CAF_TEST_TIMEOUT"),
           {n, ""} when n > 0 <- Integer.parse(s) do
        since = System.monotonic_time() - :erlang.system_info(:start_time)

        spawn(fn ->
          Process.sleep(
            max(n * 1_000 - System.convert_time_unit(since, :native, :millisecond), 0)
          )

          IO.puts("caf.test: the compile passed the bound of #{n} s")
          System.halt(1)
        end)
      end

    Mix.Task.run("compile", words)
    if is_pid(bound), do: Process.exit(bound, :kill)
  end

  # The switches `mix test` knows that take no value or a number are named, so that a path after
  # one is read as a path. Any other word goes on to `caf.test`, which refuses it by name.
  defp whole_suite?(args) do
    filters = [only: :keep, include: :keep, exclude: :keep, failed: :boolean, stale: :boolean]

    others = [
      warnings_as_errors: :boolean,
      force: :boolean,
      trace: :boolean,
      cover: :boolean,
      formatter: :keep,
      seed: :integer,
      max_cases: :integer,
      max_failures: :integer,
      slowest: :integer
    ]

    {opts, paths, _invalid} = OptionParser.parse(args, switches: filters ++ others)
    paths == [] and not Enum.any?(Keyword.keys(filters), &Keyword.has_key?(opts, &1))
  end
end
