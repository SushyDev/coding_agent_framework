defmodule CodingAgentFramework.MCP.HostWaits do
  @moduledoc """
  What an agent or a person reads of a start on another host that waits (F-891): why, and what ends the wait.
  `start_delegate` has it at once for a host that is closed to new work, and `look` for as long as the start
  waits. The reasons are those of `CodingAgentFramework.HostSeats.Moves`, as terms or as its row stores them.
  """

  @doc ~S"""
  The words for one reason.

      iex> alias CodingAgentFramework.MCP.HostWaits
      iex> HostWaits.text({:held, "power off"})
      "A person holds this host: power off. The start is stored, and begins once they release it."
      iex> HostWaits.text(["quiet", 1_796_000_000_000])
      "This host has quiet hours until 2026-11-30T00:53:20Z. The start is stored, and begins after them."
      iex> HostWaits.text({:quiet, nil})
      "This host has quiet hours with no end set. The start is stored, and begins after them."
      iex> HostWaits.text(["host", "refused", ["old_git", "mac", "git version 2.39.5"]])
      "The git of this host is too old for a node (git version 2.39.5). The start begins once it is newer."
      iex> HostWaits.text(["commit", nil])
      "The node of this host is not heard now. The start begins once it is."
      iex> HostWaits.text({:runs_with, "3-aa", "3-bb"})
      "The node of this host runs with 3-aa, and this instance with 3-bb. The start begins once the two are the same."
      iex> HostWaits.text(["fetch", "unknown", "timeout"])
      "The step fetch did not succeed: \"timeout\". It is tried again by itself."
  """
  @spec text(term) :: String.t()
  def text(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.map(&plain/1) |> text()

  def text(["held", why]),
    do:
      "A person holds this host: #{said(why)}. The start is stored, and begins once they release it."

  def text(["quiet", until]),
    do: "This host has quiet hours #{until(until)}. The start is stored, and begins after them."

  def text(["open", _kind, _why]),
    do:
      "Whether this host takes new work now could not be read. The start is stored, and that is asked again."

  def text(["unknown", why]), do: text(["open", "unknown", why])

  def text(["host", "refused", ["old_git", _host, version]]),
    do:
      "The git of this host is too old for a node (#{version}). The start begins once it is newer."

  def text(["commit", nil]),
    do: "The node of this host is not heard now. The start begins once it is."

  def text(["commit", commit]),
    do:
      "The node of this host runs another build (#{commit}). The start begins once it runs the instance's."

  def text(["runs_with", node, own]),
    do:
      "The node of this host runs with #{node}, and this instance with #{own}. The start begins once the two are the same."

  def text(["cap", cap, agents]),
    do:
      "All #{cap} seats of this host are taken, by #{Enum.join(agents, ", ")}. The start begins once one is free."

  def text(["no_project", project]),
    do: "The instance's config has no project #{project} now. The start waits until it has."

  def text([step, _kind, why]) when is_binary(step),
    do: "The step #{step} did not succeed: #{JSON.encode!(why)}. It is tried again by itself."

  def text(other), do: "It waits for #{JSON.encode!(other)}."

  defp plain(nil), do: nil
  defp plain(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp plain(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> Enum.map(&plain/1)
  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(other), do: other

  defp said(why) when is_binary(why), do: why
  defp said(why), do: JSON.encode!(why)

  defp until(nil), do: "with no end set"

  defp until(ms),
    do:
      "until " <>
        (ms
         |> DateTime.from_unix!(:millisecond)
         |> DateTime.truncate(:second)
         |> DateTime.to_iso8601())
end
