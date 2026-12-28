defmodule CodingAgentFramework.Runs.LogLines do
  @moduledoc """
  The bytes of a job's log as the lines that a run's wrapper prints: `o <line>` for each line that has its
  newline, and one `p <text>` for a last text that has none (F-891, unit 10e; `model/tla/HostLog.tla`). Pure.

  A text without a newline is held until the log's end, however long it is. So the same bytes give the same
  lines, wherever they were cut, and a count of printed lines says where to go on. `new/1` takes that count,
  and leaves out as many.

      iex> alias CodingAgentFramework.Runs.LogLines
      iex> {lines, s} = LogLines.feed(LogLines.new(0), "one\\n10%\\r2")
      iex> {lines, more} = {lines, LogLines.feed(s, "0%\\nlast")}
      iex> {lines, elem(more, 0), LogLines.last(elem(more, 1))}
      {["o one"], ["o 10%\\r20%"], ["p last"]}
      iex> {lines, s} = LogLines.feed(LogLines.new(2), "one\\ntwo\\nthree\\nlast")
      iex> {lines, LogLines.last(s), LogLines.last(%{s | skip: 1})}
      {["o three"], ["p last"], []}
  """

  @type t :: %{skip: non_neg_integer, held: iodata}

  @doc "The state at the log's first byte, with `skip` lines printed before."
  @spec new(non_neg_integer) :: t
  def new(skip), do: %{skip: skip, held: []}

  @doc "The lines that end in `text`, the log's next bytes."
  @spec feed(t, binary) :: {[String.t()], t}
  def feed(s, text) do
    case :binary.split(text, "\n", [:global]) do
      [part] ->
        {[], %{s | held: [s.held | part]}}

      [first | rest] ->
        {whole, [held]} = Enum.split(rest, -1)
        lines = [IO.iodata_to_binary([s.held | first]) | whole]
        {left_out, told} = Enum.split(lines, s.skip)
        {Enum.map(told, &("o " <> &1)), %{s | skip: s.skip - length(left_out), held: held}}
    end
  end

  @doc "What is left at the log's end."
  @spec last(t) :: [String.t()]
  def last(%{skip: skip, held: held}) do
    text = IO.iodata_to_binary(held)
    if text == "" or skip > 0, do: [], else: ["p " <> text]
  end
end
