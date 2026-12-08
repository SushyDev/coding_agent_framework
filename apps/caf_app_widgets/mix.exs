defmodule CafAppWidgets.MixProject do
  use Mix.Project

  # The app's own widgets for events outside a transcript: one table, a pure module.
  def project do
    [
      app: :caf_app_widgets,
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
      {:caf_widgets, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
