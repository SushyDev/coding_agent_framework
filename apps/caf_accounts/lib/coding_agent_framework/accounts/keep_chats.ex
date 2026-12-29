defmodule CodingAgentFramework.Accounts.KeepChats do
  @moduledoc """
  How long an account keeps its chats (F-1053): the setting `cleanupPeriodDays` in the account's
  own `settings.json`.

  Claude Code deletes transcripts, tool results and file history older than that many days. A
  sweep runs after any session starts, over the whole config directory, so one session that does
  not read the key deletes every session's old chats. The launch files reach only the sessions
  the framework starts. The account's own file reaches a login and a person's own session too.

  The value there is only ever raised. So no row says whose it is: the larger one stays, whoever
  wrote it.

      iex> alias CodingAgentFramework.Accounts.KeepChats
      iex> KeepChats.raise_to(%{"theme" => "dark"}, 3650)
      %{"cleanupPeriodDays" => 3650, "theme" => "dark"}
      iex> KeepChats.raise_to(%{"cleanupPeriodDays" => 9999}, 3650)
      %{"cleanupPeriodDays" => 9999}
  """

  @key "cleanupPeriodDays"

  @doc """
  The setting's name.

      iex> CodingAgentFramework.Accounts.KeepChats.key()
      "cleanupPeriodDays"
  """
  @spec key() :: String.t()
  def key, do: @key

  @doc """
  Whether Claude Code takes `days`: a whole number of at least 1.

      iex> Enum.map([1, 0, "30", nil], &CodingAgentFramework.Accounts.KeepChats.days?/1)
      [true, false, false, false]
  """
  @spec days?(term) :: boolean
  def days?(days), do: is_integer(days) and days >= 1

  @doc """
  `settings` with at least `days`. A larger whole number there stays, and a value that is no
  whole number of at least 1 is replaced. With `days` that are none, such as nil for a key the
  config dropped, `settings` stay as they are.

      iex> alias CodingAgentFramework.Accounts.KeepChats
      iex> KeepChats.raise_to(%{"cleanupPeriodDays" => "never"}, 3650)
      %{"cleanupPeriodDays" => 3650}
      iex> KeepChats.raise_to(%{"cleanupPeriodDays" => 30}, nil)
      %{"cleanupPeriodDays" => 30}
  """
  @spec raise_to(map, term) :: map
  def raise_to(settings, days) do
    if days?(days) and not enough?(settings[@key], days),
      do: Map.put(settings, @key, days),
      else: settings
  end

  # JSON may write a whole number as 1.0e4, which Claude Code reads as 10000.
  defp enough?(held, days), do: is_number(held) and held == trunc(held) and held >= days
end
