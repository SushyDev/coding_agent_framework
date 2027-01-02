defmodule CodingAgentFramework.Screen.Reading do
  @moduledoc """
  What one Claude Code version draws, as data `CodingAgentFramework.Screen` reads a capture by.

  Each release has a module of its own named by its version, `Reading.V<major>_<minor>_<patch>`
  (`Reading.V2_1_322` for 2.1.322). `Screen` finds it by that name, so a new release adds one
  module and changes nothing else. A release's reading comes from its own captured fixtures
  (`apps/caf_screen/test/fixtures/<release>/`), never from an older release's. A module may start
  from an older release's map (`Reading.V2_1_354` starts from 2.1.322's) for the fields its own
  fixtures show drawn the same, and says which fields none of them shows.

  The fields:

    * `box`: what starts the input box's line, the prompt mark and what follows it;
    * `prompt`: the prompt mark alone, which is an empty box too;
    * `continued`: what starts each further line of a box of more than one line;
    * `redraw`: the tmux key that redraws the screen and keeps the box's text, as the release's
      captures show it, or nil when no capture showed one. The `Inlet` sends it once per spell
      of a pane that reads unrecognized (F-548), and with nil sends nothing;
    * `named_rule`: the rule above the box of a session that has a name, with the name in it;
    * `placeholder`: the hint an empty box shows, which is not typed text;
    * `running`: the words in the footer under the box while a turn runs;
    * `wait`: a line of the footer under the box while Claude Code waits at a usage limit by
      itself, its one capture the time it names, left unset by a line that names none;
    * `retrying`: the first line of the last block above the box while Claude Code waits to try
      a request again, a turn that runs though the footer does not say so;
    * `spinner`: a running turn's spinner line, read in the same place, for the time the footer
      does not say a turn runs (while its Stop hooks run);
    * `done`: the line an ended turn leaves above the box, which says how long it ran;
    * `activity`: what a turn that runs shows it doing (F-750): `spinner`, the spinner line,
      its captures the verb and what its parentheses hold; `compacting`, the verb while the
      session compacts (F-884); `elapsed` and `tokens`, a part of
      those parentheses between ` · `, the time as hours, minutes and seconds and the tokens as a
      number and `k`; and `tool`, a tool's line as it runs, its capture the line's text;
    * `partial`: how a reply's text is drawn, for `Screen.Partial` (F-751): `marks`, the
      characters its first line starts with, drawn in the 256-color `mark`; and `tool`, the color
      of a folded tool call's summary, which has a reply's further lines' indent;
    * `message`: what starts a reply's first line, its mark;
    * `echo`: what starts an earlier prompt, echoed above the box once it is sent;
    * `result`: a result line under an echoed prompt: its `mark`, a pattern of what starts it,
      and the indent of each further line (`continued`);
    * `error`: an ended turn's last message, a reply's text or a result's, when the turn ended
      on an error after its last try; its one capture is the error's text;
    * `logged_out`: the whole lines an ended turn's last message may be when the account's
      login is lost, each to its reason (`:expired`, `:logged_out`);
    * `exited`: the line Claude Code leaves on the screen when it exits;
    * `resume`: what starts the line under `exited`;
    * `menu`: what makes a menu no dialog names (F-198): its `footers`, each what starts its
      last line, and its `hints`, a permission menu's (below); `Screen` reads any numbered
      menu with them, by its shape alone. Its `ask` is Claude
      Code's own question: its `header` line, its `free_text` option, and whether a rule inside
      the dialog parts its options (`inner_rule`, true when not given). Its `unnumbered`, only
      on a release whose screen was captured, is the labels in order of the permission menu
      that draws no numbers (F-996). Its `notice` is the dialog with keys and no options drawn
      (F-1007): its `title` and its last line (`footer`), both whole, and the `option` that
      stands for its Enter. Its `bare` is the last option of the numbered menu that draws no
      last line of keys. Its `withheld` is how the release says that a menu does not show all of
      the call's text (F-1014): `none`, what starts each sentence it draws in place of a text;
      `part`, what ends a line it cut, matched with no white space and only under one of the
      `titles`; and `hints`, each
      hint of a menu with a line cut, on a release that draws one; and `maybe`, the title of the
      menu that ends a cut text in `…` and says nothing. Its `behind_text` is the parts of a
      menu's last line while the box holds a person's text (F-1025), the first always drawn, on
      a release that then takes no key. Its `more` is the line that counts what is above the
      screen of a menu taller than its pane, on a release that draws one (F-1014);
    * `countdown`: a clock a dialog's detail line counts down on, drawn again every second
      (F-664): its first capture is what comes before the clock, its second the clock.
      `Screen.still/2` leaves the clock out, so a settle does not count its draw as a change;
    * `countdown_note`: on a release that takes the clock's sentence away at the first key that moves
      the marker (F-1094), that sentence with its clock `…` (`text`), and how a line above it starts
      (`under`). It is the last text above the dialog's question (`Screen.same?/3`);
    * `dialogs`: each dialog `Screen` knows, by its kind: its `title` (a line inside it), its
      `footer` (what starts its last line) or its `hints`, whether its options are `numbered`,
      their `indent` (the spaces before the selection mark), and, for a dialog that lists
      paths, the heading above them (`paths`) and the character of its rule (`rule`) when it
      is not `─`. A dialog about one directory (`path: true`) draws its path under the title.
      Two kinds that share a footer differ by their title or their rule.
    * `hints`, a permission menu's (F-993): its last line is hints between ` · `, and which
      are drawn changes with the marked option and the caller. `known` names each hint the
      release draws, and `cancel` the one always drawn. The line is the menu's footer when
      each part is a known hint, at most once, the cancel among them, whole, and at most one
      part cut by the pane's width, which ends in `…` and starts a known hint. A hint not in
      `known` makes the menu unrecognized: nobody gets a card for it, and the agent waits
      unseen. So a new release's hints are looked at, in its text and its screens, when its
      reading is made.
    * `first_run`: each screen of a new account's onboarding `Screen` knows (F-499), by its kind,
      drawn with no rule and no box under it: its `title` (a whole line), and either its options
      under the title (`option`, a pattern whose captures are the selection mark and the label),
      with the line just above the title its `intro`, or its `footer`, its last line, which
      Enter answers;
    * `commands`: each typed command `Screen.result/3` reads, by the text typed, which is
      echoed above the box after `❯` and a plain space once it is sent: the pattern of its
      result line, the first line under that echo, matched with its indent;
    * `side_question` (F-1100, only on a release whose panel was captured): the panel of `/btw
      <question>`, which `Screen.side_question/2` reads. `rule` is the character of the rule
      above it; `pending`, its whole last line while Claude Code answers, and `spinner`, a line
      that stands over it then; `drawn`, each whole last line it has once the answer stands;
      and `failed`, its whole last line once the request failed;
    * `mcp_reconnect` (F-781, only on a release whose lines were measured): the result lines of
      `/mcp reconnect`, which `Screen.reconnect/3` reads, each matched with its indent. `server`
      holds the lines of a reconnect by name, by outcome, each with the capture `server`;
      `none_needed` is the line of `all` with no server to reconnect, and `counts` the line of
      `all` that gives how many came back (`connected`) of how many were tried (`of`).
  """

  @type dialog :: %{
          required(:kind) => atom,
          required(:title) => String.t(),
          optional(:footer) => String.t(),
          optional(:hints) => hints,
          required(:numbered) => boolean,
          required(:indent) => pos_integer,
          optional(:paths) => String.t(),
          optional(:path) => true,
          optional(:rule) => String.t()
        }

  @type hints :: %{known: [String.t()], cancel: String.t()}

  @type first_run :: %{
          required(:kind) => atom,
          required(:title) => String.t(),
          optional(:intro) => String.t(),
          optional(:option) => Regex.t(),
          optional(:footer) => String.t()
        }

  @type t :: %{
          optional(:side_question) => %{
            rule: String.t(),
            pending: String.t(),
            spinner: Regex.t(),
            drawn: [String.t()],
            failed: String.t()
          },
          optional(:mcp_reconnect) => %{
            server: [{:reconnected | :failed | :no_server, Regex.t()}],
            none_needed: Regex.t(),
            counts: Regex.t()
          },
          optional(:countdown_note) => %{under: String.t(), text: String.t()},
          box: String.t(),
          prompt: String.t(),
          continued: String.t(),
          redraw: String.t() | nil,
          named_rule: Regex.t(),
          placeholder: Regex.t(),
          running: String.t(),
          wait: Regex.t(),
          retrying: Regex.t(),
          spinner: Regex.t(),
          done: Regex.t(),
          activity: %{
            spinner: Regex.t(),
            compacting: String.t(),
            elapsed: Regex.t(),
            tokens: Regex.t(),
            tool: Regex.t()
          },
          partial: %{marks: [String.t()], mark: 0..255, tool: 0..255},
          message: Regex.t(),
          echo: String.t(),
          result: %{mark: Regex.t(), continued: String.t()},
          error: Regex.t(),
          logged_out: %{String.t() => :expired | :logged_out},
          exited: String.t(),
          resume: String.t(),
          # `ask`: Claude Code's own question (F-230), its header line and its free-text option.
          countdown: Regex.t(),
          menu: %{
            required(:footers) => [String.t()],
            required(:hints) => hints,
            optional(:unnumbered) => [String.t()],
            optional(:notice) => %{title: String.t(), footer: String.t(), option: String.t()},
            optional(:bare) => String.t(),
            optional(:behind_text) => [String.t()],
            optional(:withheld) => %{
              required(:maybe) => String.t(),
              required(:none) => [String.t()],
              required(:part) => Regex.t(),
              required(:titles) => [String.t()],
              optional(:hints) => [String.t()]
            },
            optional(:more) => Regex.t(),
            optional(:ask) => %{
              required(:header) => Regex.t(),
              required(:free_text) => String.t(),
              optional(:inner_rule) => boolean
            }
          },
          dialogs: [dialog],
          first_run: [first_run],
          commands: %{String.t() => Regex.t()}
        }

  @doc "The release's reading."
  @callback reading() :: t
end
