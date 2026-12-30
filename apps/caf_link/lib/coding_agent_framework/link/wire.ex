defmodule CodingAgentFramework.Link.Wire do
  @moduledoc """
  The lines the two sides of a link send each other (`docs/build-notes/F-891.md`, B.3), one JSON
  object each. A pure module.

  - `{:hello, map}`: who speaks. Its `"v"` is `version/0` and its `"commit"` the app's build.
    A node's may have `"runs_with"`, what an instance must have the same to start an agent there.
  - `{:row, n, map}`: the sender's row number `n`, an order down or a fact up.
  - `{:got, n}`: every row up to `n` is on the reader's disk.
  - `:ask`: the instance heard nothing for a while. `:here`: the node's answer.
  - `{:q, ref, kind, of, left}`: a question, which no side stores, and the ms its asker still waits.
    `{:a, ref, {:ok | :refused, map}}`: its answer. A side sends a question only of a kind that the
    other side's hello names in `"reads"` (`CodingAgentFramework.Link.Reads`).

      iex> alias CodingAgentFramework.Link.Wire
      iex> Wire.encode({:got, 7})
      ~s({"got":7})
      iex> Wire.decode(~s({"got":7}))
      {:ok, {:got, 7}}
      iex> Wire.decode("a banner of some shell")
      {:refused, :bad_line}
  """

  alias CodingAgentFramework.Store.Hushed

  @version 1
  # A message holds what a person or an agent wrote, never a file. The bound keeps one row from
  # holding up every other on the link.
  @longest 1_048_576

  @type message ::
          {:hello, map}
          | {:row, pos_integer, map}
          | {:got, non_neg_integer}
          | :ask
          | :here
          | {:q, String.t(), String.t(), map, pos_integer}
          | {:a, String.t(), {:ok | :refused, map}}

  @doc """
  The protocol's version. Two sides with different ones exchange nothing but their hellos. A side
  cuts at a line it does not know. So a new kind of line needs a new version, or a word in the
  hello by which each side tells that it takes such lines, as `"reads"` is.
  """
  @spec version() :: pos_integer
  def version, do: @version

  @doc "The longest line, in bytes. A row that would be longer is refused before it is stored."
  @spec longest() :: pos_integer
  def longest, do: @longest

  @doc "Whether row `n` fits in a line."
  @spec fits(pos_integer, map) :: :ok | {:refused, {:too_large, pos_integer, pos_integer}}
  def fits(n, row) do
    size = byte_size(encode({:row, n, row}))
    if size > @longest, do: {:refused, {:too_large, size, @longest}}, else: :ok
  end

  @doc """
  The whole lines in `rest <> bytes`, and the new rest. A line that grows past `longest/0` with no
  end is refused, so a broken peer fills no memory. Start with `""`.

      iex> alias CodingAgentFramework.Link.Wire
      iex> {:ok, [], rest} = Wire.lines("", ~s({"got))
      iex> Wire.lines(rest, ~s(":7}\\n{"g))
      {:ok, [~s({"got":7})], ~s({"g)}
  """
  @spec lines(binary, binary) ::
          {:ok, [String.t()], binary} | {:refused, {:line_too_long, pos_integer}}
  def lines(rest, bytes) do
    # Only the new bytes are searched, so a long line that comes in many pieces stays cheap.
    [first | more] = :binary.split(bytes, "\n", [:global])
    {lines, [rest]} = Enum.split([rest <> first | more], -1)

    if Enum.any?([rest | lines], &(byte_size(&1) > @longest)),
      do: {:refused, {:line_too_long, @longest}},
      else: {:ok, lines, rest}
  end

  @doc "One message as one line, without its newline."
  @spec encode(message) :: String.t()
  def encode({:hello, hello}), do: JSON.encode!(%{hello: hello})
  def encode({:row, n, row}), do: JSON.encode!(%{n: n, row: row})
  def encode({:got, n}), do: JSON.encode!(%{got: n})
  def encode(:ask), do: ~s({"ask":true})
  def encode(:here), do: ~s({"here":true})

  def encode({:q, ref, kind, of, left}),
    do: JSON.encode!(%{q: ref, read: kind, of: of, left: left})

  def encode({:a, ref, {:ok, answer}}), do: JSON.encode!(%{a: ref, ok: answer})
  def encode({:a, ref, {:refused, why}}), do: JSON.encode!(%{a: ref, no: why})

  @doc """
  What a crash report may say of a process that holds lines: its `format_status/1`. A line may hold
  a person's text, so the message keeps only its tag, and the state loses its bytes. The reason and
  the stack are `hushed/1`'s, since `format_status/1` does not get the stack.

      iex> status = %{message: {:link_in, self(), "a text"}, state: %{rest: "a te", dials: 1}}
      iex> CodingAgentFramework.Link.Wire.hide(status)
      %{message: :link_in, state: %{dials: 1}}
  """
  @spec hide(map) :: map
  def hide(status) do
    Map.new(status, fn
      {:message, message} -> {:message, Hushed.tag(message)}
      {:state, %{} = state} -> {:state, Map.drop(state, [:rest, :text, :held])}
      {:log, _} -> {:log, []}
      other -> other
    end)
  end

  @doc """
  Runs a callback of a process that holds lines. A crash in it goes on as one that holds no value:
  what was raised, and the arguments that a stack may have, can be a line. Its kind and its places
  stay.

      iex> CodingAgentFramework.Link.Wire.hushed(fn -> raise "a text" end)
      ** (ErlangError) Erlang error: RuntimeError
  """
  @spec hushed((-> answer)) :: answer when answer: term
  defdelegate hushed(fun), to: Hushed, as: :run

  @doc "The message in a line. The refusal holds none of the line, which may be a person's text."
  @spec decode(String.t()) :: {:ok, message} | {:refused, :bad_line}
  def decode(line) do
    case JSON.decode(line) do
      {:ok, %{"hello" => %{"v" => v, "commit" => c} = hello}}
      when is_integer(v) and is_binary(c) ->
        {:ok, {:hello, hello}}

      {:ok, %{"n" => n, "row" => %{} = row}} when is_integer(n) and n > 0 ->
        {:ok, {:row, n, row}}

      {:ok, %{"got" => n}} when is_integer(n) and n >= 0 ->
        {:ok, {:got, n}}

      {:ok, %{"ask" => true}} ->
        {:ok, :ask}

      {:ok, %{"here" => true}} ->
        {:ok, :here}

      {:ok, %{"q" => ref, "read" => kind, "of" => %{} = of, "left" => left}}
      when is_binary(ref) and is_binary(kind) and is_integer(left) and left > 0 ->
        {:ok, {:q, ref, kind, of, left}}

      {:ok, %{"a" => ref, "ok" => %{} = answer}} when is_binary(ref) ->
        {:ok, {:a, ref, {:ok, answer}}}

      {:ok, %{"a" => ref, "no" => %{} = why}} when is_binary(ref) ->
        {:ok, {:a, ref, {:refused, why}}}

      _ ->
        {:refused, :bad_line}
    end
  end
end
