defmodule CafHomeMove.MixProject do
  use Mix.Project

  # The move of a workstation's framework data to the caf user (F-470): `mix caf.move`, which the
  # operator runs as root, once. It starts no process.
  def project do
    [
      app: :caf_home_move,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:crypto, :logger]]

  defp deps do
    [
      {:caf_store, in_umbrella: true},
      {:caf_holder, in_umbrella: true},
      {:caf_sessions, in_umbrella: true},
      {:caf_mains, in_umbrella: true},
      {:caf_delegates, in_umbrella: true},
      {:caf_transcripts, in_umbrella: true},
      {:caf_mailbox, in_umbrella: true},
      {:caf_stream, in_umbrella: true},
      {:exqlite, "~> 0.43.0"},
      {:caf_accounts, in_umbrella: true, only: :test},
      {:caf_copies, in_umbrella: true, only: :test},
      {:caf_handover, in_umbrella: true, only: :test},
      {:caf_job_queue, in_umbrella: true, only: :test},
      {:caf_jobs, in_umbrella: true, only: :test},
      {:caf_runs, in_umbrella: true, only: :test},
      {:caf_services, in_umbrella: true, only: :test},
      {:caf_settings, in_umbrella: true, only: :test},
      {:stream_data, "~> 1.4", only: :test},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
