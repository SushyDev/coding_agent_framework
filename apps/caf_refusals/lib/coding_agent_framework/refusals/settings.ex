defmodule CodingAgentFramework.Refusals.Settings do
  @moduledoc """
  The file an allowed rule goes into, and the checkout around it (F-385): an agent's working
  directory's `.claude/settings.local.json`, which Claude Code 2.1.322 watches (F-382). Only
  `CodingAgentFramework.Refusals`, the rules' one writer, calls the writes here.

  A write reads the file, adds or takes out one rule in `permissions.allow` and keeps every
  other key and rule as it was, then writes a temporary file beside it and renames it over the
  file, so a reader never sees half of it. Before the first write the path goes into the
  checkout's `info/exclude` (shared by its worktrees), so no `git add -A` commits it (F-382's
  new-4); a path git already tracks is refused.

      iex> alias CodingAgentFramework.Refusals.Settings
      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> path = Settings.path(dir)
      iex> File.mkdir_p!(Path.dirname(path))
      iex> File.write!(path, ~s|{"model":"opus","permissions":{"allow":["Read(//x)"]}}|)
      iex> Settings.add(path, "Bash(mix test)")
      :ok
      iex> JSON.decode!(File.read!(path))
      %{"model" => "opus", "permissions" => %{"allow" => ["Read(//x)", "Bash(mix test)"]}}
      iex> Settings.drop(path, "Bash(mix test)")
      :ok
      iex> JSON.decode!(File.read!(path))["permissions"]
      %{"allow" => ["Read(//x)"]}
  """

  @file_name "settings.local.json"

  @doc "The local settings file of working directory `cwd`."
  @spec path(String.t()) :: String.t()
  def path(cwd), do: Path.join([cwd, ".claude", @file_name])

  @doc """
  The settings file at `path` as a map: `%{}` when there is none; `{:refused, :bad_settings}`
  when it is not a JSON object, or its `permissions` or `permissions.allow` is not of the shape
  Claude Code reads, so no write would keep it as it was.
  """
  @spec read(String.t()) :: {:ok, map} | {:refused, :bad_settings}
  def read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{} = map} <- JSON.decode(text),
         true <- shaped?(map) do
      {:ok, map}
    else
      {:error, :enoent} -> {:ok, %{}}
      _ -> {:refused, :bad_settings}
    end
  end

  defp shaped?(map) do
    case map["permissions"] do
      nil -> true
      %{"allow" => allow} -> is_list(allow)
      %{} -> true
      _ -> false
    end
  end

  @doc "Adds `rule` to the file's `permissions.allow` when it is not there. `:ok` or unknown."
  @spec add(String.t(), String.t()) :: :ok | {:refused, :bad_settings} | {:unknown, term}
  def add(path, rule) do
    with {:ok, map} <- read(path) do
      allow = get_in(map, ["permissions", "allow"]) || []
      allow = if rule in allow, do: allow, else: allow ++ [rule]

      write(
        path,
        Map.update(map, "permissions", %{"allow" => allow}, &Map.put(&1, "allow", allow))
      )
    end
  end

  @doc """
  Takes every `rule` out of the file's `permissions.allow`. A file or directory that is gone
  (the worktree removed) holds no rule, so that is `:ok` with nothing written.
  """
  @spec drop(String.t(), String.t()) :: :ok | {:refused, :bad_settings} | {:unknown, term}
  def drop(path, rule) do
    case {File.exists?(path), read(path)} do
      {false, _} ->
        :ok

      {true, {:ok, map}} ->
        allow = get_in(map, ["permissions", "allow"]) || []

        if rule in allow,
          do:
            write(path, put_in(map, ["permissions", "allow"], Enum.reject(allow, &(&1 == rule)))),
          else: :ok

      {true, refused} ->
        refused
    end
  end

  defp write(path, map) do
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, JSON.encode!(map)),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        File.rm(tmp)
        {:unknown, {:write, reason}}
    end
  end

  @doc """
  The checkout of `cwd` as the write needs it: `{:ok, %{exclude: path, pattern: line}}`, the
  `info/exclude` of its common git directory and the line that names the file from its root.
  Refused `{:not_git, cwd, why}` when `git -C cwd rev-parse` fails: `cwd` is the folder it ran
  in and `why` is git's own message, or why git did not run. A folder outside any checkout and
  a folder that is gone are both refused this way, and `why` tells them apart. Refused
  `:tracked` when git tracks the file already, so the rule would be committed with it.

      iex> alias CodingAgentFramework.Refusals.Settings
      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> {:refused, {:not_git, ^dir, why}} = Settings.git(dir)
      iex> why =~ "not a git repository"
      true
  """
  @spec git(String.t()) ::
          {:ok, map} | {:refused, {:not_git, String.t(), String.t()} | :tracked}
  def git(cwd) do
    with {:ok, [common | prefix]} <- git(cwd, ~w(rev-parse --git-common-dir --show-prefix)),
         {:untracked, {:refused, _}} <-
           {:untracked, git(cwd, ["ls-files", "--error-unmatch", "--", rel()])} do
      exclude = Path.join([Path.expand(common, cwd), "info", "exclude"])
      {:ok, %{exclude: exclude, pattern: "/" <> Enum.join(prefix) <> rel()}}
    else
      {:untracked, {:ok, _}} -> {:refused, :tracked}
      {:refused, why} -> {:refused, {:not_git, cwd, why}}
    end
  end

  defp rel, do: ".claude/" <> @file_name

  defp git(cwd, args) do
    case System.cmd("git", ["-C", cwd | args], stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.split(out, "\n", trim: true)}
      {out, _} -> {:refused, String.trim(out)}
    end
  rescue
    e in ErlangError -> {:refused, "git did not run: #{inspect(e.original)}"}
  end

  @doc "Adds `pattern` as a line of the `exclude` file when no line is it already."
  @spec exclude(map) :: :ok | {:unknown, term}
  def exclude(%{exclude: path, pattern: pattern}) do
    text =
      case File.read(path) do
        {:ok, text} -> text
        {:error, _} -> ""
      end

    cond do
      pattern in String.split(text, "\n") ->
        :ok

      true ->
        sep = if text == "" or String.ends_with?(text, "\n"), do: "", else: "\n"

        with :ok <- File.mkdir_p(Path.dirname(path)),
             :ok <- File.write(path, text <> sep <> pattern <> "\n") do
          :ok
        else
          {:error, reason} -> {:unknown, {:exclude, reason}}
        end
    end
  end
end
