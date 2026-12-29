defmodule CodingAgentFramework.Intake.MenuEnd do
  @moduledoc """
  A hash of the end of a tool call's text, pure and total (F-1014, `Menu.tla`'s End). A permission
  menu taller than its pane shows only its lower part. Two calls whose ends differ can't both be the
  one of such a menu, when the pane shows the end.

  An end is compared with another call's end, never with the screen. It only ever rules a call out.
  What is not known to differ counts as equal, since a wrong refusal costs one press, and a wrong
  press runs a call nobody saw.

  Never show or log an end: a short command can be guessed from it.
  """

  # Raise it when what is hashed changes: ends of two versions are never compared.
  @version "1"

  # The letters of the end. The smallest pane recorded, 80 columns by 24 rows, shows 14 lines of a
  # diff and 15 of a command, on 2.1.322 and 2.1.354.
  @letters 80

  # The bytes read for them. Only white space can make them too few.
  @window 4_096

  # What a menu may draw as something else, or not at all: control and format characters, marks,
  # and spaces other than " ".
  @odd ~r/[^\P{C}\n\t]|[^\P{Z} ]|\p{M}/u

  @doc """
  The end of a `PreToolUse`'s or `PermissionRequest`'s decoded body, or nil when it names no tool or
  has no input. It has the version and three hashes:

  | Tool | What a menu's question tells | The text's last #{@letters} letters | The input |
  | --- | --- | --- | --- |
  | `Bash` | the tool | the command's | all of it |
  | `Write` | the file's name | the content's | all of it |
  | `Edit` | the file's name | `-`, as a diff may end with the file's own lines | all of it |
  | any other | `-` | `-` | all of it |

  A letter is any character but white space. A `-` is not known. So is an end with a character that
  a menu may draw as another one.

      iex> of = &CodingAgentFramework.Intake.MenuEnd.of(%{"tool_name" => &1, "tool_input" => &2})
      iex> [_, tool, last, input] = String.split(of.("Bash", %{"command" => "ls"}), ":")
      iex> [_, tool_b, last_b, input_b] = String.split(of.("Bash", %{"command" => " l s\\n"}), ":")
      iex> {tool == tool_b, last == last_b, input == input_b}
      {true, true, false}
      iex> [_, _, "-", _] = String.split(of.("Bash", %{"command" => "ls \\e[0m"}), ":")
      iex> [_, "-", "-", _] = String.split(of.("mcp__a__b", %{"x" => 1}), ":")
      iex> of.("Bash", nil)
      nil
  """
  @spec of(map) :: String.t() | nil
  def of(%{"tool_name" => tool, "tool_input" => %{} = input}) when is_binary(tool) do
    {asks, last} = told(tool, input)
    Enum.join([@version, asks, last, input |> sorted() |> JSON.encode!() |> hash()], ":")
  end

  def of(_body), do: nil

  defp told("Bash", %{"command" => text}) when is_binary(text), do: {hash("Bash"), last(text)}

  defp told("Write", %{"file_path" => path, "content" => text})
       when is_binary(path) and is_binary(text),
       do: {file(path), last(text)}

  defp told("Edit", %{"file_path" => path}) when is_binary(path), do: {file(path), "-"}
  defp told(_tool, _input), do: {"-", "-"}

  defp file(path), do: hash("file " <> Path.basename(path))

  # One form for equal inputs, whatever the order of their fields.
  defp sorted(%{} = map),
    do: [1 | map |> Enum.sort() |> Enum.map(fn {key, value} -> [key, sorted(value)] end)]

  defp sorted(list) when is_list(list), do: [2 | Enum.map(list, &sorted/1)]
  defp sorted(value), do: value

  @doc """
  Whether the menu of a call with end `a` is surely not one of a call with end `b`. `text?` says
  whether the pane shows the last #{@letters} letters of `a`'s text; without it only the tool and the
  file count, which the menu's question names. A `Bash` menu asks "Do you want to proceed?", which
  names nothing: a file's call may ask it too, so none is ever told apart from it.

      iex> alias CodingAgentFramework.Intake.MenuEnd
      iex> of = &MenuEnd.of(%{"tool_name" => &1, "tool_input" => &2})
      iex> {a, b} = {of.("Bash", %{"command" => "make a"}), of.("Bash", %{"command" => "make b"})}
      iex> {MenuEnd.other?(a, b, true), MenuEnd.other?(a, b, false), MenuEnd.other?(a, a, true)}
      {true, false, false}
      iex> file = of.("Write", %{"file_path" => "/w/a.txt", "content" => "make a"})
      iex> {MenuEnd.other?(file, a, false), MenuEnd.other?(a, file, true), MenuEnd.other?(a, nil, true)}
      {true, false, false}
      iex> edit = of.("Edit", %{"file_path" => "/w/a.txt"})
      iex> MenuEnd.other?(edit, file, true)
      false
  """
  @spec other?(String.t() | nil, String.t() | nil, boolean) :: boolean
  def other?(a, b, text?) when is_binary(a) and is_binary(b) do
    with [version, asks_a, last_a, _] <- String.split(a, ":"),
         [^version, asks_b, last_b, _] <- String.split(b, ":") do
      if asks_a == hash("Bash") and asks_b != asks_a,
        do: false,
        else: differ?(asks_a, asks_b) or (text? and differ?(last_a, last_b))
    else
      _ -> false
    end
  end

  def other?(_a, _b, _text?), do: false

  defp differ?(a, b), do: a != b and a != "-" and b != "-"

  @doc """
  Whether this build can read the end. One of an older build is missing, or has another version.

      iex> alias CodingAgentFramework.Intake.MenuEnd
      iex> made = MenuEnd.of(%{"tool_name" => "Bash", "tool_input" => %{"command" => "ls"}})
      iex> {MenuEnd.known?(made), MenuEnd.known?("0:a:b:c"), MenuEnd.known?(nil)}
      {true, false, false}
  """
  @spec known?(String.t() | nil) :: boolean
  def known?(made), do: is_binary(made) and hd(String.split(made, ":")) == @version

  @doc """
  Whether a call and a request may be of one input, by their ends. A request has the very input of
  its call, unless a hook corrected it (recorded on 2.1.322 and 2.1.354). An end that is not kept, or
  of another version, may be of any.

      iex> alias CodingAgentFramework.Intake.MenuEnd
      iex> of = &MenuEnd.of(%{"tool_name" => "Edit", "tool_input" => &1})
      iex> {a, b} = {of.(%{"file_path" => "/a", "x" => 1}), of.(%{"file_path" => "/a", "x" => 2})}
      iex> {MenuEnd.input?(a, a), MenuEnd.input?(a, b), MenuEnd.input?(a, nil)}
      {true, false, true}
  """
  @spec input?(String.t() | nil, String.t() | nil) :: boolean
  def input?(a, b) when is_binary(a) and is_binary(b),
    do: a == b or hd(String.split(a, ":")) != hd(String.split(b, ":"))

  def input?(_a, _b), do: true

  @doc "How many letters of a text its end covers."
  @spec letters() :: pos_integer
  def letters, do: @letters

  @doc """
  The text without its white space, or nil when it has a character that a menu may draw as another
  one or not at all.

      iex> CodingAgentFramework.Intake.MenuEnd.plain("echo é\\n\\tls")
      "echoéls"
      iex> CodingAgentFramework.Intake.MenuEnd.plain("ls\\u200B")
      nil
  """
  @spec plain(String.t()) :: String.t() | nil
  def plain(text), do: if(not Regex.match?(@odd, text), do: squeeze(text))

  @doc "The text without spaces, tabs and new lines."
  @spec squeeze(String.t()) :: String.t()
  def squeeze(text), do: String.replace(text, [" ", "\t", "\n"], "")

  defp last(text) do
    letters = text |> window() |> plain()

    cond do
      letters == nil -> "-"
      byte_size(text) > @window and String.length(letters) < @letters -> "-"
      true -> letters |> String.slice(-@letters..-1//1) |> hash()
    end
  end

  # The last bytes, from the start of a character on.
  defp window(text) when byte_size(text) <= @window, do: text
  defp window(text), do: text |> binary_part(byte_size(text), -@window) |> whole()

  defp whole(<<2::2, _::6, rest::binary>>), do: whole(rest)
  defp whole(text), do: text

  defp hash(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)
end
