defmodule Mix.Tasks.Caf.Test do
  @shortdoc "Runs the umbrella's apps' tests side by side"

  @moduledoc """
  Runs each app's tests, compiled once by the root's alias, in a VM of its own, at most
  `CAF_TEST_APPS` at a time, the longest first, within `CAF_TEST_TIMEOUT` seconds (F-916,
  `CodingAgentFramework.SideBySide`). The root's `test` alias runs it for a whole suite when
  `CAF_TEST_APPS` is set:

      CAF_TEST_APPS=4 CAF_TEST_TIMEOUT=3000 mix test --warnings-as-errors

  Its words are those of the alias: `--force` goes to the alias's one compile,
  `--warnings-as-errors` to the compile and to every app's tests, and each `--formatter <Module>` to
  every app's tests.
  `CAF_TEST_FORMATTER_FILE` names a file each VM loads first, and `CAF_TEST_TIMES` a file of
  `app seconds` lines that orders the apps. Any other word is refused by name.

  On Linux each VM keeps its tests' files in memory, when that has room
  (`CodingAgentFramework.TestFiles`). `CAF_TEST_FILES=disk` keeps them on the disk. It holds for
  every `mix test`, with `CAF_TEST_APPS` or without.

  At TERM it cuts the running apps as at its bound: TERM to each VM's group, then KILL.
  """

  use Mix.Task

  alias CodingAgentFramework.SideBySide

  @impl Mix.Task
  def run(args) do
    if !Mix.Project.umbrella?(), do: Mix.raise("caf.test runs from the umbrella root")

    case SideBySide.options(args, System.get_env()) do
      {:ok, opts} ->
        SideBySide.Signal.forward(self())

        case SideBySide.run(Map.put(opts, :started_ms, SideBySide.vm_started_ms()), File.cwd!()) do
          0 -> :ok
          exit -> exit({:shutdown, exit})
        end

      {:refused, reason} ->
        Mix.raise("caf.test: refused: #{inspect(reason)}")
    end
  end
end
