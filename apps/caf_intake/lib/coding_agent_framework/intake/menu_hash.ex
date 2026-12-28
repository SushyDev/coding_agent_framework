defmodule CodingAgentFramework.Intake.MenuHash do
  @moduledoc """
  A hash of what the permission menu of a tool call draws (F-1011), pure and total. `Intake` keeps
  it with each `PreToolUse` from the post on, in the column `menu_hash`, since the input itself is
  kept only with a decision. Two calls with one hash may draw menus that read the same.

  Only what a recorded menu shows may make two hashes differ. A wrong refusal costs one press, and
  a wrong press runs a call nobody saw. So a part of the input that no recording shows is left out,
  and a tool with no recording counts by its name alone.

  Never show or log a hash: a short command can be guessed from it.
  """

  # Raise it when what is hashed changes: hashes of two versions are never compared.
  @version "2"

  # How long a text may be, in code points, to be hashed: as long as a recording shows drawn
  # (`docs/build-notes/F-1011.md`, step 3). Both releases drew a command of 11,399 in short lines
  # whole, and one line of 4,001. Of one line of 5,002 they drew nothing.
  @command 11_000
  @command_line 3_000

  # Both releases draw 2,000 of a longer description, then "…". So does 2.1.354 of a prompt; of
  # 2.1.322 the first 1,041 are recorded. The longest URL recorded has 28.
  @description 2_000
  @prompt 1_041
  @url 28

  # What a menu draws for no description.
  @no_description "Run shell command"

  @doc """
  The hash of a `PreToolUse`'s decoded body, or nil when it names no tool or has no input.

  It covers what the tool's menu shows, with each run of white space as one space:

  | Tool | Covered |
  | --- | --- |
  | `Bash` | the command and the description; for none, "Run shell command" |
  | `WebFetch` | the URL and the prompt |
  | `Read` | the file's name |
  | `Edit`, `Write` | the file's name, and the two count as one tool |
  | any other | the tool's name alone |

  A text longer than recordings show drawn is left out, so it is equal to any other such text. A
  menu draws nothing of a command with a very long line, and cuts a long description. An empty text
  is left out as well, since a menu that draws nothing of a text reads the same as one without it.

  An `Edit`'s menu draws a diff, and two inputs can give one diff. So can a `Write` over a file, and
  no recording shows that one. A path's folder is left out, since a menu may draw it from the
  session's folder.

      iex> of = fn tool, input ->
      ...>   CodingAgentFramework.Intake.MenuHash.of(%{"tool_name" => tool, "tool_input" => input})
      ...> end
      iex> ls = %{"command" => "ls", "description" => "List"}
      iex> page = %{"url" => "https://example.invalid/", "prompt" => "What is this?"}
      iex> edit = %{"file_path" => "/a/b.txt", "old_string" => "x", "new_string" => "y"}
      iex> table = [
      ...>   {:bash_command, "Bash", ls, "Bash", %{"command" => "ls -a"}},
      ...>   {:bash_description, "Bash", ls, "Bash", %{"description" => "Look"}},
      ...>   {:bash_spaces, "Bash", ls, "Bash", %{"command" => " ls\\n"}},
      ...>   {:bash_timeout, "Bash", ls, "Bash", %{"timeout" => 5}},
      ...>   {:bash_new_field, "Bash", ls, "Bash", %{"later" => true}},
      ...>   {:fetch_url, "WebFetch", page, "WebFetch", %{"url" => "https://other.invalid/"}},
      ...>   {:fetch_prompt, "WebFetch", page, "WebFetch", %{"prompt" => "Why?"}},
      ...>   {:read_file, "Read", edit, "Read", %{"file_path" => "/a/c.txt"}},
      ...>   {:read_offset, "Read", edit, "Read", %{"offset" => 5}},
      ...>   {:edit_file, "Edit", edit, "Edit", %{"file_path" => "/a/c.txt"}},
      ...>   {:edit_folder, "Edit", edit, "Edit", %{"file_path" => "/z/b.txt"}},
      ...>   {:edit_text, "Edit", edit, "Edit", %{"new_string" => "z"}},
      ...>   {:edit_or_write, "Edit", edit, "Write", %{"content" => "z"}},
      ...>   {:mcp_input, "mcp__a__b", %{"x" => 1}, "mcp__a__b", %{"x" => 2}},
      ...>   {:mcp_tool, "mcp__a__b", %{"x" => 1}, "mcp__a__c", %{}}
      ...> ]
      iex> same? = fn {_, tool, input, other, change} ->
      ...>   of.(tool, input) == of.(other, Map.merge(input, change))
      ...> end
      iex> {same, different} = Enum.split_with(table, same?)
      iex> Enum.map(same, &elem(&1, 0))
      [:bash_spaces, :bash_timeout, :bash_new_field, :read_offset, :edit_folder, :edit_text,
       :edit_or_write, :mcp_input]
      iex> Enum.map(different, &elem(&1, 0))
      [:bash_command, :bash_description, :fetch_url, :fetch_prompt, :read_file, :edit_file,
       :mcp_tool]

      iex> of = &CodingAgentFramework.Intake.MenuHash.of/1
      iex> bash = &of.(%{"tool_name" => "Bash", "tool_input" => &1})
      iex> named = %{"command" => "ls", "description" => "Run shell command"}
      iex> bash.(%{"command" => "ls"}) == bash.(named)
      true
      iex> # Whether two commands differ that are equal but for their last letter.
      iex> differ? = &(bash.(%{"command" => &1 <> "b"}) != bash.(%{"command" => &1 <> "c"}))
      iex> line = &String.duplicate("a", &1)
      iex> {differ?.(line.(2_999)), differ?.(line.(3_000))}
      {true, false}
      iex> lines = &String.duplicate("echo 1234\\n", &1)
      iex> {differ?.(lines.(1_099)), differ?.(lines.(1_100))}
      {true, false}
      iex> # An empty command is equal to one too long to be drawn.
      iex> undrawn = bash.(%{"command" => line.(5_002)})
      iex> {bash.(%{"command" => ""}) == undrawn, bash.(%{"command" => " \\n"}) == undrawn}
      {true, true}
      iex> of.(%{"tool_name" => "Bash"})
      nil
  """
  @spec of(map) :: String.t() | nil
  def of(%{"tool_name" => tool, "tool_input" => input}) when is_binary(tool) do
    drawn = JSON.encode!(shown(tool, if(is_map(input), do: input, else: %{})))
    @version <> ":" <> Base.encode16(:crypto.hash(:sha256, drawn), case: :lower)
  end

  def of(_body), do: nil

  @doc """
  Whether two calls may draw the same menu, by their hashes. What is not known to differ is equal,
  since a wrong refusal costs one press, and a wrong press runs a call nobody saw. So a call with
  no hash is equal to any, and so are two hashes of different versions.

      iex> equal? = &CodingAgentFramework.Intake.MenuHash.equal?/2
      iex> {equal?.("1:aa", "1:aa"), equal?.("1:aa", "1:bb")}
      {true, false}
      iex> {equal?.("1:aa", nil), equal?.("1:aa", "2:bb")}
      {true, true}
  """
  @spec equal?(String.t() | nil, String.t() | nil) :: boolean
  def equal?(a, b) when is_binary(a) and is_binary(b),
    do: a == b or version(a) != version(b)

  def equal?(_a, _b), do: true

  defp version(hash), do: hash |> String.split(":", parts: 2) |> hd()

  defp shown("Bash", input) do
    description = text(input["description"], @description)
    ["Bash", command(input["command"]), description || @no_description]
  end

  defp shown("WebFetch", input),
    do: ["WebFetch", text(input["url"], @url), text(input["prompt"], @prompt)]

  defp shown("Read", input), do: ["Read", file(input["file_path"])]
  defp shown(tool, input) when tool in ["Edit", "Write"], do: ["Edit", file(input["file_path"])]
  defp shown(tool, _input), do: [tool]

  # A file's name has 255 bytes at most.
  defp file(path) when is_binary(path), do: path |> Path.basename() |> text(255)
  defp file(_path), do: nil

  defp command(command) when is_binary(command) do
    if fits?(command, @command) and
         command |> String.split("\n") |> Enum.all?(&fits?(&1, @command_line)),
       do: text(command, @command)
  end

  defp command(_other), do: nil

  # The length is the text's own, before its white space is collapsed.
  defp text(text, max) when is_binary(text) do
    words = if fits?(text, max), do: String.split(text), else: []
    if words != [], do: Enum.join(words, " ")
  end

  defp text(_other, _max), do: nil

  # A code point has 4 bytes at most, so a very long text is not split.
  defp fits?(text, max),
    do: byte_size(text) <= 4 * max and length(String.codepoints(text)) <= max
end
