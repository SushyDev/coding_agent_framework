defmodule CafRuns.MixProject do
  use Mix.Project

  def project do
    [
      app: :caf_runs,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  # `Runs.Drain` logs a follower it did not hear from at a stop.
  def application, do: [extra_applications: [:logger]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:caf_shell, in_umbrella: true},
      {:caf_holder, in_umbrella: true},
      {:caf_scheduler, in_umbrella: true},
      {:caf_jobs, in_umbrella: true},
      {:caf_store, in_umbrella: true},
      {:plug, "~> 1.20"},
      {:caf_test, in_umbrella: true, only: :test},
      {:caf_copies, in_umbrella: true},
      {:caf_hosts, in_umbrella: true, only: :test},
      {:caf_own, in_umbrella: true, only: :test},
      {:bandit, "~> 1.14", only: :test}
    ]
  end
end
