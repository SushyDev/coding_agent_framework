defmodule CodingAgentFramework.Home.Owner do
  @moduledoc """
  Checks that the tree runs as its declared user and that its home is that user's (F-467). On a
  workstation the framework's files, sockets and agents belong to one user, `caf`, set up by the
  repository's host module (`nix/host`). A tree started as another user would write files the
  declared user cannot read, and hold sockets it cannot attach to, so the start is refused
  instead, before anything is written under the home. There is no fallback to the user that
  started the VM: a start runs as the config's `user`, or not at all.

  The check reads three facts:

    * the running user's name and uid, from one run of the workstation's `id` program (the
      config's `programs`' `:id`): the library reads no environment, and `USER` would name
      whoever the environment says;
    * the owner of the home, from the home's own link status (`File.lstat/1`). A home that does
      not exist yet has no owner: the start makes it as the running user;
    * the declared user, the config's `user`.

  A refusal names all three, `{:refused, {:not_caf_user, %{running_as: name, expected: user,
  home_owner: owner}}}`. The owner is a user's name, or its uid when no user has it, or `:none`
  for a home not made yet. A config with no `user` is refused the same way, `expected: nil`.

  Two homes are refused because another user could swap what the start writes into:

    * a home that is a symbolic link, `{:refused, {:home_is_link, home}}`, since its target
      can change after the check;
    * a home not made yet whose nearest existing parent is owned by neither the running user nor
      root, or is writable by its group or by others, `{:refused, {:home_parent_open, %{parent:
      path, owner: uid, mode: mode}}}`. Another user could make the home there first.

  The start runs the check again once the home's lock has made the home (`check_made/2`), so a
  home made by another user between the two is refused too. That second check reads only the
  home's status: it takes the running user from the first (F-1002). A process's user cannot
  change while it runs, so the second check loses nothing, and a start runs `id` once.

  A pure module: it starts no process but the `id` run, and writes nothing.

      CodingAgentFramework.Home.Owner.check(config)
      #=> {:ok, %{name: "caf", uid: 501}}
      #=> {:refused, {:not_caf_user, %{running_as: "me", expected: "caf", home_owner: "caf"}}}
  """

  import Bitwise

  alias CodingAgentFramework.{Config, Host, Shell}

  # One `id` reads the user database once. A Mac at a load above 100 took over 10 s (F-1002),
  # and a start that gives up leaves the app without its framework, so it waits as long as the
  # store's open does (`Store.start_bound/0`). Past it the start is `{:unknown, …}`, not retried.
  # A test passes a shorter one to `check/2`; the config has no key for it.
  @bound 30_000

  # The group- and other-write bits of a mode.
  @open_write 0o022

  @doc """
  Answers `{:ok, %{name: name, uid: uid}}`, the user the VM runs as, when that is the config's
  `user` and its home is owned by that user, or does not exist yet under a parent only that
  user or root can write. Otherwise answers:

    * `{:refused, {:not_caf_user, facts}}`, `facts` as the module doc says;
    * `{:refused, {:home_is_link, home}}` or `{:refused, {:home_parent_open, facts}}`;
    * `{:refused, {:no_program, :id}}` or `{:refused, {:no_program, :kill}}` when the config's
      `programs` lacks one;
    * `{:unknown, {:id, reason}}` when the running user could not be read. A user with no entry
      in the user database has a uid but no name, and answers `{:unknown, {:id, {:no_name,
      output}}}`;
    * `{:unknown, {:home_owner, reason}}` when the home's status could not be read.

  `bound` is how long the `id` run may take, `bound/0` unless given. Past it the answer is
  `{:unknown, {:id, {:timeout, bound}}}`.
  """
  @spec check(Config.t(), pos_integer) ::
          {:ok, %{name: String.t(), uid: non_neg_integer}} | {:refused, term} | {:unknown, term}
  def check(%Config{} = c, bound \\ @bound) do
    with {:ok, host, id} <- host(c),
         {:ok, name, uid} <- whoami(host, id, bound),
         :ok <- check(c, %{name: name, uid: uid}, :maybe_new),
         do: {:ok, %{name: name, uid: uid}}
  end

  @doc """
  Answers `:ok`, or as `check/1` does, for a home the start has just made, run by `who`, the
  user `check/1` answered: a home that is now missing is `{:unknown, {:home_owner, :enoent}}`,
  not a new one. It runs no `id`, but to name the owner of a home it refuses.
  """
  @spec check_made(Config.t(), %{name: String.t(), uid: non_neg_integer}) ::
          :ok | {:refused, term} | {:unknown, term}
  def check_made(%Config{} = c, %{name: _, uid: _} = who), do: check(c, who, :made)

  @doc """
  How long the start's one `id` run may take: 30 s, the store's start bound.

      iex> CodingAgentFramework.Home.Owner.bound()
      30_000
  """
  @spec bound() :: pos_integer
  def bound, do: @bound

  defp check(c, %{name: name, uid: uid}, stage) do
    with {:ok, owner} <- owner(c.home, stage),
         :ok <- parent(c.home, owner, uid) do
      if name == c.user and owner in [uid, :none] do
        :ok
      else
        facts = %{running_as: name, expected: c.user, home_owner: owner_name(c, owner)}
        {:refused, {:not_caf_user, facts}}
      end
    end
  end

  defp host(c) do
    case c.programs do
      %{id: id, kill: kill} -> {:ok, Host.local(c.workstation, kill), id}
      %{kill: _} -> {:refused, {:no_program, :id}}
      _ -> {:refused, {:no_program, :kill}}
    end
  end

  # `id` with no argument prints `uid=1000(name) gid=…`, both facts in one run. A uid with no
  # user database entry prints no name.
  defp whoami(host, id, bound) do
    with {:ok, out} <- id(host, id, [], bound) do
      case Regex.run(~r/\Auid=(\d+)(?:\(([^)]*)\))?/, out) do
        [_, uid, name] -> {:ok, name, String.to_integer(uid)}
        [_, _uid] -> {:unknown, {:id, {:no_name, out}}}
        nil -> {:unknown, {:id, {:not_a_uid, out}}}
      end
    end
  end

  defp id(host, id, args, bound) do
    case Shell.run(host, id, args, timeout: bound) do
      {:ok, %{status: 0, output: out}} -> {:ok, String.trim(out)}
      {:ok, %{status: status, output: out}} -> {:unknown, {:id, {status, out}}}
      {_, reason} -> {:unknown, {:id, reason}}
    end
  end

  defp owner(home, stage) do
    case {File.lstat(home), stage} do
      {{:ok, %File.Stat{type: :symlink}}, _} -> {:refused, {:home_is_link, home}}
      {{:ok, %File.Stat{uid: uid}}, _} -> {:ok, uid}
      {{:error, :enoent}, :maybe_new} -> {:ok, :none}
      {{:error, reason}, _} -> {:unknown, {:home_owner, reason}}
    end
  end

  # A home not made yet is made with `mkdir -p` semantics, under its nearest existing parent.
  # That parent's target is what the start writes into, so it is read with `File.stat/1`.
  defp parent(_home, owner, _uid) when owner != :none, do: :ok

  defp parent(home, :none, uid) do
    parent = existing_parent(Path.dirname(home))

    case File.stat(parent) do
      {:ok, %File.Stat{uid: owner, mode: mode}} ->
        if owner in [uid, 0] and (mode &&& @open_write) == 0 do
          :ok
        else
          {:refused, {:home_parent_open, %{parent: parent, owner: owner, mode: mode &&& 0o7777}}}
        end

      {:error, reason} ->
        {:unknown, {:home_owner, {parent, reason}}}
    end
  end

  defp existing_parent(path) do
    cond do
      File.exists?(path) -> path
      Path.dirname(path) == path -> path
      true -> existing_parent(Path.dirname(path))
    end
  end

  # The owner's name for the refusal, read only once the start is refused: its uid when no user
  # has that uid, as `ls -l` shows it.
  defp owner_name(_c, :none), do: :none

  defp owner_name(c, uid) do
    with {:ok, host, id} <- host(c),
         {:ok, name} when name != "" <- id(host, id, ["-un", Integer.to_string(uid)], @bound) do
      name
    else
      _ -> uid
    end
  end
end
