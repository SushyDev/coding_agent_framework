defmodule CodingAgentFramework.Logins.Window do
  @moduledoc """
  The window a login runs in (F-482): the command around `claude auth login`, the read of its
  screen, and the check of a line the operator sends to it. Pure.

  The program runs under a shell that, once it exits, prints an end marker with its status and
  then waits on its input, so the window stays and still shows the program's last text until
  `CodingAgentFramework.Logins` reads it and kills the window by its pane id. Whether the login
  worked is never read from the screen: the marker only starts the check of `claude auth status`.

      iex> alias CodingAgentFramework.Logins.Window
      iex> Window.read("Open this link:\\nhttps://example.test/oauth?code=1&x=y\\nPaste code here:")
      %{text: "Open this link:\\nhttps://example.test/oauth?code=1&x=y\\nPaste code here:",
        url: "https://example.test/oauth?code=1&x=y", ended: nil}
      iex> Window.read("Invalid code\\n\\ncaf-login: ended 1").ended
      1
      iex> Window.line("abc\\e[201~")
      {:refused, {:bad_text, :control}}
  """

  # The longest line a send takes: an OAuth code is far shorter.
  @line_max 2_048
  # CSI and OSC sequences, dropped before the screen is read.
  @escape ~r{\e\[[0-?]*[ -/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)|\e[()][0-9A-Za-z]|\e[=>]}
  @url ~r{https://[^\s"'<>]+}
  @ended ~r/^caf-login: ended ([0-9]+)$/m
  # Wide enough that a long login URL stays on one row: tmux's capture splits a wrapped row.
  @size {1_000, 50}

  # `$0` names the shell; the program's argv follows. `read` waits on the pane's input, which
  # nothing sends once the login ends: the window stays until its kill.
  @wrapper ~S"""
  "$@"
  printf '\ncaf-login: ended %s\n' "$?"
  read -r _
  """

  @doc """
  The argv of a login's window: `sh` running `argv`, the login command the app builds.

      iex> CodingAgentFramework.Logins.Window.argv("/bin/sh", ["/bin/claude", "auth", "login"])
      ...> |> Enum.drop(3)
      ["caf-login", "/bin/claude", "auth", "login"]
  """
  @spec argv(String.t(), [String.t()]) :: [String.t()]
  def argv(sh, argv), do: [sh, "-c", @wrapper, "caf-login" | argv]

  @doc "The window's size, `{columns, rows}`."
  @spec size() :: {pos_integer, pos_integer}
  def size, do: @size

  @doc """
  What a captured screen says: its `text` with escapes dropped and blank rows at its end
  trimmed, the first `https://` link on it as `url` (nil when none shows), and `ended`, the
  program's exit status once the end marker shows (nil while it runs).
  """
  @spec read(String.t()) :: %{text: String.t(), url: String.t() | nil, ended: integer | nil}
  def read(screen) when is_binary(screen) do
    text =
      screen
      |> String.replace(@escape, "")
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing/1)
      |> Enum.join("\n")
      |> String.trim_trailing()

    url =
      case Regex.run(@url, text) do
        [url] -> url
        nil -> nil
      end

    ended =
      case Regex.run(@ended, text) do
        [_, status] -> String.to_integer(status)
        nil -> nil
      end

    %{text: text, url: url, ended: ended}
  end

  @doc """
  Whether `text` may be sent to a login as one line: `:ok`, or `{:refused, reason}` for one
  that is empty or not UTF-8 (`{:bad_text, :empty | :invalid}`), longer than 2 048 bytes
  (`{:too_long, 2048}`), or holds a control character, a newline or an escape among them
  (`{:bad_text, :control}`).
  """
  @spec line(term) :: :ok | {:refused, term}
  def line(text) do
    cond do
      not is_binary(text) or text == "" -> {:refused, {:bad_text, :empty}}
      not String.valid?(text) -> {:refused, {:bad_text, :invalid}}
      byte_size(text) > @line_max -> {:refused, {:too_long, @line_max}}
      Regex.match?(~r/[[:cntrl:]]/u, text) -> {:refused, {:bad_text, :control}}
      true -> :ok
    end
  end
end
