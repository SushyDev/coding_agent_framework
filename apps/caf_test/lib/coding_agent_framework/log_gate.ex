defmodule CodingAgentFramework.LogGate do
  @moduledoc """
  Finds the test files that name `ExUnit.CaptureLog`, by file and line (F-1047). A test captures
  the log with `CodingAgentFramework.TestLog`: ExUnit's one handler is removed for every test once
  one line takes over 5 s to format, and the captures after it are empty (F-1042 `new-2`).
  `mix caf.deps` gathers the files and prints what this returns.

  An import, an alias and a call all name the module, and each is found. `@tag capture_log: true`
  names no module and passes: it prints a test's log only when the test fails.
  """

  @type problem :: {:exunit_log, Path.t(), line :: pos_integer()}

  @doc """
  The problems in one app's test files, each `{path, quoted}`, in the order of the files.

      iex> file = &{&1, Code.string_to_quoted!(&2)}
      iex> CodingAgentFramework.LogGate.check([file.("a_test.exs", "import ExUnit.CaptureLog")])
      [{:exunit_log, "a_test.exs", 1}]
      iex> CodingAgentFramework.LogGate.check([file.("a_test.exs", "import CodingAgentFramework.TestLog")])
      []
  """
  @spec check([{Path.t(), Macro.t()}]) :: [problem()]
  def check(files) do
    for {path, quoted} <- files,
        {:__aliases__, meta, [:ExUnit, :CaptureLog]} <- Macro.prewalker(quoted) do
      {:exunit_log, path, meta[:line]}
    end
  end
end
