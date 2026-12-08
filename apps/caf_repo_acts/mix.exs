defmodule CafRepoActs.MixProject do
  use Mix.Project

  # Repo acts (F-492; `docs/design.md`, "Records"; `model/tla/RepoActs.tla`): the acts an app
  # declares on a git-backed records repo, run one at a time from a fetched checkout, and the
  # next free number of a folder, reserved until a land or a deadline.
  def project do
    [
      app: :caf_repo_acts,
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
      {:caf_acts, in_umbrella: true},
      {:caf_shell, in_umbrella: true},
      {:caf_store, in_umbrella: true},
      {:caf_test, in_umbrella: true, only: :test}
    ]
  end
end
