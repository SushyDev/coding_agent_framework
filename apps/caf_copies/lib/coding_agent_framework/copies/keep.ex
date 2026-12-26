defmodule CodingAgentFramework.Copies.Keep do
  @moduledoc """
  What stays in a numbered copy when it changes worktrees (F-923). Everything that neither git
  nor the new worktree has goes, but the paths a project declares as `copy_keep`:

      copy_keep: %{
        own: ["_build", "deps", ".devenv", ".devenv/state/hex"],
        drop: [".devenv/state"],
        beside: %{"lib_beta" => ["_build", "deps"]}
      }

  `own` is for the project's own tree, and `beside` for each sibling tree. A name without `/`
  stays at any depth. A path with `/` starts at the tree's root. `drop` names what goes from
  inside a kept path of the own tree. Between `own` and `drop` the longest path wins: here
  `.devenv/state` goes and `.devenv/state/hex` in it stays.

  Only a copy named `+copy-<n>` is ever cleaned. A copy named by a worktree may hold a service's
  data. No agent's name starts with `+`, so no copy an earlier release made has such a name.

  A pure module; `CodingAgentFramework.Copies.sync/5` runs what `cleans/2` answers.
  """

  @type t :: %{
          optional(:own) => [String.t()],
          optional(:drop) => [String.t()],
          optional(:beside) => %{String.t() => [String.t()]}
        }

  @numbered ~r/\A\+copy-[1-9][0-9]{0,3}\z/
  # Letters, digits and a few signs: none that git reads as a pattern.
  @path ~r"\A[A-Za-z0-9_.@+-]+(/[A-Za-z0-9_.@+-]+)*\z"
  # A tree's name, as `Copies.beside/2` takes it.
  @tree ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,249}\z/

  @doc """
  Whether `name` is a numbered copy's.

      iex> alias CodingAgentFramework.Copies.Keep
      iex> Enum.map(["+copy-1", "+copy-12", "+copy-0", "+checkout", "fix-1"], &Keep.numbered?/1)
      [true, true, false, false, false]
  """
  @spec numbered?(String.t()) :: boolean
  def numbered?(name), do: name =~ @numbered

  @doc """
  Whether `name` is a numbered copy above `number`, the copies its project declares (`copies`). A run
  makes one when all the others are taken, and an eviction takes it before any other copy. With no
  number declared none is above it.

      iex> alias CodingAgentFramework.Copies.Keep
      iex> Enum.map(["+copy-2", "+copy-10", "fix-9"], &Keep.above?(&1, 2))
      [false, true, false]
      iex> Keep.above?("+copy-10", nil)
      false
  """
  @spec above?(String.t(), pos_integer | nil) :: boolean
  def above?(_name, nil), do: false

  def above?(name, number) do
    numbered?(name) and name |> String.trim_leading("+copy-") |> String.to_integer() > number
  end

  @doc """
  Checks a project's `copies`, the number of its numbered copies each host keeps.

      iex> alias CodingAgentFramework.Copies.Keep
      iex> Enum.map([nil, 3, 0, "3"], &Keep.check_number(&1, "app_alpha"))
      [:ok, :ok, {:bad, 0}, {:bad, "3"}]
  """
  @spec check_number(term, String.t()) :: :ok | {:bad, term}
  def check_number(nil, _own), do: :ok
  def check_number(n, _own) when is_integer(n) and n > 0, do: :ok
  def check_number(bad, _own), do: {:bad, bad}

  @doc """
  Checks a project's `copy_keep`; `own` is its own tree's name. The first fault is named.

      iex> alias CodingAgentFramework.Copies.Keep
      iex> Keep.check(%{own: ["_build", "priv/static"]}, "app_alpha")
      :ok
      iex> Keep.check(%{own: ["../deps"]}, "app_alpha")
      {:bad, {:path, "../deps"}}
      iex> Keep.check(%{own: [".devenv/state"], drop: [".devenv/state"]}, "app_alpha")
      {:bad, {:own_and_drop, ".devenv/state"}}
  """
  @spec check(term, String.t()) :: :ok | {:bad, term}
  def check(nil, _own), do: :ok

  def check(keep, own) when is_map(keep) do
    kept = Map.get(keep, :own, [])
    drop = Map.get(keep, :drop, [])
    beside = Map.get(keep, :beside, %{})

    cond do
      Map.keys(keep) -- [:own, :drop, :beside] != [] ->
        {:bad, :shape}

      not is_map(beside) ->
        {:bad, :shape}

      not Enum.all?([kept, drop | Map.values(beside)], &is_list/1) ->
        {:bad, :shape}

      not Enum.all?(
        Enum.concat([Map.keys(beside), kept, drop | Map.values(beside)]),
        &is_binary/1
      ) ->
        {:bad, :shape}

      tree = Enum.find(Map.keys(beside), &(not tree?(&1, own))) ->
        {:bad, {:tree, tree}}

      path = Enum.find(Enum.concat([kept, drop | Map.values(beside)]), &bad?/1) ->
        bad(path)

      both = Enum.find(drop, &(&1 in kept)) ->
        {:bad, {:own_and_drop, both}}

      true ->
        :ok
    end
  end

  def check(_keep, _own), do: {:bad, :shape}

  defp tree?(tree, own), do: tree =~ @tree and tree != own

  defp bad(path), do: {:bad, {:path, path}}

  defp bad?(path) do
    not (path =~ @path) or
      Enum.any?(String.split(path, "/"), &(&1 in [".", "..", ".git"]))
  end

  @doc """
  The kept and the dropped paths of `tree`; `own` is the own tree's name.

      iex> keep = %{own: ["_build"], beside: %{"lib_beta" => ["deps"]}}
      iex> for tree <- ["app", "lib_beta", "lib_gamma"] do
      ...>   CodingAgentFramework.Copies.Keep.of(keep, tree, "app")
      ...> end
      [{["_build"], []}, {["deps"], []}, {[], []}]
  """
  @spec of(t | nil, String.t(), String.t() | nil) :: {[String.t()], [String.t()]}
  def of(nil, _tree, _own), do: {[], []}
  def of(keep, own, own), do: {Map.get(keep, :own, []), Map.get(keep, :drop, [])}
  def of(keep, tree, _own), do: {keep |> Map.get(:beside, %{}) |> Map.get(tree, []), []}

  @doc """
  The arguments of each `git clean` that leaves only `kept` less `drop`, in order: one for the
  whole tree, then one for each dropped path, the shortest first, which keeps the longer kept
  paths in it.

      iex> CodingAgentFramework.Copies.Keep.cleans(["_build", ".x", ".x/s/hex"], [".x/s"])
      [["-e", "_build", "-e", ".x", "-e", ".x/s/hex"], ["-e", ".x/s/hex", "--", ".x/s"]]
  """
  @spec cleans([String.t()], [String.t()]) :: [[String.t()]]
  def cleans(kept, drop) do
    inside =
      for path <- Enum.sort_by(drop, &byte_size/1),
          do: except(Enum.filter(kept, &String.starts_with?(&1, path <> "/"))) ++ ["--", path]

    [except(kept) | inside]
  end

  defp except(paths), do: Enum.flat_map(paths, &["-e", &1])
end
