defmodule CodingAgentFramework.Screen do
  @moduledoc ~S"""
  Reads one captured screen of an interactive Claude Code session for a named release.

  A capture is what `tmux capture-pane -p` prints for the pane, with or without `-e` (the
  escapes are dropped before reading, after the input box's line drops its runs drawn dim;
  `Tmux.capture/3` captures with them). `read/2` places it in one state, by what the release
  draws at the bottom of the screen (`CodingAgentFramework.Screen.Reading`):

      iex> rule = String.duplicate("─", 20)
      iex> CodingAgentFramework.Screen.read("#{rule}\n❯\u00a0hello\n#{rule}\n", "2.1.322")
      {:ok, %{state: :idle, box: {:text, "hello"}}}
      iex> CodingAgentFramework.Screen.read("Welcome\n", "2.1.322")
      {:unknown, {:unrecognized, "2.1.322"}}
      iex> CodingAgentFramework.Screen.read("Welcome\n", "0.0.1")
      {:refused, {:unknown_release, "0.0.1"}}

  The states:

    * `%{state: :idle, box: :empty}`: the turn has ended and the input box is empty;
    * `%{state: :idle, box: {:text, text}}`: text typed in the box and not sent. A prompt
      suggestion is not typed text: Claude Code draws it dim (`ESC[2m` up to the reset), and a
      run drawn dim on the box's line is dropped, so a box holding only a suggestion is
      `:empty`. Only a capture with escapes (`capture-pane -e`) shows it; without them a
      suggestion reads as text. Only the screen sees a suggestion: what a person typed and sent
      reaches the framework from `UserPromptSubmit` (F-194), never from here;
    * `%{state: :idle, box: {:lines, [line]}}`: text of more than one line in the box, each
      line as drawn (F-544's captures). A text wider than the pane wraps at a word's end, and a
      typed newline starts a line too: both draw each further line at the release's indent
      (`continued`), so the screen cannot tell a wrap from a newline, and the lines are not
      joined into one text. A paste of many lines is drawn folded on one line, `[Pasted text
      #1 +11 lines]`, and so reads `{:text, …}` as drawn;
    * `%{state: :idle, box: box, error: text}`: as above, a turn that ended on an error after
      its last try, its last message above the box the release's error line ("API Error: 500
      …", "Request timed out (API_TIMEOUT_MS=4000ms, try increasing it)", F-545's captures),
      under its `… · done` line or not. `text` is that line from the error's words on, with any
      lines it wraps to joined by a space. The turn has ended, so whatever reads an ended turn
      reads this one too; the error tells it that the turn's last words are no answer;
    * `%{state: :logged_out, reason: :expired | :logged_out}`: a turn that ended with the
      account's login lost, its box empty, its last message one of the release's logged-out
      lines: "Login expired · Please run /login" as a reply, or "Not logged in · Please run
      /login" as the last result line under the last block (F-545's captures). A plan on hold
      draws the first too. It is no ended turn: Claude Code makes no call until a new login, so
      nothing may be typed into it (F-563, `Login.tla`);
    * `login: :success` on an `:idle` or `:running` screen: a person's `/login` in the pane
      succeeded, and its line is the last one drawn. The last block above the box, past one
      spinner, retry or `done` line, is the `/login` echo, and the release's success line is
      the only result line under it. Claude Code sends the failed turn again after the login,
      and a logged-out line it draws under the echo is never read past (F-857). A release with
      no recorded line reads none;
    * `%{state: :running}`: a turn runs. The footer under the box says so, or the first line of
      the last block above the box (under it only indented lines: a `⎿` tip, the effort hint)
      is the release's retry line ("Request timed out. · Retrying in 2s · attempt 2/2") or its
      spinner ("Roosting… (running Stop hooks… 1/2 · 0s)"): between two tries, and while the
      turn's Stop hooks run, the footer says nothing, yet the turn still runs. An ended turn's
      `… · done` line in that place is no spinner. It has `retrying: true` when that line is the
      retry line, and `compacting: %{elapsed_s: seconds | nil}` when it is the spinner of a
      compaction, with its clock (F-884). A retry line does not say what is tried again, and a
      spinner that runs the compaction's hooks is not one of these;
    * `%{state: :usage_limit_wait, at: time}`: Claude Code's own wait at a usage limit, `at` the
      time its notice under the box names as drawn ("Continuing automatically at <time> · Esc to
      cancel"), or nil past that time, when the notice names none ("Continuing shortly · Esc to
      cancel"). The box is drawn empty under it, as at an ended turn, but the wait is no ended
      turn: a text typed into it would start a turn into the limit (F-181's new-3), or a second
      turn beside the one the CLI sends at the reset (F-545's new-1);
    * `%{state: :dialog, kind: kind, options: [label], selected: label}`: a dialog, its
      options' labels in order and the one the `❯` marks. Answer it by label (`option_keys/2`).
      Its kinds: `:trust` (the folder trust dialog), `:imports` (external `CLAUDE.md` imports,
      with `paths:`, the external paths it lists, and `shortened:`, those of them drawn
      shortened: a path wider than the pane is cut in its middle with `…` on one line, never
      wrapped, so it reads as one path that is not whole), `:add_dir` (2.1.354's dialog for a
      directory given by `--add-dir` that no trust mark covers, that one path its `paths:`),
      `:permission` and `:usage_limit_menu`
      (the menu at a usage limit, in place of the input box; its options are read by label,
      since the third is what the account allows, F-181's new-4). The two a start meets first,
      `:trust` and `:imports`, send no hook event. A new account's onboarding draws two more
      before them (F-499), with no box under either: `:theme`, the theme picker, its options
      the themes and `selected` the one the `❯` marks; and `:security_notes`, whose one
      option is its footer, "Press Enter to continue…", answered by Enter;
    * `%{state: :dialog, kind: :menu, title: title, detail: [line], options: [label], selected:
      label}`: any other numbered menu (F-198), read by its shape where no kind names it: under
      a rule, its title (its first line), the lines under it (`detail`), two or more numbered
      options in a row, numbered from 1 at one indent with the `❯` on one, and the footer
      "Enter to confirm · Esc to cancel", drawn in place of the box or above it. Only with that
      footer is it a menu, so a numbered list in the agent's own output never reads as one.
      Claude Code draws a count at the right end of the title's line for calls that run side by
      side; it is `count: "1 of 3"`, and no part of the title (F-1011).
      Claude Code's own question (`AskUserQuestion`, F-230) is one too: its question is the
      title, each option's description a `detail` line (`"<label>: <description>"`), its
      free-text option ("Type something.") left out of `options`, which no press answers, and
      `numbers:` each option's number as drawn, so `option_keys/2` counts the one left out.
      2.1.354's permission menu for a call auto mode can't check is one too (F-996): its
      options, "No" then "Yes", have no numbers, so they are read by those labels alone. So is
      the dialog "Auto mode can't check actions in this session" (F-1007), whose one option,
      "Stay in auto mode", is its Enter; its shift+tab is no option. So is 2.1.322's WebFetch
      menu, which draws no footer: it is read by its last option, with no box under it.
      A permission menu that says itself that it does not show all of the call's text has
      `withheld:` too (F-1014): `:all` when a sentence of Claude Code's stands in place of a text,
      `:part` when a line of it is cut. WebFetch's menu says nothing, so a line of its call that
      ends in `…` is only `:maybe`. The sentence stays a line of `detail`.
      While a person's text is in the box, 2.1.354's numbered menu marks no option and takes no
      key: `selected` is nil, and it has `text_in_box: true` (F-1025), without the text. 2.1.322
      draws nothing of it, and its menu takes the keys;
    * `%{state: :exited}`: Claude Code has exited.

  A screen the release's reading cannot place, or places only by a guess, is unrecognized: a
  box whose further lines are not at the release's indent, a dialog of an unknown kind,
  options with no one selected or a label twice. An idle box with text in it is never
  unrecognized, so an unrecognized screen holds no typed text the release draws as captured. This module starts no process and reads no file.

  Nothing it reads depends on the pane's width: a rule is a line of `─` alone, however long, and
  the rule above the box may carry the session's name (`──── name ─`, a session started with
  `--name`). A person who attaches to a viewer redraws it at their own width, so the same
  session is read at 80 columns and at 400 (F-153's new-2).

  A side panel drawn at the screen's right (the reading's `side_panel`, F-679) is cut off
  before any of this: only its whole shape is one, the main column left of its edge is read as
  if no panel were drawn, and nothing right of the edge is read. A screen that starts like a
  panel and is not one in full is unrecognized.
  """

  alias CodingAgentFramework.Screen.Reading

  @type box :: :empty | {:text, String.t()} | {:lines, [String.t(), ...]}
  @type t ::
          %{
            required(:state) => :idle,
            required(:box) => box,
            optional(:error) => String.t(),
            optional(:login) => :success
          }
          | %{state: :logged_out, reason: :expired | :logged_out}
          | %{
              required(:state) => :running,
              optional(:login) => :success,
              optional(:retrying) => true,
              optional(:compacting) => %{elapsed_s: non_neg_integer | nil}
            }
          | %{
              required(:state) => :dialog,
              required(:kind) => atom,
              required(:options) => [String.t()],
              required(:selected) => String.t(),
              optional(:title) => String.t(),
              optional(:detail) => [String.t()],
              optional(:count) => String.t(),
              optional(:withheld) => :all | :part | :maybe,
              optional(:paths) => [String.t()],
              optional(:numbers) => %{String.t() => pos_integer},
              optional(:shortened) => [String.t()]
            }
          | %{state: :usage_limit_wait, at: String.t() | nil}
          | %{state: :exited}

  @doc """
  Places `capture` in one state, read as Claude Code `release` draws it.

  Answers `{:ok, screen}`, `{:unknown, {:unrecognized, release}}` for a screen it cannot place,
  or `{:refused, {:unknown_release, release}}` for a release with no reading.
  """
  @spec read(String.t(), String.t()) ::
          {:ok, t}
          | {:unknown, {:unrecognized, String.t()}}
          | {:refused, {:unknown_release, term}}
  def read(capture, release) when is_binary(capture) do
    with {:ok, reading} <- reading(release),
         {:ok, lines, typed} <- lines(capture, reading),
         {:ok, screen} <- place(lines, typed, reading) do
      {:ok, screen}
    else
      :no_reading -> {:refused, {:unknown_release, release}}
      :error -> {:unknown, {:unrecognized, release}}
    end
  end

  @doc ~S"""
  The permission menu of `capture` that is taller than its pane (F-1014), which `read/2` can't place:
  its title and its upper rule are above the screen. `{:ok, menu}` has what stands:

    - `rows`, those of the call's text as drawn, blank ones left out. The text ends at the last rule of
      `╌`. With no such rule on the screen `rows` is empty: a hook's reason under it is no text of the
      call;
    - `question`, the menu's last question, its rows joined by a space;
    - `options`, `selected` and, when the menu says it, `withheld`, as `read/2` gives them.

  `:none` for any other screen, one that `read/2` places among them. Refused as `read/2` for a release
  with no reading.

      iex> rows = [" │ ls b", "╌╌╌╌", " Do you want to proceed?", " ❯ 1. Yes", "   2. No"]
      iex> cut = &CodingAgentFramework.Screen.cut_menu(Enum.join(rows ++ &1, "\n"), "2.1.322")
      iex> cut.([" Esc to cancel · Tab to amend"])
      {:ok, %{rows: [" │ ls b"], question: "Do you want to proceed?", options: ["Yes", "No"], selected: "Yes"}}
      iex> cut.([])
      :none
  """
  @spec cut_menu(String.t(), String.t()) ::
          {:ok,
           %{
             required(:rows) => [String.t()],
             required(:question) => String.t(),
             required(:options) => [String.t()],
             required(:selected) => String.t(),
             optional(:withheld) => :all | :part
           }}
          | :none
          | {:refused, {:unknown_release, term}}
  def cut_menu(capture, release) when is_binary(capture) do
    with {:ok, reading} <- reading(release),
         {:ok, lines, _typed} <- lines(capture, reading) do
      cut(lines, reading)
    else
      :no_reading -> {:refused, {:unknown_release, release}}
      :error -> :none
    end
  end

  @doc ~S"""
  The side question's panel in `capture` (F-1100): what `/btw <question>` opens, drawn under a
  rule of `▔` in place of the input box. Escape closes it, and it takes every other key.
  `{:ok, panel}` has:

    - `answer`, `:pending` while Claude Code still answers, `:drawn` once the answer stands, and
      `:failed` once the request failed, with its error drawn in the answer's place;
    - `question`, the question as drawn, so a caller tells its own panel from a person's.

  `:none` for any other screen. `read/2` calls the panel unrecognized: it hides the input box
  and the footer, so nothing on the screen says whether a turn runs behind it. Refused
  `{:unknown_command, "/btw"}` for a release whose panel no capture shows, and as `read/2` for
  one with no reading.

      iex> panel = &Enum.join(["▔▔▔▔", "  /btw Say only OK." | &1], "\n")
      iex> pending = panel.(["    ✽ Answering…", "  esc to close"])
      iex> CodingAgentFramework.Screen.side_question(pending, "2.1.358")
      {:ok, %{answer: :pending, question: "Say only OK."}}
      iex> drawn = panel.(["    OK", "  c to copy · f to fork · esc to close"])
      iex> CodingAgentFramework.Screen.side_question(drawn, "2.1.358")
      {:ok, %{answer: :drawn, question: "Say only OK."}}
      iex> CodingAgentFramework.Screen.side_question(drawn, "2.1.354")
      {:refused, {:unknown_command, "/btw"}}
  """
  @spec side_question(String.t(), String.t()) ::
          {:ok, %{answer: :pending | :drawn | :failed, question: String.t()}}
          | :none
          | {:refused, {:unknown_release, term} | {:unknown_command, String.t()}}
  def side_question(capture, release) when is_binary(capture) do
    case reading(release) do
      {:ok, %{side_question: panel}} -> capture |> plain_lines() |> side_question_panel(panel)
      {:ok, _reading} -> {:refused, {:unknown_command, "/btw"}}
      :no_reading -> {:refused, {:unknown_release, release}}
    end
  end

  # Under its rule the question comes first and the hints last; what stands between is the
  # spinner, or the answer, whose own words say nothing of the panel's state.
  defp side_question_panel(lines, panel) do
    with {:ok, _, [first | rest]} <- split_at_last_rule(lines, &dialog_rule?(&1, panel)),
         "/btw " <> question <- String.trim_leading(first),
         {between, [hints]} <- Enum.split(rest, -1),
         {:ok, answer} <- side_answer(between, String.trim(hints), panel) do
      {:ok, %{answer: answer, question: question}}
    else
      _ -> :none
    end
  end

  defp side_answer(between, hints, panel) do
    cond do
      hints in panel.drawn -> {:ok, :drawn}
      hints == panel.failed -> {:ok, :failed}
      hints == panel.pending and Enum.any?(between, &(&1 =~ panel.spinner)) -> {:ok, :pending}
      true -> :error
    end
  end

  @doc ~S"""
  What `capture` shows of typed command `command`, one the release's reading names (F-233,
  `"/reload-plugins"`), for the caller that typed it. Only an idle screen with an empty box is
  read: the command was sent. `above` is every line above the box, so the caller tells a
  result drawn after its Enter from one drawn before. `result` is the command's result line,
  its `⎿` dropped, when the last prompt echoed above the box is that command and the line under
  the echo is its result; else nil.

      iex> rule = String.duplicate("─", 20)
      iex> capture = "❯ /reload-plugins\n  ⎿  Reloaded: 1 plugin\n#{rule}\n❯ \n#{rule}\n"
      iex> CodingAgentFramework.Screen.result(capture, "2.1.322", "/reload-plugins")
      {:ok, %{result: "Reloaded: 1 plugin", above: ["❯ /reload-plugins", "  ⎿  Reloaded: 1 plugin"]}}
      iex> CodingAgentFramework.Screen.result(capture, "2.1.322", "/compact")
      {:refused, {:unknown_command, "/compact"}}

  Refused `{:screen, reading}` for any other screen, and as `read/2`.
  """
  @spec result(String.t(), String.t(), String.t()) ::
          {:ok, %{result: String.t() | nil, above: [String.t()]}}
          | {:refused, term}
          | {:unknown, {:unrecognized, String.t()}}
  def result(capture, release, command) when is_binary(capture) do
    with {:ok, reading} <- reading(release),
         {:ok, pattern} <- command(reading, command),
         {:ok, line, above} <- under_echo(capture, release, reading, command) do
      {:ok, %{result: line && command_result(line, pattern), above: above}}
    else
      :no_reading -> {:refused, {:unknown_release, release}}
      other -> other
    end
  end

  # A command with arguments (`/model haiku`) is known by its first word.
  defp command(reading, command) do
    [word | _] = String.split(command, " ", parts: 2)

    case Map.fetch(Map.get(reading, :commands, %{}), word) do
      {:ok, c} -> {:ok, c}
      :error -> {:refused, {:unknown_command, command}}
    end
  end

  defp command_result(line, pattern) do
    if Regex.match?(pattern, line),
      do: line |> String.trim_leading() |> String.replace_prefix("⎿", "") |> String.trim_leading()
  end

  @doc ~S"""
  What `capture` shows of `/mcp reconnect <server>` typed (F-781), `server` a name or `:all`.
  As `result/3`, only an idle screen with an empty box is read, and only the first line under
  the last echoed prompt, when that prompt is this command. `result` is:

    * by name, `{:reconnected, name}`, `{:failed, name}` or `{:no_server, name}`, only when the
      line names `server`, so the line of a reconnect of another server is never this one's;
    * for `:all`, `:reconnected` when every server it tried came back, `{:failed, connected,
      of}` when some did not (the line gives counts and names none), or `:none_needed`;
    * `{:line, line}` for a line the release's wording does not know, or that names another
      server: never a guess;
    * nil while no line is under the echo.

  `above` is as `result/3`'s. Refused `{:unknown_command, "/mcp reconnect"}` for a release
  whose reading has no `mcp_reconnect` wording, and as `result/3`.

      iex> rule = String.duplicate("─", 20)
      iex> line = "  ⎿ \u00a0Reconnected to slow"
      iex> capture = "❯ /mcp reconnect slow\n#{line}\n#{rule}\n❯\u00a0\n#{rule}\n"
      iex> {:ok, %{result: result}} = CodingAgentFramework.Screen.reconnect(capture, "2.1.354", "slow")
      iex> result
      {:reconnected, "slow"}
      iex> CodingAgentFramework.Screen.reconnect(capture, "2.1.322", "slow")
      {:refused, {:unknown_command, "/mcp reconnect"}}
  """
  @spec reconnect(String.t(), String.t(), String.t() | :all) ::
          {:ok, %{result: term, above: [String.t()]}}
          | {:refused, term}
          | {:unknown, {:unrecognized, String.t()}}
  def reconnect(capture, release, server) when is_binary(capture) do
    typed = "/mcp reconnect " <> if(server == :all, do: "all", else: server)

    with {:ok, reading} <- reading(release),
         {:ok, wording} <- reconnect_wording(reading),
         {:ok, line, above} <- under_echo(capture, release, reading, typed) do
      {:ok, %{result: line && reconnect_result(line, wording, server), above: above}}
    else
      :no_reading -> {:refused, {:unknown_release, release}}
      other -> other
    end
  end

  defp reconnect_wording(reading) do
    case Map.fetch(reading, :mcp_reconnect) do
      {:ok, wording} -> {:ok, wording}
      :error -> {:refused, {:unknown_command, "/mcp reconnect"}}
    end
  end

  defp reconnect_result(line, wording, :all) do
    case Regex.named_captures(wording.counts, line) do
      %{"connected" => n, "of" => of} when n == of -> :reconnected
      %{"connected" => n, "of" => of} -> {:failed, String.to_integer(n), String.to_integer(of)}
      nil -> if Regex.match?(wording.none_needed, line), do: :none_needed, else: {:line, line}
    end
  end

  defp reconnect_result(line, wording, server) do
    Enum.find_value(wording.server, {:line, line}, fn {outcome, pattern} ->
      if Regex.named_captures(pattern, line) == %{"server" => server}, do: {outcome, server}
    end)
  end

  # The first line under the last echoed prompt of an idle screen with an empty box, when that
  # prompt is `typed` and the line is not blank, else nil; and the lines above the box.
  defp under_echo(capture, release, reading, typed) do
    case read(capture, release) do
      {:ok, %{state: :idle, box: :empty}} ->
        # An idle box sits between two rules, so both splits find one.
        {:ok, lines, _} = lines(capture, reading)
        {:ok, above, _} = split_at_last_rule(lines)
        {:ok, before, _} = split_at_last_rule(above, &upper?(&1, reading))
        {:ok, echoed(before, typed), before}

      {:ok, screen} ->
        {:refused, {:screen, screen}}

      other ->
        other
    end
  end

  defp echoed(before, typed) do
    at =
      before
      |> Enum.with_index()
      |> Enum.filter(fn {line, _} -> String.starts_with?(line, "❯ ") end)
      |> List.last()

    with {echo, i} <- at,
         true <- echo == "❯ " <> typed,
         line when is_binary(line) <- Enum.at(before, i + 1),
         false <- String.trim(line) == "" do
      line
    else
      _ -> nil
    end
  end

  @doc ~S"""
  Whether a `:model_switch` dialog, with its Yes selected, switches to `model`, a word a
  `/model` takes: an alias (`haiku`) or a model id (`claude-haiku-5-5`). The dialog names the
  model as Claude Code shows it ("Haiku 5.5"); that name, in lower case with its spaces and dots
  as dashes (`haiku-5-5`), names `model` when one of the two is a run of the other's
  dash-separated parts. Any other dialog, a Yes not selected, or a name that does not map to
  `model` is refused, naming what was shown: such a dialog is never pressed (F-796).

      iex> screen = %{state: :dialog, kind: :model_switch,
      ...>   options: ["Yes, switch to Haiku 5.5", "No, go back"], selected: "Yes, switch to Haiku 5.5"}
      iex> CodingAgentFramework.Screen.switch_to(screen, "claude-haiku-5-5")
      {:ok, "Haiku 5.5"}
      iex> CodingAgentFramework.Screen.switch_to(screen, "haiku")
      {:ok, "Haiku 5.5"}
      iex> CodingAgentFramework.Screen.switch_to(screen, "opus")
      {:refused, {:model_switch, "Haiku 5.5"}}
  """
  @spec switch_to(t, String.t()) ::
          {:ok, String.t()} | {:refused, {:model_switch, String.t() | nil} | :no_dialog}
  def switch_to(%{state: :dialog, kind: :model_switch} = screen, model) do
    name = switch_name(screen)

    cond do
      name == nil or screen.selected != hd(screen.options) -> {:refused, {:model_switch, name}}
      names_model?(name, model) -> {:ok, name}
      true -> {:refused, {:model_switch, name}}
    end
  end

  def switch_to(_screen, _model), do: {:refused, :no_dialog}

  @doc """
  The model a `:model_switch` dialog's Yes, its first option, names as Claude Code shows it, or
  nil for any other screen or a first option that is not "Yes, switch to <name>".

      iex> CodingAgentFramework.Screen.switch_name(%{state: :dialog, kind: :model_switch,
      ...>   options: ["Yes, switch to Haiku 5.5", "No, go back"], selected: "No, go back"})
      "Haiku 5.5"
      iex> CodingAgentFramework.Screen.switch_name(%{state: :idle})
      nil
  """
  @spec switch_name(t | map) :: String.t() | nil
  def switch_name(%{state: :dialog, kind: :model_switch, options: [yes | _]}) do
    case Regex.run(~r/\AYes, switch to (.+)\z/u, yes) do
      [_, name] -> name
      nil -> nil
    end
  end

  def switch_name(_screen), do: nil

  # An alias (`opus`) names every version of its family: the shown name's first word. An id
  # names one version: past `claude-` and before a date of 8 digits, it is the shown name
  # whole, so `claude-opus-5-6` never matches "Opus 5" and `claude-opus-5` never "Opus 5.6".
  defp names_model?(name, model) do
    shown = name |> String.downcase() |> String.replace(~r/[\s.]+/u, "-")
    asked = String.downcase(model)

    if asked =~ ~r/\A[a-z]+\z/ do
      shown == asked or String.starts_with?(shown, asked <> "-")
    else
      case Regex.run(~r/\A(?:claude-)?(.+?)(?:-\d{8})?\z/, asked) do
        [_, version] -> version == shown
        nil -> false
      end
    end
  end

  @doc """
  The keys that move a dialog's selection from its selected option to the one labeled `label`:
  a list of `"Down"` or of `"Up"`, empty when that option is already selected.

      iex> screen = %{state: :dialog, kind: :trust, options: ["No", "Yes"], selected: "No"}
      iex> CodingAgentFramework.Screen.option_keys(screen, "Yes")
      {:ok, ["Down"]}
      iex> CodingAgentFramework.Screen.option_keys(screen, "Maybe")
      {:refused, {:no_option, "Maybe"}}
  """
  @spec option_keys(t, String.t()) ::
          {:ok, [String.t()]}
          | {:refused, {:no_option, String.t()} | :no_dialog | :text_in_box}
  # Its box holds a person's text, so it takes no key (F-1025).
  def option_keys(%{state: :dialog, text_in_box: true}, _label), do: {:refused, :text_in_box}

  # A dialog that leaves an option out (Claude Code's own question, F-230) counts by the numbers
  # drawn, since the marker crosses the option left out.
  def option_keys(
        %{state: :dialog, options: options, selected: selected, numbers: numbers},
        label
      ) do
    case {label in options && numbers[label], numbers[selected]} do
      {to, _} when not is_integer(to) -> {:refused, {:no_option, label}}
      {_, nil} -> {:refused, {:no_option, selected}}
      {to, from} when to >= from -> {:ok, List.duplicate("Down", to - from)}
      {to, from} -> {:ok, List.duplicate("Up", from - to)}
    end
  end

  def option_keys(%{state: :dialog, options: options, selected: selected}, label) do
    case {Enum.find_index(options, &(&1 == label)), Enum.find_index(options, &(&1 == selected))} do
      {nil, _} -> {:refused, {:no_option, label}}
      {_, nil} -> {:refused, {:no_option, selected}}
      {to, from} when to >= from -> {:ok, List.duplicate("Down", to - from)}
      {to, from} -> {:ok, List.duplicate("Up", from - to)}
    end
  end

  def option_keys(_screen, _label), do: {:refused, :no_dialog}

  @doc """
  The tmux key that redraws the screen of Claude Code `release` and keeps the box's text (its
  reading's `redraw`), or nil when no capture of the release showed one. The `Inlet` sends it
  once per spell of a pane that reads unrecognized (F-548).

      iex> CodingAgentFramework.Screen.redraw_key("2.1.322")
      {:ok, "C-l"}
      iex> CodingAgentFramework.Screen.redraw_key("0.0.1")
      {:refused, {:unknown_release, "0.0.1"}}
  """
  @spec redraw_key(String.t() | nil) :: {:ok, String.t() | nil} | {:refused, term}
  def redraw_key(release) do
    case reading(release) do
      {:ok, reading} -> {:ok, reading.redraw}
      :no_reading -> {:refused, {:unknown_release, release}}
    end
  end

  @doc """
  A reading of Claude Code `release` as a settle compares it (F-664): each countdown clock in a
  dialog's `detail` (its reading's `countdown`) put as `…`. 2.1.322's auto mode confirm counts
  down to an automatic denial and draws the clock again every second, as often as the
  `Inlet`'s settle; the clock moves no marker, so its draw is no change a press waits out. Any
  other reading answers as it is.

      iex> line = "⚠ Claude Code will automatically block this request in 1:56, to avoid it"
      iex> {:ok, %{detail: [still]}} =
      ...>   CodingAgentFramework.Screen.still(%{state: :dialog, detail: [line]}, "2.1.322")
      iex> still
      "⚠ Claude Code will automatically block this request in …, to avoid it"
      iex> CodingAgentFramework.Screen.still(%{state: :idle}, "0.0.1")
      {:refused, {:unknown_release, "0.0.1"}}
  """
  @spec still(map, String.t() | nil) :: {:ok, map} | {:refused, term}
  def still(screen, release) do
    case {reading(release), screen} do
      {:no_reading, _} ->
        {:refused, {:unknown_release, release}}

      {{:ok, %{countdown: clock}}, %{state: :dialog, detail: detail}} ->
        {:ok, %{screen | detail: Enum.map(detail, &Regex.replace(clock, &1, "\\1…"))}}

      {{:ok, _}, screen} ->
        {:ok, screen}
    end
  end

  @doc """
  Whether `later` shows the dialog that `earlier` read, both of Claude Code `release` (F-1094). They
  are equal but for a clock (`still/2`), or `later` lacks only the sentence of the countdown, which
  2.1.358 takes away at the first key that moves the marker. It never puts it back, so a `later`
  that alone has the sentence is another dialog. Only the sentence's own place counts, right above
  the question, so a call whose command holds the same words is not taken for another call.

      iex> note = "⚠ Claude Code will automatically block this request in 1:53, to avoid holding up an unattended session"
      iex> asks = ["touch a", "Auto mode needs your confirmation for this command."]
      iex> counted = %{state: :dialog, detail: asks ++ [note, "Do you want to proceed?"]}
      iex> moved = %{counted | detail: asks ++ ["Do you want to proceed?"]}
      iex> CodingAgentFramework.Screen.same?(counted, moved, "2.1.358")
      true
      iex> CodingAgentFramework.Screen.same?(moved, counted, "2.1.358")
      false
  """
  @spec same?(map, map, String.t() | nil) :: boolean
  def same?(earlier, later, release) do
    case {still(earlier, release), still(later, release)} do
      {{:ok, same}, {:ok, same}} -> true
      {{:ok, earlier}, {:ok, later}} -> unannounced(earlier, release) == {:ok, later}
      _ -> earlier == later
    end
  end

  @doc """
  Whether a dialog of Claude Code `release` shows a countdown whose sentence goes away at the first
  key that moves the marker (F-1094, `same?/3`).

      iex> CodingAgentFramework.Screen.announced?(%{state: :dialog, detail: ["Proceed?"]}, "2.1.358")
      false
  """
  @spec announced?(map, String.t() | nil) :: boolean
  def announced?(screen, release) do
    case still(screen, release) do
      {:ok, screen} -> unannounced(screen, release) != :none
      _ -> false
    end
  end

  # The dialog without that sentence, or `:none` when it has none.
  defp unannounced(%{detail: [_ | _] = detail} = screen, release) do
    with {:ok, %{countdown_note: note}} <- reading(release),
         [question | above] = Enum.reverse(detail),
         {:ok, above} <- drop_note(above, note.text, []),
         true <- Enum.any?(above, &String.starts_with?(&1, note.under)) do
      {:ok, %{screen | detail: Enum.reverse(above, [question])}}
    else
      _ -> :none
    end
  end

  defp unannounced(_screen, _release), do: :none

  # The lines above the question, the last first. A narrow pane wraps the sentence.
  defp drop_note([line | above], text, under) do
    lines = [line | under]
    drawn = Enum.join(lines, " ")

    cond do
      drawn == text -> {:ok, above}
      String.ends_with?(text, " " <> drawn) -> drop_note(above, text, lines)
      true -> :none
    end
  end

  defp drop_note([], _text, _under), do: :none

  @typedoc "What a pane shows its agent doing, as `activity/2` reads it."
  @type activity :: %{
          state: :working | :idle,
          why: String.t() | nil,
          verb: String.t() | nil,
          elapsed_s: non_neg_integer | nil,
          tokens_down: non_neg_integer | nil,
          tool: String.t() | nil,
          compacting: boolean
        }

  @doc ~S"""
  What `capture` shows the agent doing, read as `release` draws it (F-750): `:working` while a
  turn runs (`read/2`'s `:running`), else `:idle`, with `why` the state that is not a plain
  ended turn (`"error"`, `"dialog"`, `"usage_limit_wait"`, `"logged_out"`, `"expired"`,
  `"exited"`). A turn that runs reads its spinner by the release's `activity` reading: `verb`,
  and from what its parentheses hold `elapsed_s` and `tokens_down`; and `tool`, a tool's line
  drawn as it runs in the block above the spinner. Each is nil when the screen does not draw it.
  `compacting` is true while the spinner is a compaction's (F-884), whose words are the release's,
  so a reader never compares `verb`. A retry line in the spinner's place reads false.
  Answers as `read/2` for a screen it cannot place.

      iex> rule = String.duplicate("─", 20)
      iex> CodingAgentFramework.Screen.activity("✳ Ionizing… (4s)\n#{rule}\n❯ \n#{rule}\n", "2.1.322")
      {:ok, %{state: :working, why: nil, verb: "Ionizing", elapsed_s: 4, tokens_down: nil,
        tool: nil, compacting: false}}
  """
  @spec activity(String.t(), String.t()) ::
          {:ok, activity}
          | {:unknown, {:unrecognized, String.t()}}
          | {:refused, {:unknown_release, term}}
  def activity(capture, release) when is_binary(capture) do
    with {:ok, screen} <- read(capture, release),
         {:ok, reading} <- reading(release),
         {:ok, lines, _typed} <- lines(capture, reading) do
      {:ok,
       Map.merge(
         %{verb: nil, elapsed_s: nil, tokens_down: nil, tool: nil, compacting: false},
         doing(screen, lines, reading)
       )}
    end
  end

  defp doing(%{state: :running}, lines, %{activity: parts} = reading) do
    with {:ok, above, _below} <- split_at_last_rule(lines),
         {:ok, before, _box} <- split_at_last_rule(above, &upper?(&1, reading)) do
      {head, _under, earlier} = last_block(before)

      tail =
        earlier |> Enum.reverse() |> Enum.take_while(&(&1 == "" or String.starts_with?(&1, " ")))

      tool =
        Enum.find_value(
          tail,
          &(parts.tool |> Regex.run(&1, capture: :all_but_first) |> hd_or_nil())
        )

      Map.merge(%{state: :working, why: nil, tool: tool}, spinner(head, parts))
    else
      :error -> %{state: :working, why: nil}
    end
  end

  defp doing(%{state: :running}, _lines, _reading), do: %{state: :working, why: nil}
  defp doing(%{state: :idle, error: _}, _lines, _reading), do: %{state: :idle, why: "error"}
  defp doing(%{state: :idle}, _lines, _reading), do: %{state: :idle, why: nil}
  defp doing(%{state: :logged_out, reason: r}, _, _), do: %{state: :idle, why: Atom.to_string(r)}
  defp doing(%{state: state}, _lines, _reading), do: %{state: :idle, why: Atom.to_string(state)}

  # The spinner's verb, and from its parentheses, each part between ` · `, the time and tokens.
  defp spinner(head, parts) do
    case Regex.run(parts.spinner, head, capture: :all_but_first) do
      [verb | inside] ->
        inside = inside |> List.first("") |> String.split(" · ")

        %{
          verb: verb,
          compacting: verb == parts.compacting,
          elapsed_s:
            Enum.find_value(
              inside,
              &seconds(Regex.run(parts.elapsed, &1, capture: :all_but_first))
            ),
          tokens_down:
            Enum.find_value(inside, &tokens(Regex.run(parts.tokens, &1, capture: :all_but_first)))
        }

      nil ->
        %{}
    end
  end

  defp seconds([h, m, s]), do: (count(h) * 60 + count(m)) * 60 + count(s)

  defp seconds(_none), do: nil

  defp count(""), do: 0
  defp count(digits), do: String.to_integer(digits)

  defp tokens([n, k]),
    do:
      round(
        String.to_float(if(n =~ ".", do: n, else: n <> ".0")) * if(k == "k", do: 1000, else: 1)
      )

  defp tokens(_none), do: nil

  defp hd_or_nil([one | _]), do: one
  defp hd_or_nil(_none), do: nil

  @escape ~r{\e\[[0-?]*[ -/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)}
  @cursor_on_dim ~r/\e\[7m\X\e\[(?:0;)?2m/u

  @doc """
  The reading of `release` (`Screen.Reading`), for a reader beside `read/2` such as
  `Screen.Partial`, or `:no_reading` when no module reads that release.

      iex> CodingAgentFramework.Screen.reading("0.0.1")
      :no_reading
  """
  @spec reading(term) :: {:ok, Reading.t()} | :no_reading
  def reading(release) when is_binary(release) do
    # Only a version string reaches Module.concat, so the atoms it makes stay few.
    with true <- Regex.match?(~r/\A\d{1,4}\.\d{1,4}\.\d{1,4}\z/, release),
         module = Module.concat(Reading, "V" <> String.replace(release, ".", "_")),
         true <- Code.ensure_loaded?(module) and function_exported?(module, :reading, 0) do
      {:ok, module.reading()}
    else
      false -> :no_reading
    end
  end

  def reading(_release), do: :no_reading

  # Each line with its escapes dropped, and each as typed: with the runs drawn dim dropped too,
  # for the input line (a prompt suggestion is drawn dim). Trailing spaces say nothing, and a
  # capture with escapes keeps some that one without drops. A side panel's column is cut off
  # first; a screen that starts like one and is not one in full is `:error`.
  defp lines(capture, reading) do
    raw = String.split(capture, "\n")
    lines = plain_lines(capture)

    with {:ok, raw} <- beside_panel(Enum.take(raw, length(lines)), lines, reading) do
      lines = raw |> Enum.map(&plain/1) |> drop_trailing_blanks()
      {:ok, lines, raw |> Enum.take(length(lines)) |> Enum.map(&(&1 |> undim() |> plain()))}
    end
  end

  # A side panel at the screen's right (F-679's capture): its edge in one column on every line,
  # its close mark alone right of the edge on the first line and its source picker on the
  # second. Only that whole shape is a panel. The main column is the text left of the edge, as
  # if no panel were drawn; nothing right of it is read. A first line that ends in the close
  # mark after an edge, on a screen of any other shape, cannot be placed.
  #
  # An idle screen (F-682's capture) draws the box's rows under the panel, at the full width:
  # the box's upper rule, its lines, its lower rule and the footer. So the edge holds on every
  # line down to a rule wider than the main column, and those rows hold a second full rule.
  # They are read whole. Any other line that breaks the edge cannot be placed.
  defp beside_panel(raw, [first, second | _] = lines, %{side_panel: panel} = reading) do
    case panel_edge(first, panel) do
      nil ->
        {:ok, raw}

      at ->
        {beside, below} = Enum.split_while(lines, &(String.at(&1, at) == panel.edge))

        with true <- Regex.match?(panel.source, right_of(second, at)),
             true <- box_below?(below, at, reading) do
          {cut, whole} = Enum.split(raw, length(beside))
          {:ok, Enum.map(cut, &take_visible(&1, at)) ++ whole}
        else
          false -> :error
        end
    end
  end

  defp beside_panel(raw, _lines, _reading), do: {:ok, raw}

  defp box_below?([], _at, _reading), do: true

  defp box_below?([upper | rows], at, reading) do
    full_rule?(upper, at, reading.named_rule) and Enum.any?(rows, &full_rule?(&1, at, nil))
  end

  # A rule of `─` (or, for the box's upper rule, one with the session's name) past the edge.
  defp full_rule?(line, at, named) do
    String.length(line) > at + 1 and
      (Regex.match?(~r/\A─+\z/u, line) or (named != nil and Regex.match?(named, line)))
  end

  # The column of the last edge on `line` with only the close mark right of it.
  defp panel_edge(line, panel) do
    line
    |> String.graphemes()
    |> Enum.with_index()
    |> Enum.filter(fn {g, _} -> g == panel.edge end)
    |> Enum.map(&elem(&1, 1))
    |> List.last()
    |> case do
      nil -> nil
      at -> if right_of(line, at) == panel.close, do: at
    end
  end

  defp right_of(line, at), do: line |> String.slice((at + 1)..-1//1) |> String.trim()

  # The first `count` columns of a line drawn with escapes: each escape is kept and takes none.
  defp take_visible(line, count) do
    @escape
    |> Regex.split(line, include_captures: true)
    |> Enum.reduce_while({[], count}, fn part, {kept, left} ->
      cond do
        Regex.match?(@escape, part) ->
          {:cont, {[part | kept], left}}

        left == 0 ->
          {:halt, {kept, 0}}

        true ->
          {:cont, {[String.slice(part, 0, left) | kept], left - min(String.length(part), left)}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.join()
  end

  defp plain_lines(capture),
    do: capture |> String.split("\n") |> Enum.map(&plain/1) |> drop_trailing_blanks()

  defp plain(line), do: line |> String.replace(@escape, "") |> String.trim_trailing(" ")

  # The line with every run drawn dim (SGR 2, up to a reset, SGR 0 or 22) dropped; its other
  # escapes stay, for `plain/1`. The cursor drawn in reverse (SGR 7) on a dim run's first letter
  # is part of that run: 2.1.354 draws its placeholder so (`api-error-500.ansi`).
  defp undim(line) do
    ~r/\e\[([0-9;]*)m/
    |> Regex.split(Regex.replace(@cursor_on_dim, line, "\e[2m"), include_captures: true)
    |> Enum.reduce({[], false}, fn part, {kept, dim} ->
      case Regex.run(~r/\A\e\[([0-9;]*)m\z/, part) do
        [_, params] -> {kept, dim(String.split(params, ";"), dim)}
        nil -> {if(dim, do: kept, else: [part | kept]), dim}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.join()
  end

  # An SGR's parameters in order; a color's own (38, 48 or 58, then 5;n or 2;r;g;b) are no dim.
  defp dim([], dim), do: dim
  defp dim([p | rest], _dim) when p in ["", "0", "22"], do: dim(rest, false)
  defp dim(["2" | rest], _dim), do: dim(rest, true)
  defp dim([c, "5", _ | rest], dim) when c in ["38", "48", "58"], do: dim(rest, dim)
  defp dim([c, "2", _, _, _ | rest], dim) when c in ["38", "48", "58"], do: dim(rest, dim)
  defp dim([_ | rest], dim), do: dim(rest, dim)

  # A dialog drawn in place of the box comes first, then a new account's onboarding screen, then
  # a menu no rule names, which may be drawn above the box, then the box.
  defp place(lines, typed, reading) do
    with :error <- exited(lines, reading),
         :error <- dialog(lines, reading),
         :error <- first_run(lines, reading),
         :none <- menu(lines, reading),
         :none <- menu_behind_text(lines, typed, reading) do
      boxed(lines, typed, reading)
    end
  end

  # A new account's onboarding screen (F-499), under its title, the last line that reads it. It
  # has no box under it, so a title the agent's own output prints above a box is never one.
  defp first_run(lines, reading) do
    Enum.find_value(Map.get(reading, :first_run, []), :error, fn kind ->
      with {:ok, above, below} <- under_title(lines, kind.title),
           false <- Enum.any?(below, &upper?(&1, reading)),
           {:ok, screen} <- first_run_screen(above, below, kind) do
        {:ok, Map.put(screen, :state, :dialog)}
      else
        _ -> nil
      end
    end)
  end

  # A picker: its intro just above the title, then a line of help, a blank line, and two or
  # more options with one marked and no label twice, then a blank line or the screen's end.
  defp first_run_screen(above, below, %{option: option, intro: intro} = kind) do
    rest = below |> Enum.drop_while(&(&1 != "")) |> Enum.drop_while(&(&1 == ""))
    {run, after_run} = Enum.split_while(rest, &Regex.match?(option, &1))
    parsed = Enum.map(run, &Regex.run(option, &1, capture: :all_but_first))
    labels = Enum.map(parsed, &List.last/1)

    with true <- above == intro and length(run) >= 2 and Enum.uniq(labels) == labels,
         true <- List.first(after_run, "") == "",
         [selected] <- for([mark, label] <- parsed, mark == "❯", do: label) do
      {:ok, %{kind: kind.kind, options: labels, selected: selected}}
    else
      _ -> :error
    end
  end

  # Notes answered by Enter: the footer is the last line, and its words the one option.
  defp first_run_screen(_above, below, %{footer: footer} = kind) do
    if below |> drop_trailing_blanks() |> List.last("") |> String.trim() == footer,
      do: {:ok, %{kind: kind.kind, options: [footer], selected: footer}},
      else: :error
  end

  # The lines under the last line that reads `title`, and the nearest line above it that is not
  # blank, trimmed.
  defp under_title(lines, title) do
    case lines |> Enum.reverse() |> Enum.find_index(&(String.trim(&1) == title)) do
      nil ->
        :error

      from_end ->
        at = length(lines) - 1 - from_end
        above = lines |> Enum.take(at) |> Enum.reverse() |> Enum.find("", &(&1 != ""))
        {:ok, String.trim(above), Enum.drop(lines, at + 1)}
    end
  end

  defp boxed(lines, typed, reading) do
    case split_at_last_rule(lines) do
      {:ok, above, below} -> box(above, below, typed, reading)
      :error -> :error
    end
  end

  defp exited(lines, %{exited: exited, resume: resume}) do
    case Enum.take(lines, -2) do
      [^exited, command] -> if String.starts_with?(command, resume), do: {:ok, %{state: :exited}}
      _ -> nil
    end || :error
  end

  # The box sits between two rules; its footer, under the lower one, is the last thing drawn.
  # The upper rule carries the session's name when it has one (`--name`).
  defp box(above, footer, typed, reading) do
    with {:ok, before, [first | _] = inside} <- split_at_last_rule(above, &upper?(&1, reading)),
         true <- first == reading.prompt or String.starts_with?(first, reading.box) do
      # The box's line as typed: a prompt suggestion, drawn dim, is not in it.
      first = Enum.at(typed, length(before) + 1, first)

      wait =
        Enum.find_value(
          footer,
          &Regex.run(reading.wait, String.trim(&1), capture: :all_but_first)
        )

      {head, under, rest} = last_block(before)

      cond do
        wait ->
          {:ok, %{state: :usage_limit_wait, at: wait_time(wait)}}

        Enum.any?(footer, &String.contains?(&1, reading.running)) or runs?(head, reading) ->
          login({:ok, running(head, reading)}, before, reading)

        length(inside) == 1 ->
          idle = %{state: :idle, box: box_text(first, reading)}
          login(ended(idle, head, under, rest, reading), before, reading)

        true ->
          with {:ok, idle} <- box_lines(first, tl(inside), reading),
               do: login(ended(idle, head, under, rest, reading), before, reading)
      end
    else
      _ -> :error
    end
  end

  # The wait's time as drawn; a notice that names none (past the reset) leaves its group unset.
  defp wait_time([at | _]) when at != "", do: at
  defp wait_time(_unset), do: nil

  # The last block drawn above the box says a turn runs: the release's retry line (the turn waits
  # to try again), or its spinner line (the turn's Stop hooks run with no footer that says so).
  defp runs?(head, reading),
    do: Regex.match?(reading.retrying, head) or Regex.match?(reading.spinner, head)

  # What that line says of the turn that runs: a request tried again, or a compaction (F-884).
  defp running(head, %{activity: parts} = reading) do
    compacting = parts.compacting

    case Regex.match?(reading.retrying, head) || spinner(head, parts) do
      true -> %{state: :running, retrying: true}
      %{verb: ^compacting, elapsed_s: s} -> %{state: :running, compacting: %{elapsed_s: s}}
      _other -> %{state: :running}
    end
  end

  # An ended turn whose last message, under its `done` line or not, is a logged-out line (no
  # ended turn, then) or the release's error line: the turn ended in an error after its last
  # try, and that line is all it answered.
  defp ended(idle, head, under, rest, reading) do
    {lost, lost_under} = past_notices({head, under, rest}, reading)

    {head, under} =
      case Regex.match?(reading.done, head) && last_block(rest) do
        {message, wrapped, _above} -> {message, wrapped}
        false -> {head, under}
      end

    with nil <- logged_out(idle, lost, lost_under, reading),
         {first, more} <- message(head, under, reading),
         [text] <- Regex.run(reading.error, first, capture: :all_but_first) do
      {:ok, Map.put(idle, :error, Enum.join([text | more], " "))}
    else
      {:logged_out, reason} -> {:ok, %{state: :logged_out, reason: reason}}
      _ -> {:ok, idle}
    end
  end

  # The login lost (F-563): the last block's reply, or the last result line under it, is a
  # whole logged-out line of the release. The last, since a turn sent again after a pane login
  # draws its line under the success line (F-857). Text in the box is a person's, so it reads
  # as typed.
  defp logged_out(%{box: :empty}, head, under, %{logged_out: lines} = reading) do
    reply = if Regex.match?(reading.message, head), do: Regex.replace(reading.message, head, "")

    result =
      Enum.find_value(Enum.reverse(under), fn line ->
        Regex.match?(reading.result.mark, line) && Regex.replace(reading.result.mark, line, "")
      end)

    case Enum.find_value([reply, result], &lines[&1]) do
      nil -> nil
      reason -> {:logged_out, reason}
    end
  end

  defp logged_out(_idle, _head, _under, _reading), do: nil

  # F-857: `login: :success` on an idle or running screen whose last block is a pane login that
  # succeeded (`login_success?/2`), taken only from what the screen draws.
  defp login({:ok, %{state: state} = screen}, before, reading) when state in [:idle, :running] do
    if login_success?(before, reading),
      do: {:ok, Map.put(screen, :login, :success)},
      else: {:ok, screen}
  end

  defp login(answer, _before, _reading), do: answer

  # The last block above the box, past one spinner, retry or `done` line, is the `/login` echo,
  # and the only result line under it is the release's success line. The turn sent again after
  # the login draws its spinner or, on 2.1.354, its retry line there (F-857's recordings).
  defp login_success?(before, %{login_success: line} = reading) when is_binary(line) do
    {head, under, rest} = last_block(before)

    turn_line? =
      Enum.any?([reading.spinner, reading.retrying, reading.done], &Regex.match?(&1, head))

    {head, under} = if turn_line? and rest != [], do: pick(last_block(rest)), else: {head, under}
    mark = reading.result.mark
    results = for l <- under, Regex.match?(mark, l), do: Regex.replace(mark, l, "")
    head == reading.echo <> "/login" and results == [line]
  end

  defp login_success?(_before, _reading), do: false

  # The block a logged-out line is read from (F-857): the last one above the box, past the
  # turn's `done` line, once, and past any helpers' notices (the reading's `notices`), in any
  # order. Any other block stops it, so a line an earlier turn drew, under a prompt's echo or a
  # later reply, is never read as this turn's.
  defp past_notices(block, reading, done? \\ false)

  defp past_notices({head, under, [_ | _] = rest} = block, reading, done?) do
    cond do
      not done? and Regex.match?(reading.done, head) ->
        past_notices(last_block(rest), reading, true)

      notice?(head, under, reading[:notices]) ->
        past_notices(last_block(rest), reading, done?)

      true ->
        pick(block)
    end
  end

  defp past_notices(block, _reading, _done?), do: pick(block)

  defp pick({head, under, _rest}), do: {head, under}

  defp notice?(_head, _under, nil), do: false

  defp notice?(head, under, notices) do
    Regex.match?(notices.waiting, head) or
      (Regex.match?(notices.agent, head) and
         Enum.any?(under, &Regex.match?(notices.backgrounded, &1)))
  end

  # A block's message and the lines it wraps to: a reply after its mark, or, under an echoed
  # prompt, the first result line after its `⎿`, where the release draws an error that came
  # before any reply (the timeout's). Nil for any other block.
  defp message(head, under, %{message: mark, result: result} = reading) do
    cond do
      Regex.match?(mark, head) ->
        {Regex.replace(mark, head, ""), wrapped(under, reading.continued)}

      String.starts_with?(head, reading.echo) ->
        case Enum.drop_while(under, &(not Regex.match?(result.mark, &1))) do
          [line | more] -> {Regex.replace(result.mark, line, ""), wrapped(more, result.continued)}
          [] -> nil
        end

      true ->
        nil
    end
  end

  # A line wider than the pane goes on at its own indent, up to a blank line; a line indented
  # further (the effort hint) is no part of it.
  defp wrapped(lines, indent) do
    lines
    |> Enum.take_while(
      &(String.starts_with?(&1, indent) and not String.starts_with?(&1, indent <> " "))
    )
    |> Enum.map(&String.trim/1)
  end

  # The last block drawn above the box: its first line, at the screen's left edge, trimmed; the
  # lines under it, each indented or blank (a wrapped line, a `⎿` line, the effort hint); and
  # the lines above it. An empty head when nothing is drawn at the left edge.
  defp last_block(lines) do
    case lines
         |> Enum.reverse()
         |> Enum.split_while(&(&1 == "" or String.starts_with?(&1, " "))) do
      {under, [head | above]} -> {String.trim(head), Enum.reverse(under), Enum.reverse(above)}
      {under, []} -> {"", Enum.reverse(under), []}
    end
  end

  # A box of more than one line: each further line at the release's indent, or blank (an empty
  # line of a text with newlines). Any other line in the box is no text the release draws.
  defp box_lines(first, rest, %{continued: indent} = reading) do
    if Enum.all?(rest, &(&1 == "" or String.starts_with?(&1, indent))) do
      head =
        case box_text(first, reading) do
          :empty -> ""
          {:text, text} -> text
        end

      {:ok,
       %{
         state: :idle,
         box: {:lines, [head | Enum.map(rest, &String.replace_prefix(&1, indent, ""))]}
       }}
    else
      :error
    end
  end

  defp upper?(line, reading), do: rule?(line) or Regex.match?(reading.named_rule, line)

  defp box_text(line, %{prompt: line}), do: :empty

  defp box_text(line, reading) do
    case String.replace_prefix(line, reading.box, "") do
      "" -> :empty
      text -> if Regex.match?(reading.placeholder, text), do: :empty, else: {:text, text}
    end
  end

  # A dialog is drawn under its rule, with its footer last and its options just above it. A
  # kind names its rule's character when it is not `─` (the usage limit's menu, `▔`). Its footer
  # is read by its start, or, for a kind that names `hints`, by its hints (F-993).
  defp dialog(lines, reading) do
    Enum.find_value(reading.dialogs, :error, fn kind ->
      with {:ok, _, region} <- split_at_last_rule(lines, &dialog_rule?(&1, kind)) do
        footer = region |> List.last("") |> String.trim_leading()
        dialog_footer?(footer, kind) && options(Enum.drop(region, -1), kind)
      else
        :error -> nil
      end
    end)
  end

  @option ~r/\A( *)([❯ ]) (\d+)\. (\S.*)\z/u

  # A menu no rule names (F-198): under a rule, its title, any lines under it, two or more
  # numbered options in a row at one indent, one marked, then the release's menu footer, with
  # nothing but blank lines under it before the box's upper rule or the screen's end. The footer
  # makes it a menu, so a numbered list in the agent's own output is never one; with the footer
  # and anything else in that shape, the screen is unrecognized, but for the one menu with no
  # numbers the release's reading names (F-996).
  defp menu(lines, %{menu: menu} = reading) do
    top = box_top(lines, reading)

    at =
      lines
      |> Enum.with_index()
      |> Enum.filter(fn {line, _} -> footer?(line, menu) end)
      |> Enum.map(&elem(&1, 1))
      |> Enum.filter(&closed?(lines, &1, top, reading))
      |> List.last()

    with at when is_integer(at) <- at || bare_menu(lines, reading),
         {:ok, _, region} <- split_at_last_rule(Enum.take(lines, at)) do
      footer = Enum.at(lines, at)

      with :none <- ask(Enum.take(lines, at), reading),
           :error <- notice(region, footer, menu),
           :error <- region |> menu_options() |> withheld(region, footer, menu),
           do: region |> unnumbered_options(footer, menu) |> withheld(region, footer, menu)
    else
      {:ok, _} = read -> read
      :none -> :none
      :error -> :none
    end
  end

  # A numbered menu that stands while the box under it holds a person's text (F-1025): no option
  # is marked, and its last line says that no key answers it. It is no such menu when the box is
  # empty: that line is then the agent's own output. With text in the box and any other shape
  # above that line, the screen is unrecognized.
  defp menu_behind_text(lines, typed, %{menu: %{behind_text: words}} = reading) do
    with top when is_integer(top) <- box_top(lines, reading),
         {over, [last]} <- lines |> Enum.take(top) |> drop_trailing_blanks() |> Enum.split(-1),
         true <- behind_text?(last, words),
         {:ok, boxed, _} <- split_at_last_rule(lines),
         [first | more] = Enum.drop(boxed, top + 1),
         true <- more != [] or box_text(Enum.at(typed, top + 1, first), reading) != :empty do
      with {:ok, _, region} <- split_at_last_rule(over),
           {:ok, read} <-
             region |> menu_options(:unmarked) |> withheld(region, last, reading.menu),
           do: {:ok, Map.put(read, :text_in_box, true)}
    else
      _ -> :none
    end
  end

  defp menu_behind_text(_lines, _typed, _reading), do: :none

  # The line's parts, the first of them always drawn, and one of them cut by the pane's width.
  defp behind_text?(line, [first | _] = words) do
    parts = line |> String.trim() |> String.split(" · ")
    {cut, whole} = Enum.split_with(parts, &String.ends_with?(&1, "…"))
    said? = hd(parts) == first or (hd(parts) in cut and cut_of?(hd(parts), [first]))

    said? and parts == Enum.uniq(parts) and Enum.all?(whole, &(&1 in words)) and
      length(cut) <= 1 and Enum.all?(cut, &cut_of?(&1, words))
  end

  # A permission menu taller than its pane (F-1014): it fills the screen from the first line, so no
  # rule stands above it, and no box under it. An agent's own text that reads the same has the box.
  # A session with a name draws the box's named rule under the hints, as the screen's last line.
  defp cut(lines, %{menu: menu} = reading) do
    {above, last} = lines |> without_named(reading) |> Enum.split(-1)

    with [footer] <- last,
         true <- hints?(footer, menu.hints),
         :error <- split_at_last_rule(above),
         {:ok, above} <- without_more(drop_trailing_blanks(above), menu[:more]),
         {rows, under} = under_text(above),
         {:ok, read} <- under |> menu_options() |> withheld(above, footer, menu),
         [_ | _] = question <- question([read.title | read.detail]) do
      {:ok,
       read
       |> Map.take([:options, :selected, :withheld])
       |> Map.merge(%{rows: rows, question: Enum.join(question, " ")})}
    else
      _ -> :none
    end
  end

  defp without_named(lines, reading) do
    shown = drop_trailing_blanks(lines)

    if shown != [] and Regex.match?(reading.named_rule, List.last(shown)),
      do: shown |> Enum.drop(-1) |> drop_trailing_blanks(),
      else: shown
  end

  # A release that counts the lines above the screen draws so on each cut menu, over its hints.
  defp without_more(lines, nil), do: {:ok, lines}

  defp without_more(lines, more) do
    if List.last(lines, "") =~ more, do: {:ok, Enum.drop(lines, -1)}, else: :error
  end

  # The rows of the call's text, and the lines under its lower rule.
  defp under_text(lines) do
    text? = &rule?(&1, "╌")

    case split_at_last_rule(lines, text?) do
      {:ok, above, under} ->
        rows = with {:ok, _, rows} <- split_at_last_rule(above, text?), do: rows
        rows = if rows == :error, do: above, else: rows
        {Enum.reject(rows, &(&1 == "")), under}

      :error ->
        {[], lines}
    end
  end

  defp question(lines) do
    asks = fn line -> String.starts_with?(line, "Do you want to ") end
    {after_it, rest} = lines |> Enum.reverse() |> Enum.split_while(&(not asks.(&1)))
    with [asked | _] <- rest, do: [asked | Enum.reverse(after_it)]
  end

  # A menu with no footer (F-1007): its last option is the one the release's reading names, and
  # under it is nothing, or the box's named rule as the screen's last line. With a box under it,
  # it may be the agent's own output, so it is no menu.
  defp bare_menu(lines, %{menu: %{bare: label}} = reading) do
    shown = without_named(lines, reading)

    with [_, _, _, _, ^label] <- Regex.run(@option, List.last(shown, "")),
         {:ok, _, region} <- split_at_last_rule(shown),
         {:ok, _} = read <- region |> menu_options() |> withheld(region, "", reading.menu) do
      read
    else
      _ -> :none
    end
  end

  defp bare_menu(_lines, _reading), do: :none

  # A dialog with a key and no options drawn (F-1007): exactly the title and the last line the
  # release's reading names. Its one option stands for Enter, the key it draws for it.
  defp notice(region, footer, %{notice: %{title: title, footer: footer_text, option: option}}) do
    with true <- String.trim(footer) == footer_text,
         [first | detail] <- Enum.drop_while(region, &(&1 == "")),
         true <- String.trim(first) == title do
      {:ok, menu_reading(first, detail, [option], option)}
    else
      _ -> :error
    end
  end

  defp notice(_region, _footer, _menu), do: :error

  defp dialog_footer?(footer, %{hints: hints}), do: hints?(footer, hints)
  defp dialog_footer?(footer, kind), do: String.starts_with?(footer, kind.footer)

  # A menu's footer by its start, or a permission menu's by its hints.
  defp footer?(line, menu) do
    hints?(line, menu.hints) or String.trim(line) == menu[:notice][:footer] or
      Enum.any?(menu.footers, &String.starts_with?(String.trim(line), &1))
  end

  # A permission menu's last line is its hints between ` · `, and which are drawn changes with the
  # menu (F-993): "Tab to amend" only while the marked option takes a comment and none is being
  # typed, the hint that stops background agents only for a call of a subagent that runs in the
  # background. So each part must be one of the release's `known` hints, at most once, and its
  # `cancel` one of them, whole. A pane too narrow for the line cuts one hint, which then ends in
  # `…`: a cut part counts as the hint it starts, wherever it stands (2.1.322 cuts the last,
  # 2.1.354 the one before the cancel). A line that only starts with the hints is no footer.
  defp hints?(line, %{known: known, cancel: cancel}) do
    parts = line |> String.trim() |> String.split(" · ")
    {cut, whole} = Enum.split_with(parts, &String.ends_with?(&1, "…"))

    cancel in whole and parts == Enum.uniq(parts) and Enum.all?(whole, &(&1 in known)) and
      length(cut) <= 1 and Enum.all?(cut, &cut_of?(&1, known))
  end

  defp cut_of?(part, known) do
    start = String.replace_suffix(part, "…", "")
    start != "" and Enum.any?(known, &String.starts_with?(&1, start))
  end

  # Under a menu's footer: blank lines, then the box's own upper rule or the screen's end, or the
  # box's named rule as the screen's last line: a dialog drawn in the box's place, with no box
  # under it (F-228's capture of "Allow this read outside the working directories?"). A rule the
  # agent's output prints (a capture of a menu, say) is not the box's.
  defp closed?(lines, at, top, reading) do
    case lines
         |> Enum.with_index()
         |> Enum.drop(at + 1)
         |> Enum.drop_while(&(elem(&1, 0) == "")) do
      [] -> true
      [{line, i}] -> i == top or Regex.match?(reading.named_rule, line)
      [{_, i} | _] -> i == top
    end
  end

  # The index of the box's upper rule: above the last rule, the last rule or named rule.
  defp box_top(lines, reading) do
    with {:ok, above, _} <- split_at_last_rule(lines),
         {:ok, before, _} <- split_at_last_rule(above, &upper?(&1, reading)) do
      length(before)
    else
      :error -> nil
    end
  end

  # `marker` is `:marked` for a menu with one option marked, `:unmarked` for one with none.
  defp menu_options(region, marker \\ :marked) do
    body = region |> Enum.drop_while(&(&1 == "")) |> drop_trailing_blanks() |> fold_wraps()
    numbered = for {line, i} <- Enum.with_index(body), m = Regex.run(@option, line), do: {i, m}

    with [{first, _} | _] when first > 0 <- numbered,
         [title | detail] = Enum.take(body, first),
         indices = Enum.map(numbered, &elem(&1, 0)),
         true <- indices == Enum.to_list(first..(length(body) - 1)//1),
         true <- length(numbered) >= 2,
         parsed =
           Enum.map(numbered, fn {_, [_, pad, mark, n, label]} -> {pad, mark, n, label} end),
         true <- parsed |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() == 1,
         true <- Enum.map(parsed, &elem(&1, 2)) == Enum.map(1..length(parsed), &to_string/1),
         labels = Enum.map(parsed, &elem(&1, 3)),
         true <- Enum.uniq(labels) == labels,
         {:ok, selected} <- marked(for({_, "❯", _, label} <- parsed, do: label), marker) do
      {:ok, menu_reading(title, detail, labels, selected)}
    else
      _ -> :error
    end
  end

  defp marked([label], :marked), do: {:ok, label}
  defp marked([], :unmarked), do: {:ok, nil}
  defp marked(_labels, _marker), do: :error

  @unnumbered ~r/\A( *)([❯ ]) (\S.*)\z/u

  # The permission menu whose options have no numbers (F-996): above its hints, exactly the
  # labels the release's reading names, in order, at one indent, the marker on one. A line at
  # their indent just above them could be an option the reading does not know, so that menu is
  # not read. Only under a permission menu's hints: nothing else tells the options from text.
  defp unnumbered_options(region, footer, %{unnumbered: labels, hints: hints}) do
    body = region |> Enum.drop_while(&(&1 == "")) |> drop_trailing_blanks()
    {head, drawn} = Enum.split(body, -length(labels))
    parsed = Enum.map(drawn, &unnumbered/1)

    with true <- hints?(footer, hints),
         [title | detail] <- head,
         ^labels <- Enum.map(parsed, &elem(&1, 2)),
         [pad] <- parsed |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
         false <- match?({^pad, _, _}, unnumbered(List.last(head))),
         [selected] <- for({_, "❯", label} <- parsed, do: label) do
      {:ok, menu_reading(title, detail, labels, selected)}
    else
      _ -> :error
    end
  end

  defp unnumbered_options(_region, _footer, _menu), do: :error

  defp unnumbered(line) do
    case Regex.run(@unnumbered, line) do
      [_, pad, mark, label] -> {pad, mark, label}
      nil -> {nil, nil, nil}
    end
  end

  # A permission menu that says it does not show all (F-1014), by its last line's hint or by a
  # line of its own. A narrow pane may break such a line in two, so each is read with the one
  # under it, and with no white space. The lines are the drawn ones: a command that prints such a
  # sentence has it behind the `│` of its section.
  defp withheld({:ok, read}, region, footer, %{withheld: marks}) do
    lines = for line <- region, line != "", do: unspaced(line)
    pairs = lines |> Enum.zip_with(Enum.drop(lines, 1) ++ [""], &{&1, &1 <> &2})
    cut? = String.starts_with?(read.title, marks.titles)

    cond do
      Enum.any?(pairs, fn {_, two} ->
        String.starts_with?(two, Enum.map(marks.none, &unspaced/1))
      end) ->
        {:ok, Map.put(read, :withheld, :all)}

      hinted?(footer, marks[:hints] || []) or
          (cut? and Enum.any?(pairs, fn {one, two} -> one =~ marks.part or two =~ marks.part end)) ->
        {:ok, Map.put(read, :withheld, :part)}

      read.title == marks.maybe and Enum.any?(asked(read.detail), &String.ends_with?(&1, "…")) ->
        {:ok, Map.put(read, :withheld, :maybe)}

      true ->
        {:ok, read}
    end
  end

  defp withheld(read, _region, _footer, _menu), do: read

  # The call's own lines: a hook's note stands under them.
  defp asked(detail), do: Enum.take_while(detail, &(not String.starts_with?(&1, "Hook ")))

  defp hinted?(footer, hints) do
    footer
    |> String.trim()
    |> String.split(" · ")
    |> Enum.any?(&(&1 in hints or (String.ends_with?(&1, "…") and cut_of?(&1, hints))))
  end

  defp unspaced(line), do: String.replace(line, ~r/\s+/u, "")

  defp menu_reading(title, detail, labels, selected) do
    title
    |> title_and_count()
    |> Map.merge(%{
      state: :dialog,
      kind: :menu,
      # A dialog's inner rules of `╌` (around the tool and its input) are no text of it, nor
      # the left edge of a boxed section between them (F-679's command and its note).
      detail: for(line <- detail, line != "", not rule?(line, "╌"), do: detail_line(line)),
      options: labels,
      selected: selected
    })
  end

  # The spaces between the title and its count change with the pane's width, so they are read as
  # neither. A single space before it is the title's own text ("Step 1 of 3").
  defp title_and_count(line) do
    case Regex.run(~r/\A(.*\S) {2,}(\d+ of \d+)\z/u, String.trim(line)) do
      [_, title, count] -> %{title: title, count: count}
      nil -> %{title: String.trim(line)}
    end
  end

  defp detail_line(line), do: line |> String.trim() |> String.replace_prefix("│ ", "")

  # A numbered option wider than the dialog goes on under it, each further line at its label's
  # column (F-679's capture of "2. Yes, and always allow access to <path> from this project").
  # Such a line is joined to its option by a space, as drawn: a path broken across lines reads
  # with a space at the break, and a character the break dropped stays dropped. A line at any
  # other column is no part of an option, so the options around it are not read.
  defp fold_wraps(lines) do
    lines
    |> Enum.reduce([], fn line, acc ->
      with [prev | rest] <- acc,
           nil <- Regex.run(@option, line),
           [_, pad, _, n, _] <- Regex.run(@option, prev),
           true <- indent(line) == String.length(pad) + String.length(n) + 4,
           true <- String.trim(line) != "" do
        [prev <> " " <> String.trim(line) | rest]
      else
        _ -> [line | acc]
      end
    end)
    |> Enum.reverse()
  end

  # Claude Code's own question (`AskUserQuestion`, F-230), above its footer: under a rule, one
  # header (`☐ <header>`; a form of several questions shows more than one, and is not read), the
  # question, numbered options each with any description lines under it, then a rule inside the
  # dialog and the options after it. With the header and anything else, it is unrecognized,
  # never read as another menu. The free-text option is left out: Enter on it opens a field in
  # the same dialog, so no press answers it. `numbers` keeps each option's number as drawn, the
  # one left out too, so the keys count the rows the marker crosses. A release whose question
  # draws no rule inside it (`inner_rule: false`, 2.1.354) has all its options under the header.
  defp ask(lines, %{menu: %{ask: ask}}) do
    with {:ok, region, tail} <- ask_region(lines, Map.get(ask, :inner_rule, true)),
         [header | body] <- Enum.drop_while(region, &(&1 == "")),
         true <- Regex.match?(ask.header, header) do
      ask_menu(Enum.reject(body, &(&1 == "")), Enum.reject(tail, &(&1 == "")), ask)
    else
      _ -> :none
    end
  end

  defp ask(_lines, _reading), do: :none

  # The dialog's lines above its inner rule, and those under it; with no inner rule, every line
  # under the dialog's own rule, and none under.
  defp ask_region(lines, true) do
    with {:ok, above, tail} <- split_at_last_rule(lines),
         {:ok, _, region} <- split_at_last_rule(above),
         do: {:ok, region, tail}
  end

  defp ask_region(lines, false) do
    with {:ok, _, region} <- split_at_last_rule(lines), do: {:ok, region, []}
  end

  defp ask_menu(body, tail, ask) do
    {question, listed} = Enum.split_while(body, &(not Regex.match?(@option, &1)))
    inner = Map.get(ask, :inner_rule, true)

    with true <- question != [] and (tail != [] or not inner),
         {:ok, above} <- described(listed),
         {:ok, below} <- if(inner, do: described(tail), else: {:ok, []}),
         all = above ++ below,
         true <- all |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() == 1,
         true <- Enum.map(all, &elem(&1, 2)) == Enum.map(1..length(all), &to_string/1),
         labels = Enum.map(all, &elem(&1, 3)),
         true <- Enum.uniq(labels) == labels,
         # A question that takes more than one answer draws a box before each label.
         false <- Enum.any?(labels, &String.starts_with?(&1, "[")),
         [selected] <- for({_, "❯", _, label, _} <- all, do: label) do
      kept = Enum.reject(all, &(elem(&1, 3) == ask.free_text))

      {:ok,
       %{
         state: :dialog,
         kind: :menu,
         title: Enum.map_join(question, " ", &String.trim/1),
         detail: for({_, _, _, label, [_ | _] = d} <- kept, do: "#{label}: #{Enum.join(d, " ")}"),
         options: Enum.map(kept, &elem(&1, 3)),
         selected: selected,
         numbers: Map.new(all, fn {_, _, n, label, _} -> {label, String.to_integer(n)} end)
       }}
    else
      _ -> :error
    end
  end

  # Numbered options, each with the lines under it indented past its label's number.
  defp described(lines) do
    Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, acc} ->
      case {Regex.run(@option, line), acc} do
        {[_, pad, mark, n, label], _} ->
          {:cont, {:ok, [{pad, mark, n, label, []} | acc]}}

        {nil, [{pad, mark, n, label, d} | rest]} ->
          if indent(line) > String.length(pad) + 2,
            do: {:cont, {:ok, [{pad, mark, n, label, d ++ [String.trim(line)]} | rest]}},
            else: {:halt, :error}

        {nil, []} ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, [_ | _] = acc} -> {:ok, Enum.reverse(acc)}
      _ -> :error
    end
  end

  defp options(body, kind) do
    pad = String.duplicate(" ", kind.indent)

    body = if kind.numbered, do: fold_wraps(body), else: body

    {run, rest} =
      body |> drop_trailing_blanks() |> Enum.reverse() |> Enum.split_while(&option?(&1, pad))

    titled = Enum.any?(rest, &(String.trim(&1) == kind.title))
    # A line just above the options that is neither blank nor the title may be a wrapped option.
    bounded = String.trim(List.first(rest, "")) in ["", kind.title]
    parsed = run |> Enum.reverse() |> Enum.map(&parse_option(&1, pad))
    labels = Enum.map(parsed, &label(&1, kind))

    with true <- titled and bounded and run != [],
         [selected] <- parsed |> Enum.filter(&elem(&1, 0)) |> Enum.map(&label(&1, kind)),
         true <- Enum.all?(labels, &is_binary/1) and Enum.uniq(labels) == labels,
         true <- not kind.numbered or numbered_in_order?(parsed),
         {:ok, extra} <- paths(Enum.reverse(rest), kind) do
      {:ok,
       Map.merge(%{state: :dialog, kind: kind.kind, options: labels, selected: selected}, extra)}
    else
      _ -> nil
    end
  end

  # The paths a dialog lists under its heading, one a line, more indented than the heading,
  # up to the first blank line. A heading with no path under it is not the dialog the
  # fixture shows. A path drawn with the release's ellipsis was shortened to fit the pane.
  defp paths(body, %{paths: heading} = kind) do
    with [line | after_it] <- Enum.drop_while(body, &(String.trim(&1) != heading)),
         depth = indent(line),
         listed = Enum.take_while(after_it, &(&1 != "")),
         true <- listed != [] and Enum.all?(listed, &(indent(&1) > depth)) do
      paths = Enum.map(listed, &String.trim/1)
      {:ok, %{paths: paths, shortened: Enum.filter(paths, &String.contains?(&1, kind.shortened))}}
    else
      _ -> :error
    end
  end

  # The one path a dialog asks about, under its title with a blank line between (F-1097). A path
  # wider than the pane goes on over the next lines, up to the blank line under it. It breaks
  # within the path, or at a space, which the pane then does not show.
  defp paths(body, %{path: true, title: title}) do
    with [_ | after_it] <- Enum.drop_while(body, &(String.trim(&1) != title)),
         [_ | _] = lines <-
           after_it |> Enum.drop_while(&(&1 == "")) |> Enum.take_while(&(&1 != "")) do
      {:ok, %{paths: [Enum.map_join(lines, &String.trim/1)], shortened: []}}
    else
      _ -> :error
    end
  end

  defp paths(_body, _kind), do: {:ok, %{}}

  defp option?(line, pad) do
    case String.split_at(line, String.length(pad)) do
      {^pad, rest} -> Regex.match?(~r/\A[❯ ] \S/u, rest)
      _ -> false
    end
  end

  defp parse_option(line, pad) do
    case String.replace_prefix(line, pad, "") do
      "❯ " <> text -> {true, text}
      "  " <> text -> {false, text}
    end
  end

  defp label({_, text}, %{numbered: false}), do: text

  defp label({_, text}, %{numbered: true}) do
    case Regex.run(~r/\A\d+\. (.+)\z/u, text) do
      [_, label] -> label
      nil -> nil
    end
  end

  defp numbered_in_order?(parsed) do
    parsed
    |> Enum.with_index(1)
    |> Enum.all?(fn {{_, text}, n} -> String.starts_with?(text, "#{n}. ") end)
  end

  defp split_at_last_rule(lines, rule? \\ &rule?/1) do
    case lines |> Enum.reverse() |> Enum.find_index(rule?) do
      nil ->
        :error

      after_it ->
        {:ok, Enum.take(lines, length(lines) - after_it - 1), Enum.take(lines, -after_it)}
    end
  end

  # A rule of a kind's own character may carry a notice at its right, after a space: the CLI
  # draws its usage warning there ("▔▔▔ You've used 95% of your weekly limit · …", F-545's
  # new-3). A rule of `─` stays bare: the agent's own output may draw `─` with text after it.
  defp dialog_rule?(line, %{rule: char}) when char != "─" do
    case String.split(line, " ", parts: 2) do
      [run, notice] -> rule?(run, char) and String.trim(notice) != ""
      [run] -> rule?(run, char)
    end
  end

  defp dialog_rule?(line, _kind), do: rule?(line)

  defp indent(line), do: String.length(line) - String.length(String.trim_leading(line, " "))

  defp rule?(line, char \\ "─"), do: line != "" and String.trim(line, char) == ""

  defp drop_trailing_blanks(lines),
    do: lines |> Enum.reverse() |> Enum.drop_while(&(&1 == "")) |> Enum.reverse()
end
