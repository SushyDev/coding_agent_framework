defmodule CafFeeds.MixProject do
  use Mix.Project

  # The feeds (`docs/design.md`, "Feeds"): a snapshot of one kind of row, then its changes. It
  # reads the tables its writers own and stamp; it writes none.
  def project do
    [
      app: :caf_feeds,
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
      {:caf_delegates, in_umbrella: true},
      {:caf_sessions, in_umbrella: true},
      {:caf_store, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
