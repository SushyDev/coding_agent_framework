defmodule CafRefusals.MixProject do
  use Mix.Project

  # Each tool call Claude Code's permission check refused, one row the operator sees (F-381),
  # read from the transcripts' folds and told apart from the framework's own deny.
  def project do
    [
      app: :caf_refusals,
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
      {:caf_acts, in_umbrella: true},
      {:caf_grants, in_umbrella: true},
      {:caf_intake, in_umbrella: true},
      {:caf_sessions, in_umbrella: true},
      {:caf_shell, in_umbrella: true},
      {:caf_store, in_umbrella: true},
      {:caf_transcripts, in_umbrella: true},
      {:caf_mailbox, in_umbrella: true, only: :test},
      {:caf_test, in_umbrella: true, only: :test},
      {:plug, "~> 1.20", only: :test},
      {:bandit, "~> 1.14", only: :test},
      {:stream_data, "~> 1.4", only: :test}
    ]
  end
end
