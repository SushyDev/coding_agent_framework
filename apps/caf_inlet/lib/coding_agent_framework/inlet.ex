defmodule CodingAgentFramework.Inlet do
  @moduledoc """
  The checked typed write into an interactive session with no waiter (`docs/design.md`, "The
  parts", "A session with no waiter"; `model/tla/Delivery.tla`'s `typed`). It is `Mailbox`'s
  `typed` transport, and the one writer of text into a session's pane on its host.

  The caller's supervision tree starts one `Inlet` per host, with no name of its own. A write
  names a session, which is also its viewer pane's tag (`Sessions` opens the viewers), and goes
  out only through `Tmux`'s one-command check of that tag (`model/tla/Agent.tla`, `WriteAsked`).

  `type/4` types only into an ended turn, never on one read alone (F-113's new-2). In one turn
  of the queue, with no other call between, it reads both again, then writes:

  1. the turn, by the caller's `turn:` function (`Mailbox` reads `Sessions.Turn` there): it
     answers `:ok` or `{:refused, reason}`;
  2. the screen, captured and read by `Screen` as the session's recorded release draws it: the
     turn ended and the input box empty. A release with no reading refuses the write, and so
     does a session with no recorded release;
  3. the text, pasted bracketed with its newlines kept and no Enter (F-279): loaded into a
     tmux buffer named for this write alone (`buffer:`) from stdin, then pasted under the tag
     check, which drops the buffer (`Tmux.write/4`'s `{:paste, buffer, text}`); then the
     screen again, until the box is no longer empty (`see:` ms, 2 000 by default, or the
     instance's own `see:`);
  4. Enter, as its own tmux command, once the paste is drawn: Claude Code takes the paste
     first, so the Enter submits it whole.

  **What the box shows.** Claude Code 2.1.322 draws a long or many-line paste folded, as
  `[Pasted text #1 +N lines]`, and a short one as its text (F-544's captures); 2.1.354 draws
  both the same, with "paste again to expand" under the box (F-749's captures). `Screen` reads
  the fold as the box's text and a box of more than one line by its lines. So the check after
  the paste is that the idle box holds text, `{:text, …}` or `{:lines, …}`: the box was empty
  before the paste, so what it holds is the paste. A screen `Screen` cannot read is not the
  paste drawn.
  The text is confirmed by the transcript's user line, which carries it whole with its mark
  (`Mailbox`'s settle), never by the screen. A text is refused, not pasted, as
  `Tmux.paste_text/1` refuses it: empty, over `Tmux.paste_max/0` bytes, or with a control
  character but newline and tab.

  Answers `{:ok, :sent}`; `{:refused, reason}` when nothing was typed; `{:unknown, reason}`
  when something may have been typed: an unknown write is never typed again here.

  **The redraw** (F-548, `model/tla/Inlet.tla`). A screen `Screen` cannot read while the turn
  check passes is a pane whose drawing went wrong, or a dialog with no hook event that `Screen`
  does not know; the read cannot tell them apart (F-544). Step 2 then sends the release's
  redraw key (`Screen.redraw_key/1`, Ctrl-L for 2.1.322 and 2.1.354, which keeps the box's
  text on both, F-749's captures) once, and reads the screen again
  until it is recognized (`see:` ms). A recognized read goes on as step 2 does. A read still
  unrecognized answers `{:unknown, {:screen, :unrecognized}}`, and so does a release whose
  reading names no key, with nothing sent. That opens the session's spell, which this process
  keeps: until a typed write reads the session's screen recognized again, no second key goes,
  and an unrecognized screen is refused `{:screen, :unrecognized}` with no key. The spell is
  this process's memory, so a restart of it opens a new one. A permission menu taller than its
  pane is recognized by what stands of it (`Screen.cut_menu/2`, F-1014), so it is refused
  `{:screen, %{state: :dialog, kind: :cut_menu}}` as any menu is, and gets no key.

  **The queue** (F-249, `model/tla/Inlet.tla`). This process runs the calls on its host one at
  a time, each in a task, so it answers the others while one runs. Every call has a finite
  `timeout:` (15 s by default), and its deadline is that less 1 000, the reply's way back: the
  caller waits the whole `timeout:`, so the `Inlet`'s answer always comes first. A call starts
  only while its own bound still fits before its deadline. A call still queued when that stops
  being so is answered `{:refused, :busy}` at once, and never starts: nothing touched the
  screen. A press's bound is `press_bound/1`; the other calls' bounds are not counted, so each
  starts while its deadline has not passed.

  **A side question** (F-1103, `model/tla/SideQuestion.tla`). `/btw <question>` opens a panel that
  takes every key until Escape. `side_open/4`, `side_look/4` and `side_close/4` are calls of their
  own, so this process serves other sessions while the answer is written. From the open's first key
  to the close the session is held: each other call that may send it a key waits in the queue, and
  is answered `{:refused, :busy}` as above. The hold ends by itself after `hold:` ms, when this process
  closes the panel. The hold is this process's memory, but a close needs only the question: a panel
  left open across a restart of this process is told by its text, and closed. A typed write that
  meets such a panel, or a person's own, sends it no redraw key: it answers `{:unknown, {:screen,
  :unrecognized}}` at once, as for a release with none.

      iex> {:ok, fake} = CodingAgentFramework.Tmux.Fake.start_link(key: {"laptop", "fake"})
      iex> server = CodingAgentFramework.Tmux.Fake.new(fake, {"laptop", "fake"})
      iex> {:ok, inlet} = CodingAgentFramework.Inlet.start_link(tmux: server)
      iex> opts = [release: "2.1.322", turn: fn -> :ok end, buffer: "caf-u1"]
      iex> CodingAgentFramework.Inlet.type(inlet, "alpha", "a\\nb", opts)
      {:refused, :no_server}
      iex> CodingAgentFramework.Inlet.type(inlet, "alpha", "a\\e[201~b", opts)
      {:refused, {:bad_text, :control}}
  """

  use GenServer

  alias CodingAgentFramework.{Screen, Tmux}

  @timeout 15_000
  @see 2_000
  # The tmux commands of one press, counted in `act/3`'s choose (F-245): the pane's list
  # (`pane/2`), the dialog's capture (`dialog/5`), the keys (`move/4`) and Enter (`enter/3`)
  # outside its reads, and the capture that may start just before the deadline of its settle
  # (`settling/8`, F-246), its read before Enter and its read after it (`left/6`). The read
  # before Enter is `selected/7`, and for a dialog that counted down a second settle (F-1094),
  # whose deadline counts from that of `selected/7`, so only one capture runs past the two. An
  # Escape's press runs fewer: the list, the capture, Escape and two reads.
  @commands 7
  # The press's own work between its commands, Screen's reading of each capture, and its
  # reply: not measured.
  @reply 1_000
  # The caller waits its whole `timeout:`; the deadline it hands the queue is this much
  # earlier, for the answer's way back to it. Not measured: a message within one VM.
  @answer 1_000
  # How long a press may wait in the queue behind other calls: a look, a typed line or a short
  # press, each well under a second on a host that answers. Not measured.
  @queue 10_000
  # How long a dialog must read the same before a press's keys go (F-246). 2.1.322 draws a
  # dialog again about 150 ms after its first draw (147 to 214 ms measured, at loads 20 to 47),
  # setting its selection back; a key before then is lost and an Enter dropped, and with no key
  # the second draw changes nothing on the screen. 1 s is over six times the common case and
  # over F-238's x4 for a loaded host.
  @settle 1_000
  # How long a dialog that counted down must read the same again, its countdown gone, before the
  # Enter goes (F-1094). 2.1.358 loses an Enter for about 150 ms from the draw that takes the
  # countdown away: 36 of 36 sent within 121 ms of it, and none of 12 sent 151 ms after it or
  # later. 1 s is over 6 times that time. Measured on that release alone.
  @resettle 1_000
  # How long a typed command's result line may take to be drawn: not measured (F-233's new-1).
  @result 10_000
  # How long after a `/model`'s Enter its "Switch model?" dialog may take to be drawn (F-796):
  # 60 ms measured once on the CLI tier, so 5 s is over 80 times it, for a loaded host. A
  # `/model` that switches at once ends the look sooner, at its result line.
  @press 5_000
  # Between two captures while the box is drawn; only spaces the reads.
  @look 20
  # The prompt, its space, and two columns to spare.
  @margin 4

  @type outcome :: {:ok, :sent} | {:refused, term} | {:unknown, term}

  @doc """
  Starts an `Inlet` for one host's tmux server. `opts`: `tmux:` the server (required), and
  `see:`, the ms each read of a `choose/5`, and of a `type/4` that names no `see:` of its own,
  waits for the screen to show its keys (2 000 by default). This is the one place a press's
  `see` is set (F-245): `press_bound/1` answers the bound that covers it. A loaded host redraws
  late: a press whose read back passes that bound is unknown, never made again (F-238).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts) do
    see = Keyword.get(opts, :see, @see)
    GenServer.start_link(__MODULE__, %{tmux: Keyword.fetch!(opts, :tmux), see: see})
  end

  @doc """
  The `see:` an instance takes when it is given none, in ms: 2 000.

      iex> CodingAgentFramework.Inlet.see()
      2000
  """
  @spec see() :: pos_integer
  def see, do: @see

  @doc """
  How long a dialog must read the same before `choose/5` sends its keys, in ms: 1 000 (F-246,
  `model/tla/Press.tla`). Claude Code 2.1.322 draws a dialog again about 150 ms after its first
  draw and sets its selection back to its first option; a press before then is lost, and its
  Enter may confirm that first option. The second draw cannot be read, so only time tells it
  has passed.

      iex> CodingAgentFramework.Inlet.settle()
      1000
  """
  @spec settle() :: pos_integer
  def settle, do: @settle

  @doc """
  The most a `command/4` of `/model` adds after its Enter, by an `Inlet` whose `see:` is `see`
  ms, with the default `press:`: the look for the "Switch model?" dialog, the dialog read until
  it settles, its read before Enter and the read that it left. A caller adds it to its bound.

      iex> CodingAgentFramework.Inlet.switch_press(2_000)
      11000
  """
  @spec switch_press(pos_integer) :: pos_integer
  def switch_press(see), do: @press + @settle + 2 * see + @reply

  @doc """
  The bound of one `choose/5` by an `Inlet` whose `see:` is `see` ms, on a tmux server whose
  one command takes at most `command` ms (`Tmux.bound/1`), F-245: its four reads, each up to
  `see` and the pause between two captures (the settle's, F-246, also up to `settle/0` more;
  the marker's; the second settle's of a dialog that counted down, as long as the first, F-1094;
  and the dialog's leaving after the Enter); the seven tmux commands a
  press runs (the module's `@commands`), each up to `command`; and a margin of 1 000 for the
  press's own work and its reply. The instance answers its own (`press_bound/1`); a caller that
  waits on a press takes its bound from there.

      iex> CodingAgentFramework.Inlet.press_bound_at(10_000, 6_500)
      88580
      iex> CodingAgentFramework.Inlet.press_bound_at(2_000, 6_500)
      56580
  """
  @spec press_bound_at(pos_integer, pos_integer) :: pos_integer
  def press_bound_at(see, command)
      when is_integer(see) and see > 0 and is_integer(command) and command > 0,
      do: 4 * (see + @look) + @settle + @resettle + @commands * command + @reply

  @doc """
  This instance's press bound: `press_bound_at/2` of its own `see:` and its server's
  `Tmux.bound/1`. No part asks it at run time: the tree computes the same number from the
  options it starts this instance with and gives it to every caller of a press (F-828b). This
  process answers it at once, outside the queue, so
  the ask never waits behind a press (F-249). Answers `{:ok, ms}`, or the call's refusal or
  unknown. Option `timeout:` (15 000 by default).

      iex> {:ok, fake} = CodingAgentFramework.Tmux.Fake.start_link(key: {"laptop", "fake"})
      iex> server = CodingAgentFramework.Tmux.Fake.new(fake, {"laptop", "fake"})
      iex> {:ok, inlet} = CodingAgentFramework.Inlet.start_link(tmux: server, see: 10_000)
      iex> CodingAgentFramework.Inlet.press_bound(inlet)
      {:ok, 78080}
  """
  @spec press_bound(GenServer.server(), keyword) ::
          {:ok, pos_integer} | {:refused, term} | {:unknown, term}
  def press_bound(inlet, opts \\ []), do: call(inlet, :press_bound, nil, opts)

  @doc """
  The `timeout:` a caller of `choose/5` passes, from the press bound `press` (`press_bound/1`),
  F-249: the press itself, up to 10 000 waiting in the queue behind other calls, and the 1 000
  the call keeps for the answer's way back. Past the queue's 10 000 the press is answered
  `{:refused, :busy}` and never made. Pure.

      iex> CodingAgentFramework.Inlet.press_timeout(60_040)
      71040
  """
  @spec press_timeout(pos_integer) :: pos_integer
  def press_timeout(press) when is_integer(press) and press > 0, do: press + @queue + @answer

  @doc """
  Pastes `text` into `session` and then Enter, checked as the module doc says: any number of
  lines, up to `Tmux.paste_max/0` bytes. Options: `release:` (required: the Claude Code release
  the session runs, or nil when none was recorded), `turn:` (required: a function read in the
  write's step, `:ok` when the turn has ended), `buffer:` (required: the tmux buffer's name,
  this write's alone; `Mailbox` names it for the row's uuid), `see:` and `timeout:` (ms).

  **A screen that reads logged out** (F-563) takes nothing, unless option `logged_out:`, a
  function read in the write's step once the screen reads so, answers `:ok`: the account's mark
  was cleared since the session's look read the line (F-582, `Login.tla`'s Pickup). The text
  then goes into it as into an empty box, and its turn's request takes up the login on disk
  (F-571's new-1). Its box is empty: `Screen` reads the line only above an empty box.

  Refusals: `Tmux.paste_text/1`'s (`{:bad_text, :empty | :invalid | :control}`, `{:too_long,
  max}`), `{:bad_buffer, name}`, `:no_release`, `{:unknown_release, release}`, `{:turn,
  reason}`, `{:logged_out, reason}` (the screen reads logged out, `reason` `Screen`'s, and no
  `logged_out:` answered `:ok`), `{:screen, reading}` (the screen read but not idle with an
  empty box, or `:unrecognized`), and `Tmux`'s (`:no_pane`, `{:tagged_for, other}`, `:no_server`, `{:load,
  reason}`, `:no_buffer`). Unknown: `{:screen, :unrecognized}` (the screen still unrecognized
  after the redraw key, or with no key to send; nothing pasted), `{:redraw, reason}` (the
  key's outcome not known), `{:not_seen, reading}` (pasted, and the box never showed it; no
  Enter went), `{:enter, reason}` (pasted and seen, the Enter's outcome not known), or
  `Tmux`'s.
  """
  @spec type(GenServer.server(), String.t(), String.t(), keyword) :: outcome
  def type(inlet, session, text, opts) do
    checks = {Keyword.fetch!(opts, :release), Keyword.fetch!(opts, :turn), opts[:logged_out]}
    request = {:type, session, text, checks, Keyword.fetch!(opts, :buffer)}
    call(inlet, request, Keyword.get(opts, :see), opts)
  end

  @doc """
  Answers a dialog of `kind` on `session`'s screen by the option labeled `label`: the checked
  press of a start's dialog (F-140, `model/tla/Dialog.tla`'s `Press`), which `Sessions` makes
  for a person's answer or the app's. In one turn of the queue, with no other call between: the
  screen is read as the session's release draws it, and must show that dialog; it is read again
  until its reading has stayed the same for `settle/0` (up to `see:` ms past it; a reading that
  changes starts the wait again, but not a countdown's clock, `Screen.still/2`, F-664), so a
  press never goes before the program's second draw of the dialog (F-246,
  `model/tla/Press.tla`); the keys that move its selection there
  (`Screen.option_keys/2`) go as one tmux command; the screen is read again until that option is
  selected (`see:` ms); then Enter, as its own command; then the screen again, until that dialog
  has left (`see:` ms, the instance's own): the pane reads another screen or another dialog. A
  screen caught mid-draw (unrecognized) is read again, since the program may be drawing the same
  dialog again, as it does after an Enter it dropped (F-701). A pane gone after the Enter or the Escape (`Tmux`
  refuses its capture `:no_pane`, or `:no_server` once its server went with it) is the dialog
  left, and answers at once: "No, exit" ends the program and its pane (F-242, from F-238's
  new-2). Options `release:` and `timeout:` (required): `press_timeout/1` of `press_bound/1` is
  the `timeout:` that covers a press and its wait in the queue. A press takes no `see:` of its
  own, so its reads and its bound come from the instance's one `see:` (F-245).

  Answers `{:ok, :sent}` once the dialog has left; `{:refused, reason}` when no key went:
  `:busy` (its bound no longer fits before its deadline, as the module doc says),
  `:no_release`, `{:screen, reading}` (another screen, or another dialog), `{:unsettled,
  reading}` (the dialog never read the same for `settle/0` within the bound), `{:no_option,
  label}`, or `Tmux`'s; `{:unknown, reason}` once a key may have gone: `{:not_selected,
  reading}` (the keys went and the screen never showed the option selected; no Enter went),
  `{:enter, reason}`, or `{:still_shown, reading}` (Enter went and no read showed the dialog
  gone by the bound; `reading`, the last, shows it, is a screen caught mid-draw, or is a menu
  on a pane that changed its width since, which may be the same one). An
  unknown press is never made again by the caller: its keys may still land.

  A menu no rule names (`Screen`'s kind `:menu`, F-198, `model/tla/Menu.tla`) is named
  `{:menu, title, detail, options, count}`: the pane must show a menu with that title, those
  lines under it, those options and that count, and it is read back, the marker on the option,
  before Enter. The detail names the call a permission menu is about: two calls' menus often
  share the rest (F-997). The count (`"1 of 2"`, `nil` for none) tells equal calls that run side
  by side apart (F-1011). The detail is compared with a countdown's clock left out
  (`Screen.still/2`); `nil`, a menu read before its detail was kept, is no menu shown. The dialog
  about a directory of `--add-dir` is named `{:add_dir, paths}` (F-1097): a start draws one for
  each such directory, so the pane must show that path. `label` `:esc` presses Escape in
  place of a choice, checked the same way: the pane shows that dialog and settles, Escape goes as its own
  command, and the dialog leaves; unknown `{:escape, reason}` or `{:still_shown, reading}`.

  A menu whose box holds a person's text takes no key on a release that says so (F-1025): the
  press is refused `:text_in_box` before its first key. Text read after the keys that move the
  marker gets no Enter, `{:unknown, {:not_selected, :text_in_box}}`. Text typed between that
  read and the Enter is not seen: the Enter then sends it, and the answer is `{:unknown,
  {:still_shown, reading}}`.

  Two calls one after another may draw menus that read the same (F-1011). `another:` is a
  function of the caller's that tells them apart: `{:ok, true}` once the menu it named has given
  way to another, `{:ok, false}`, or `{:unread, reason}`. It runs in the press's process, so it
  must not raise. It is asked before the first key, where it refuses `:another_menu` or
  `{:unread_calls, reason}`; right before the Enter, where the answer is `{:unknown,
  {:not_selected, reason}}` with the same reasons; and after the Enter or Escape, where a menu
  that still reads the same has left once it says `{:ok, true}`. Without it, a menu is told by
  its text alone.

  A permission menu taller than its pane (F-1014) is named `{:cut_menu, question, rows, options}`, as
  `look/4` with `cut: true` reads it. The pane must show the same rows. They do not say whose menu it
  is, so `another:` takes two arguments there: `:press` before the first key and before the Enter, or
  `:left` after it, and the pane's reading. After the Enter only its answer says that the menu left,
  while the pane still shows one.

      iex> {:ok, fake} = CodingAgentFramework.Tmux.Fake.start_link(key: {"laptop", "fake"})
      iex> server = CodingAgentFramework.Tmux.Fake.new(fake, {"laptop", "fake"})
      iex> {:ok, inlet} = CodingAgentFramework.Inlet.start_link(tmux: server)
      iex> CodingAgentFramework.Inlet.choose(inlet, "alpha", :trust, "Yes", release: nil, timeout: 60_000)
      {:refused, :no_release}
  """
  @spec choose(
          GenServer.server(),
          String.t(),
          atom
          | {:menu, String.t(), [String.t()] | nil, [String.t()], String.t() | nil}
          | {:cut_menu, String.t(), [String.t()], [String.t()]}
          | {:add_dir, [String.t()]},
          String.t() | :esc,
          keyword
        ) :: outcome
  def choose(inlet, session, kind, label, opts) do
    another = Keyword.get(opts, :another, &same/0)
    request = {:choose, session, kind, label, Keyword.fetch!(opts, :release), another}
    call(inlet, request, nil, timeout: Keyword.fetch!(opts, :timeout))
  end

  @doc """
  Interrupts `session`'s running turn by Escape, as a person would (F-142, item 4: an
  interactive delegate's interrupt, which no `Stream` carries). In one turn of the queue, with
  no other call between: the screen is read as the session's release draws it, and must show a
  turn running; Escape goes as its own tmux command; then the screen is read again until it no
  longer shows the turn running (`see:` ms, 5 000 by default). Options `release:` (required), `see:` and `timeout:`.

  Answers `{:ok, :sent}` once the turn has ended; `{:refused, reason}` when no key went:
  `:no_release`, `{:screen, reading}` (no turn runs), or `Tmux`'s; `{:unknown, reason}` once
  the key may have gone: `{:escape, reason}`, or `{:still_running, reading}`.

      iex> {:ok, fake} = CodingAgentFramework.Tmux.Fake.start_link(key: {"laptop", "fake"})
      iex> server = CodingAgentFramework.Tmux.Fake.new(fake, {"laptop", "fake"})
      iex> {:ok, inlet} = CodingAgentFramework.Inlet.start_link(tmux: server)
      iex> CodingAgentFramework.Inlet.interrupt(inlet, "alpha", release: nil)
      {:refused, :no_release}
  """
  @spec interrupt(GenServer.server(), String.t(), keyword) :: outcome
  def interrupt(inlet, session, opts) do
    request = {:interrupt, session, Keyword.fetch!(opts, :release)}
    call(inlet, request, Keyword.get(opts, :see, 5_000), opts)
  end

  @doc """
  A way out of `session`'s unreadable prompt (F-503c, `Inlet.tla`'s Way): `:redraw` sends the
  release's redraw key, `:interrupt` sends Escape. It reads the screen first, and a screen it
  reads recognized gets no key, so no key ever goes over a box's text. Over an unrecognized
  read the key goes, and the screen is read again until it is recognized (`see:` ms). A
  recognized read closes the session's spell. A redraw's key is a new spell's: a screen still
  unrecognized after it leaves that spell open, as a typed write's redraw does. An interrupt
  ends the spell, so the next typed write sends its own redraw key. Options `release:`
  (required), `see:` (5 000 by default) and `timeout:`.

  Answers `{:ok, :readable}` when the first read was recognized and nothing went, `{:ok,
  :mended}` when the key went and the screen reads now; `{:refused, reason}` when no key
  went: `:no_release`, `:no_redraw_key` (the release names none), or `Tmux`'s; `{:unknown,
  reason}` once the key may have gone: `{:screen, :unrecognized}` (still unreadable) or
  `{:key, reason}`.

      iex> {:ok, fake} = CodingAgentFramework.Tmux.Fake.start_link(key: {"laptop", "fake"})
      iex> server = CodingAgentFramework.Tmux.Fake.new(fake, {"laptop", "fake"})
      iex> {:ok, inlet} = CodingAgentFramework.Inlet.start_link(tmux: server)
      iex> CodingAgentFramework.Inlet.mend(inlet, "alpha", :redraw, release: nil)
      {:refused, :no_release}
  """
  @spec mend(GenServer.server(), String.t(), :redraw | :interrupt, keyword) :: outcome
  def mend(inlet, session, way, opts) when way in [:redraw, :interrupt] do
    request = {:mend, session, way, Keyword.fetch!(opts, :release)}
    call(inlet, request, Keyword.get(opts, :see, 5_000), opts)
  end

  @doc """
  Types `/reload-plugins` into `session` and reads its result line (F-233): a person's way to
  load a changed plugin into a running session, which the framework types for them since it
  owns every write. It goes as `type/4`'s text goes, with the same checks in one turn of the
  queue: the turn by `turn:`, an idle screen with an empty box, the command typed and seen in
  the box (`see:` ms), then Enter. Then the screen is read, one capture a call of its own, so
  this process writes for other sessions meanwhile, until `Screen.result/3` shows the command's
  result line under its echo, above a box that is empty again, and the lines above the box
  differ from those read before the command was typed, so a result an earlier reload left is
  never read as this one's (`result:` ms, 10 000 by default). Options `release:` and `turn:`
  (required), `see:`, `result:` and `timeout:` (ms a call, 15 000 by default).

  Answers `{:ok, :reloaded}`; refused as `type/4` is, when nothing was typed (`{:turn,
  reason}`, `{:screen, reading}` for a turn running, a dialog shown or a box not empty); unknown
  as `type/4` is once something may have been typed, and `{:no_result, reading}` when the
  bound passed with no result line. An unknown reload is never typed again here.

      iex> {:ok, fake} = CodingAgentFramework.Tmux.Fake.start_link(key: {"laptop", "fake"})
      iex> server = CodingAgentFramework.Tmux.Fake.new(fake, {"laptop", "fake"})
      iex> {:ok, inlet} = CodingAgentFramework.Inlet.start_link(tmux: server)
      iex> CodingAgentFramework.Inlet.reload_plugins(inlet, "alpha", release: nil, turn: fn -> :ok end)
      {:refused, :no_release}
  """
  @spec reload_plugins(GenServer.server(), String.t(), keyword) ::
          {:ok, :reloaded} | {:refused, term} | {:unknown, term}
  def reload_plugins(inlet, session, opts) do
    text = "/reload-plugins"
    release = Keyword.fetch!(opts, :release)
    request = {:command, session, text, {release, Keyword.fetch!(opts, :turn)}}

    with {:ok, before} <- call(inlet, request, Keyword.get(opts, :see, @see), opts),
         {:ok, _line} <- result(inlet, {:result, session, release, text}, before, opts),
         do: {:ok, :reloaded}
  end

  @doc """
  Types `/mcp reconnect <server>` into `session`, `server` a name or `:all`, and reads its
  result line (F-781): the operator's act, which reconnects an MCP server of a running session.
  It goes as `reload_plugins/3` goes, with its checks and options, and its line is read by
  `Screen.reconnect/3`, only under this command's own echo and only once the lines above the
  box differ from those read before it was typed.

  The name is checked before anything is typed: one word with no space or control character,
  not `all`, the word `:all` types (`{:bad_server, "all", :use_all}`), and short enough for the
  box's line; else refused `{:bad_server, name}`. By name it answers `{:ok, %{done:
  :reconnected | :failed, server: name}}` when the line names that server, and refused
  `{:no_server, name}` when the session has no server of that name. `:all` answers `{:ok,
  %{done: :reconnected | :none_needed}}`, or `{:ok, %{done: :failed, connected: n, of: m}}`:
  its line gives counts and no names. Refused as `reload_plugins/3` is, and `{:unknown_command,
  "/mcp reconnect"}` for a release whose reading has no wording of it, with nothing typed.
  Unknown `{:line, line}` when the bound passed on a line the wording does not know, or one
  that names another server; unknown as `reload_plugins/3` is otherwise. Never typed again
  here.

  Option `calls:`, a function read in the same step just before the keys, after the turn and
  the empty box: anything but `:ok` is answered as it is, with nothing typed. `MCP` gives one
  for `caf`, whose reconnect would cut the calls open on it (F-781d).

      iex> {:ok, fake} = CodingAgentFramework.Tmux.Fake.start_link(key: {"laptop", "fake"})
      iex> server = CodingAgentFramework.Tmux.Fake.new(fake, {"laptop", "fake"})
      iex> {:ok, inlet} = CodingAgentFramework.Inlet.start_link(tmux: server)
      iex> CodingAgentFramework.Inlet.reconnect_mcp(inlet, "alpha", "two words", release: "2.1.354", turn: fn -> :ok end)
      {:refused, {:bad_server, "two words"}}
  """
  @spec reconnect_mcp(GenServer.server(), String.t(), String.t() | :all, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def reconnect_mcp(inlet, session, server, opts) do
    release = Keyword.fetch!(opts, :release)
    checks = {release, Keyword.fetch!(opts, :turn), Keyword.get(opts, :calls)}
    request = {:reconnect, session, server, checks}

    with :ok <- check_server(server),
         {:ok, before} <- typed_reconnect(inlet, request, server, opts),
         {:ok, outcome} <-
           result(inlet, {:result, session, release, {:reconnect, server}}, before, opts) do
      reconnected(outcome)
    end
  end

  @doc """
  Checks a server `reconnect_mcp/4` is asked for, with nothing typed: `:all`, or a name of one
  word with no space or control character that is not `all`. A name too long for the box is
  refused only in the write's step, which knows the box.

      iex> CodingAgentFramework.Inlet.check_server("docs")
      :ok
      iex> CodingAgentFramework.Inlet.check_server("all")
      {:refused, {:bad_server, "all", :use_all}}
  """
  @spec check_server(term) :: :ok | {:refused, term}
  def check_server(:all), do: :ok
  def check_server("all"), do: {:refused, {:bad_server, "all", :use_all}}

  def check_server(name) when is_binary(name) do
    if name =~ ~r/\A[^\s[:cntrl:]]+\z/u, do: :ok, else: {:refused, {:bad_server, name}}
  end

  def check_server(name), do: {:refused, {:bad_server, name}}

  # A name too long for the box's line is the name's fault, refused before anything is typed.
  defp typed_reconnect(inlet, request, server, opts) do
    case call(inlet, request, Keyword.get(opts, :see, @see), opts) do
      {:refused, {:too_long, _}} -> {:refused, {:bad_server, server}}
      other -> other
    end
  end

  defp reconnected({:reconnected, name}), do: {:ok, %{done: :reconnected, server: name}}
  defp reconnected({:failed, name}), do: {:ok, %{done: :failed, server: name}}
  defp reconnected({:no_server, name}), do: {:refused, {:no_server, name}}
  defp reconnected({:failed, n, of}), do: {:ok, %{done: :failed, connected: n, of: of}}
  defp reconnected(done) when done in [:reconnected, :none_needed], do: {:ok, %{done: done}}

  defp reconnect_text(:all), do: "/mcp reconnect all"
  defp reconnect_text(name), do: "/mcp reconnect " <> name

  @doc """
  Types the slash command `text` into `session` and Enter, in one turn of the queue with the
  checks `reload_plugins/3` makes there (F-356): the turn by `turn:`, an idle screen with an
  empty box, the command fitting on the box's line, typed and seen in the box (`see:` ms), then
  Enter. It reads no result line: a command such as `/model <m>` or `/effort <l>` is read back
  by its caller (`Mailbox`'s switch reads the session's status line). Options `release:` and
  `turn:` (required), `see:` and `timeout:`.

  Answers `{:ok, :sent}` once the Enter went; refused as `reload_plugins/3` is when nothing was
  typed, and `{:bad_command, text}` for a text that is not one line starting with `/`; unknown
  once something may have been typed (`{:not_seen, reading}`, `Tmux`'s). An unknown command is
  never typed again here.

  `/model <m>`, on a release whose reading knows its result (2.1.354), may draw the "Switch
  model?" dialog instead of switching (F-796, `Reload.tla`'s Press). In the same turn of the
  queue, after the Enter, the screen is read for `press:` ms (5 000): the dialog, settled as
  `choose/5` settles one, with Yes selected and naming `m` (`Screen.switch_to/2`), gets one
  Enter, and the answer is `{:ok, :pressed}` once it has left. A dialog naming another model,
  or a name that does not map to `m`, is never pressed: `{:unknown, {:model_switch, name}}`.
  The command's own result line ("Set model to …"), or no dialog within `press:`, answers
  `{:ok, :sent}`. Either way the caller reads the switch back: a press is not a switch. A
  person who answers the dialog between the last read and the Enter gets that Enter in an empty
  box, which does nothing.

      iex> {:ok, fake} = CodingAgentFramework.Tmux.Fake.start_link(key: {"laptop", "fake"})
      iex> server = CodingAgentFramework.Tmux.Fake.new(fake, {"laptop", "fake"})
      iex> {:ok, inlet} = CodingAgentFramework.Inlet.start_link(tmux: server)
      iex> CodingAgentFramework.Inlet.command(inlet, "alpha", "/effort high", release: nil, turn: fn -> :ok end)
      {:refused, :no_release}
      iex> CodingAgentFramework.Inlet.command(inlet, "alpha", "effort\\nhigh", release: nil, turn: fn -> :ok end)
      {:refused, {:bad_command, "effort\\nhigh"}}
  """
  @spec command(GenServer.server(), String.t(), String.t(), keyword) :: outcome
  def command(inlet, session, text, opts) do
    checks = {Keyword.fetch!(opts, :release), Keyword.fetch!(opts, :turn)}

    if String.starts_with?(text, "/") and not (text =~ ~r/[[:cntrl:]]/) do
      request = {:slash, session, text, checks, Keyword.get(opts, :press, @press)}
      call(inlet, request, Keyword.get(opts, :see, @see), opts)
    else
      {:refused, {:bad_command, text}}
    end
  end

  # The result is read by one capture a call, not in the write's step: this process writes for
  # every session on its host, and a command may take seconds to draw its result. A line the
  # reading does not know is read again until the bound, since a command may draw a passing line
  # first; at the bound it is the answer.
  defp result(inlet, request, before, opts),
    do: result(inlet, request, before, now() + Keyword.get(opts, :result, @result), opts)

  defp result(inlet, request, before, deadline, opts) do
    reading = call(inlet, request, 0, opts)

    seen =
      case reading do
        {:ok, %{result: {:line, line}, above: above}} when above != before -> {:line, line}
        {:ok, %{result: r, above: above}} when r != nil and above != before -> {:done, r}
        _ -> nil
      end

    case seen do
      {:done, r} ->
        {:ok, r}

      _ ->
        if now() >= deadline do
          {:unknown, seen || {:no_result, reading}}
        else
          receive do
          after
            @look -> result(inlet, request, before, deadline, opts)
          end
        end
    end
  end

  @doc """
  Opens a side question in `session` (F-1103): types `/btw <question>` and Enter, then waits for its
  panel (`see:` ms). In one turn of the queue it reads, each with its own refusal and no key sent:

  1. the release: `{:unknown_command, "/btw"}` for one whose panel `Screen.side_question/2` can't
     read, `:no_release` or `{:unknown_release, release}`;
  2. the turn, by `turn:`, as `type/4` does: `{:turn, reason}`;
  3. every terminal attached to the session: the last input from each came over `quiet:` ms ago, else
     `{:client_active, %{tty: tty, quiet: seconds}}`. No terminal passes, and one that can't be read
     is `{:clients, reason}`. Input is more than keys (`Tmux`'s `c:Tmux.list_clients/1`), so this errs
     towards refusing. tmux counts whole seconds, so it may refuse up to a second too long;
  4. the screen, last before the keys: idle with an empty box, else `{:screen, reading}`, or `{:panel,
     question}` when a side question's panel is open, this process's own or a person's.

  Also refused: `{:bad_question, question}` (not one line of text, or with a space at an end),
  `{:too_long, max}` (it must fit on the box's line), `{:unread, reason}` and `Tmux`'s. Options, all
  required but the last two: `release:`, `turn:`, `quiet:`, `hold:`, `see:` and `timeout:`.

  Answers `{:ok, :open}`, or `{:unknown, reason}` once a key may have gone: `{:keys, reason}`, `{:not_seen,
  reading}` (no Enter went), `{:enter, reason}` or `{:not_open, reading}` (the panel was not drawn
  in time). On both the session is held until `side_close/4`, or for `hold:` ms, after which this
  process closes the panel itself. The caller picks a question no person would type, since the
  question is what tells its panel from a person's.

  A key that a person types between the last read and the keys here can't be seen, and the question
  is then typed after it. A terminal attached past tmux, to the session's own dtach socket, is not
  counted.

      iex> {:ok, fake} = CodingAgentFramework.Tmux.Fake.start_link(key: {"laptop", "fake"})
      iex> server = CodingAgentFramework.Tmux.Fake.new(fake, {"laptop", "fake"})
      iex> {:ok, inlet} = CodingAgentFramework.Inlet.start_link(tmux: server)
      iex> opts = [release: "2.1.354", turn: fn -> :ok end, quiet: 120_000, hold: 60_000]
      iex> CodingAgentFramework.Inlet.side_open(inlet, "alpha", "Say only OK.", opts)
      {:refused, {:unknown_command, "/btw"}}
  """
  @spec side_open(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, :open} | {:refused, term} | {:unknown, term}
  def side_open(inlet, session, question, opts) do
    [release, turn, quiet, hold] =
      Enum.map([:release, :turn, :quiet, :hold], &Keyword.fetch!(opts, &1))

    if is_binary(question) and question =~ ~r/\A[^\s[:cntrl:]]([^[:cntrl:]]*[^\s[:cntrl:]])?\z/u do
      request = {:side_open, session, question, {release, turn, quiet, hold}}
      call(inlet, request, Keyword.get(opts, :see), opts)
    else
      {:refused, {:bad_question, question}}
    end
  end

  @doc """
  Reads the side question's panel in `session` by one capture, and sends nothing (F-1103). Answers
  `{:ok, :pending | :drawn | :failed}` for the panel of `question`, as `Screen.side_question/2` has
  them; `{:ok, {:panel, other}}` for another question's; `{:ok, {:screen, reading}}` when no panel is
  open; `{:unknown, {:unrecognized, release}}`; or a refusal, as `side_open/4`'s release and `Tmux`'s.
  It needs no open of this process's. Options `release:` (required) and `timeout:`.
  """
  @spec side_look(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, :pending | :drawn | :failed | {:panel, String.t()} | {:screen, Screen.t()}}
          | {:refused, term}
          | {:unknown, term}
  def side_look(inlet, session, question, opts),
    do: call(inlet, {:side_look, session, question, Keyword.fetch!(opts, :release)}, 0, opts)

  @doc """
  Closes the side question's panel in `session` by one Escape (F-1103), only over the panel of
  `question`, then reads the screen until it is another (`see:` ms). It needs no open of this
  process's, so it also closes a panel left open across a restart. Options `release:` (required),
  `see:` and `timeout:`.

  Answers, with the session no longer held:

  - `{:ok, {:closed, reading}}`, the screen as it reads now: `%{state: :idle, box: :empty}`, or
    another when a turn started behind the panel or a person typed since;
  - `{:ok, {:gone, reading}}`: no panel was open, and no key went. After an open that did not see
    its panel the session stays held for its `hold:`, since the panel may still come;
  - `{:refused, {:panel, other}}`: another question's panel, a person's, which gets no key;
  - `{:refused, :no_pane | :no_server}`: the session ended.

  Answers, with the session still held as it was: `{:refused, {:screen, :unrecognized}}`, another
  refusal as `side_look/4`'s, or `{:unknown, reason}` once the Escape may have gone: `{:escape, reason}` or
  `{:still_shown, reading}`. It may then be called again: it reads the panel first.
  """
  @spec side_close(GenServer.server(), String.t(), String.t(), keyword) ::
          {:ok, {:closed | :gone, Screen.t()}} | {:refused, term} | {:unknown, term}
  def side_close(inlet, session, question, opts) do
    request = {:side_close, session, question, Keyword.fetch!(opts, :release)}
    call(inlet, request, Keyword.get(opts, :see), opts)
  end

  @doc """
  Whether this process can type into a session of `release`: `:ok`, or the refusal that each
  typing call gives, for a caller that changes something before it types (F-986).

      iex> CodingAgentFramework.Inlet.typable("2.1.322")
      :ok
      iex> CodingAgentFramework.Inlet.typable(nil)
      {:refused, :no_release}
      iex> CodingAgentFramework.Inlet.typable("0.0.1")
      {:refused, {:unknown_release, "0.0.1"}}
  """
  @spec typable(String.t() | nil) ::
          :ok | {:refused, :no_release | {:unknown_release, String.t()}}
  def typable(nil), do: {:refused, :no_release}

  def typable(release) do
    case Screen.reading(release) do
      {:ok, _reading} -> :ok
      :no_reading -> {:refused, {:unknown_release, release}}
    end
  end

  @doc """
  Reads `session`'s screen as `release` draws it (`Screen.read/2`), for a caller that writes
  nothing: `Sessions` reads a starting session's pane for a dialog. A countdown's clock in a
  dialog reads `…` (`Screen.still/2`), so one dialog reads the same each time. Answers `{:ok, screen}`,
  `{:unknown, {:unrecognized, release}}`, or a refusal (`:no_release`, `{:unknown_release,
  release}`, `Tmux`'s). Option `timeout:`. With `cut: true` a permission menu taller than its pane, which
  `Screen.read/2` can't place, answers `%{state: :dialog, kind: :cut_menu, title: question, detail:
  rows, options:, selected:}` and `withheld:`, all as `Screen.cut_menu/2` reads them (F-1014).

      iex> {:ok, fake} = CodingAgentFramework.Tmux.Fake.start_link(key: {"laptop", "fake"})
      iex> server = CodingAgentFramework.Tmux.Fake.new(fake, {"laptop", "fake"})
      iex> {:ok, inlet} = CodingAgentFramework.Inlet.start_link(tmux: server)
      iex> CodingAgentFramework.Inlet.look(inlet, "alpha", nil)
      {:refused, :no_release}
  """
  @spec look(GenServer.server(), String.t(), String.t() | nil, keyword) ::
          {:ok, Screen.t()} | {:refused, term} | {:unknown, term}
  def look(inlet, session, release, opts \\ []),
    do: call(inlet, {:look, session, release, opts[:cut] == true}, 0, Keyword.delete(opts, :cut))

  @doc """
  Whether `session`'s screen shows the "Switch model?" dialog now (F-796), by one `look/4`:
  `{:shown, name}` with the model its Yes names (`Screen.switch_name/1`, nil when it names
  none), else `:none`, a failed look included. For a caller that ends a switch unknown and says
  why: a dialog still up is not a plain missing read-back.
  """
  @spec switch_shown(GenServer.server(), String.t(), String.t() | nil, keyword) ::
          {:shown, String.t() | nil} | :none
  def switch_shown(inlet, session, release, opts \\ []) do
    case look(inlet, session, release, opts) do
      {:ok, %{state: :dialog, kind: :model_switch} = screen} ->
        {:shown, Screen.switch_name(screen)}

      _other ->
        :none
    end
  end

  defp call(inlet, request, see, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    deadline = now() + timeout - @answer

    try do
      GenServer.call(inlet, {request, see, deadline}, timeout)
    catch
      # An Inlet that is not there typed nothing; one that ended or stalled mid-call may have.
      :exit, {:noproc, _} -> {:refused, :no_inlet}
      :exit, {:timeout, _} -> {:unknown, {:timeout, timeout}}
      :exit, {reason, _} -> {:unknown, {:exit, reason}}
    end
  end

  @impl true
  # `spells`: the sessions whose redraw key went and whose screen no typed write has read
  # recognized since (F-548). `sides`: each held session's side question, `seen` once its panel
  # was, and the `ref` its hold's end names (F-1103).
  def init(state) do
    memory = %{queue: [], running: nil, spells: MapSet.new(), sides: %{}}
    {:ok, Map.merge(state, memory)}
  end

  @impl true
  def handle_call({:press_bound, _see, _deadline}, _from, state),
    do: {:reply, {:ok, press_bound_at(state.see, Tmux.bound(state.tmux))}, state}

  # Queued, with a timer at the last time its bound fits before its deadline.
  def handle_call({request, see, deadline}, from, state) do
    id = make_ref()
    bound = bound(request, state)
    timer = Process.send_after(self(), {:late, id}, max(deadline - bound - now(), 0))
    entry = %{id: id, from: from, request: request, see: see || state.see, timer: timer}
    entry = Map.merge(entry, %{deadline: deadline, bound: bound})
    {:noreply, next(%{state | queue: state.queue ++ [entry]})}
  end

  @impl true
  def handle_info({ref, {answer, change}}, %{running: %{ref: ref, from: from}} = state) do
    Process.demonitor(ref, [:flush])
    if from, do: GenServer.reply(from, answer)
    {:noreply, next(remember(%{state | running: nil}, change))}
  end

  # The hold's time is up: this process closes the panel itself, before any queued call, and frees
  # the session whatever it finds. Nobody waits for it, so it has no deadline.
  def handle_info({:hold_end, session, ref}, state) do
    case state.sides do
      %{^session => %{ref: ^ref, question: question, release: release}} ->
        request = {:side_end, session, question, release}
        entry = %{id: ref, from: nil, request: request, see: state.see, timer: nil}
        {:noreply, next(%{state | queue: [entry | state.queue]})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:late, id}, state) do
    case Enum.split_with(state.queue, &(&1.id == id)) do
      {[entry], rest} ->
        GenServer.reply(entry.from, {:refused, :busy})
        {:noreply, %{state | queue: rest}}

      {[], _} ->
        {:noreply, state}
    end
  end

  # The turn of the oldest call whose session no side question holds (`SideQuestion.tla`'s
  # WriteStart): a held one stays queued, and its timer answers it at its last start. The task is
  # linked, as a call run in this process was: a call that crashes ends the Inlet, and its
  # caller's call answers the exit unknown.
  defp next(%{running: nil} = state) do
    case Enum.split_while(state.queue, &held?(&1.request, state.sides)) do
      {_held, []} -> state
      {held, [entry | rest]} -> start(entry, %{state | queue: held ++ rest})
    end
  end

  defp next(state), do: state

  defp start(entry, state) do
    if entry.timer, do: Process.cancel_timer(entry.timer)

    if entry.from == nil or now() + entry.bound <= entry.deadline do
      tmux = state.tmux
      memory = Map.take(state, [:spells, :sides])
      task = Task.async(fn -> run(entry.request, entry.see, tmux, memory) end)
      %{state | running: %{ref: task.ref, from: entry.from}}
    else
      GenServer.reply(entry.from, {:refused, :busy})
      next(state)
    end
  end

  # The calls that may send a key; the looks, and the side question's own calls, are never held.
  @sending [:type, :command, :reconnect, :slash, :interrupt, :mend, :choose]
  defp held?(request, sides),
    do: elem(request, 0) in @sending and is_map_key(sides, elem(request, 1))

  # A call's own bound: a press's is counted (F-245); the others' are not, so they start
  # while their deadline has not passed.
  defp bound({:choose, _session, _kind, _label, _release, _another}, state),
    do: press_bound_at(state.see, Tmux.bound(state.tmux))

  defp bound(_request, _state), do: 0

  # `reader` is what tells the command's result line (`read_result/5`), or nil for a command
  # whose caller reads it back.
  defp typed_command(session, text, {release, turn}, see, tmux, reader),
    do: typed_command(session, text, {release, turn, nil}, see, tmux, reader)

  defp typed_command(session, text, {release, turn, calls}, see, tmux, reader) do
    with :ok <- if(is_binary(release), do: :ok, else: {:refused, :no_release}),
         {:ok, pane} <- pane(tmux, session),
         :ok <- turn(turn),
         {:ok, width} <- empty_box(tmux, pane, session, release),
         :ok <- fits(text, width),
         {:ok, before} <- above(reader, tmux, pane, session, release),
         :ok <- if(calls, do: calls.(), else: :ok),
         {:ok, :sent} <- Tmux.write(tmux, pane, session, {:text, text}),
         :seen <- seen(tmux, pane, session, release, text, now() + see),
         {:ok, :sent} <- enter(tmux, pane, session) do
      {:ok, before}
    else
      {:not_seen, reading} -> {:unknown, {:not_seen, reading}}
      other -> other
    end
  end

  defp above(nil, _tmux, _pane, _session, _release), do: {:ok, nil}

  defp above(reader, tmux, pane, session, release) do
    with {:ok, %{above: before}} <- read_result(tmux, pane, session, release, reader),
         do: {:ok, before}
  end

  # A call's answer, and what this process remembers of it (`remember/2`): a typed write opens or
  # closes its session's spell (F-548), a side question holds its session or frees it (F-1103).
  defp run({:type, session, _text, _checks, _buffer} = request, see, tmux, memory),
    do: type_write(request, see, tmux, MapSet.member?(memory.spells, session))

  defp run({:side_open, session, question, {release, turn, quiet, hold}}, see, tmux, memory) do
    with :ok <- unheld(memory.sides, session),
         :ok <- side_release(release),
         {:ok, panes} <- unread(Tmux.list_panes(tmux)),
         {:ok, pane} <- pane_of(panes, session),
         :ok <- turn(turn),
         :ok <- quiet(tmux, for(%{pane: ^pane, session: shown} <- panes, do: shown), quiet),
         :ok <- side_box(tmux, pane, session, release, "/btw " <> question) do
      {answer, seen?} = ask_aside(tmux, pane, session, release, question, see)
      hold = %{question: question, release: release, seen: seen?, ms: hold}
      {answer, if(match?({:refused, _}, answer), do: nil, else: {:hold, session, hold})}
    else
      refused -> {refused, nil}
    end
  end

  defp run({:side_look, session, question, release}, _see, tmux, _memory) do
    with :ok <- side_release(release),
         {:ok, pane} <- pane(tmux, session) do
      case side_screen(tmux, pane, session, release) do
        {:panel, %{question: ^question, answer: answer}} -> {{:ok, answer}, nil}
        {:panel, %{question: other}} -> {{:ok, {:panel, other}}, nil}
        {:screen, reading, _width} -> {{:ok, {:screen, reading}}, nil}
        unread -> {unread, nil}
      end
    else
      unread -> {unread, nil}
    end
  end

  defp run({:side_close, session, question, release}, see, tmux, _memory) do
    with :ok <- side_release(release),
         {:ok, pane} <- pane(tmux, session) do
      case side_screen(tmux, pane, session, release) do
        {:panel, %{question: ^question}} -> escape_side(tmux, pane, session, release, see)
        {:panel, %{question: other}} -> {{:refused, {:panel, other}}, {:free, session}}
        {:screen, reading, _width} -> {{:ok, {:gone, reading}}, {:free_seen, session}}
        {:refused, why} -> {{:refused, why}, freed(why, session)}
        {:unknown, {:unrecognized, _}} -> {{:refused, {:screen, :unrecognized}}, nil}
        {:unknown, why} -> {{:refused, {:unread, why}}, nil}
      end
    else
      {_, why} -> {{:refused, why}, freed(why, session)}
    end
  end

  defp run({:side_end, session, question, release}, see, tmux, memory) do
    {answer, _} = run({:side_close, session, question, release}, see, tmux, memory)
    {answer, {:free, session}}
  end

  defp run({:mend, session, way, release}, see, tmux, _memory) do
    with :ok <- if(is_binary(release), do: :ok, else: {:refused, :no_release}),
         {:ok, pane} <- pane(tmux, session) do
      case screen_read(tmux, pane, session, release) do
        :recognized -> {{:ok, :readable}, {:close, session}}
        :unrecognized -> keyed(tmux, pane, session, release, way, see)
        refused -> {refused, nil}
      end
    else
      refused -> {refused, nil}
    end
  end

  defp run(request, see, tmux, _memory), do: {act(request, see, tmux), nil}

  defp unheld(sides, session) do
    case sides do
      %{^session => %{question: question}} -> {:refused, {:panel, question}}
      _ -> :ok
    end
  end

  # A release whose panel can't be read is refused before anything else.
  defp side_release(nil), do: {:refused, :no_release}

  defp side_release(release) do
    with :none <- Screen.side_question("", release), do: :ok
  end

  # Before any key, what could not be read is a refusal.
  defp unread({:unknown, why}), do: {:refused, {:unread, why}}
  defp unread(read), do: read

  # The last input of every terminal that shows the pane came over `ms` ago. `quiet` counts whole
  # seconds, so the true time is over one second less.
  defp quiet(tmux, shown, ms) do
    case Tmux.list_clients(tmux) do
      {:ok, clients} ->
        Enum.find_value(clients, :ok, fn
          {:malformed, _} = line ->
            {:refused, {:clients, line}}

          %{session: session, tty: tty, quiet: seconds} ->
            if session in shown and (seconds - 1) * 1_000 < ms,
              do: {:refused, {:client_active, %{tty: tty, quiet: seconds}}}
        end)

      {:unknown, why} ->
        {:refused, {:clients, why}}

      refused ->
        refused
    end
  end

  # The screen: a side question's panel, a reading of `Screen.read/2`, or why there is none.
  defp side_screen(tmux, pane, session, release) do
    with {:ok, %{text: screen, width: width}} <- Tmux.capture(tmux, pane, session),
         :none <- Screen.side_question(screen, release),
         {:ok, reading} <- read(screen, release, true) do
      {:screen, reading, width}
    else
      {:ok, panel} -> {:panel, panel}
      other -> other
    end
  end

  defp side_box(tmux, pane, session, release, text) do
    case side_screen(tmux, pane, session, release) do
      {:screen, %{state: :idle, box: :empty}, width} -> fits(text, width)
      {:screen, reading, _width} -> refused(reading)
      {:panel, %{question: question}} -> {:refused, {:panel, question}}
      {:unknown, {:unrecognized, _}} -> refused(:unrecognized)
      other -> unread(other)
    end
  end

  # The keys and the panel they open, and whether it was seen.
  defp ask_aside(tmux, pane, session, release, question, see) do
    text = "/btw " <> question

    with {:ok, :sent} <- Tmux.write(tmux, pane, session, {:text, text}),
         :seen <- seen(tmux, pane, session, release, text, now() + see),
         {:ok, :sent} <- enter(tmux, pane, session) do
      own? = &match?({:panel, %{question: ^question}}, &1)

      case side_until(tmux, pane, session, release, own?, now() + see) do
        {:ok, _panel} -> {{:ok, :open}, true}
        {:late, last} -> {{:unknown, {:not_open, last}}, false}
      end
    else
      {:refused, why} -> {{:refused, why}, false}
      {:not_seen, reading} -> {{:unknown, {:not_seen, reading}}, false}
      {:unknown, {:enter, _}} = unknown -> {unknown, false}
      {:unknown, why} -> {{:unknown, {:keys, why}}, false}
    end
  end

  # One Escape, then the screen read until it is no panel. A turn that runs by then, or a box with a
  # person's text, is a close too: the reading says which.
  defp escape_side(tmux, pane, session, release, see) do
    case Tmux.write(tmux, pane, session, {:keys, ["Escape"]}) do
      {:ok, :sent} ->
        left? = &(elem(&1, 0) in [:screen, :refused])

        case side_until(tmux, pane, session, release, left?, now() + see) do
          {:ok, {:screen, reading, _width}} -> {{:ok, {:closed, reading}}, {:free, session}}
          {:ok, {:refused, why}} -> {{:refused, why}, freed(why, session)}
          {:late, last} -> {{:unknown, {:still_shown, last}}, nil}
        end

      {:refused, why} ->
        {{:refused, why}, freed(why, session)}

      {:unknown, why} ->
        {{:unknown, {:escape, why}}, nil}
    end
  end

  defp side_until(tmux, pane, session, release, done?, deadline) do
    screen = side_screen(tmux, pane, session, release)

    cond do
      done?.(screen) ->
        {:ok, screen}

      now() >= deadline ->
        {:late, screen}

      true ->
        receive do
        after
          @look -> side_until(tmux, pane, session, release, done?, deadline)
        end
    end
  end

  # A session whose pane is gone has no panel to hold it for.
  defp freed(why, session) when why in [:no_pane, :no_server], do: {:free, session}
  defp freed(_why, _session), do: nil

  defp screen_read(tmux, pane, session, release) do
    with {:ok, %{text: screen}} <- Tmux.capture(tmux, pane, session) do
      case read(screen, release, true) do
        {:ok, _reading} -> :recognized
        {:unknown, {:unrecognized, _}} -> :unrecognized
        other -> other
      end
    end
  end

  # The way's key over an unrecognized read, then the screen read until it is recognized. What
  # an answer that may have sent the key leaves of the spell: a redraw's opens it, an
  # interrupt's ends it.
  defp keyed(tmux, pane, session, release, way, see) do
    left = if way == :redraw, do: {:open, session}, else: {:close, session}

    with {:ok, key} when is_binary(key) <- way_key(way, release),
         {:ok, :sent} <- Tmux.write(tmux, pane, session, {:keys, [key]}) do
      if read_again(tmux, pane, session, release, now() + see),
        do: {{:ok, :mended}, {:close, session}},
        else: {{:unknown, {:screen, :unrecognized}}, left}
    else
      {:ok, nil} -> {{:refused, :no_redraw_key}, nil}
      {:refused, _} = refused -> {refused, nil}
      {:unknown, reason} -> {{:unknown, {:key, reason}}, left}
    end
  end

  defp way_key(:redraw, release), do: Screen.redraw_key(release)
  defp way_key(:interrupt, _release), do: {:ok, "Escape"}

  defp read_again(tmux, pane, session, release, deadline) do
    cond do
      screen_read(tmux, pane, session, release) == :recognized ->
        true

      now() >= deadline ->
        false

      true ->
        receive do
        after
          @look -> read_again(tmux, pane, session, release, deadline)
        end
    end
  end

  defp remember(state, nil), do: state
  defp remember(s, {:open, session}), do: %{s | spells: MapSet.put(s.spells, session)}
  defp remember(s, {:close, session}), do: %{s | spells: MapSet.delete(s.spells, session)}

  defp remember(state, {:hold, session, hold}) do
    ref = make_ref()
    Process.send_after(self(), {:hold_end, session, ref}, hold.ms)
    %{state | sides: Map.put(state.sides, session, Map.put(hold, :ref, ref))}
  end

  defp remember(s, {:free, session}), do: %{s | sides: Map.delete(s.sides, session)}

  # No panel was open. One that no read has seen yet may still come (`SideQuestion.tla`'s GoneDrops).
  defp remember(state, {:free_seen, session}) do
    if match?(%{^session => %{seen: false}}, state.sides),
      do: state,
      else: remember(state, {:free, session})
  end

  defp type_write({:type, session, text, {release, turn, lost}, buffer}, see, tmux, spent?) do
    with :ok <- Tmux.paste_text(text),
         :ok <- if(is_binary(release), do: :ok, else: {:refused, :no_release}),
         {:ok, pane} <- pane(tmux, session),
         :ok <- turn(turn) do
      {box, spell} = redrawn_box(tmux, pane, session, release, spent?, see)

      answer =
        with {:ok, _width} <- picked_up(box, lost),
             {:ok, :sent} <- Tmux.write(tmux, pane, session, {:paste, buffer, text}) do
          case pasted(tmux, pane, session, release, now() + see) do
            :seen -> enter(tmux, pane, session)
            {:not_seen, reading} -> {:unknown, {:not_seen, reading}}
          end
        end

      {answer, spell && {spell, session}}
    else
      other -> {other, nil}
    end
  end

  # A logged-out screen's box is empty, and takes the text only once the caller's `logged_out:`,
  # read now, after the screen, answers `:ok` (`Login.tla`'s Pickup). A paste reads no width.
  defp picked_up({:refused, {:screen, %{state: :logged_out, reason: why}}}, lost) do
    if is_function(lost, 0) and lost.() == :ok,
      do: {:ok, :logged_out},
      else: {:refused, {:logged_out, why}}
  end

  defp picked_up(box, _lost), do: box

  # The box read empty, with at most one redraw key per spell between two reads (F-548,
  # `Inlet.tla`'s FirstRead and SecondRead). A recognized read closes the session's spell; the
  # key, or a release with none, opens it. A spell already open refuses as before, no key.
  defp redrawn_box(tmux, pane, session, release, spent?, see) do
    case box(tmux, pane, session, release) do
      {:refused, {:screen, :unrecognized}} = refused when spent? -> {refused, nil}
      {:refused, {:screen, :unrecognized}} -> redraw(tmux, pane, session, release, see)
      # A side question's panel is drawn well and takes every key, so it gets none (F-1103).
      :panel when spent? -> {{:refused, {:screen, :unrecognized}}, nil}
      :panel -> {{:unknown, {:screen, :unrecognized}}, :open}
      {:ok, _width} = ok -> {ok, :close}
      {:refused, {:screen, _reading}} = refused -> {refused, :close}
      other -> {other, nil}
    end
  end

  defp redraw(tmux, pane, session, release, see) do
    with {:ok, key} when is_binary(key) <- Screen.redraw_key(release),
         {:ok, :sent} <- Tmux.write(tmux, pane, session, {:keys, [key]}) do
      reread(tmux, pane, session, release, now() + see)
    else
      {:ok, nil} -> {{:unknown, {:screen, :unrecognized}}, :open}
      {:refused, _} = refused -> {refused, nil}
      {:unknown, reason} -> {{:unknown, {:redraw, reason}}, :open}
    end
  end

  # After the key: the screen read until it is recognized or the bound passes. Once recognized
  # the write goes on as at a first read, so a box that is not empty still refuses: the key
  # typed nothing into it (F-544's capture).
  defp reread(tmux, pane, session, release, deadline) do
    case empty_box(tmux, pane, session, release) do
      {:refused, {:screen, :unrecognized}} ->
        if now() >= deadline do
          {{:unknown, {:screen, :unrecognized}}, :open}
        else
          receive do
          after
            @look -> reread(tmux, pane, session, release, deadline)
          end
        end

      {:ok, _width} = ok ->
        {ok, :close}

      {:refused, {:screen, _reading}} = refused ->
        {refused, :close}

      # The key went: a capture that fails now says nothing of the screen.
      {_, reason} ->
        {{:unknown, {:redraw, reason}}, :open}
    end
  end

  # A typed command: `type`'s checks and writes. It answers the lines above the box read before
  # the command was typed, which its result is told from. A command read back by its caller
  # (`command/4`) reads none: `Screen` knows no result line of it.
  defp act({:command, session, text, checks}, see, tmux),
    do: typed_command(session, text, checks, see, tmux, text)

  defp act({:reconnect, session, server, checks}, see, tmux),
    do: typed_command(session, reconnect_text(server), checks, see, tmux, {:reconnect, server})

  defp act({:slash, session, text, {release, _turn} = checks, press}, see, tmux) do
    model = switch_model(text, release)

    with {:ok, before} <- typed_command(session, text, checks, see, tmux, model && text) do
      if model,
        do: asked(tmux, session, {release, text, model, before}, see, now() + press),
        else: {:ok, :sent}
    end
  end

  defp act({:result, session, release, reader}, _see, tmux) do
    with {:ok, pane} <- pane(tmux, session),
         do: read_result(tmux, pane, session, release, reader)
  end

  # Checked: a turn runs, the press lands, the turn ends.
  defp act({:interrupt, session, release}, see, tmux) do
    with :ok <- if(is_binary(release), do: :ok, else: {:refused, :no_release}),
         {:ok, pane} <- pane(tmux, session),
         :ok <- running(tmux, pane, session, release) do
      case Tmux.write(tmux, pane, session, {:keys, ["Escape"]}) do
        {:ok, :sent} ->
          ended(tmux, pane, session, release, now() + see)

        {:refused, _} = refused ->
          refused

        {:unknown, reason} ->
          {:unknown, {:escape, reason}}
      end
    end
  end

  defp act(:press_bound, see, tmux), do: {:ok, press_bound_at(see, Tmux.bound(tmux))}

  defp act({:look, session, release, cut?}, _see, tmux) do
    with :ok <- if(is_binary(release), do: :ok, else: {:refused, :no_release}),
         {:ok, pane} <- pane(tmux, session),
         {:ok, %{text: screen}} <- Tmux.capture(tmux, pane, session),
         {:ok, reading} <- read(screen, release, cut?) do
      Screen.still(reading, release)
    end
  end

  # Escape on the dialog named: checked shown, then left.
  defp act({:choose, session, kind, :esc, release, another}, see, tmux) do
    with :ok <- if(is_binary(release), do: :ok, else: {:refused, :no_release}),
         {:ok, pane} <- pane(tmux, session),
         {:ok, screen} <- dialog(tmux, pane, session, release, kind),
         {:ok, %{width: width} = screen} <-
           settled(tmux, pane, session, release, kind, screen, see),
         :ok <- standing(another, screen) do
      case Tmux.write(tmux, pane, session, {:keys, ["Escape"]}) do
        {:ok, :sent} ->
          left(tmux, pane, session, release, {kind, another, width}, now() + see)

        {:refused, _} = refused ->
          refused

        {:unknown, reason} ->
          {:unknown, {:escape, reason}}
      end
    end
  end

  defp act({:choose, session, kind, label, release, another}, see, tmux) do
    with :ok <- if(is_binary(release), do: :ok, else: {:refused, :no_release}),
         {:ok, pane} <- pane(tmux, session),
         {:ok, first} <- dialog(tmux, pane, session, release, kind),
         {:ok, screen} <- settled(tmux, pane, session, release, kind, first, see),
         {:ok, keys} <- Screen.option_keys(screen, label),
         :ok <- standing(another, screen),
         {:ok, :sent} <- move(tmux, pane, session, keys) do
      deadline = now() + see
      counted? = keys != [] and Screen.announced?(screen, release)

      # One Enter and never a second: a lost one moved the marker one option down (F-1094), so the
      # next would answer another option.
      with {:selected, back} <- selected(tmux, pane, session, release, kind, label, deadline),
           {:selected, back} <-
             resettled(
               counted?,
               tmux,
               pane,
               session,
               release,
               {kind, label},
               back,
               deadline + see
             ),
           {:back, :ok} <- {:back, standing(another, back)},
           {:ok, :sent} <- enter(tmux, pane, session) do
        left(tmux, pane, session, release, {kind, another, screen.width}, now() + see)
      else
        {:not_selected, reading} -> {:unknown, {:not_selected, reading}}
        {:back, {:refused, why}} -> {:unknown, {:not_selected, why}}
        unknown -> unknown
      end
    end
  end

  # What a press with no `another:` is told: its dialog is told by its text alone.
  defp same, do: {:ok, false}

  # Whether the dialog named is still the one its caller read, as far as the caller can tell
  # (`Menu.tla`'s Sign): asked before the first key, and again right before the Enter.
  defp standing(another, screen) do
    case asked(another, :press, screen) do
      {:ok, false} -> :ok
      {:ok, true} -> {:refused, :another_menu}
      {:unread, reason} -> {:refused, {:unread_calls, reason}}
    end
  end

  # Of a menu that shows only a part of its text the caller judges the reading too (F-1014).
  defp asked(another, _step, _screen) when is_function(another, 0), do: another.()
  defp asked(another, step, screen), do: another.(step, screen)

  # `Screen.read/2`, and for a caller that asks for it what stands of a menu taller than its pane.
  # What comes before a key asks for it: to a write, an interrupt and a way out of an unreadable
  # screen it is a menu as any other (F-1014, `Inlet.tla`'s `cut`).
  defp read(screen, release, false), do: Screen.read(screen, release)

  defp read(screen, release, true) do
    with {:unknown, {:unrecognized, _}} = unread <- Screen.read(screen, release) do
      case Screen.cut_menu(screen, release) do
        {:ok, %{rows: rows, question: question} = menu} ->
          menu = Map.drop(menu, [:rows, :question])

          {:ok,
           Map.merge(menu, %{state: :dialog, kind: :cut_menu, title: question, detail: rows})}

        _ ->
          unread
      end
    end
  end

  defp cut?(kind), do: is_tuple(kind) and elem(kind, 0) == :cut_menu

  # After the Enter, the dialog of `kind` leaves: the pane is read, and shows another screen or
  # another dialog, or is gone: tmux never gives a pane's id to another, so a pane gone is not
  # one that may still show the dialog. A screen being drawn (unrecognized) says nothing: a
  # program that dropped the Enter draws the same dialog again, and a loaded host shows that
  # draw half done (F-701). Nor does any other failed capture. A dialog that reads the same is
  # another one once `another` says so (`Menu.tla`'s Left, F-1011). A menu on a pane whose
  # width is not `width`, that of the settled read, says nothing by its lines, which wrap anew: a
  # person may have attached with another terminal (F-1014). An added directory's path wraps too.
  defp left(tmux, pane, session, release, {kind, another, width} = dialog, deadline) do
    {reading, now_width} =
      case Tmux.capture(tmux, pane, session) do
        {:ok, %{text: screen, width: now_width}} -> {read(screen, release, cut?(kind)), now_width}
        failed -> {failed, nil}
      end

    gone? =
      case reading do
        # Another size of the pane draws other rows, so the calls alone say it (`Menu.tla`'s Left).
        {:ok, %{kind: shown} = screen}
        when shown in [:menu, :cut_menu] and elem(kind, 0) == :cut_menu ->
          asked(another, :left, screen) == {:ok, true}

        {:ok, %{kind: shown}}
        when now_width != width and {elem(kind, 0), shown} in [menu: :menu, add_dir: :add_dir] ->
          another.() == {:ok, true}

        {:ok, screen} ->
          not shows?(screen, kind, release) or another.() == {:ok, true}

        {:refused, why} when why in [:no_pane, :no_server] ->
          true

        _ ->
          false
      end

    cond do
      gone? ->
        {:ok, :sent}

      now() >= deadline ->
        {:unknown, {:still_shown, reading}}

      true ->
        receive do
        after
          @look -> left(tmux, pane, session, release, dialog, deadline)
        end
    end
  end

  # Before any key: the dialog read until its reading has stayed the same for @settle, so the
  # program's second draw, which sets the selection back and cannot be read, has passed
  # (`Press.tla`'s Keys). A changed reading starts the wait again, and so does a screen caught
  # mid-draw (unrecognized); another screen refuses, as the first read does; past `see` beyond
  # @settle nothing went, so it is refused too. A countdown's clock is no change (`Press.tla`'s
  # Clock, F-664): it is drawn again every second, as often as @settle, so with it counted a
  # dialog that counts down never settles.
  defp settled(tmux, pane, session, release, kind, reading, see) do
    first = {reading, now()}
    settling(tmux, pane, session, release, kind, first, @settle, now() + @settle + see)
  end

  # After the marker's keys, for a dialog that counted down (`Press.tla`'s Again, F-1094): the
  # program takes its countdown away and then no Enter for a time that the screen does not show.
  # So the dialog is read until it stayed the same for @resettle. The countdown's going is a
  # change, which starts that wait again. The last of these reads is the one the Enter goes on:
  # the same dialog, its countdown gone, the marker on the label. Anything else gets no Enter.
  defp resettled(false, _tmux, _pane, _session, _release, _asked, back, _deadline),
    do: {:selected, back}

  defp resettled(true, tmux, pane, session, release, {kind, label}, back, deadline) do
    first = {back, now()}

    case settling(tmux, pane, session, release, kind, first, @resettle, deadline + @resettle) do
      {:ok, %{selected: ^label} = screen} ->
        if Screen.announced?(screen, release),
          do: {:not_selected, {:unsettled, screen}},
          else: {:selected, screen}

      {:ok, screen} ->
        {:not_selected, {:ok, screen}}

      {_, why} ->
        {:not_selected, why}
    end
  end

  defp settling(tmux, pane, session, release, kind, {reading, since}, settle, deadline) do
    receive do
    after
      @look -> :ok
    end

    next =
      case dialog(tmux, pane, session, release, kind) do
        {:ok, next} -> next
        {:refused, {:screen, :unrecognized}} -> :unrecognized
        refused -> refused
      end

    since = if still?(next, reading, release), do: since, else: now()

    cond do
      match?({:refused, _}, next) -> next
      next != :unrecognized and now() - since >= settle -> {:ok, next}
      now() >= deadline -> {:refused, {:unsettled, next}}
      true -> settling(tmux, pane, session, release, kind, {next, since}, settle, deadline)
    end
  end

  # Both readings are of `release`, which `Screen` read them by, so `still/2` takes it.
  defp still?(%{} = next, %{} = reading, release),
    do: Screen.still(next, release) == Screen.still(reading, release)

  defp still?(next, reading, _release), do: next == reading

  defp running(tmux, pane, session, release) do
    with {:ok, %{text: screen}} <- Tmux.capture(tmux, pane, session) do
      case read(screen, release, true) do
        {:ok, %{state: :running}} -> :ok
        {:ok, reading} -> {:refused, {:screen, reading}}
        {:unknown, {:unrecognized, _}} -> {:refused, {:screen, :unrecognized}}
        {:refused, _} = refused -> refused
      end
    end
  end

  # After the Escape, the turn ends: the screen shows anything but a turn running.
  defp ended(tmux, pane, session, release, deadline) do
    reading =
      with {:ok, %{text: screen}} <- Tmux.capture(tmux, pane, session),
           do: Screen.read(screen, release)

    cond do
      match?({:ok, %{state: state}} when state != :running, reading) ->
        {:ok, :sent}

      now() >= deadline ->
        {:unknown, {:still_running, reading}}

      true ->
        receive do
        after
          @look -> ended(tmux, pane, session, release, deadline)
        end
    end
  end

  # The dialog's reading, with the width of its pane.
  defp dialog(tmux, pane, session, release, kind) do
    with {:ok, %{text: screen, width: width}} <- Tmux.capture(tmux, pane, session) do
      case read(screen, release, cut?(kind)) do
        {:ok, screen} ->
          cond do
            not shows?(screen, kind, release) -> refused(screen)
            screen[:text_in_box] -> {:refused, :text_in_box}
            true -> {:ok, Map.put(screen, :width, width)}
          end

        {:unknown, {:unrecognized, _}} ->
          {:refused, {:screen, :unrecognized}}

        {:refused, _} = refused ->
          refused
      end
    end
  end

  # Whether a reading is the dialog named: a kind a rule names, or a menu by its title, detail,
  # options and count (`Menu.tla`'s Shows, F-997, F-1011). A menu that only lost its countdown is
  # the one named (`Press.tla`'s ShownBack and ShownLeave, F-1094).
  defp shows?(%{state: :dialog, kind: :menu} = s, {:menu, title, detail, options, count}, release)
       when is_list(detail),
       do:
         s[:count] == count and
           Screen.same?(%{s | title: title, detail: detail, options: options}, s, release)

  defp shows?(%{kind: :cut_menu} = s, {:cut_menu, title, detail, options}, _release),
    do: {s.title, s.detail, s.options} == {title, detail, options}

  defp shows?(%{state: :dialog, kind: :add_dir, paths: paths}, {:add_dir, paths}, _release),
    do: true

  defp shows?(%{state: :dialog, kind: kind}, kind, _release) when is_atom(kind), do: true
  defp shows?(_screen, _kind, _release), do: false

  defp refused(reading), do: {:refused, {:screen, reading}}

  defp move(_tmux, _pane, _session, []), do: {:ok, :sent}

  defp move(tmux, pane, session, keys) do
    case Tmux.write(tmux, pane, session, {:keys, keys}) do
      {:ok, :sent} -> {:ok, :sent}
      {:refused, _} = refused -> refused
      {:unknown, reason} -> {:unknown, {:keys, reason}}
    end
  end

  defp selected(tmux, pane, session, release, kind, label, deadline) do
    reading =
      with {:ok, %{text: screen}} <- Tmux.capture(tmux, pane, session),
           do: read(screen, release, cut?(kind))

    cond do
      match?({:ok, %{selected: ^label}}, reading) and shows?(elem(reading, 1), kind, release) ->
        {:selected, elem(reading, 1)}

      # An Enter now would send the person's text (F-1025).
      match?({:ok, %{text_in_box: true}}, reading) ->
        {:not_selected, :text_in_box}

      now() >= deadline ->
        {:not_selected, reading}

      true ->
        receive do
        after
          @look -> selected(tmux, pane, session, release, kind, label, deadline)
        end
    end
  end

  # The session's pane is the one its tag names; the writes check that tag again themselves.
  defp pane(tmux, session) do
    with {:ok, panes} <- Tmux.list_panes(tmux), do: pane_of(panes, session)
  end

  defp pane_of(panes, session) do
    case Enum.find(panes, &match?(%{tag: ^session}, &1)) do
      %{pane: pane} -> {:ok, pane}
      nil -> {:refused, :no_pane}
    end
  end

  defp turn(turn) do
    case turn.() do
      :ok -> :ok
      {:refused, reason} -> {:refused, {:turn, reason}}
      other -> {:refused, {:turn, other}}
    end
  end

  defp empty_box(tmux, pane, session, release) do
    with :panel <- box(tmux, pane, session, release), do: refused(:unrecognized)
  end

  # As `empty_box/4`, but a side question's panel is told from a screen that can't be read.
  defp box(tmux, pane, session, release) do
    with {:ok, %{text: screen, width: width}} <- Tmux.capture(tmux, pane, session) do
      case read(screen, release, true) do
        {:ok, %{state: :idle, box: :empty}} ->
          {:ok, width}

        {:ok, reading} ->
          refused(reading)

        {:unknown, {:unrecognized, _}} ->
          if match?({:ok, _panel}, Screen.side_question(screen, release)),
            do: :panel,
            else: refused(:unrecognized)

        {:refused, _} = refused ->
          refused
      end
    end
  end

  defp fits(text, width) do
    limit = width - @margin
    if String.length(text) <= limit, do: :ok, else: {:refused, {:too_long, limit}}
  end

  # The box is drawn after the keys arrive; the screen is read until it shows the text, or the
  # bound passes. Anything else drawn there (a turn started, a paste marker) is not the text.
  defp seen(tmux, pane, session, release, expected, deadline) do
    reading =
      with {:ok, %{text: screen}} <- Tmux.capture(tmux, pane, session),
           do: Screen.read(screen, release)

    cond do
      match?({:ok, %{state: :idle, box: {:text, ^expected}}}, reading) ->
        :seen

      now() >= deadline ->
        {:not_seen, reading}

      true ->
        receive do
        after
          @look -> seen(tmux, pane, session, release, expected, deadline)
        end
    end
  end

  # After the paste, the idle box holds text: the text, its fold, or its lines. A turn started,
  # a dialog, an empty box or a screen `Screen` cannot read is not the paste drawn.
  defp pasted(tmux, pane, session, release, deadline) do
    reading =
      with {:ok, %{text: screen}} <- Tmux.capture(tmux, pane, session),
           do: Screen.read(screen, release)

    drawn? =
      match?({:ok, %{state: :idle, box: {:text, _}}}, reading) or
        match?({:ok, %{state: :idle, box: {:lines, _}}}, reading)

    cond do
      drawn? ->
        :seen

      now() >= deadline ->
        {:not_seen, reading}

      true ->
        receive do
        after
          @look -> pasted(tmux, pane, session, release, deadline)
        end
    end
  end

  defp read_result(tmux, pane, session, release, reader) do
    with {:ok, %{text: screen}} <- Tmux.capture(tmux, pane, session) do
      case reader do
        {:reconnect, server} -> Screen.reconnect(screen, release, server)
        text -> Screen.result(screen, release, text)
      end
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp enter(tmux, pane, session) do
    case Tmux.write(tmux, pane, session, {:keys, ["Enter"]}) do
      {:ok, :sent} -> {:ok, :sent}
      {_, reason} -> {:unknown, {:enter, reason}}
    end
  end

  # The model a `/model <m>` asks for, on a release whose reading knows its result line; else
  # nil, and the command is typed as any other.
  defp switch_model(text, release) do
    with ["/model", model] <- String.split(text, " ", trim: true),
         {:ok, %{commands: %{"/model" => _}}} <- Screen.reading(release) do
      model
    else
      _ -> nil
    end
  end

  # After a `/model`'s Enter, in the same turn of the queue: its dialog pressed, its result
  # line, or nothing by `deadline`. Each answer is after the Enter, so no refusal is left.
  defp asked(tmux, session, {release, text, _model, before} = switch, see, deadline) do
    with {:ok, pane} <- pane(tmux, session),
         {:ok, %{text: screen}} <- Tmux.capture(tmux, pane, session) do
      case Screen.read(screen, release) do
        {:ok, %{state: :dialog, kind: :model_switch} = dialog} ->
          press_switch(tmux, pane, session, switch, dialog, see)

        _other ->
          if switched?(screen, release, text, before),
            do: {:ok, :sent},
            else: ask_later(tmux, session, switch, see, deadline)
      end
    else
      _capture -> ask_later(tmux, session, switch, see, deadline)
    end
  end

  defp ask_later(tmux, session, switch, see, deadline) do
    if now() >= deadline do
      {:ok, :sent}
    else
      receive do
      after
        @look -> asked(tmux, session, switch, see, deadline)
      end
    end
  end

  defp switched?(screen, release, text, before) do
    match?(
      {:ok, %{result: line, above: above}} when is_binary(line) and above != before,
      Screen.result(screen, release, text)
    )
  end

  # The dialog settled, then read again just before the one Enter: Yes selected, naming the
  # model asked for (`Reload.tla`'s Press).
  defp press_switch(tmux, pane, session, {release, _text, model, _before}, dialog, see) do
    with {:ok, _name} <- switch_to(dialog, model),
         {:ok, screen} <- settled(tmux, pane, session, release, :model_switch, dialog, see),
         {:ok, _name} <- switch_to(screen, model),
         {:ok, :sent} <- enter(tmux, pane, session),
         kind = {:model_switch, &same/0, screen.width},
         {:ok, :sent} <- left(tmux, pane, session, release, kind, now() + see) do
      {:ok, :pressed}
    else
      {:refused, why} -> {:unknown, {:press, why}}
      unknown -> unknown
    end
  end

  defp switch_to(screen, model) do
    case Screen.switch_to(screen, model) do
      {:ok, name} -> {:ok, name}
      {:refused, {:model_switch, _name} = why} -> {:unknown, why}
      {:refused, why} -> {:unknown, {:press, why}}
    end
  end
end
