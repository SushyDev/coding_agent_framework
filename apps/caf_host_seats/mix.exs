defmodule CafHostSeats.MixProject do
  use Mix.Project

  def project do
    [
      app: :caf_host_seats,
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
      {:caf_host_git, in_umbrella: true},
      {:caf_link, in_umbrella: true},
      {:caf_sessions, in_umbrella: true},
      {:caf_shell, in_umbrella: true, only: :test},
      {:caf_store, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test},
      {:caf_watch, in_umbrella: true}
    ]
  end
end
