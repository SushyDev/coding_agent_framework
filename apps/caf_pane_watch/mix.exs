defmodule CafPaneWatch.MixProject do
  use Mix.Project

  def project do
    [
      app: :caf_pane_watch,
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
      {:caf_screen, in_umbrella: true},
      {:caf_tmux, in_umbrella: true},
      {:caf_transcripts, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
