defmodule CodingAgentFramework.PanePartial do
  @moduledoc """
  The reader of one agent's reply as Claude Code writes it, before the transcript has it
  (F-751, `model/tla/PanePartial.tla`). Pure: `PaneWatch` runs it at each read of a watched
  pane. `take/2` folds the transcript's new bytes in, then the pane is captured, then
  `step/3` gives the next state and at most one event, the model's `Look`:

      %{event: "pane.partial", turn: prompt_uuid, index: 0, seq: 3, text: text,
        clipped: false, final: false, message_uuid: nil}
      # once the transcript holds the reply: its text is the transcript's
      %{event: "pane.partial", turn: …, index: 0, seq: 4, text: text, clipped: false,
        final: true, message_uuid: uuid}
      # a reply whose turn ended, or a new prompt followed, before its line was written
      %{event: "pane.partial", …, final: true, message_uuid: nil, text: last_partial_text}
      %{event: "pane.partial", turn: …, index: …, seq: …, state: :unreadable, why: why}

  `turn` is the uuid of the line that began the turn (a prompt or a notice), and `index` the
  reply's place among its turn's text replies. `text` is never a delta: a subscriber replaces
  what it shows. `seq` rises within a turn, across watches too (`new/1` takes it on).

  The rules, each a guard of the model:

  - **Recheck.** A step whose transcript grew across the screen's read sends nothing.
  - **Finals first.** While the transcript holds more of the turn's replies than finals were
    sent for, the step sends the next final.
  - **The cut reply.** A reply with a partial whose turn ended, or that a new turn followed,
    before its line was written gets a final with no uuid.
  - **Fresh text only.** The screen's reply is the one at `index` only if a block that is no
    reply (an echo, a tool call) was read since that reply's place opened: at the watch's first
    read, at the last final, or at a new turn. So a reply drawn and written whole between two
    reads gets only its final.
  - **First read.** A watch's first read takes its turn; replies already whole are not sent.
  - **Changes only.** A partial goes out when its text changed, an unreadable screen once.
  """

  alias CodingAgentFramework.Transcripts.Fold

  defstruct path: nil,
            at: 0,
            open: %{},
            queue: [],
            turns: [],
            taken: false,
            turn: nil,
            next_final: 0,
            partial_open: false,
            fresh: false,
            last: nil,
            shown: nil,
            seq: 0,
            seq_turn: nil

  @type t :: %__MODULE__{}
  @type screen ::
          {:ok, %{text: String.t(), clipped: boolean}} | {:ok, :past | :none} | {:unknown, term}

  @doc """
  A reader with no transcript read yet, for a watch that starts, or a transcript that changed
  under one. `seq` is `{turn, seq}` of the last event an earlier reader of the agent sent, so
  `seq` goes on rising within that turn. `path` names the transcript it reads (`path/1`).

      iex> CodingAgentFramework.PanePartial.new({"u-1", 4}).seq
      4
  """
  @spec new({String.t() | nil, non_neg_integer} | nil, String.t() | nil) :: t
  def new(seq, path \\ nil)
  def new(nil, path), do: %__MODULE__{path: path}
  def new({turn, seq}, path), do: %__MODULE__{path: path, seq_turn: turn, seq: seq}

  @slice 256_000

  @doc "The transcript this reader reads, as `new/2` was given it."
  @spec path(t) :: String.t() | nil
  def path(%__MODULE__{path: path}), do: path

  @doc "The byte of the transcript the next read starts at."
  @spec at(t) :: non_neg_integer
  def at(%__MODULE__{at: at}), do: at

  @doc "`{turn, seq}` of the last event, for `new/1` of the agent's next watch."
  @spec seq(t) :: {String.t() | nil, non_neg_integer}
  def seq(%__MODULE__{seq_turn: turn, seq: seq}), do: {turn, seq}

  @doc """
  Folds `bytes`, the transcript from `at/1` on, into the turns. Only whole lines are read;
  the rest is read again next time. Turns before the reader's own are dropped.
  """
  @spec take(t, binary) :: t
  def take(%__MODULE__{} = s, bytes) when byte_size(bytes) <= @slice, do: fold(s, bytes)

  # `Fold.entries/2` costs the square of the entries one call folds, so a long read is folded
  # in slices cut at a line's end; `open` and `queue` carry from one slice to the next.
  def take(%__MODULE__{} = s, bytes) do
    case :binary.match(bytes, "\n", scope: {@slice, byte_size(bytes) - @slice}) do
      {cut, 1} ->
        s = fold(s, binary_part(bytes, 0, cut + 1))
        take(s, binary_part(bytes, cut + 1, byte_size(bytes) - cut - 1))

      :nomatch ->
        fold(s, bytes)
    end
  end

  defp fold(s, bytes) do
    %{entries: entries, used: used, open: open, queue: queue} =
      Fold.entries(bytes, limit: 1_000_000, at: s.at, open: s.open, queue: s.queue)

    turns = Enum.reduce(entries, s.turns, &turned/2)
    keep = if s.taken, do: s.turn, else: turns |> List.last() |> elem_or_nil()
    %{s | at: s.at + used, open: open, queue: queue, turns: from(turns, keep)}
  end

  # The turns from `id` on, or all of them when `id` is not among them.
  defp from(turns, id) do
    case Enum.find_index(turns, fn {each, _} -> each == id end) do
      nil -> turns
      i -> Enum.drop(turns, i)
    end
  end

  defp elem_or_nil(nil), do: nil
  defp elem_or_nil({id, _}), do: id

  # Each turn as `{id, %{texts: [{uuid, text}], ended: boolean}}`, oldest first; the replies
  # before any prompt are turn nil's.
  defp turned(%{kind: kind, uuid: uuid}, turns) when kind in ["prompt", "notice"],
    do: turns ++ [{uuid, %{texts: [], ended: false}}]

  defp turned(%{kind: "assistant", uuid: uuid, text: text}, turns),
    do: last(turns, &%{&1 | texts: &1.texts ++ [{uuid, text}]})

  defp turned(%{kind: "system", subtype: "turn_duration"}, turns),
    do: last(turns, &%{&1 | ended: true})

  defp turned(%{kind: "interrupt"}, turns), do: last(turns, &%{&1 | ended: true})
  defp turned(_entry, turns), do: turns

  defp last([], fun), do: [{nil, fun.(%{texts: [], ended: false})}]
  defp last(turns, fun), do: List.update_at(turns, -1, fn {id, t} -> {id, fun.(t)} end)

  @doc """
  One read's step, after `take/2` and the capture: `screen` is `Screen.Partial.read/3`'s answer
  or `{:unknown, why}` for a pane not read, and `grew` whether the transcript grew across the
  capture. Answers the next state and nil or one event.
  """
  @spec step(t, screen, boolean) :: {t, map | nil}
  def step(%__MODULE__{} = s, _screen, true), do: {s, nil}

  def step(%__MODULE__{taken: false} = s, screen, false) do
    now = newest(s)
    {%{s | taken: true, turn: now, next_final: written(s, now), fresh: past?(screen)}, nil}
  end

  def step(%__MODULE__{} = s, screen, false) do
    texts = turn(s, s.turn).texts
    now = newest(s)

    cond do
      s.next_final < length(texts) ->
        {uuid, text} = Enum.at(texts, s.next_final)
        s = %{s | next_final: s.next_final + 1, partial_open: false, fresh: past?(screen)}

        send_event(s, s.next_final - 1,
          text: text,
          clipped: false,
          final: true,
          message_uuid: uuid
        )

      s.partial_open and (turn(s, s.turn).ended or now != s.turn) ->
        {text, clipped} = s.shown
        s = %{s | partial_open: false, fresh: past?(screen)}
        send_event(s, s.next_final, text: text, clipped: clipped, final: true, message_uuid: nil)

      now != s.turn ->
        turns = from(s.turns, now)

        {%{s | turn: now, turns: turns, next_final: 0, partial_open: false, fresh: past?(screen)},
         nil}

      match?({:unknown, _}, screen) ->
        unreadable(s, screen)

      text_of(screen) != nil and not turn(s, s.turn).ended and (s.fresh or s.partial_open) and
          s.last != {:partial, s.next_final, text_of(screen), clipped_of(screen)} ->
        partial(s, screen)

      true ->
        {%{s | fresh: s.fresh or past?(screen)}, nil}
    end
  end

  defp unreadable(%{last: {:unreadable, _}} = s, _screen), do: {s, nil}

  defp unreadable(s, {:unknown, why}) do
    {s, event} = send_event(s, s.next_final, state: :unreadable, why: why(why))
    {%{s | last: {:unreadable, why}}, event}
  end

  defp partial(s, {:ok, %{text: text, clipped: clipped}}) do
    {s, event} =
      send_event(s, s.next_final, text: text, clipped: clipped, final: false, message_uuid: nil)

    {%{
       s
       | partial_open: true,
         last: {:partial, s.next_final, text, clipped},
         shown: {text, clipped}
     }, event}
  end

  defp send_event(s, index, fields) do
    seq = if s.seq_turn == s.turn, do: s.seq + 1, else: 1

    event =
      Map.merge(%{event: "pane.partial", turn: s.turn, index: index, seq: seq}, Map.new(fields))

    {%{s | seq: seq, seq_turn: s.turn, last: {:sent, index}}, event}
  end

  defp why(why) when is_binary(why), do: why
  defp why(why), do: inspect(why)

  defp newest(%{turns: []}), do: nil
  defp newest(%{turns: turns}), do: elem(List.last(turns), 0)

  defp turn(s, id) do
    case List.keyfind(s.turns, id, 0) do
      {_, turn} -> turn
      nil -> %{texts: [], ended: false}
    end
  end

  defp written(s, id), do: length(turn(s, id).texts)

  # A block that is no reply, read whole: text drawn after it is a new reply.
  defp past?({:ok, kind}) when kind in [:past, :none], do: true
  defp past?(_screen), do: false

  defp text_of({:ok, %{text: text}}) when text != "", do: text
  defp text_of(_screen), do: nil
  defp clipped_of({:ok, %{clipped: clipped}}), do: clipped
  defp clipped_of(_screen), do: false
end
