defmodule CafMcp.MixProject do
  use Mix.Project

  def project do
    [
      app: :caf_mcp,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp deps do
    [
      {:caf_acts, in_umbrella: true},
      {:caf_grants, in_umbrella: true},
      {:caf_screen, in_umbrella: true},
      {:caf_shell, in_umbrella: true},
      {:caf_store, in_umbrella: true},
      {:caf_tmux, in_umbrella: true},
      {:plug, "~> 1.20"},
      {:caf_accounts, in_umbrella: true, only: :test},
      {:caf_copies, in_umbrella: true, only: :test},
      {:caf_delegates, in_umbrella: true, only: :test},
      {:caf_logins, in_umbrella: true, only: :test},
      {:caf_mailbox, in_umbrella: true, only: :test},
      {:caf_sessions, in_umbrella: true, only: :test},
      {:caf_stream, in_umbrella: true, only: :test},
      {:caf_tracker, in_umbrella: true, only: :test},
      {:caf_transcripts, in_umbrella: true, only: :test},
      {:caf_turn_costs, in_umbrella: true, only: :test},
      {:caf_usage, in_umbrella: true, only: :test},
      {:caf_services, in_umbrella: true, only: :test},
      {:caf_test, in_umbrella: true, only: :test},
      {:bandit, "~> 1.14", only: :test},
      {:stream_data, "~> 1.4", only: :test}
    ]
  end
end
