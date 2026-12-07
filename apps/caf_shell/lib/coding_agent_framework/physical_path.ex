defmodule CodingAgentFramework.PhysicalPath do
  @moduledoc """
  Resolves a path to its physical form, every symlink in it followed, as the kernel reaches it
  and as `pwd -P` prints it. It is the one resolver the framework uses (F-460): `Runs.folder/2`
  matches a run's folder with it, `ToolHome` writes a checkout's path with it, `Refusals`
  compares a settings file's two names with it, and `TestHost.vm_dir/0` makes its directory
  physical with it.
  """

  # The kernel's own limit on the symlinks one lookup follows (Linux MAXSYMLINKS).
  @hops 40

  @doc """
  Answers `path`, made absolute against the working directory, with every symlink in it
  followed. Each `..` is taken out against the physical folder reached so far, never against
  the path as written, so `link/..` is the folder that holds the link's target. A part that does
  not exist is kept as written. A `..` after a regular file answers that file's folder, where
  the kernel would answer `ENOTDIR`. A link loop, or more than 40 links on the way, answers
  `{:error, :loop}`, never a path resolved only in part.

      iex> CodingAgentFramework.PhysicalPath.resolve("/no/such/../folder")
      {:ok, "/no/folder"}
      iex> CodingAgentFramework.PhysicalPath.resolve("/")
      {:ok, "/"}
  """
  @spec resolve(String.t()) :: {:ok, String.t()} | {:error, :loop}
  def resolve(path) when is_binary(path) do
    ["/" | parts] = Path.split(Path.absname(path))
    walk(parts, "/", @hops)
  end

  defp walk([], at, _hops), do: {:ok, at}
  defp walk(["." | rest], at, hops), do: walk(rest, at, hops)
  # `at` holds no symlink, so its parent is the physical one.
  defp walk([".." | rest], at, hops), do: walk(rest, Path.dirname(at), hops)

  defp walk([part | rest], at, hops) do
    next = Path.join(at, part)

    case :file.read_link(next) do
      {:ok, _target} when hops == 0 ->
        {:error, :loop}

      # A target is read against the folder that holds the link, as the kernel reads it, its
      # own `..` included.
      {:ok, target} ->
        case Path.split(to_string(target)) do
          ["/" | parts] -> walk(parts ++ rest, "/", hops - 1)
          parts -> walk(parts ++ rest, at, hops - 1)
        end

      {:error, _not_a_link} ->
        walk(rest, next, hops)
    end
  end
end
