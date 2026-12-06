defmodule CafWidgets.MixProject do
  use Mix.Project

  # The widget envelope: one pure module every part that names an automated text uses.
  def project do
    [
      app: :caf_widgets,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      deps: []
    ]
  end
end
