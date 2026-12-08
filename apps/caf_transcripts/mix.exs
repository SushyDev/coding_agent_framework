defmodule CafTranscripts.MixProject do
  use Mix.Project

  def project do
    [
      app: :caf_transcripts,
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
      {:caf_shell, in_umbrella: true},
      {:caf_store, in_umbrella: true},
      {:caf_turn_costs, in_umbrella: true},
      {:caf_widgets, in_umbrella: true},
      {:caf_app_widgets, in_umbrella: true, only: :test},
      {:caf_test, in_umbrella: true, only: :test},
      {:stream_data, "~> 1.4", only: :test}
    ]
  end
end
