defmodule CodingAgentFramework.Intake.Background do
  @moduledoc """
  The framework's own `PreToolUse` check for background commands (`docs/design.md`,
  "Intercepted, not added"; F-180, F-512), always on.

  Claude Code gives a `Bash` command run with `run_in_background: true` a stdin that is an open
  socket and never closes (a foreground command gets `/dev/null`), so a program that reads stdin
  (`cat` with no file, `python3 -`, a listing program that reads a pipe) waits on it for ever,
  and a delegate's report waits with it. So every such call must run as

      exec </dev/null; <command>

  and every program in it reads end of file at once. A command that redirects stdin keeps its
  own: a `<`, a here-doc or a pipe gives that program its stdin after the `exec`, and the
  programs after it still read end of file.

  A background command lacking it is denied, with a reason that gives the exact command to send:
  `exec </dev/null; ` and the command as written. The call is never rewritten: under Claude
  Code's auto mode, a hook that changes a call's input after the classifier reviewed it gets the
  call refused, so a rewrite cost the agent a refused call and a resend (F-512).

  A command counts as closed when, after leading blanks, it starts with `exec </dev/null;`
  (blanks allowed around `<` and `;`), or reaches it after only plain `cd <arg> &&` or
  `cd <arg>;` steps. A plain `<arg>` is one word with no shell syntax in it, or one quoted
  string with no `$`, backquote or backslash. `cd x && exec </dev/null; bar` is closed;
  `cd x && foo && exec </dev/null; bar` is not, since `foo` reads the open stdin.

  `pre_tool_use/1` wraps the next callback (the heavy commands' rewrite and the app's own). It
  asks that callback first, on the call as the agent made it. A deny from it stays as it is.
  Any other answer, for a background command that is not closed, becomes this deny, so the
  command the agent sends again goes through the callback again, as written.

  `kept/1` is the other half: what a started command's row keeps, for its owner's record.
  """

  @prefix "exec </dev/null; "
  # A plain `cd` argument: a quoted string with nothing the shell expands, or one bare word.
  @arg ~S{(?:'[^']*'|"[^"$`\\]*"|[^\s;&|<>()$`'"\\]+)}
  @closed Regex.compile!(
            ~S{\A\s*(?:cd\s+} <> @arg <> ~S{\s*(?:&&|;)\s*)*exec\s*<\s*/dev/null\s*;}
          )
  @why "Claude Code gives a background command a stdin that never closes, so a program that " <>
         "reads stdin would wait for ever. A `<` redirect, a here-doc or a pipe still gives a " <>
         "program its own stdin."

  # A command longer than this is cut, so a long script does not fill a row.
  @kept_command 500

  @doc """
  What the row of a `PostToolUse` keeps of the background command its call started (F-888): its
  task id, its tool (`bash` or `monitor`), its command, the file its output goes to, and the
  type of the subagent that ran the call. `%{}` for a call that started none. `Backgrounds`
  reads it.

  Claude Code does not always name the output file. It keeps it in `tasks`, beside the session's
  scratchpad (read in 2.1.322's code), so the file is then taken from `scratchpad_dir`. With
  neither it is nil.

      iex> CodingAgentFramework.Intake.Background.kept(%{"tool_name" => "Bash",
      ...>   "tool_input" => %{"command" => "make it"},
      ...>   "tool_response" => %{"backgroundTaskId" => "b1", "backgroundOutputPath" => "/t/b1.output"}})
      %{"background" => %{"task" => "b1", "kind" => "bash", "command" => "make it",
        "output" => "/t/b1.output", "agent_type" => nil}}
      iex> CodingAgentFramework.Intake.Background.kept(%{"tool_name" => "Bash",
      ...>   "scratchpad_dir" => "/t/s1/scratchpad",
      ...>   "tool_response" => %{"backgroundTaskId" => "b1"}})["background"]["output"]
      "/t/s1/tasks/b1.output"
      iex> CodingAgentFramework.Intake.Background.kept(%{"tool_name" => "Bash", "tool_response" => %{}})
      %{}
  """
  @spec kept(map) :: map
  def kept(%{"tool_name" => "Bash", "tool_response" => %{"backgroundTaskId" => id} = ran} = data)
      when is_binary(id),
      do: started(data, "bash", id, ran["backgroundOutputPath"] || beside(data, id))

  def kept(%{"tool_name" => "Monitor", "tool_response" => %{"taskId" => id}} = data)
      when is_binary(id),
      do: started(data, "monitor", id, nil)

  def kept(_data), do: %{}

  @doc """
  The output file of task `id`, from the `scratchpad_dir` that each hook's input carries, or nil.

      iex> alias CodingAgentFramework.Intake.Background
      iex> Background.beside(%{"scratchpad_dir" => "/t/s1/scratchpad"}, "b1")
      "/t/s1/tasks/b1.output"
  """
  @spec beside(map, String.t()) :: String.t() | nil
  def beside(%{"scratchpad_dir" => "/" <> _ = dir}, id),
    do: Path.join([Path.dirname(dir), "tasks", id <> ".output"])

  def beside(_data, _id), do: nil

  defp started(data, kind, id, output) do
    command =
      case data["tool_input"] do
        %{"command" => text} when is_binary(text) -> String.slice(text, 0, @kept_command)
        _other -> nil
      end

    kept = %{"task" => id, "kind" => kind, "command" => command, "output" => output}
    %{"background" => Map.put(kept, "agent_type", data["agent_type"])}
  end

  @doc """
  The check around `then` (the next callback, or nil for none). A callback that raises is taken
  as `:pass`, as `Intake` takes it.

      iex> pre = CodingAgentFramework.Intake.Background.pre_tool_use(nil)
      iex> {:deny, reason} = pre.(%{tool_name: "Bash",
      ...>   tool_input: %{"command" => "make it", "run_in_background" => true}})
      iex> String.starts_with?(reason, "Send exactly this command: exec </dev/null; make it\\n")
      true
      iex> pre.(%{tool_name: "Bash",
      ...>   tool_input: %{"command" => "cd src && exec </dev/null; make it", "run_in_background" => true}})
      :pass
      iex> pre.(%{tool_name: "Bash", tool_input: %{"command" => "make it"}})
      :pass
  """
  @spec pre_tool_use((map -> term) | nil) :: (map -> term)
  def pre_tool_use(then) do
    fn event ->
      answer =
        try do
          if then, do: then.(event), else: :pass
        rescue
          _ -> :pass
        end

      check(event, answer)
    end
  end

  @doc """
  `answer`, or the deny that names the exact command when `event` is a background `Bash` call
  whose command is not closed and `answer` is not a deny.

      iex> alias CodingAgentFramework.Intake.Background
      iex> event = %{tool_name: "Bash", tool_input: %{"command" => "ls", "run_in_background" => true}}
      iex> Background.check(event, {:deny, "no"})
      {:deny, "no"}
      iex> {:deny, "Send exactly this command: exec </dev/null; ls\\n" <> _} = Background.check(event, :ask)
      iex> closed = %{event | tool_input: %{"command" => "exec </dev/null; ls", "run_in_background" => true}}
      iex> Background.check(closed, :allow)
      :allow
  """
  @spec check(map, term) :: term
  def check(event, answer) do
    with false <- deny?(answer),
         %{tool_name: "Bash", tool_input: %{"run_in_background" => true} = input} <- event,
         %{"command" => command} when is_binary(command) <- input,
         false <- String.trim(command) == "" or closed?(command) do
      {:deny, reason(command)}
    else
      _ -> answer
    end
  end

  @doc """
  Whether `command` already runs with its stdin closed, by the rule in the module's doc.

      iex> alias CodingAgentFramework.Intake.Background
      iex> Background.closed?("  exec < /dev/null ; ls")
      true
      iex> Background.closed?("cd '/my dir'; cd b && exec </dev/null; ls")
      true
      iex> Background.closed?("cd x && foo && exec </dev/null; bar")
      false
      iex> Background.closed?("cd $(pick) && exec </dev/null; bar")
      false
  """
  @spec closed?(String.t()) :: boolean
  def closed?(command) when is_binary(command), do: Regex.match?(@closed, command)

  @doc """
  The deny's reason for `command`: the exact command to send, then why.

      iex> CodingAgentFramework.Intake.Background.reason("ls") |> String.split("\\n") |> hd()
      "Send exactly this command: exec </dev/null; ls"
  """
  @spec reason(String.t()) :: String.t()
  def reason(command), do: "Send exactly this command: " <> @prefix <> command <> "\n" <> @why

  defp deny?({:deny, _reason}), do: true
  defp deny?({:deny, _reason, _opts}), do: true
  defp deny?(_answer), do: false
end
