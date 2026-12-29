defmodule Mix.Tasks.Caf.Deps do
  @shortdoc "Checks that each umbrella app declares every umbrella app it uses"

  @moduledoc """
  Fails when an app's code names a module of an umbrella app it does not declare directly, or
  when an app declares an umbrella app its code (or, for an `only: :test` entry, its tests) never
  names. Hex packages are not checked. It also fails when a module is defined in two places, or
  when a test file defines a module in a namespace that code builds names in, since one VM loads
  every app's tests. `CodingAgentFramework.DepsGate` decides; this task gathers and prints.

  As it reads every test file, it also fails when a test waits with a bound that does not grow
  with the host's load, by file and line. `CodingAgentFramework.BoundsGate` decides that. It fails
  too when a test names `ExUnit.CaptureLog` instead of `CodingAgentFramework.TestLog` (F-1047);
  `CodingAgentFramework.LogGate` decides that.
  And it fails when a test writes to a named pipe with `File` instead of `TestHost.write_pipe!/2`
  (F-1041); `CodingAgentFramework.PipeGate` decides that.

  Run it from the umbrella root, in the test env, so that `caf_test` and its own code compile:

      MIX_ENV=test mix caf.deps

  What the code names comes from each app's compile manifest, the data `mix xref` reads, for
  sources outside `test/`. What the tests name, `test/support/` included, comes from reading
  `test/**/*.{ex,exs}` with `DepsGate.names_in/1`; nothing in them runs. What the test files
  define comes from `test/**/*.exs` (`DepsGate.defined_in/1`), and the namespaces code builds
  names in from `lib/**/*.ex` (`DepsGate.concat_bases/1`).
  """

  use Mix.Task

  require Mix.Compilers.Elixir, as: Manifest
  alias CodingAgentFramework.{BoundsGate, DepsGate, LogGate, PipeGate}

  @impl Mix.Task
  def run(_args) do
    if !Mix.Project.umbrella?(), do: Mix.raise("caf.deps runs from the umbrella root")
    Mix.Task.run("compile", [])

    apps = for {app, path} <- Enum.sort(Mix.Project.apps_paths()), do: gather(app, path)

    case DepsGate.check(apps) ++ Enum.flat_map(apps, & &1.bounds) do
      [] ->
        Mix.shell().info(
          "caf.deps: each of #{length(apps)} apps declares the apps it uses, " <>
            "its tests' waits grow with the load, they capture the log with TestLog, and write to pipes with write_pipe!"
        )

      problems ->
        Enum.each(problems, &Mix.shell().error(describe(&1)))
        Mix.raise("caf.deps: #{length(problems)} found, each named above")
    end
  end

  defp gather(app, path) do
    Mix.Project.in_project(app, path, fn _module ->
      {modules, sources} =
        Mix.Project.manifest_path()
        |> Path.join("compile.elixir")
        |> Manifest.read_manifest()

      # A part's `test/support/` compiles in the test env (F-42), so the manifest holds it too;
      # it is test code, read below with the other test files, not counted as the app's code.
      code =
        for {path, source} <- sources,
            not String.starts_with?(Path.relative_to_cwd(path), "test/"),
            module <- references(source),
            uniq: true,
            do: module

      test_files = for file <- Path.wildcard("test/**/*.{ex,exs}"), do: {file, quoted(file)}

      tests =
        for {_file, quoted} <- test_files,
            module <- DepsGate.names_in(quoted),
            uniq: true,
            do: module

      # A `test/support/` module is in the manifest's modules already.
      defined =
        for {file, quoted} <- test_files,
            String.ends_with?(file, ".exs"),
            module <- DepsGate.defined_in(quoted),
            do: {module, Path.join(path, file)}

      resolved =
        for file <- Path.wildcard("lib/**/*.ex"),
            base <- DepsGate.concat_bases(quoted(file)),
            uniq: true,
            do: base

      %{
        app: app,
        deps: umbrella_deps(Mix.Project.config()[:deps]),
        modules: Map.keys(modules),
        code: code,
        tests: tests,
        defined: defined,
        resolved: resolved,
        bounds:
          BoundsGate.check(for {file, quoted} <- test_files, do: {Path.join(path, file), quoted}) ++
            BoundsGate.scripts(sources(test_files, path)) ++
            BoundsGate.options(sources(test_files, path)) ++
            LogGate.check(for {file, quoted} <- test_files, do: {Path.join(path, file), quoted}) ++
            PipeGate.check(for {file, quoted} <- test_files, do: {Path.join(path, file), quoted})
      }
    end)
  end

  defp sources(test_files, path),
    do: for({file, _} <- test_files, do: {Path.join(path, file), File.read!(file)})

  defp quoted(file), do: file |> File.read!() |> Code.string_to_quoted!(file: file)

  # A manifest's source entry is a Mix.Compilers.Elixir `source` record; a reference of any
  # kind (compile, export, runtime) is a use.
  defp references(source) do
    Manifest.source(source, :compile_references) ++
      Manifest.source(source, :export_references) ++
      Manifest.source(source, :runtime_references)
  end

  defp umbrella_deps(deps) do
    for dep <- deps, opts = List.last(Tuple.to_list(dep)), is_list(opts), opts[:in_umbrella] do
      {elem(dep, 0), if(opts[:only] in [:test, [:test]], do: :test, else: :code)}
    end
  end

  defp describe({:undeclared, app, :code, module, owner}),
    do:
      "#{app}: its code names #{inspect(module)} of #{owner}, which #{app} does not declare for its code"

  defp describe({:undeclared, app, :test, module, owner}),
    do: "#{app}: its tests name #{inspect(module)} of #{owner}, which #{app} does not declare"

  defp describe({:unused, app, dep, :code}),
    do: "#{app}: declares #{dep}, and its code names no module of it"

  defp describe({:unused, app, dep, :test}),
    do: "#{app}: declares #{dep} only: :test, and its tests name no module of it"

  defp describe({:twice, module, where}),
    do:
      "#{inspect(module)} is defined in #{Enum.map_join(where, " and in ", &to_string/1)}; " <>
        "one test VM loads them all, and one of them is lost"

  defp describe({:resolved_by_name, file, module, namespace}),
    do:
      "#{file} defines #{inspect(module)} in #{inspect(namespace)}, whose names code builds " <>
        "at run time; define it in test/support of the app that owns #{inspect(namespace)}"

  defp describe({:fixed_bound, file, line, :get_state}),
    do:
      "#{file}:#{line}: :sys.get_state with a fixed bound; use TestHost.state_of/1 or scaled/1" <>
        subject()

  defp describe({:fixed_bound, file, line, :script}),
    do:
      "#{file}:#{line}: a script waits with a fixed bound or none; use TestHost.shell_until_file/2, " <>
        "shell_while_file/2 or stand_in_idle/0" <> subject()

  defp describe({:fixed_bound, file, line, call}),
    do: "#{file}:#{line}: #{call} with a fixed bound; give it TestHost.scaled/1" <> subject()

  defp describe({:exunit_log, file, line}),
    do: "#{file}:#{line}: names ExUnit.CaptureLog; use CodingAgentFramework.TestLog"

  defp describe({:pipe_write, file, line, call}),
    do:
      "#{file}:#{line}: File.#{call} to a named pipe blocks the test VM until a reader comes; " <>
        "use TestHost.write_pipe!/2"

  defp describe({:fixed_option, file, line, key}),
    do:
      "#{file}:#{line}: option #{key} with a fixed bound; give it TestHost.scaled/1" <> subject()

  defp subject, do: ", or name a bound the test is about @subject_..."
end
