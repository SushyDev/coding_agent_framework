defmodule CafMerge.MixProject do
  use Mix.Project

  def project do
    [
      app: :caf_merge,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      deps: deps()
    ]
  end

  defp deps do
    [
      {:caf_acts, in_umbrella: true},
      {:caf_shell, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test},
      {:plug, "~> 1.20", only: :test},
      {:bandit, "~> 1.14", only: :test}
    ]
  end
end
