defmodule CafTurnCosts.MixProject do
  use Mix.Project

  # A turn's token cost: the rows a transcript's fold writes, and the read over them (F-487).
  def project do
    [
      app: :caf_turn_costs,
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
      {:caf_intake, in_umbrella: true},
      {:caf_store, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
