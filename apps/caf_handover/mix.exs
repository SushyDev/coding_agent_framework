defmodule CafHandover.MixProject do
  use Mix.Project

  # The handover queue (F-788): the check of what the app declares, the order it sets, the read
  # of an agent's facts, and the queue's process with its own table. The facts come in as the
  # `Registry` row's plain map, from a function the app's surface gives it.
  def project do
    [
      app: :caf_handover,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:caf_store, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
