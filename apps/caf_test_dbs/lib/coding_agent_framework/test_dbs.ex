defmodule CodingAgentFramework.TestDbs do
  @moduledoc """
  An agent's own test databases (F-699): the reset the `test_db_reset` tool runs. A pure
  module with no process; each step is one `psql` run through `Shell`, bounded by the
  instance's `timeout`.

  **Whose names.** An agent's databases are the ones whose names begin with its prefix,
  `caf_<instance>_a<hash>_` (`prefix/2`): `<instance>` the eight hex digits the app gives this
  instance, the hash the first 8 hex digits of a SHA-256 of the agent's name. The caller is the
  agent its MCP token names, so no argument of a call chooses whose prefix it is. The prefix is
  23 bytes, so a name of at most 63 bytes leaves 40 for the app's own part. The app's test
  config builds its database's name from the variable `CAF_DB_PREFIX` (`env/2`), the one a job
  with a database gets for its own prefix (F-408): one config line serves both.

  **What a reset is.** `reset/3` takes one name or `:all_own`. A name that is not the caller's
  (`own?/2`: its prefix, then only letters, digits, `_` and `-`) is refused `{:not_own, name}`
  before any SQL runs. The SQL is fixed and takes only such names, double-quoted, so no role,
  grant, extension, or other database can be named through it. Each database is dropped and
  made again empty from `template0`, with its old encoding, collation and ctype.

  **Connections.** All connections use the server's one role, so a connection cannot be proved
  the caller's. The reset never ends one: while any session other than its own is on a chosen
  database, it is refused `{:in_use, n}`, `n` those sessions. The caller stops its own test run
  and calls again.

      iex> alias CodingAgentFramework.TestDbs
      iex> TestDbs.prefix("0a1b2c3d", "app-fix")
      "caf_0a1b2c3d_af78d83bd_"
      iex> TestDbs.own?("caf_0a1b2c3d_af78d83bd_", "caf_0a1b2c3d_af78d83bd_app_test2")
      true
      iex> TestDbs.own?("caf_0a1b2c3d_af78d83bd_", "app_test")
      false
      iex> TestDbs.own?("caf_0a1b2c3d_af78d83bd_", ~S(caf_0a1b2c3d_af78d83bd_x"; ALTER ROLE))
      false
  """

  alias CodingAgentFramework.{Host, Shell}

  @enforce_keys [:host, :socket, :port, :psql, :instance, :timeout]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}
  @type target :: String.t() | :all_own

  # A PostgreSQL name holds 63 bytes; a longer one would be cut, and two names could meet.
  @name_max 63
  @variable "CAF_DB_PREFIX"
  # The SQLSTATE of a database another session is using.
  @in_use "55006"

  @doc """
  Checks an instance's options: `:host` (the `Host` the server's socket is on), `:socket` (the
  socket's directory, absolute), `:port` (the port its socket file is named for, a string),
  `:psql` (the server's own `psql`, absolute), `:instance` (eight hex digits) and `:timeout`
  (ms, each `psql` run's bound). Answers `{:ok, t}` or `{:refused, {:bad, key}}`.

      iex> alias CodingAgentFramework.{Host, TestDbs}
      iex> {:ok, _} = TestDbs.new(host: Host.local("laptop", "/bin/kill"), socket: "/run/pg",
      ...>   port: "5432", psql: "/bin/psql", instance: "0a1b2c3d", timeout: 10_000)
      iex> TestDbs.new(host: Host.local("laptop", "/bin/kill"), socket: "/run/pg",
      ...>   port: "5432", psql: "psql", instance: "0a1b2c3d", timeout: 10_000)
      {:refused, {:bad, :psql}}
  """
  @spec new(keyword) :: {:ok, t} | {:refused, {:bad, atom}}
  def new(opts) do
    checks = [
      host: &match?(%Host{}, &1),
      socket: &absolute?/1,
      port: &(is_binary(&1) and &1 =~ ~r/\A[0-9]{1,5}\z/),
      psql: &absolute?/1,
      instance: &(is_binary(&1) and &1 =~ ~r/\A[0-9a-f]{8}\z/),
      timeout: &(is_integer(&1) and &1 > 0)
    ]

    case Enum.find(checks, fn {key, ok?} -> not ok?.(opts[key]) end) do
      nil -> {:ok, struct!(__MODULE__, Keyword.take(opts, Keyword.keys(checks)))}
      {key, _} -> {:refused, {:bad, key}}
    end
  end

  @doc "Agent `agent`'s prefix: `caf_<instance>_a<hash>_`, 23 bytes."
  @spec prefix(String.t(), String.t()) :: String.t()
  def prefix(instance, agent) do
    hash = :crypto.hash(:sha256, agent) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    "caf_#{instance}_a#{hash}_"
  end

  @doc """
  The variable an agent's test config reads its prefix from.

      iex> alias CodingAgentFramework.{Host, TestDbs}
      iex> {:ok, t} = TestDbs.new(host: Host.local("laptop", "/bin/kill"), socket: "/run/pg",
      ...>   port: "5432", psql: "/bin/psql", instance: "0a1b2c3d", timeout: 10_000)
      iex> TestDbs.env(t, "app-fix")
      [{"CAF_DB_PREFIX", "caf_0a1b2c3d_af78d83bd_"}]
  """
  @spec env(t, String.t()) :: [{String.t(), String.t()}]
  def env(%__MODULE__{instance: instance}, agent), do: [{@variable, prefix(instance, agent)}]

  @doc "Whether `name` is one of `prefix`'s: the prefix, then 1 or more safe bytes, 63 in all."
  @spec own?(String.t(), term) :: boolean
  def own?(prefix, name) do
    is_binary(name) and byte_size(name) <= @name_max and String.starts_with?(name, prefix) and
      binary_part(name, byte_size(prefix), byte_size(name) - byte_size(prefix)) =~
        ~r/\A[A-Za-z0-9_-]+\z/
  end

  @doc """
  Drops and makes again `agent`'s database `target`, or each of them for `:all_own`. Answers
  `{:ok, %{prefix: prefix, reset: names}}`; `{:refused, {:not_own, name}}`; `{:refused,
  {:no_database, name}}` for an own name the server does not have; `{:refused, {:in_use, n}}`;
  or `{:unknown, reason}` when a run failed or outlived the timeout. A reset that fails after
  some names were done answers `{:unknown, {:partial, done, reason}}`.

      TestDbs.reset(t, "app-fix", :all_own)
      #=> {:ok, %{prefix: "caf_0a1b2c3d_af78d83bd_", reset: ["caf_0a1b2c3d_af78d83bd_app_test"]}}
  """
  @spec reset(t, String.t(), target) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def reset(%__MODULE__{} = t, agent, target) when is_binary(agent) do
    prefix = prefix(t.instance, agent)

    with :ok <- target_own(prefix, target),
         {:ok, found} <- list(t, prefix),
         {:ok, chosen} <- choose(found, target),
         :ok <- idle(t, chosen),
         {:ok, names} <- recreate(t, chosen, []) do
      {:ok, %{prefix: prefix, reset: names}}
    end
  end

  defp target_own(_prefix, :all_own), do: :ok
  defp target_own(prefix, name), do: if(own?(prefix, name), do: :ok, else: not_own(name))

  defp not_own(name) when is_binary(name), do: {:refused, {:not_own, name}}
  defp not_own(name), do: {:refused, {:not_own, inspect(name)}}

  # The prefix holds only `[a-z0-9_]`, so it is a safe literal. A name the server has under
  # the prefix that `own?/2` refuses is left alone.
  defp list(t, prefix) do
    sql =
      "SELECT datname || '|' || pg_encoding_to_char(encoding) || '|' || " <>
        "coalesce(datcollate, '') || '|' || coalesce(datctype, '') FROM pg_database " <>
        "WHERE NOT datistemplate AND left(datname, #{byte_size(prefix)}) = '#{prefix}' " <>
        "ORDER BY datname"

    with {:ok, out} <- psql(t, [sql]) do
      found =
        for line <- String.split(out, "\n", trim: true),
            [name, enc, collate, ctype] <- [String.split(line, "|", parts: 4)],
            own?(prefix, name) and Enum.all?([enc, collate, ctype], &(&1 =~ ~r/\A[\w.@-]*\z/)),
            do: %{name: name, encoding: enc, collate: collate, ctype: ctype}

      {:ok, found}
    end
  end

  defp choose(found, :all_own), do: {:ok, found}

  defp choose(found, name) do
    case Enum.filter(found, &(&1.name == name)) do
      [] -> {:refused, {:no_database, name}}
      one -> {:ok, one}
    end
  end

  defp idle(_t, []), do: :ok

  defp idle(t, chosen) do
    names = Enum.map_join(chosen, ", ", &"'#{&1.name}'")

    sql =
      "SELECT count(*) FROM pg_stat_activity WHERE datname IN (#{names}) " <>
        "AND pid <> pg_backend_pid()"

    case psql(t, [sql]) do
      {:ok, out} ->
        case String.trim(out) do
          "0" -> :ok
          n -> {:refused, {:in_use, String.to_integer(n)}}
        end

      other ->
        other
    end
  end

  defp recreate(_t, [], done), do: {:ok, Enum.reverse(done)}

  defp recreate(t, [db | rest], done) do
    create =
      ~s(CREATE DATABASE "#{db.name}" TEMPLATE template0 ENCODING '#{db.encoding}') <>
        locale("LC_COLLATE", db.collate) <> locale("LC_CTYPE", db.ctype)

    case psql(t, [~s(DROP DATABASE "#{db.name}"), create]) do
      {:ok, _} -> recreate(t, rest, [db.name | done])
      {:unknown, {:sql, @in_use, _}} when done == [] -> {:refused, {:in_use, 1}}
      {:unknown, why} when done == [] -> {:unknown, why}
      {:unknown, why} -> {:unknown, {:partial, Enum.reverse(done), why}}
    end
  end

  defp locale(_key, ""), do: ""
  defp locale(key, value), do: " #{key} '#{value}'"

  # Each statement its own `-c`, so none is in a transaction (a drop cannot be). Errors print
  # only their SQLSTATE, so the answer reads the same in every locale.
  defp psql(t, statements) do
    args =
      ~w(-X -A -t -q -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate) ++
        ["-h", t.socket, "-p", t.port, "-d", "postgres"] ++
        Enum.flat_map(statements, &["-c", &1])

    case Shell.run(t.host, t.psql, args, timeout: t.timeout, max_output: 64_000) do
      {:ok, %{status: 0, output: out}} ->
        {:ok, out}

      {:ok, %{output: out} = run} ->
        case Regex.run(~r/\b([0-9A-Z]{5})\s*\z/, out) do
          [_, state] -> {:unknown, {:sql, state, run.status}}
          nil -> {:unknown, {:psql, run.status, String.slice(out, -500, 500)}}
        end

      {_refused_or_unknown, why} ->
        {:unknown, {:psql, why}}
    end
  end

  defp absolute?("/" <> _), do: true
  defp absolute?(_), do: false
end
