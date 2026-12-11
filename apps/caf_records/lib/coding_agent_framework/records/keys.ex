defmodule CodingAgentFramework.Records.Keys do
  @moduledoc """
  A records instance's key words and feature types (F-578; `docs/design.md`, "Records";
  `Records.tla`'s `KeyResolvesForever`, `TypeInSet` and `TypedWhenRequired`). A pure module:
  `CodingAgentFramework.Records` builds one at its start from its options and reads keys and
  types through it.

  **Words.** A key is a kind's word and a number. The feature kind has several words that
  name the same record: `FEAT` always, the instance's shown word `key_word` ("FEAT" by
  default), and its `aliases`. So with `key_word: "WORK"`, `FEAT-12` and `WORK-12` are one
  record, and answers show `WORK-12`. Every word resolves for as long as the instance runs, so
  a key that resolved once resolves again. The other kinds keep one word each: `KB`, `PRF`,
  `REL`.

  **Types.** `types` is the feature types the instance declares; none by default. With
  `type_required: true`, a feature created by a caller must name one. A record made before the
  instance declared types has none, and stays valid.

      iex> alias CodingAgentFramework.Records.Keys
      iex> {:ok, keys} = Keys.new(key_word: "WORK", aliases: ["TASK"], types: ["bug"])
      iex> Keys.parse(keys, "TASK-3")
      {:ok, nil, "feature", 3}
      iex> Keys.key(keys, "feature", 3)
      "WORK-3"
      iex> Keys.type(keys, "feature", "chore", :create)
      {:refused, {:bad, :type}}
  """

  @kinds %{"feature" => "FEAT", "knowledge" => "KB", "proof" => "PRF", "release" => "REL"}
  @word ~r/\A[A-Z][A-Z0-9]*\z/

  @enforce_keys [:key_word, :words, :pattern]
  defstruct [:key_word, :words, :pattern, types: [], type_required: false]

  @type t :: %__MODULE__{
          key_word: String.t(),
          words: %{String.t() => String.t()},
          pattern: Regex.t(),
          types: [String.t()],
          type_required: boolean
        }

  @doc "The kinds, each to its own word."
  @spec kinds() :: %{String.t() => String.t()}
  def kinds, do: @kinds

  @doc """
  Checks the options `types`, `type_required`, `key_word` and `aliases` and builds the
  instance's keys: `{:ok, keys}`, or `{:refused, {:bad, option}}`. A word is uppercase letters
  and digits, and no feature word is another kind's. `type_required: true` needs types.
  """
  @spec new(keyword) :: {:ok, t} | {:refused, {:bad, atom}}
  def new(opts) do
    types = Keyword.get(opts, :types) || []
    required = Keyword.get(opts, :type_required) || false
    key_word = Keyword.get(opts, :key_word) || "FEAT"
    aliases = Keyword.get(opts, :aliases) || []

    cond do
      not types?(types) -> {:refused, {:bad, :types}}
      not is_boolean(required) or (required and types == []) -> {:refused, {:bad, :type_required}}
      not word?(key_word) -> {:refused, {:bad, :key_word}}
      not words?(aliases) -> {:refused, {:bad, :aliases}}
      true -> {:ok, build(key_word, aliases, types, required)}
    end
  end

  defp build(key_word, aliases, types, required) do
    feature_words = Enum.uniq(["FEAT", key_word | aliases])
    others = for {kind, word} <- @kinds, kind != "feature", do: {word, kind}
    words = Map.new(others ++ Enum.map(feature_words, &{&1, "feature"}))
    # Longer words first, so a word that starts another one never takes its place.
    alternation = words |> Map.keys() |> Enum.sort_by(&(-String.length(&1))) |> Enum.join("|")

    %__MODULE__{
      key_word: key_word,
      words: words,
      pattern: Regex.compile!("\\A(?:([A-Z][A-Z0-9]*)-)?(#{alternation})-([1-9][0-9]*)\\z"),
      types: types,
      type_required: required
    }
  end

  @doc "The keys of an instance given no options: caf's words and no types."
  @spec default() :: t
  def default do
    {:ok, keys} = new([])
    keys
  end

  @doc """
  Reads `text` as a key: `{:ok, prefix | nil, kind, number}`, or `:none` when it has no key's
  shape. Any of the feature kind's words reads as the feature kind.
  """
  @spec parse(t, String.t()) :: {:ok, String.t() | nil, String.t(), pos_integer} | :none
  def parse(%__MODULE__{} = keys, text) when is_binary(text) do
    case Regex.run(keys.pattern, text) do
      [_, "", word, n] -> {:ok, nil, keys.words[word], String.to_integer(n)}
      [_, pre, word, n] -> {:ok, pre, keys.words[word], String.to_integer(n)}
      nil -> :none
    end
  end

  def parse(_keys, _text), do: :none

  @doc "The key shown for `kind` and `number`: a feature's under the instance's `key_word`."
  @spec key(t, String.t(), pos_integer) :: String.t()
  def key(%__MODULE__{key_word: word}, "feature", number), do: "#{word}-#{number}"
  def key(_keys, kind, number), do: "#{@kinds[kind]}-#{number}"

  @doc """
  The type a create (`:create`) or an update (`:update`) of a record of `kind` writes:
  `{:ok, type}`, `{:ok, nil}` for none, `{:refused, {:bad, :type}}` for a type outside the
  set or on a kind that is not a feature, or `{:refused, {:missing, :type}}` for a create with
  none when the instance requires one.
  """
  @spec type(t, String.t(), term, :create | :update) ::
          {:ok, String.t() | nil} | {:refused, {:bad | :missing, :type}}
  def type(keys, "feature", nil, :create),
    do: if(keys.type_required, do: {:refused, {:missing, :type}}, else: {:ok, nil})

  def type(_keys, _kind, nil, _when), do: {:ok, nil}

  def type(keys, "feature", type, _when) do
    if type in keys.types, do: {:ok, type}, else: {:refused, {:bad, :type}}
  end

  def type(_keys, _kind, _type, _when), do: {:refused, {:bad, :type}}

  @doc "Whether `v` is a key's word: uppercase letters and digits, from a letter."
  @spec word?(term) :: boolean
  def word?(v), do: is_binary(v) and v =~ @word and v not in ~w(KB PRF REL)

  @doc "Whether `v` is a list of words, as `aliases` takes."
  @spec words?(term) :: boolean
  def words?(v), do: is_list(v) and Enum.all?(v, &word?/1)

  @doc "Whether `v` is a list of distinct type names, none empty, as `types` takes."
  @spec types?(term) :: boolean
  def types?(v) do
    is_list(v) and Enum.all?(v, &(is_binary(&1) and String.trim(&1) != "")) and
      length(Enum.uniq(v)) == length(v)
  end
end
