defmodule CafBackgrounds.MixProject do
  use Mix.Project

  # Who started each background command, and what still runs (F-888).
  def project do
    [
      app: :caf_backgrounds,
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
      {:caf_holder, in_umbrella: true},
      {:caf_intake, in_umbrella: true},
      {:caf_sessions, in_umbrella: true},
      {:caf_shell, in_umbrella: true},
      {:caf_store, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
