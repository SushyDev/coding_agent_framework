defmodule CafWaits.MixProject do
  use Mix.Project

  # What agents wait for, held by the framework (F-888).
  def project do
    [
      app: :caf_waits,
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
      {:caf_store, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
