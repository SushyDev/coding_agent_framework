defmodule CafTest.MixProject do
  use Mix.Project

  # The shared test aids: the per-VM directory, the programs from devenv and the stand-ins.
  # Other apps use it `only: :test`. It also holds the tests of caf_shell: TestHost uses Host,
  # Programs and Shell, so caf_shell's own tests may not use caf_test. They stay here; splitting
  # TestHost into a part with no host and a host part would let them move, and is not worth it. And `mix caf.deps`, the gate that each app
  # declares the umbrella apps it uses and that its tests' waits grow with the load: a test-only
  # aid like the others, so it lives here.
  def project do
    [
      app: :caf_test,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  # `ScriptedApi` ends TLS with an authority it makes.
  def application, do: [extra_applications: [:ssl, :public_key]]

  # The aids compile only for tests, as they did under test/support.
  defp elixirc_paths(:test), do: ["lib"]
  defp elixirc_paths(_), do: []

  defp deps do
    [
      {:caf_shell, in_umbrella: true},
      # `HttpRemote` serves a repository over http.
      {:plug, "~> 1.20"},
      {:bandit, "~> 1.14"},
      # Dev too, so that `mix format` can import its formatter rules.
      {:stream_data, "~> 1.4", only: [:dev, :test]}
    ]
  end
end
