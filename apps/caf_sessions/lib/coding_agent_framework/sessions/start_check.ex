defmodule CodingAgentFramework.Sessions.StartCheck do
  @moduledoc """
  Whether a headless process started with the hooks and MCP servers its launch passed (F-893,
  `Start.tla`'s `bare`). Pure: it compares the agent row's `expects`, written before the hold,
  with the process's first init, as `Stream.Fold` keeps it.

  A process whose `SessionStart` hook wrote no line before that init runs with its hooks off, as
  one started with `--bare` does. A server counts as there when the init names it at all, also as
  failed. Only when it names none of the passed servers were they not taken.

  A wrong answer here ends a healthy agent. So a start fails only on a release whose lines were
  recorded (`recorded/0`). On any other the answer is `:unchecked`, with what was missing.
  """

  alias CodingAgentFramework.Stream.Fold

  @type reason ::
          {:hooks_off, String.t() | nil} | {:servers_missing, [String.t()]} | :other_account

  # The releases `cli_start_lines_test.exs` recorded: each hook case, and each kind of server.
  @recorded ~w(2.1.322 2.1.354 2.1.358)

  @doc "The Claude Code releases on which a start may fail by this check."
  @spec recorded() :: [String.t()]
  def recorded, do: @recorded

  @doc """
  What the first init in `fold` says of a start that expects `expects` (the row's JSON text).
  `:ok` also when nothing is expected: no `SessionStart` hook and no server, or no text at all.

      iex> alias CodingAgentFramework.Sessions.StartCheck
      iex> expects = ~s({"start_hook":true,"servers":["tools"]})
      iex> init = %{release: "2.1.354", servers: ["tools"]}
      iex> StartCheck.read(expects, %{start_hook: true, first_init: init})
      :ok
      iex> StartCheck.read(expects, %{start_hook: false, first_init: init})
      {:failed, {:hooks_off, "2.1.354"}}
      iex> StartCheck.read(expects, %{start_hook: true, first_init: %{init | servers: []}})
      {:failed, {:servers_missing, ["tools"]}}
      iex> StartCheck.read(expects, %{start_hook: false, first_init: %{init | release: "9.0.0"}})
      {:unchecked, "9.0.0", {:hooks_off, "9.0.0"}}
      iex> StartCheck.read(nil, %{start_hook: false, first_init: init})
      :ok
  """
  @spec read(String.t() | nil, map) ::
          :ok | {:failed, reason} | {:unchecked, String.t() | nil, reason | nil}
  def read(nil, _fold), do: :ok

  def read(expects, fold) do
    case JSON.decode(expects) do
      {:ok, %{"start_hook" => false, "servers" => []}} -> :ok
      {:ok, %{"start_hook" => hook, "servers" => servers}} -> judge(hook, servers, fold)
      _ -> :ok
    end
  end

  # A fold whose first init an older build read says nothing of it.
  defp judge(_hook, _servers, %{first_init: nil}), do: {:unchecked, nil, nil}

  defp judge(hook, servers, %{first_init: %{release: release} = init} = fold) do
    missing = missing(hook, servers, fold.start_hook, init)

    cond do
      release not in @recorded -> {:unchecked, release, missing}
      missing == nil -> :ok
      true -> {:failed, missing}
    end
  end

  defp missing(true, _servers, false, init), do: {:hooks_off, init.release}

  # `Fold` keeps a name it does not take for a plain one as "unknown": it may be any of them.
  defp missing(_hook, [_ | _] = servers, _ran, init) do
    if not Enum.any?(init.servers, &(&1 == "unknown" or &1 in servers)),
      do: {:servers_missing, servers}
  end

  defp missing(_hook, _servers, _ran, _init), do: nil

  @doc """
  Whether the end of a headless process' `stderr.log` says that it stopped since another account
  began its conversation (F-1066). Only what came after the newest start's line counts
  (`ClaudeCLI.wrapper/4`), since each process of the session adds to the one file.

      iex> alias CodingAgentFramework.Sessions.StartCheck
      iex> said = "This session was started with another account.\\n"
      iex> {StartCheck.other_account?("-- start 7\\n" <> said),
      ...>  StartCheck.other_account?("-- start 7\\n" <> said <> "-- start 9\\n")}
      {true, false}
  """
  @spec other_account?(binary) :: boolean
  def other_account?(text),
    do: text |> :binary.split("-- start ", [:global]) |> List.last() |> Fold.other_account?()

  @doc """
  The failure an agent row's stored `reason` names, or nil for any other reason.

      iex> alias CodingAgentFramework.Sessions.StartCheck
      iex> StartCheck.failure(~s(["hooks_off","2.1.354"]))
      {:hooks_off, "2.1.354"}
      iex> StartCheck.failure("exited")
      nil
  """
  @spec failure(String.t() | nil) :: reason | nil
  def failure("other_account"), do: :other_account

  def failure(reason) when is_binary(reason) do
    case JSON.decode(reason) do
      {:ok, ["hooks_off", release]} -> {:hooks_off, release}
      {:ok, ["servers_missing", names]} -> {:servers_missing, names}
      _ -> nil
    end
  end

  def failure(_reason), do: nil

  @doc """
  A failure as a person reads it.

      iex> CodingAgentFramework.Sessions.StartCheck.text({:servers_missing, ["docs", "tools"]})
      "Claude Code took none of the MCP servers it was given (docs, tools)"
  """
  @spec text(reason) :: String.t()
  def text(:other_account),
    do: "Claude Code stopped, since another account began this conversation"

  def text({:hooks_off, release}),
    do: "Claude Code #{release} ran without the hooks it was given: no SessionStart hook ran"

  def text({:servers_missing, names}),
    do: "Claude Code took none of the MCP servers it was given (#{Enum.join(names, ", ")})"
end
