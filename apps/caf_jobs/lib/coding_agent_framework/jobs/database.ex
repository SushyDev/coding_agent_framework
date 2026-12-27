defmodule CodingAgentFramework.Jobs.Database do
  @moduledoc """
  A run's own database on a pool host (F-372, F-386, `model/tla/Clone.tla`): the host-side
  steps `Jobs.run/6` takes for its `db:` option. A pure module; each step is one shell on the
  host, run with the host's `Shell`, against the `caf` user's own PostgreSQL server (F-378).

  The server is found from the one line the host module writes to `/etc/caf-host/postgres`
  (`server/3`): the socket's directory, the port its socket file is named for, and the server's
  own `psql`, by tabs. A host entry names that file as `postgres:` to say it has a server.

  **Every name holds the instance** (F-386): the `Jobs` instance's own name, eight hex digits
  kept in the file `instance` beside its table (`instance/1`). Two `Jobs` on one server, of one
  app or of two, never make or sweep each other's databases.

  **The template** of a migrations digest is `caf_<instance>_tpl_<digest>` (`digest/3`: the
  files the app names in the worktree and its migrate command). It is built once: a run that
  finds none creates `<template>_build`, runs the migrate command against it in the copy, marks
  it a template that takes no connection, and renames it into place only then. The create is
  atomic in the server, so while one run builds, another of the same digest is refused
  `{:db, :template_busy}` at once. A run whose build finds the name taken at its rename drops
  its own build and clones the one there, so a template is never replaced. A new digest makes
  a new template. A template's comment is `<family> <ms>`: its migrations' family (`family/2`:
  the project and the paths, not what is in them) and the time it was last put in place or
  cloned from. The sweep at `Jobs`' start retires one by it (`retire/3`).

  **The clone** is `caf_<instance>_job_<id>`, made from its digest's template before the job's
  start and dropped (`drop/4`, `WITH (FORCE)`) once its end is read. An empty clone (F-411,
  `db: %{template: [], migrate: []}`) has the same name and is made fresh from `template0`:
  no digest, no build, no template kept for it.

  **The run's prefix** (F-408) is `caf_<instance>_x<hash>_`, the hash the first 8 hex digits
  of a SHA-256 of the job's id (`prefix/2`): 23 bytes, so a database the run makes under it
  has a name of at most 63 bytes when what follows the prefix is at most 40. The job gets it
  as `CAF_DB_PREFIX` and may make databases of its own under it while it runs; the drop after
  its end drops every database whose name begins with it (`drop_prefix/4`) before the clone.
  Two ids may hash alike: `Jobs` refuses a clone while another row that names a clone has its
  prefix.

  `orphans/4` lists what a sweep may drop on a host: the instance's clones, builds, templates
  and prefixes, and apart from them the names made before F-386 (`caf_job_<id>`,
  `caf_tpl_<digest>` and its build).

      iex> alias CodingAgentFramework.Jobs.Database
      iex> Database.check(%{template: ["priv/migrations"], migrate: ["/bin/mix", "ecto.migrate"]})
      :ok
      iex> Database.check(%{template: ["/abs"], migrate: ["mix"]})
      {:refused, {:bad, :db}}
      iex> Database.clone_name("0a1b2c3d", "run-7")
      {:ok, "caf_0a1b2c3d_job_run-7"}
      iex> Database.prefix("0a1b2c3d", "run-7")
      "caf_0a1b2c3d_xb4c05df0_"
      iex> Database.template_name("0a1b2c3d", "00ff00ff00ff00ff")
      "caf_0a1b2c3d_tpl_00ff00ff00ff00ff"
      iex> Database.env(%{dir: "/run/pg", port: "5432", user: "caf"}, "caf_0a1b2c3d_job_r",
      ...>   "caf_0a1b2c3d_x454349e4_")
      [{"PGHOST", "/run/pg"}, {"PGPORT", "5432"}, {"PGDATABASE", "caf_0a1b2c3d_job_r"},
       {"PGUSER", "caf"}, {"CAF_DB_PREFIX", "caf_0a1b2c3d_x454349e4_"}]
  """

  alias CodingAgentFramework.Shell

  @published "/etc/caf-host/postgres"
  # A PostgreSQL name holds 63 bytes; a longer one would be cut, and two runs could share it.
  @name_max 63
  @log_max 2_000

  # $1 the file. The user the run reaches the host as, by its real uid, which is what the
  # server's peer authentication checks (`id` is coreutils', on caf's `PATH`), then the file's
  # one line, three fields by tabs; `none` when the host has no such file.
  @server ~S"""
  [ -e "$1" ] || { echo none; exit 0; }
  IFS= read -r l < "$1" || exit 1
  printf 'line\t%s\t%s\n' "$(id -un 2>/dev/null)" "$l"
  """
  # $1 psql, $2 the socket's directory, $3 the port; then each statement. Errors print only
  # their SQLSTATE, so the answer is read the same in every locale.
  @psql ~S"""
  p=$1; export PGHOST=$2 PGPORT=$3; shift 3
  for s do
    "$p" -X -A -t -q -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate -d postgres -c "$s" 2>&1 || exit 1
  done
  """
  # $1 psql, $2 dir, $3 port, $4 the template's name: `ready` when it is there; else `build`
  # once this shell created its build database, or `busy` when another's is there (42P04).
  @begin ~S"""
  p=$1; export PGHOST=$2 PGPORT=$3; t=$4
  q() { "$p" -X -A -t -q -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate -d postgres -c "$1" 2>&1; }
  x=$(q "SELECT 1 FROM pg_database WHERE datname = '$t'") || { echo "$x"; exit 1; }
  [ "$x" = 1 ] && { echo ready; exit 0; }
  x=$(q "CREATE DATABASE \"${t}_build\"") && { echo build; exit 0; }
  case $x in *42P04*) echo busy; exit 0 ;; esac
  echo "$x"; exit 1
  """
  # $1 psql, $2 dir, $3 port, $4 the template's name, $5 its comment. The build is marked and
  # renamed into place; a name already taken (42P04) keeps its template, and this build is
  # dropped (the clone's own step then writes the comment of the one there).
  @finish ~S"""
  p=$1; export PGHOST=$2 PGPORT=$3; t=$4
  q() { "$p" -X -A -t -q -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate -d postgres -c "$1" 2>&1; }
  x=$(q "ALTER DATABASE \"${t}_build\" WITH IS_TEMPLATE true ALLOW_CONNECTIONS false") ||
    { echo "$x"; exit 1; }
  x=$(q "ALTER DATABASE \"${t}_build\" RENAME TO \"$t\"") && {
    x=$(q "COMMENT ON DATABASE \"$t\" IS '$5'") || { echo "$x"; exit 1; }
    echo ready; exit 0
  }
  case $x in *42P04*) ;; *) echo "$x"; exit 1 ;; esac
  q "ALTER DATABASE \"${t}_build\" IS_TEMPLATE false" >/dev/null
  x=$(q "DROP DATABASE IF EXISTS \"${t}_build\" WITH (FORCE)") || { echo "$x"; exit 1; }
  echo ready
  """
  # $1 psql, $2 dir, $3 port, $4 a SELECT whose columns are statements: psql runs each one by
  # itself (`\gexec`), out of any transaction, as DROP DATABASE needs; a null one is skipped.
  @gexec ~S"""
  p=$1; export PGHOST=$2 PGPORT=$3
  printf '%s \\gexec\n' "$4" |
    "$p" -X -A -t -q -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate -d postgres 2>&1
  """
  # $1 the copy; then the migrate command, in the environment `env` gives it.
  @migrate ~S"""
  cd "$1" && shift && exec "$@"
  """

  @doc """
  `:ok` for `nil` (no database), for `%{template: [], migrate: []}` (an empty clone, F-411:
  made fresh from the server's `template0`, with no template of its own), or for
  `%{template: paths, migrate: argv}`: `paths` relative paths in the worktree, at least one,
  none with `.` or `..`; `argv` a command whose program is an absolute path. Anything else is
  `{:refused, {:bad, :db}}`, the two half-empty shapes among them: paths with no command would
  name a template nothing builds, and a command with no paths a digest of the command alone, so
  a change to the migrations would not make a new template.

  Either shape may add `when: :host_has_server` (F-713, `conditional?/1`): the database is made
  only when the job's host has a server. Any other `when` is `{:refused, {:bad, :db}}`.

      iex> alias CodingAgentFramework.Jobs.Database
      iex> Database.check(%{template: [], migrate: []})
      :ok
      iex> Database.check(%{template: [], migrate: [], when: :host_has_server})
      :ok
      iex> Database.check(%{template: [], migrate: [], when: :always})
      {:refused, {:bad, :db}}
      iex> Database.check(%{template: [], migrate: ["/bin/mix", "ecto.migrate"]})
      {:refused, {:bad, :db}}
      iex> Database.check(%{template: ["priv/migrations"], migrate: []})
      {:refused, {:bad, :db}}
  """
  @spec check(term) :: :ok | {:refused, {:bad, :db}}
  def check(nil), do: :ok
  def check(%{when: :host_has_server} = db), do: check(Map.delete(db, :when))
  def check(%{template: [], migrate: []} = db) when map_size(db) == 2, do: :ok

  def check(%{template: [_ | _] = paths, migrate: [program | _] = argv} = db)
      when map_size(db) == 2 do
    if Enum.all?(paths, &relative?/1) and Enum.all?(argv, &is_binary/1) and
         Path.type(program) == :absolute,
       do: :ok,
       else: {:refused, {:bad, :db}}
  end

  def check(_), do: {:refused, {:bad, :db}}

  @doc """
  Whether a `db` that `check/1` took applies only on a host with a server (F-713,
  `model/tla/Clone.tla`'s `Cond`). On a host whose server's file is not there, such a job makes
  no clone and gets none of the variables of `env/3`; any other answer of `server/3` refuses
  it, as it refuses any job's database.

      iex> CodingAgentFramework.Jobs.Database.conditional?(%{template: [], migrate: [],
      ...>   when: :host_has_server})
      true
      iex> CodingAgentFramework.Jobs.Database.conditional?(%{template: [], migrate: []})
      false
  """
  @spec conditional?(map | nil) :: boolean
  def conditional?(db), do: match?(%{when: :host_has_server}, db)

  @doc """
  The migrations digest: the first 16 hex digits of a SHA-256 over every regular file under
  `paths` in `worktree` (each one's path and bytes, in path order) and the migrate command.
  A path that is not there is `{:refused, {:db, {:no_files, paths}}}`.
  """
  @spec digest(String.t(), [String.t()], [String.t()]) :: {:ok, String.t()} | {:refused, term}
  def digest(worktree, paths, argv) do
    case Enum.reject(paths, &File.exists?(Path.join(worktree, &1))) do
      [] ->
        files = paths |> Enum.flat_map(&files(worktree, &1)) |> Enum.uniq() |> Enum.sort()

        hash =
          Enum.reduce(files, :crypto.hash_init(:sha256), fn rel, h ->
            bytes = File.read!(Path.join(worktree, rel))
            :crypto.hash_update(h, [rel, 0, <<byte_size(bytes)::64>>, bytes])
          end)
          |> :crypto.hash_update(:erlang.term_to_binary(argv))
          |> :crypto.hash_final()

        {:ok, binary_part(Base.encode16(hash, case: :lower), 0, 16)}

      missing ->
        {:refused, {:db, {:no_files, missing}}}
    end
  end

  @doc """
  The instance's name, from the file `instance` in `dir` (the `Jobs` table's directory): eight
  hex digits, made at random and written once (to a temporary file, then renamed), so it holds
  while the directory does. `{:ok, name}`; `{:refused, {:bad, :instance}}` for a file that holds
  anything else; `{:error, reason}` when the file could not be read or written.
  """
  @spec instance(String.t()) :: {:ok, String.t()} | {:refused, {:bad, :instance}} | {:error, term}
  def instance(dir) do
    file = Path.join(dir, "instance")

    case kept_instance(dir) do
      {:error, :enoent} ->
        name = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
        temp = file <> ".new"

        with :ok <- File.write(temp, name <> "\n"),
             :ok <- File.rename(temp, file),
             do: {:ok, name}

      kept ->
        kept
    end
  end

  @doc "The name that `instance/1` made in `dir`, which is never made here: with no file, `{:error, :enoent}`."
  @spec kept_instance(String.t()) ::
          {:ok, String.t()} | {:refused, {:bad, :instance}} | {:error, term}
  def kept_instance(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "instance")) do
      name = String.trim_trailing(text, "\n")
      if name =~ ~r/\A[0-9a-f]{8}\z/, do: {:ok, name}, else: {:refused, {:bad, :instance}}
    end
  end

  @doc """
  The clone's name for job `id`: `{:ok, "caf_<instance>_job_<id>"}`, or `{:refused, {:bad,
  :db}}` for an id of other than letters, digits, `-` and `_`, or one too long for a PostgreSQL
  name (46 bytes at most).
  """
  @spec clone_name(String.t(), String.t()) :: {:ok, String.t()} | {:refused, {:bad, :db}}
  def clone_name(instance, id) do
    name = "caf_#{instance}_job_" <> id

    if id =~ ~r/\A[A-Za-z0-9_-]+\z/ and byte_size(name) <= @name_max,
      do: {:ok, name},
      else: {:refused, {:bad, :db}}
  end

  @doc """
  The prefix of job `id`'s extra databases: `caf_<instance>_x<hash>_`, the hash the first 8
  hex digits of a SHA-256 of the id. Every id has one, of 23 bytes.
  """
  @spec prefix(String.t(), String.t()) :: String.t()
  def prefix(instance, id) do
    hash = :crypto.hash(:sha256, id) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    "caf_#{instance}_x#{hash}_"
  end

  @doc "The template's name for a digest."
  @spec template_name(String.t(), String.t()) :: String.t()
  def template_name(instance, digest), do: "caf_#{instance}_tpl_" <> digest

  @doc """
  The family of a run's migrations: the first 8 hex digits of a SHA-256 over its project and
  its `db:`'s paths. Its templates of every digest are one family, and the sweep keeps the one
  of them last used (`retire/3`).
  """
  @spec family(String.t(), [String.t()]) :: String.t()
  def family(project, paths) do
    hash = :crypto.hash(:sha256, :erlang.term_to_binary({project, Enum.sort(paths)}))
    binary_part(Base.encode16(hash, case: :lower), 0, 8)
  end

  @doc """
  The templates a sweep retires, of `templates` as `orphans/4` gives them: each last used more
  than `keep` ms before `now` and not the one of its family last used. A template whose comment
  could not be read is kept.

      iex> alias CodingAgentFramework.Jobs.Database
      iex> Database.retire([
      ...>   %{name: "a", family: "f", used: 10}, %{name: "b", family: "f", used: 20},
      ...>   %{name: "c", family: "f", used: 95}, %{name: "d", family: "g", used: 5},
      ...>   %{name: "e", family: nil, used: nil}], 50, 100)
      ["a", "b"]
  """
  @spec retire([map], pos_integer, integer) :: [String.t()]
  def retire(templates, keep, now) do
    used = Enum.filter(templates, &is_integer(&1.used))

    newest =
      used
      |> Enum.group_by(& &1.family)
      |> Map.new(fn {family, of} -> {family, Enum.max_by(of, & &1.used).name} end)

    for t <- used, t.used < now - keep, newest[t.family] != t.name, do: t.name
  end

  @doc """
  The variables of a database `name` on `server`: `PGHOST`, `PGPORT`, `PGDATABASE` and `PGUSER`,
  the user the run reaches the host as (F-380), and for a job's clone its `prefix` as
  `CAF_DB_PREFIX`. No `PGPASSWORD`: the module's server takes its user by peer authentication on
  its socket. Every variable a client reads to connect is set, so none falls back to its default.
  """
  @spec env(map, String.t(), String.t() | nil) :: [{String.t(), String.t()}]
  def env(server, name, prefix \\ nil) do
    pg = [{"PGHOST", server.dir}, {"PGPORT", server.port}, {"PGDATABASE", name}]
    pg = pg ++ [{"PGUSER", server.user}]
    if prefix, do: pg ++ [{"CAF_DB_PREFIX", prefix}], else: pg
  end

  @doc """
  The host's server, from the file the host module writes (`/etc/caf-host/postgres` unless
  `file` names another): `{:ok, %{dir: dir, port: port, psql: psql, user: user}}`, `user` the
  user the run reaches the host as; `{:refused, {:db, :no_server}}` when the file is not there,
  `{:refused, {:db, :no_user}}` when the host names no user, `{:refused, {:db, {:bad_server, line}}}`, or
  `{:unknown, {:db, reason}}` when the host did not answer.
  """
  @spec server(map, String.t() | nil, timeout) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def server(ctx, file, timeout) do
    case sh(ctx, @server, [file || @published], timeout) do
      {:ok, %{status: 0, output: "none\n"}} ->
        {:refused, {:db, :no_server}}

      {:ok, %{status: 0, output: "line\t" <> out}} ->
        [user, line] = String.split(String.trim_trailing(out, "\n"), "\t", parts: 2)

        case {user, String.split(line, "\t")} do
          {"", _} ->
            {:refused, {:db, :no_user}}

          {_, ["/" <> _ = dir, port, "/" <> _ = psql]} ->
            {:ok, %{dir: dir, port: port, psql: psql, user: user}}

          _ ->
            {:refused, {:db, {:bad_server, line}}}
        end

      other ->
        {:unknown, {:db, {:server, other}}}
    end
  end

  @doc """
  Makes sure the template `tpl` (`%{name: template_name, family: family}`) is there, building
  it once if not: `migrate` runs in the copy at `copy`, with `env` and the build database's
  variables, for at most `timeout` ms. `:ok`; `{:refused, {:db, :template_busy}}` while another
  run builds it; `{:refused, {:db, {:migrate, status, tail}}}` when the command failed (its
  build dropped); or `{:unknown, {:db, reason}}`.
  """
  @spec template(map, map, map, map, timeout) :: :ok | {:refused, term} | {:unknown, term}
  def template(ctx, server, tpl, %{copy: copy, argv: argv, env: env}, timeout) do
    case psql(ctx, server, @begin, [tpl.name], timeout) do
      {:ok, "ready\n"} -> :ok
      {:ok, "busy\n"} -> {:refused, {:db, :template_busy}}
      {:ok, "build\n"} -> build(ctx, server, tpl, {copy, argv, env}, timeout)
      other -> {:unknown, {:db, {:template, other}}}
    end
  end

  defp build(ctx, server, %{name: t} = tpl, {copy, argv, env}, timeout) do
    pairs = Enum.map(env ++ env(server, t <> "_build"), fn {k, v} -> "#{k}=#{v}" end)
    args = pairs ++ [ctx.programs.paths.sh, "-c", @migrate, "caf-migrate", copy | argv]

    case Shell.run(ctx.programs.host, ctx.programs.paths.env, args, timeout: timeout) do
      {:ok, %{status: 0}} ->
        case psql(ctx, server, @finish, [t, comment(tpl)], timeout) do
          {:ok, "ready\n"} -> :ok
          other -> {:unknown, {:db, {:template, other}}}
        end

      {:ok, %{status: status, output: out}} ->
        drop(ctx, server, t <> "_build", timeout)
        {:refused, {:db, {:migrate, status, tail(out)}}}

      other ->
        drop(ctx, server, t <> "_build", timeout)
        {:unknown, {:db, {:migrate, other}}}
    end
  end

  @doc """
  Creates the clone `name` from the template `tpl` (as `template/5` takes it), its comment
  first naming it used now, or for `tpl` `:empty` (F-411) fresh from the server's own
  `template0`, which no comment marks: `:ok`, `{:refused, {:db, {:clone, output}}}` when the
  server refused it (a name already there, or the template gone), or `{:unknown, {:db,
  reason}}`.
  """
  @spec clone(map, map, String.t(), map | :empty, timeout) ::
          :ok | {:refused, term} | {:unknown, term}
  def clone(ctx, server, name, tpl, timeout) do
    statements =
      case tpl do
        :empty ->
          [~s(CREATE DATABASE "#{name}" TEMPLATE template0)]

        %{name: t} ->
          [
            ~s(COMMENT ON DATABASE "#{t}" IS '#{comment(tpl)}'),
            ~s(CREATE DATABASE "#{name}" TEMPLATE "#{t}")
          ]
      end

    case psql(ctx, server, @psql, statements, timeout) do
      {:ok, _} -> :ok
      {:unknown, {:ok, %{status: 1, output: out}}} -> {:refused, {:db, {:clone, tail(out)}}}
      other -> {:unknown, {:db, {:clone, other}}}
    end
  end

  @doc "Drops database `name` if it is there, ending its sessions: `:ok` or `{:unknown, reason}`."
  @spec drop(map, map, String.t(), timeout) :: :ok | {:unknown, term}
  def drop(ctx, server, name, timeout) do
    sql = ~s(DROP DATABASE IF EXISTS "#{name}" WITH \(FORCE\))

    case psql(ctx, server, @psql, [sql], timeout) do
      {:ok, _} -> :ok
      other -> {:unknown, {:db, {:drop, other}}}
    end
  end

  @doc """
  Drops every database whose name begins with `prefix` (a job's, `prefix/2`), ending its
  sessions, a template among them made an ordinary database first: `:ok` or `{:unknown,
  reason}`. The prefix's `\\`, `_` and `%` are escaped in its `LIKE`.
  """
  @spec drop_prefix(map, map, String.t(), timeout) :: :ok | {:unknown, term}
  def drop_prefix(ctx, server, prefix, timeout) do
    like = String.replace(prefix, ["\\", "_", "%"], &("\\" <> &1))

    sql =
      "SELECT CASE WHEN datistemplate THEN format('ALTER DATABASE %I IS_TEMPLATE false', " <>
        "datname) END, format('DROP DATABASE IF EXISTS %I WITH (FORCE)', datname) " <>
        "FROM pg_database WHERE datname LIKE '#{like}%' ESCAPE '\\'"

    case psql(ctx, server, @gexec, [sql], timeout) do
      {:ok, _} -> :ok
      other -> {:unknown, {:db, {:drop_prefix, other}}}
    end
  end

  @doc """
  Drops the template `name`: it is made an ordinary database first, as the server drops no
  template. `:ok` or `{:unknown, reason}`.
  """
  @spec drop_template(map, map, String.t(), timeout) :: :ok | {:unknown, term}
  def drop_template(ctx, server, name, timeout) do
    plain = ~s(ALTER DATABASE "#{name}" IS_TEMPLATE false)
    sql = ~s(DROP DATABASE IF EXISTS "#{name}" WITH \(FORCE\))

    case psql(ctx, server, @psql, [plain, sql], timeout) do
      {:ok, _} -> :ok
      other -> {:unknown, {:db, {:drop, other}}}
    end
  end

  @doc """
  The databases of `instance` on the host a sweep may drop: `{:ok, %{clones: ids, builds:
  names, templates: [%{name: name, family: family, used: ms}], prefixes: prefixes, legacy:
  %{clones: ids, builds: names, templates: names}}}`, where `prefixes` are the runs' prefixes
  (`prefix/2`) some database's name begins with, and `legacy` holds the names made before
  F-386, of no instance. A template whose comment cannot be read has `family` and `used` `nil`. Another
  instance's names are in none of them. `{:unknown, reason}` when the host did not answer.
  """
  @spec orphans(map, map, String.t(), timeout) :: {:ok, map} | {:unknown, term}
  def orphans(ctx, server, instance, timeout) do
    sql =
      "SELECT datname || '|' || coalesce(shobj_description(oid, 'pg_database'), '') " <>
        "FROM pg_database WHERE datname LIKE 'caf\\_%'"

    case psql(ctx, server, @psql, [sql], timeout) do
      {:ok, out} ->
        found =
          for l <- String.split(out, "\n", trim: true),
              do: List.to_tuple(String.split(l, "|", parts: 2))

        legacy = sort(found, "caf_")
        own = sort(found, "caf_#{instance}_")
        p = Regex.escape("caf_#{instance}_x")

        prefixes =
          for({n, _} <- found, [pre] <- [Regex.run(~r/\A#{p}[0-9a-f]{8}_/, n)], do: pre)
          |> Enum.uniq()

        legacy = %{legacy | templates: Enum.map(legacy.templates, & &1.name)}
        {:ok, own |> Map.put(:prefixes, prefixes) |> Map.put(:legacy, legacy)}

      other ->
        {:unknown, {:db, {:orphans, other}}}
    end
  end

  defp comment(tpl), do: "#{tpl.family} #{System.os_time(:millisecond)}"

  # The clones, builds and templates among `found` whose names begin `prefix`.
  defp sort(found, prefix) do
    p = Regex.escape(prefix)
    names = Enum.map(found, &elem(&1, 0))

    %{
      clones: for(n <- names, [_, id] <- [Regex.run(~r/\A#{p}job_(.+)\z/, n)], do: id),
      builds: for(n <- names, n =~ ~r/\A#{p}tpl_[0-9a-f]+_build\z/, do: n),
      templates: for({n, note} <- found, n =~ ~r/\A#{p}tpl_[0-9a-f]+\z/, do: used(n, note))
    }
  end

  defp used(name, note) do
    case Regex.run(~r/\A([0-9a-f]{8}) ([0-9]+)\z/, note) do
      [_, family, ms] -> %{name: name, family: family, used: String.to_integer(ms)}
      nil -> %{name: name, family: nil, used: nil}
    end
  end

  defp psql(ctx, server, script, args, timeout) do
    case sh(ctx, script, [server.psql, server.dir, server.port | args], timeout) do
      {:ok, %{status: 0, output: out}} -> {:ok, out}
      other -> {:unknown, other}
    end
  end

  defp sh(ctx, script, args, timeout),
    do:
      Shell.run(ctx.programs.host, ctx.programs.paths.sh, ["-c", script, "caf-db" | args],
        timeout: timeout
      )

  defp tail(out) when byte_size(out) > @log_max,
    do: binary_part(out, byte_size(out) - @log_max, @log_max)

  defp tail(out), do: out

  defp files(worktree, rel) do
    full = Path.join(worktree, rel)

    if File.dir?(full) do
      Path.wildcard(Path.join(full, "**"), match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, worktree))
    else
      [rel]
    end
  end

  defp relative?(p) when is_binary(p) and p != "",
    do: Path.type(p) == :relative and Enum.all?(Path.split(p), &(&1 not in [".", ".."]))

  defp relative?(_), do: false
end
