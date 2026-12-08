defmodule CodingAgentFramework.Logins.Secret do
  @moduledoc """
  A value that inspect never shows: a login window's text and URL, and a line sent to it
  (F-482). The URL carries the OAuth state and the window echoes the code, each a secret for
  its few minutes. Inspect is what writes a process's state, its last message and a stack
  frame's arguments into a crash report or `:sys.get_status/1`, so wrapped values stay out of
  each.

      iex> secret = %CodingAgentFramework.Logins.Secret{value: "the-code"}
      iex> inspect(secret) =~ "the-code"
      false
      iex> secret.value
      "the-code"
  """

  @derive {Inspect, except: [:value]}
  defstruct [:value]

  @type t :: %__MODULE__{value: term}
end
