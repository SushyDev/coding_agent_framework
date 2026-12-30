defmodule CodingAgentFramework.TryRelease do
  @moduledoc """
  Lets the CLI tier run a Claude Code release that has no `Screen.Reading` yet (`bin/try-claude`).

  `Screen` finds a release's reading by its module's name, and answers `:no_reading` for a release
  with no such module. A trial makes that module in its own test VM, and it answers the reading of
  the newest older release. Nothing of it is compiled into the library, so a tree outside such a
  VM reads an unknown release as before: not at all.
  """

  alias CodingAgentFramework.Screen
  alias CodingAgentFramework.Screen.Reading

  @doc """
  Makes `release` readable in this VM. Answers `:own` when it has a reading, or `{:older, from}`
  with the release whose reading it now takes. Raises when no reading is older.
  """
  def read!(release) do
    case Screen.reading(release) do
      {:ok, _reading} ->
        :own

      :no_reading ->
        from = newest_older(readings(), release) || raise "no reading is older than #{release}"
        older = module(from)
        body = quote do: def(reading, do: unquote(older).reading())
        Module.create(module(release), body, Macro.Env.location(__ENV__))
        {:older, from}
    end
  end

  @doc """
  The newest of `releases` that is older than `release`, or nil.

      iex> CodingAgentFramework.TryRelease.newest_older(["2.1.99", "2.1.100", "2.2.0"], "2.1.101")
      "2.1.100"
  """
  def newest_older(releases, release) do
    releases
    |> Enum.filter(&(Version.compare(&1, release) == :lt))
    |> Enum.max(Version, fn -> nil end)
  end

  @doc "The releases that have a reading in `caf_screen`."
  def readings do
    for module <- Application.spec(:caf_screen, :modules),
        ["V" <> version] <- [Module.split(module) -- Module.split(Reading)],
        do: String.replace(version, "_", ".")
  end

  defp module(release), do: Module.concat(Reading, "V" <> String.replace(release, ".", "_"))
end
