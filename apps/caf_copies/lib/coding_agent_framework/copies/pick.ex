defmodule CodingAgentFramework.Copies.Pick do
  @moduledoc """
  Orders a project's free numbered copies on a host for a run (F-923): the copies that hold the
  run's worktree first, then those whose commit differs from the worktree's in the fewest files,
  then the ones nothing is known of. The order is a hint: any free copy is right, and a near one
  has less to sync and to build.

  No host is asked. The distance is one local `git diff-tree` per copy, within one bound for all
  of them. A commit the local git does not have, and a git that fails or is late, leave a copy
  last.
  """

  alias CodingAgentFramework.{Programs, Shell}

  @doc """
  The names of `copies` (`Copies.numbered/3`'s), the best first, for a run from `worktree`.
  `programs` are the workstation's. `:timeout` (ms) bounds all of it.

      iex> alias CodingAgentFramework.Copies.Pick
      iex> copies = [%{name: "+copy-1", worktree: nil, commit: nil},
      ...>           %{name: "+copy-2", worktree: "/w", commit: nil}]
      iex> Pick.order(copies, "/w", CodingAgentFramework.TestHost.programs(), timeout: 1_000)
      ["+copy-2", "+copy-1"]
  """
  @spec order([map], String.t(), Programs.t(), keyword) :: [String.t()]
  def order(copies, worktree, programs, opts) do
    deadline = now() + Keyword.fetch!(opts, :timeout)

    copies
    |> Enum.sort_by(&rank(&1, worktree, programs, deadline))
    |> Enum.map(& &1.name)
  end

  # Numbers sort before atoms, so a copy with no distance is last.
  defp rank(%{worktree: worktree}, worktree, _programs, _deadline), do: -1
  defp rank(%{commit: nil}, _worktree, _programs, _deadline), do: :unknown

  defp rank(%{commit: commit}, worktree, programs, deadline) do
    args = [
      "-C",
      worktree,
      "diff-tree",
      "-r",
      "--name-only",
      "--no-renames",
      commit,
      "HEAD",
      "--"
    ]

    left = deadline - now()

    with true <- left > 0,
         {:ok, %{git: git, env: env}} <- Programs.take(programs, [:git, :env]),
         words = Shell.git_env() ++ [git | args],
         {:ok, %{status: 0, output: out}} <-
           Shell.run(programs.host, env, words, timeout: left) do
      out |> String.split("\n", trim: true) |> length()
    else
      _late_or_failed -> :unknown
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
