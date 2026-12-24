defmodule CafRecords.MixProject do
  use Mix.Project

  # Records (F-430; `docs/design.md`, "Records"; `model/tla/Records.tla`): features, knowledge
  # articles, proofs and releases, their keys, typed links and a feature's status, kept by one
  # writer, and the `records` verb the library ships as an extension.
  def project do
    [
      app: :caf_records,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      deps: deps()
    ]
  end

  # A plan's steps are kept as their digest.
  def application, do: [extra_applications: [:crypto]]

  defp deps do
    [
      {:caf_delegates, in_umbrella: true},
      {:caf_grants, in_umbrella: true},
      {:caf_intake, in_umbrella: true},
      {:caf_mailbox, in_umbrella: true},
      {:caf_repo_acts, in_umbrella: true},
      {:caf_sessions, in_umbrella: true},
      {:caf_store, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test},
      {:stream_data, "~> 1.4", only: :test}
    ]
  end
end
