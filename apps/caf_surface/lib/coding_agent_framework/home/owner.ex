defmodule CodingAgentFramework.Home.Owner do
  @moduledoc """
  Checks that the tree runs as its declared user and that its home is that user's (F-467). On a
  workstation the framework's files, sockets and agents belong to one user, `caf`, set up by the
  repository's host module (`nix/host`). A tree started as another user would write files the
  declared user cannot read, and hold sockets it cannot attach to, so the start is refused
  instead, before anything is written under the home. There is no fallback to the user that
  started the VM: a start runs as the config's `user`, or not at all.

  The check reads three facts:

    * the running user's name and uid, from the workstation's `id` program (the config's
      `programs`' `:id`): the library reads no environment, and `USER` would name whoever the
      environment says;
    * the owner of the home, from the home's own file status. A home that does not exist yet
      has no owner: the start makes it as the running user, which the check has shown to be the
      declared one;
    * the declared user, the config's `user`.

  A refusal names all three, `{:refused, {:not_caf_user, %{running_as: name, expected: user,
  home_owner: owner}}}`. The owner is a user's name, or its uid when no user has it, or `:none`
  for a home not made yet. A config with no `user` is refused the same way, `expected: nil`.

  A pure module: it starts no process but the `id` runs, and writes nothing.

      CodingAgentFramework.Home.Owner.check(config)
      #=> :ok
      #=> {:refused, {:not_caf_user, %{running_as: "me", expected: "caf", home_owner: "caf"}}}
  """

  alias CodingAgentFramework.{Config, Host, Shell}

  # Each `id` reads the user database once; a workstation answers well within this.
  @timeout 10_000

  @doc """
  Answers `:ok` when the tree runs as the config's `user` and its home is owned by that user,
  or does not exist yet. Otherwise answers `{:refused, {:not_caf_user, facts}}`, `facts` as the
  module doc says; `{:refused, {:no_program, :id}}` or `{:refused, {:no_program, :kill}}` when
  the config's `programs` lacks one; or `{:unknown, {:id, reason}}` and `{:unknown,
  {:home_owner, reason}}` when a fact could not be read.
  """
  @spec check(Config.t()) :: :ok | {:refused, term} | {:unknown, term}
  def check(%Config{} = c) do
    with {:ok, host, id} <- host(c),
         {:ok, name} <- id(host, id, ["-un"]),
         {:ok, uid} <- id(host, id, ["-u"]),
         {:ok, owner} <- owner(c.home) do
      if name == c.user and owner in [uid, :none] do
        :ok
      else
        facts = %{running_as: name, expected: c.user, home_owner: owner_name(host, id, owner)}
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

  defp id(host, id, args) do
    case Shell.run(host, id, args, timeout: @timeout) do
      {:ok, %{status: 0, output: out}} -> parse(args, String.trim(out))
      {:ok, %{status: status, output: out}} -> {:unknown, {:id, {status, out}}}
      {_, reason} -> {:unknown, {:id, reason}}
    end
  end

  defp parse(["-u"], out) do
    case Integer.parse(out) do
      {uid, ""} -> {:ok, uid}
      _ -> {:unknown, {:id, {:not_a_uid, out}}}
    end
  end

  defp parse(_args, out), do: {:ok, out}

  defp owner(home) do
    case File.stat(home) do
      {:ok, %File.Stat{uid: uid}} -> {:ok, uid}
      {:error, :enoent} -> {:ok, :none}
      {:error, reason} -> {:unknown, {:home_owner, reason}}
    end
  end

  # The owner's name for the refusal, read only once the start is refused: its uid when no user
  # has that uid, as `ls -l` shows it.
  defp owner_name(_host, _id, :none), do: :none

  defp owner_name(host, id, uid) do
    case id(host, id, ["-un", Integer.to_string(uid)]) do
      {:ok, name} when name != "" -> name
      _ -> uid
    end
  end
end
