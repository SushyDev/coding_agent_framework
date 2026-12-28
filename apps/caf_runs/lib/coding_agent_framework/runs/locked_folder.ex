defmodule CodingAgentFramework.Runs.LockedFolder do
  @moduledoc false
  # What `Runs.RunTree` and `Runs.RunFolder` share: a folder on this machine that is written only by steps
  # of `sh` which hold its `lock`. A step can outlive the caller that began it, so the next one waits.

  alias CodingAgentFramework.{Programs, Shell}

  # Its answer is the last line that starts so; what git printed comes before it.
  @mark "caf-run-tree "

  # A step that waited may find that the folder went meanwhile: its lock is then no longer there.
  @locked ~S"""
  k=$1 f=$2 w=$3 s=$4 x=$5; shift 5
  "$k" -E 75 -w "$w" "$f/lock" "$s" -c "$x" "$@"; s=$?
  [ "$s" = 75 ] && echo "caf-run-tree busy"
  exit "$s"
  """
  @common ~S"""
  f=$1 g=$2 r=$3; shift 3
  say() { printf '\ncaf-run-tree %s\n' "$1"; exit 0; }
  [ -e "$f/lock" ] || say gone
  """

  @doc "Makes `dir`, which only its user reads: a tree may hold what git does not ignore."
  @spec made(String.t()) :: :ok | {:refused, term}
  def made(dir) do
    with {:error, :eexist} <- File.mkdir(dir),
         {:ok, %{type: :directory}} <- File.lstat(dir) do
      :ok
    else
      :ok -> with {:error, why} <- File.chmod(dir, 0o700), do: {:refused, {:folder, why}}
      {:error, why} -> {:refused, {:folder, why}}
      {:ok, _not_a_folder} -> {:refused, {:bad, :folder}}
    end
  end

  @doc """
  Runs `script` under the lock of `folder`, and answers the word that it said. It has `$f`, the folder; `$g`,
  git; `$r`, rm; and `words` from `$1`. `env` is set for it. git never looks for a repository in `ceiling` or
  above it, so a worktree that lost its `.git` is no part of another.
  """
  @spec step(Programs.t(), String.t(), String.t(), [String.t()], String.t(), keyword, list) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def step(programs, folder, script, words, ceiling, opts, env \\ []) do
    wait = Keyword.get_lazy(opts, :lock_wait, fn -> div(Keyword.fetch!(opts, :timeout), 2) end)
    secs = :erlang.float_to_binary(wait / 1000, decimals: 3)

    with {:ok, p} <- Programs.take(programs, [:env, :sh, :git, :flock, :rm]) do
      env = Shell.git_env([{"GIT_CEILING_DIRECTORIES", ceiling} | env])
      locked = [p.sh, "-c", @locked, "caf-run-tree", p.flock, folder, secs, p.sh]
      args = [@common <> script, "caf-run-tree", folder, p.git, p.rm | words]
      bound = Keyword.take(opts, [:timeout])
      programs.host |> Shell.run(p.env, env ++ locked ++ args, bound) |> answer()
    end
  end

  # A step's own word ends its output. Without it the step may have done anything, or nothing.
  defp answer({:ok, %{status: status, output: out}}) do
    case Regex.run(~r/\A(.*)^#{@mark}([^\n]+)\n?\z/ms, out) do
      [_, _, "busy"] -> {:refused, :busy}
      [_, text, "failed " <> step] -> {:refused, {:git, step, String.trim(text)}}
      [_, _, word] -> {:ok, word}
      nil -> {:unknown, {:no_answer, status, out}}
    end
  end

  defp answer(other), do: other
end
