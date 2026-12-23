defmodule CafHandover.MixProject do
  use Mix.Project

  # The handover queue (F-788). Its pure parts come first: the check of what the app declares,
  # the order it sets, and the read of an agent's facts. They use no other app: the facts come
  # in as the `Registry` row's plain map.
  def project do
    [
      app: :caf_handover,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      deps: []
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
