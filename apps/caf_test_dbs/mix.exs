defmodule CafTestDbs.MixProject do
  use Mix.Project

  # An agent's own test databases (F-699): the reset the `test_db_reset` tool runs. A pure
  # module; it starts no process.
  def project do
    [
      app: :caf_test_dbs,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp deps do
    [
      {:caf_shell, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
