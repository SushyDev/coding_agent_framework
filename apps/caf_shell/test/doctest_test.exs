defmodule CodingAgentFramework.ShellDoctestTest do
  # The examples in caf_shell's docs. Its parts are tested through the apps that use them; this
  # file keeps their examples true.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Host
  doctest CodingAgentFramework.PhysicalPath
  doctest CodingAgentFramework.Programs
  doctest CodingAgentFramework.Shell
  doctest CodingAgentFramework.WorktreeFile
end
