defmodule CodingAgentFramework.HomeMove.Encoded do
  @moduledoc """
  The stored values of a framework home that a text search cannot read, by file, table and
  column (F-815, `model/tla/HomeMove.tla`'s `opaque` and `trusted`). This list is the only
  place they are named. Each entry gives its file (relative to the home, from
  `CodingAgentFramework.Store.Places`), its table, its column, how it is encoded, and the
  owner's function a rewrite runs on it, if any:

    * `:term`, an Erlang term in a BLOB (`:erlang.term_to_binary/1`);
    * `:base64_term`, such a term in base64, in a TEXT column;
    * `:integer`, a number the owner's function alone changes.

  An owner's function is the part's own, pure, and runs on every row of its column in a
  rewrite, whether or not the row holds an old path. It takes the row's decoded value (and the
  columns it names, in order) and gives the value to store: `Transcripts.Table.moved/1` makes a
  transcript's fold one the next read takes as rewritten, and `Mailbox.Table.moved_from_byte/2`
  makes a row not settled read its transcript from the start, and `Transcripts.Fold.moved_place/1`
  makes a delegate's stored place read its next chunk as rewritten. Both keep nothing that points at
  a byte a rewrite may have moved.

  **Decoding.** A term is read with `:erlang.binary_to_term/1`, without `:safe`, so an atom
  this build does not know is made rather than refused. Nothing in a decoded term is ever
  called. A value that does not decode is refused by name, before anything is changed.

  **The walk** (`walk/2`) rewrites each binary and each printable character list inside a
  term, and leaves an improper list, a bitstring that is not whole bytes, a function, a pid,
  a port and a reference whole. Two map keys that become equal are a refusal, never a lost
  entry. `left/2` then reads every part of the walked term, the parts the walk left whole
  included: an old path left anywhere in it is a refusal, as the rewrite cannot reach it.

  **Values nobody declared** are found by SQLite's `instr` (`fragments/1`): the old prefix as
  bytes in a BLOB, a compressed term (its first bytes 131, 80) in a BLOB, and the prefix's
  base64 in a TEXT. Random bytes start 131, 80 too, once in 65,536, so such a BLOB counts only
  when it decodes and holds an old path (`left/2`). In a file of the framework's own
  (`Places.ours?/1`) each is a refusal; in another file it is listed, as the framework does not
  know that file's columns.

  **Rows of another host** (F-979). Several hosts share one store, and a path is a path on one of
  them. In a file of the framework's own, a table with a `host` column is rewritten in the rows of
  the move's own host alone (`own/3`): the same text in another host's row is a path there, which
  did not move. A row with no host, or an empty one, is this host's. A table with no `host` column
  is this host's too.

  What `host` says is not the same in every table, so each table that has one is declared here, and
  a test fails for one that is not:

    * whose row it is (`whose/0`): each host writes its own, as in `agents`;
    * where the work runs, or which other host the row tells of (`elsewhere/0`), as in `jobs`. Some
      columns of such a table still name a place in this home, such as the worktree a job is synced
      from: `here?/2` says which, and they are rewritten in every row.

  **The check reads what the rewrite reads**: the same rows, every row of a column with an
  owner's function in both, and the same mapping, the project folders' pairs included. A value
  of such a column that does not decode, holds no old prefix as bytes and is no compressed term
  is left as it is in both: its owner reads it as nothing kept. Every other value that does not
  decode is a refusal in the check, so the rewrite never refuses what the check let through.

      iex> alias CodingAgentFramework.HomeMove.Encoded
      iex> Enum.map(Encoded.columns(), &{&1.table, &1.column}) |> Enum.take(2)
      [{"main_starts", "start"}, {"delegates", "start"}]
  """

  alias CodingAgentFramework.Mailbox
  alias CodingAgentFramework.Store.Places
  alias CodingAgentFramework.Transcripts

  @type codec :: :term | :base64_term | :integer
  @type column :: %{
          file: String.t(),
          table: String.t(),
          column: String.t(),
          codec: codec,
          owner: nil | {module, atom, [String.t()]}
        }

  @doc "Every declared column."
  @spec columns() :: [column]
  def columns do
    caf = Places.caf_db()
    services = Places.db(:services)

    [
      column(caf, "main_starts", "start", :term),
      column(caf, "delegates", "start", :term),
      column(caf, "delegates", "place", :term, {Transcripts.Fold, :moved_place, []}),
      column(caf, "handover_rows", "data", :term),
      column(caf, "settings_answers", "answers", :term),
      column(caf, "stream_delegates", "fold", :term),
      column(caf, "transcripts_sessions", "fold", :term, {Transcripts.Table, :moved, []}),
      column(
        caf,
        "messages",
        "from_byte",
        :integer,
        {Mailbox.Table, :moved_from_byte, ["status"]}
      ),
      column(Places.db(:jobs), "jobs", "record", :base64_term),
      column(Places.db(:runs), "runs", "spec", :base64_term),
      column(services, "services", "argv", :base64_term),
      column(services, "services", "env", :base64_term),
      column(services, "services", "prepare", :base64_term)
    ]
  end

  defp column(file, table, column, codec, owner \\ nil),
    do: %{file: file, table: table, column: column, codec: codec, owner: owner}

  # The tables whose `host` says whose row it is (F-979).
  @whose ~w(account_settings agent_ends agents allowed backgrounds checkouts delegates
            handover_rows intake_events intake_pauses intake_places intake_starts intake_stops
            main_starts refusals registry_reads registry_sessions settings_answers
            settings_declared stream_delegates stream_reads tmux_sample_reads tmux_samples
            transcripts_reads transcripts_sessions turn_costs turn_tools waits)

  # The tables whose `host` says where the work runs, or which other host the row tells of, each
  # with its columns that name a place in this home whatever that host is (F-979). A job and a
  # service run in a copy on their `host`, synced from a worktree here, and a numbered copy keeps
  # the worktree each of its trees came from. `runs` keeps in `host` where a run's job was last
  # read, and `job_queue` where a job was granted: everything else in the row is what its caller
  # here asked for.
  @elsewhere %{
    "copies" => ["trees"],
    "holds" => [],
    "host_agents" => [],
    "host_beats" => [],
    "host_calls" => [],
    "host_heads" => [],
    "host_holds" => [],
    "host_logins" => [],
    "host_runs" => [],
    "host_messages" => [],
    "host_prompts" => [],
    "host_removals" => [],
    "host_seats" => [],
    "host_starts" => [],
    "host_turns" => [],
    "job_queue" => :all,
    "jobs" => ["worktree", "record"],
    "leases" => [],
    "lent_logins" => [],
    "link_nodes" => [],
    "link_orders" => [],
    "link_passed" => [],
    "link_removed" => [],
    "link_replaced" => [],
    "messages" => [],
    "quiet_lifts" => [],
    "run_history" => [],
    "runs" => :all,
    "services" => ["worktree", "source"]
  }

  @doc "The tables whose `host` says whose row it is (see the moduledoc)."
  @spec whose() :: [String.t()]
  def whose, do: @whose

  @doc """
  The tables whose `host` says where the work runs, or which other host the row tells of (see the
  moduledoc).
  """
  @spec elsewhere() :: [String.t()]
  def elsewhere, do: Map.keys(@elsewhere)

  @doc """
  Whether `column` of `table` names a place in this home in every row, whatever the row's `host`.

      iex> alias CodingAgentFramework.HomeMove.Encoded
      iex> {Encoded.here?("jobs", "worktree"), Encoded.here?("jobs", "log")}
      {true, false}
  """
  @spec here?(String.t(), String.t()) :: boolean
  def here?(table, column) do
    case Map.get(@elsewhere, table, []) do
      :all -> true
      columns -> column in columns
    end
  end

  @doc """
  The SQL that keeps a query to the rows of `host` in a table with `columns`, as an `AND` after a
  `WHERE`, with `host` bound as parameter `at`: `{sql, args}`. A row with no host, or an empty
  one, is this host's: a job no host took yet has one. Nothing is added for a table with no
  `host` column, or for no `host`.

      iex> alias CodingAgentFramework.HomeMove.Encoded
      iex> Encoded.own(["name", "host"], "laptop", 2)
      {~s| AND ("host" IS NULL OR "host" IN ('', ?2))|, ["laptop"]}
      iex> Encoded.own(["name"], "laptop", 2)
      {"", []}
  """
  @spec own([String.t()], String.t() | nil, pos_integer) :: {String.t(), [String.t()]}
  def own(columns, host, at) do
    if host != nil and "host" in columns,
      do: {~s| AND ("host" IS NULL OR "host" IN ('', ?#{at}))|, [host]},
      else: {"", []}
  end

  @doc """
  What a walk needs to know of a database file at `path` when each of `homes` may hold it: the
  columns declared for it, whether it is the framework's own, and then `host`, whose rows the
  move may change (`own/3`). A file in no home is another's, and what its `host` columns mean is
  not known, so it has none.

      iex> alias CodingAgentFramework.HomeMove.Encoded
      iex> place = Encoded.place(["/h"], "laptop")
      iex> {length(place.("/h/caf.db").declared), place.("/h/caf.db").ours, place.("/x/a.db").ours}
      {8, true, false}
      iex> {place.("/h/caf.db").host, place.("/h/projects/app/dev.db").host}
      {"laptop", nil}
  """
  @spec place([String.t()], String.t()) ::
          (String.t() -> %{declared: [column], ours: boolean, host: String.t() | nil})
  def place(homes, host) do
    by_file = Enum.group_by(columns(), & &1.file)

    fn path ->
      case Enum.find_value(homes, &relative(path, &1)) do
        nil ->
          %{declared: [], ours: false, host: nil}

        rel ->
          ours = Places.ours?(rel)
          %{declared: Map.get(by_file, rel, []), ours: ours, host: if(ours, do: host)}
      end
    end
  end

  defp relative(path, home) do
    if String.starts_with?(path, home <> "/"),
      do: binary_part(path, byte_size(home) + 1, byte_size(path) - byte_size(home) - 1)
  end

  @doc """
  The framework's own database files under `home` that are there: `caf.db`, `claims.db`, and
  each SQLite file under `parts/`. `kind` tells a file's kind by its first bytes.
  """
  @spec files(String.t(), (String.t() -> atom)) :: [String.t()]
  def files(home, kind) do
    roots = [Places.caf_db(), Places.claims_db()]
    top = for name <- roots, path = Path.join(home, name), File.regular?(path), do: path
    top ++ Enum.filter(Path.wildcard(Path.join(home, "parts/**/*")), &database?(&1, kind))
  end

  defp database?(path, kind), do: File.regular?(path) and kind.(path) == :sqlite

  @doc """
  The value stored in a column of `codec`, decoded: `{:ok, term}` or `:error`.

      iex> alias CodingAgentFramework.HomeMove.Encoded
      iex> text = Base.encode64(:erlang.term_to_binary(["/o/x"]))
      iex> {Encoded.decode(:base64_term, text), Encoded.decode(:term, "no")}
      {{:ok, ["/o/x"]}, :error}
  """
  @spec decode(codec, term) :: {:ok, term} | :error
  def decode(:integer, value), do: {:ok, value}

  def decode(:base64_term, text) when is_binary(text) do
    case Base.decode64(text) do
      {:ok, bytes} -> decode(:term, bytes)
      :error -> :error
    end
  end

  def decode(:term, bytes) when is_binary(bytes) do
    {:ok, :erlang.binary_to_term(bytes)}
  rescue
    ArgumentError -> :error
  end

  def decode(_codec, _value), do: :error

  @doc """
  `term` encoded as `old`, the value it replaces, was: a compressed term stays compressed.
  """
  @spec encode(codec, term, term) :: term
  def encode(:integer, value, _old), do: value
  def encode(:term, term, old), do: {:blob, to_binary(term, old)}

  def encode(:base64_term, term, old),
    do: Base.encode64(to_binary(term, Base.decode64!(old)))

  defp to_binary(term, <<131, 80, _::binary>>), do: :erlang.term_to_binary(term, [:compressed])
  defp to_binary(term, _old), do: :erlang.term_to_binary(term)

  @doc """
  `term` with `replace` run on each binary and each printable character list in it. Answers
  `{:ok, term}`, or `{:refused, {:key_clash, key}}` when two keys of a map become one.

      iex> alias CodingAgentFramework.HomeMove.Encoded
      iex> up = &String.replace(&1, "/o", "/n")
      iex> Encoded.walk(%{dir: "/o/x", argv: [~c"/o", {:keep, [1 | "/o"]}]}, up)
      {:ok, %{dir: "/n/x", argv: [~c"/n", {:keep, [1 | "/o"]}]}}
      iex> Encoded.walk(%{"/o" => 1, "/n" => 2}, up)
      {:refused, {:key_clash, "/n"}}
  """
  @spec walk(term, (binary -> binary)) :: {:ok, term} | {:refused, term}
  def walk(term, replace) do
    {:ok, rewrite(term, replace)}
  catch
    {:key_clash, _} = clash -> {:refused, clash}
  end

  defp rewrite(binary, replace) when is_binary(binary), do: replace.(binary)

  defp rewrite(list, replace) when is_list(list) do
    cond do
      not proper?(list) -> list
      list != [] and :io_lib.printable_unicode_list(list) -> chars(list, replace)
      true -> Enum.map(list, &rewrite(&1, replace))
    end
  end

  defp rewrite(tuple, replace) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&rewrite(&1, replace)) |> List.to_tuple()

  defp rewrite(map, replace) when is_map(map) do
    new = Map.new(map, fn {k, v} -> {rewrite(k, replace), rewrite(v, replace)} end)

    if map_size(new) == map_size(map) do
      new
    else
      throw({:key_clash, clash(map, replace)})
    end
  end

  defp rewrite(other, _replace), do: other

  defp chars(list, replace) do
    text = List.to_string(list)

    case replace.(text) do
      ^text -> list
      new -> String.to_charlist(new)
    end
  end

  defp clash(map, replace) do
    map
    |> Map.keys()
    |> Enum.group_by(&rewrite(&1, replace))
    |> Enum.find_value(fn {key, olds} -> if length(olds) > 1, do: key end)
  end

  defp proper?([]), do: true
  defp proper?([_ | rest]), do: proper?(rest)
  defp proper?(_), do: false

  @doc """
  How many old paths `count` finds anywhere in `term`: in each binary, character list, atom,
  improper list, bitstring's whole bytes and function's captured values. What the walk left
  whole is read too, so an old path it could not reach is found.

      iex> alias CodingAgentFramework.HomeMove.Encoded
      iex> n = &length(String.split(&1, "/o")) - 1
      iex> Encoded.left({[1 | "/o"], :"/o", "/n"}, n)
      2
  """
  @spec left(term, (binary -> non_neg_integer)) :: non_neg_integer
  def left(binary, count) when is_binary(binary), do: count.(binary)

  def left(bits, count) when is_bitstring(bits) do
    whole = div(bit_size(bits), 8)
    <<bytes::binary-size(^whole), _::bitstring>> = bits
    count.(bytes)
  end

  def left(atom, count) when is_atom(atom), do: count.(Atom.to_string(atom))
  def left([], _count), do: 0

  def left([head | tail], count) do
    chars =
      if is_integer(head) and printable?([head | tail]), do: chars_left([head | tail], count)

    chars || left(head, count) + left(tail, count)
  end

  def left(tuple, count) when is_tuple(tuple), do: left(Tuple.to_list(tuple), count)

  def left(map, count) when is_map(map),
    do: Enum.reduce(map, 0, fn {k, v}, n -> n + left(k, count) + left(v, count) end)

  def left(fun, count) when is_function(fun) do
    case Function.info(fun, :env) do
      {:env, env} -> left(env, count)
      _ -> 0
    end
  end

  def left(_other, _count), do: 0

  defp printable?(list), do: proper?(list) and :io_lib.printable_unicode_list(list)
  defp chars_left(list, count), do: count.(List.to_string(list))

  @doc """
  What `instr` looks for so that a value holding an old prefix is never missed: each prefix as
  bytes (`:bytes`), and for TEXT, each prefix's base64 (`:base64`) in its three alignments,
  cut to the characters that do not depend on the bytes around it.

      iex> CodingAgentFramework.HomeMove.Encoded.fragments(["/srv/ab"]).base64
      ["L3Nydi9h", "9zcnYv", "vc3J2L2Fi"]
  """
  @spec fragments([String.t()]) :: %{bytes: [binary], base64: [String.t()]}
  def fragments(olds) do
    base64 =
      for old <- olds, pad <- 0..2 do
        bytes = String.duplicate(<<0>>, pad) <> old
        whole = div(byte_size(bytes), 3) * 3
        encoded = Base.encode64(binary_part(bytes, 0, whole))
        drop = Enum.at([0, 2, 3], pad)
        binary_part(encoded, drop, byte_size(encoded) - drop)
      end

    %{bytes: olds, base64: Enum.uniq(base64)}
  end
end
