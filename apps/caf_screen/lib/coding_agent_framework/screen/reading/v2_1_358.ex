defmodule CodingAgentFramework.Screen.Reading.V2_1_358 do
  @moduledoc """
  The reading of Claude Code 2.1.358, checked on its own captures
  (`apps/caf_screen/test/fixtures/2.1.358/`). It is 2.1.354's map (`Reading.V2_1_354`): the same
  scenarios, captured on both releases with one script, drew the same screens. They differ only
  in the version, the clock, the server's port and the spinner's verb.

  A compacting turn, its retry and its end were read live on 2.1.358
  (`cli_compaction_pane_test.exs`), and no fixture holds them.

  No capture shows these on 2.1.358, so they are read as 2.1.354 draws them:

    * a pane's `/login` and its success line;
    * a permission menu with a hook's reason, or for a subagent's call;
    * a background agent's notices under a lost login.
  """

  @behaviour CodingAgentFramework.Screen.Reading

  alias CodingAgentFramework.Screen.Reading.V2_1_354

  @impl true
  def reading, do: V2_1_354.reading()
end
