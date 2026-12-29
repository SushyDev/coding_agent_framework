defmodule CafDelegates.MixProject do
  use Mix.Project

  def project do
    [
      app: :caf_delegates,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:caf_accounts, in_umbrella: true},
      {:caf_acts, in_umbrella: true},
      {:caf_mailbox, in_umbrella: true},
      {:caf_host_seats, in_umbrella: true},
      {:caf_cli, in_umbrella: true},
      {:caf_sessions, in_umbrella: true},
      {:caf_stream, in_umbrella: true},
      {:caf_transcripts, in_umbrella: true},
      {:caf_usage, in_umbrella: true},
      {:caf_scheduler, in_umbrella: true},
      {:caf_registry, in_umbrella: true},
      {:caf_store, in_umbrella: true},
      {:caf_inlet, in_umbrella: true},
      {:caf_intake, in_umbrella: true},
      {:caf_grants, in_umbrella: true, only: :test},
      {:caf_host_git, in_umbrella: true, only: :test},
      {:caf_link, in_umbrella: true},
      {:caf_holder, in_umbrella: true, only: :test},
      {:caf_logins, in_umbrella: true, only: :test},
      {:caf_mover, in_umbrella: true, only: :test},
      {:caf_shell, in_umbrella: true, only: :test},
      {:caf_tmux, in_umbrella: true, only: :test},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
