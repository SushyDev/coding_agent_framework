defmodule CodingAgentFramework.RepoActs.Spec do
  @moduledoc """
  Checks one repo of the config's `repo_acts` (F-492), and fills an act's argv from a call's
  args. Pure.

  A repo is `%{path, remote_branch, timeout, wait, hold, projects, acts}`, and optionally
  `delegates: true`:

  - `path`: the checkout, absolute; `remote_branch`: the branch of `origin` each act starts
    from, checked out detached;
  - `timeout`: the bound of each command (the fetch, the checkout, each act), in ms; `wait`:
    how long a call may wait for its turn, in ms; `hold`: how long a next number stays
    reserved, in ms;
  - `projects`: the projects whose main sessions reach the repo; `delegates: true` lets their
    delegates reach it too;
  - `acts`: name to `%{argv, args}`, and optionally `lands: folder` (a land: each new file it
    writes in that folder, relative to the checkout, must hold a number its caller was handed,
    and its land ends that reservation; a path arg may name a file or the folder itself; a
    file already at origin is an edit; `CodingAgentFramework.RepoActs`). `argv` is a list of
    words: its first is the program, absolute or relative to the checkout; every other is a
    string, or a hole `{:arg, name}` that names one of `args`. `args` is name to a type:
    `:string` (one that begins with `-` is refused `:option`), `{:path, roots}` (an absolute
    path strictly under one of the absolute `roots`), `{:list, :string}` or `{:list, {:path,
    roots}}`. A list fills as many words as it holds. Every declared arg is used and every
    call gives each one. The argv is never a shell line: each word reaches the program as it
    is.
  - Two repos never share a path.

      iex> alias CodingAgentFramework.RepoActs.Spec
      iex> act = %{argv: ["bin/kb", "land", {:arg, "files"}], args: %{"files" => {:list, {:path, ["/srv/tmp"]}}}}
      iex> Spec.fill(act, %{"files" => ["/srv/tmp/P-3.md"]})
      {:ok, ["land", "/srv/tmp/P-3.md"]}
      iex> Spec.fill(act, %{"files" => ["/etc/passwd"]})
      {:refused, {:bad_arg, "files", {:outside_roots, "/etc/passwd"}}}
  """

  alias CodingAgentFramework.PhysicalPath

  @keys ~w(path remote_branch timeout wait hold projects acts)a
  @optional ~w(delegates)a
  # The op that reads a next number: no act of the config may take its name.
  @next "next_number"

  @type repo :: map
  @type act :: %{argv: [String.t() | {:arg, String.t()}], args: map}

  @doc "The op name `next_number/4` answers to, which no act may take."
  @spec next_op() :: String.t()
  def next_op, do: @next

  @doc """
  Checks the config's `repo_acts`, name to repo: `:ok`, or `{:refused, {name, why}}` for the
  first repo out of shape.

      iex> CodingAgentFramework.RepoActs.Spec.check(%{"kb" => %{path: "kb"}})
      {:refused, {"kb", {:missing, [:remote_branch, :timeout, :wait, :hold, :projects, :acts]}}}
  """
  @spec check(term) :: :ok | {:refused, term}
  def check(repos) when is_map(repos) do
    Enum.find_value(repos, nil, fn {name, repo} ->
      case repo(name, repo) do
        :ok -> nil
        why -> {:refused, {name, why}}
      end
    end) || same_path(repos)
  end

  def check(other), do: {:refused, {:not_a_map, other}}

  # Two repos on one checkout would run their turns at once on it.
  defp same_path(repos) do
    repos
    |> Enum.group_by(fn {_name, repo} -> Path.expand(repo.path) end, &elem(&1, 0))
    |> Enum.find_value(:ok, fn
      {_path, [_]} -> nil
      {_path, names} -> {:refused, {Enum.min(names), {:same_path, Enum.sort(names)}}}
    end)
  end

  @doc """
  Whether `folder` names a folder inside the checkout in its one spelling: relative, with no
  `..`, `.`, empty part, trailing `/` or NUL. Reservations are keyed by the folder as written,
  so `facts/` beside `facts` would hand out a number twice (F-600).

      iex> CodingAgentFramework.RepoActs.Spec.folder?("facts/2026")
      true
      iex> CodingAgentFramework.RepoActs.Spec.folder?("../etc")
      false
      iex> CodingAgentFramework.RepoActs.Spec.folder?("facts/")
      false
  """
  @spec folder?(term) :: boolean
  def folder?(folder) when is_binary(folder) and folder != "" do
    parts = String.split(folder, "/")

    Path.type(folder) == :relative and not String.contains?(folder, <<0>>) and
      Enum.all?(parts, &(&1 not in ["", ".", ".."]))
  end

  def folder?(_folder), do: false

  defp repo(name, _repo) when not is_binary(name) or name == "", do: :name

  defp repo(_name, repo) when is_map(repo) do
    missing = Enum.reject(@keys, &Map.has_key?(repo, &1))
    extra = Map.keys(repo) -- (@keys ++ @optional)

    cond do
      missing != [] -> {:missing, missing}
      extra != [] -> {:unknown, extra}
      not absolute?(repo.path) -> :path
      not word?(repo.remote_branch) -> :remote_branch
      not Enum.all?([repo.timeout, repo.wait, repo.hold], &(is_integer(&1) and &1 > 0)) -> :ms
      not (is_list(repo.projects) and Enum.all?(repo.projects, &word?/1)) -> :projects
      Map.get(repo, :delegates, false) not in [true, false] -> :delegates
      not (is_map(repo.acts) and map_size(repo.acts) > 0) -> :acts
      true -> Enum.find_value(repo.acts, :ok, fn {n, a} -> if(why = act(n, a), do: {n, why}) end)
    end
  end

  defp repo(_name, _repo), do: :not_a_map

  # Nil when the act is in shape, else why not.
  defp act(name, _act) when not is_binary(name) or name == @next, do: :name

  defp act(_name, %{argv: [program | words], args: args} = act)
       when is_binary(program) and program != "" and is_map(args) do
    holes = for {:arg, n} <- words, do: n

    cond do
      Map.keys(act) -- [:argv, :args, :lands] != [] -> :unknown_key
      not (Map.get(act, :lands) == nil or folder?(act.lands)) -> :lands
      not Enum.all?(words, &(is_binary(&1) or match?({:arg, n} when is_binary(n), &1))) -> :argv
      (bad = Enum.find(args, fn {n, t} -> not (is_binary(n) and type?(t)) end)) != nil -> bad
      (unknown = holes -- Map.keys(args)) != [] -> {:undeclared, unknown}
      (unused = Map.keys(args) -- holes) != [] -> {:unused, unused}
      true -> nil
    end
  end

  defp act(_name, _act), do: :argv

  defp type?(:string), do: true

  defp type?({:path, roots}),
    do: is_list(roots) and roots != [] and Enum.all?(roots, &absolute?/1)

  defp type?({:list, :string}), do: true
  defp type?({:list, {:path, _} = t}), do: type?(t)
  defp type?(_), do: false

  @doc """
  The argv's words after the program, each hole filled from `args`. Refused
  `{:bad_arg, name, why}` for an arg out of its type (a path outside its roots, a word with a
  NUL byte, which no argv can hold), `{:missing_args, names}` and `{:unknown_args, names}`.
  A path fills as its physical form, every symlink and `..` resolved, so the path checked is
  the path the program gets.
  """
  @spec fill(act, map) :: {:ok, [String.t()]} | {:refused, term}
  def fill(%{argv: [_program | words], args: types}, args) when is_map(args) do
    missing = Map.keys(types) -- Map.keys(args)
    unknown = Map.keys(args) -- Map.keys(types)

    cond do
      missing != [] ->
        {:refused, {:missing_args, Enum.sort(missing)}}

      unknown != [] ->
        {:refused, {:unknown_args, Enum.sort(unknown)}}

      true ->
        with {:ok, values} <- values(types, args) do
          {:ok, Enum.flat_map(words, &word(&1, values))}
        end
    end
  end

  def fill(_act, _args), do: {:refused, :args}

  defp values(types, args) do
    Enum.reduce_while(types, {:ok, %{}}, fn {name, type}, {:ok, acc} ->
      case value(type, args[name]) do
        {:ok, v} -> {:cont, {:ok, Map.put(acc, name, v)}}
        {:refused, why} -> {:halt, {:refused, {:bad_arg, name, why}}}
      end
    end)
  end

  defp word({:arg, name}, values), do: List.wrap(values[name])
  defp word(word, _values), do: [word]

  # A word that begins with `-` is an option to most programs, whatever the act meant by it.
  defp value(:string, v) when is_binary(v) do
    cond do
      String.contains?(v, <<0>>) -> {:refused, :nul}
      String.starts_with?(v, "-") -> {:refused, :option}
      true -> {:ok, v}
    end
  end

  defp value({:path, roots}, v) when is_binary(v) do
    with {:ok, _} <- value(:string, v),
         true <- absolute?(v) || {:refused, {:not_absolute, v}},
         {:ok, path} <- resolve(v),
         true <- Enum.any?(roots, &under?(path, &1)) || {:refused, {:outside_roots, v}} do
      {:ok, path}
    end
  end

  defp value({:list, type}, vs) when is_list(vs) do
    Enum.reduce_while(Enum.reverse(vs), {:ok, []}, fn v, {:ok, acc} ->
      case value(type, v) do
        {:ok, w} -> {:cont, {:ok, [w | acc]}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp value(type, v), do: {:refused, {:not, type_name(type), v}}

  defp type_name({:list, _}), do: :list
  defp type_name(_), do: :string

  defp under?(path, root) do
    case resolve(root) do
      {:ok, root} ->
        String.starts_with?(path, String.trim_trailing(root, "/") <> "/")

      _ ->
        false
    end
  end

  defp resolve(path) do
    case PhysicalPath.resolve(path) do
      {:ok, p} -> {:ok, p}
      {:error, why} -> {:refused, {why, path}}
    end
  end

  defp absolute?(p), do: is_binary(p) and Path.type(p) == :absolute
  defp word?(w), do: is_binary(w) and w != "" and not String.contains?(w, <<0>>)
end
