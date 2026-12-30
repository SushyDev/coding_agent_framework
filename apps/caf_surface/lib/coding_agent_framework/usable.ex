defmodule CodingAgentFramework.Usable do
  @moduledoc ~S"""
  Which accounts the app lets a start or a resume use, named in the config as data (F-207,
  F-209): `usable: {module, opts}`, where `module` implements `usable?/3` and `opts` is plain
  data, what a config file could hold, as `tool_hooks`' and `extensions`' are. A function, pid, port or reference in
  it is refused `{:not_data, module}`, and a struct `{:not_data, module, {:struct, struct}}`.
  A function in place of the pair is refused `{:not_usable, value}`.

  An app refuses its own starts on an account it has flagged (two accounts logged in to one
  organization, say). A start the framework makes itself picks its account without asking the
  app: a delegate's, by its parent's call or the operator's, one that waited at a usage limit,
  a main session's, a move's. So the tree hands the module to every part that picks an account
  (`Delegates`, `Mains` and the `Mover`, as their `usable:`), beside its own check
  (`CodingAgentFramework.Logins.usable/3`: prepared and logged in). An account is usable only
  if both say so; the framework's check is read first, and its refusal is the answer when it
  refuses. With no `usable` in the config, its check alone decides.

  `usable?(account, opts, part)` gets the account's name, the config's `opts` and `part`, a
  lookup of a part's process by its key in the tree (`CodingAgentFramework.parts/1`'s keys),
  called when the check runs, so it reaches the live part after a restart. It answers `true`,
  or `{false, reason}`, `reason` any term a person can read. It runs in the process of the part
  that picks, at each pick and for each account, so it answers from what the app already holds,
  and does not wait.

  A refused account reads in the pick's refusal as `{:refused, {:app, reason}}`, tagged so the
  app's reason is never taken for the framework's own (a `{:allowance, retry_at}` of its own
  would read as a usage limit). A pick that finds none usable says why for each:

      {:refused, {:none_usable, %{"work" => {:refused, {:app, "same organization as side"}}}}}

  A callback that raises, exits, or answers something else is `{:unknown, {:raised, module,
  message}}`, `{:unknown, {:exit, module, reason}}` or `{:unknown, {:bad_answer, module,
  answer}}`: the account is not picked, and the part goes on.

      defmodule App.Accounts do
        @behaviour CodingAgentFramework.Usable

        @impl true
        def usable?(account, opts, _part) do
          if account in opts[:flagged], do: {false, "flagged by the app"}, else: true
        end
      end

      Config.new(..., usable: {App.Accounts, flagged: ["side"]})

  **Accounts kept for the main sessions** (F-1074). The module may also implement
  `share?(opts, part)`: whether delegates may use an account that a main session has. A module
  without it, and a config with no `usable`, share every account. While it answers `false`, every
  pick for a delegate leaves those accounts out: a start here or on another host, a held start's
  new pick, a move by a usage limit or with no account named, and a resume that must leave its own
  account. A person may still move a delegate to a named one, a delegate that runs on one stays
  there, and the main sessions pick as before.

  A main session has its account from its start until it ends, also while it is stopped, and both
  accounts while it moves (`Mains.Work.accounts/1`). Both this and the app's answer are read at each
  pick, so a change needs no reload. With no other account, a start here waits, with the reason
  `{:kept_for_mains, retry_at}`. `retry_at` is when one of the others has room again (ms), or nil when
  no time is known. One on another host is refused with that reason at once.

      @impl true
      def share?(_opts, _part), do: App.Settings.get(:share_main_accounts)

  A waiting start asks again at every pass of `Delegates`, and at least each 5 minutes
  (`check_wait:`). To have a changed setting taken at once, give `Delegates` a cue:

      Delegates.cue(CodingAgentFramework.parts(caf).delegates, %{topic: "usable", ids: []})

  An answer that is no boolean, a raise or an exit is an unknown, as `usable?/3`'s is: nothing is
  picked, and a waiting start asks again.
  """

  @type part :: (atom -> pid | nil)

  @callback usable?(account :: String.t(), opts :: term, part) :: true | {false, term}
  @callback share?(opts :: term, part) :: boolean
  @optional_callbacks share?: 2

  @doc """
  Whether `module` implements `usable?/3`.

      iex> CodingAgentFramework.Usable.implemented?(Enum)
      false
      iex> CodingAgentFramework.Usable.implemented?(NoSuchModule)
      false
  """
  @spec implemented?(module) :: boolean
  def implemented?(module) when is_atom(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :usable?, 3)

  @doc """
  What the app says of `account`: `:ok` (usable, or the config has no `usable`),
  `{:refused, {:app, reason}}`, or `{:unknown, reason}` for a callback that raised, exited or
  answered something that is neither `true` nor `{false, reason}`. `part` is the live lookup of
  a part by its key.

      iex> CodingAgentFramework.Usable.check(nil, "work", fn _ -> nil end)
      :ok
  """
  @spec check({module, term} | nil, String.t(), part) ::
          :ok | {:refused, {:app, term}} | {:unknown, term}
  def check(nil, _account, _part), do: :ok

  def check({module, opts}, account, part) do
    asked(module, fn ->
      case module.usable?(account, opts, part) do
        true -> :ok
        {false, reason} -> {:refused, {:app, reason}}
        other -> {:unknown, {:bad_answer, module, other}}
      end
    end)
  end

  @doc """
  The accounts that a pick for a delegate leaves out now: none while the app lets delegates share
  the main sessions' accounts, else what `mains`, a function of no arguments, answers. The
  `{:unknown, reason}` of a `share?/2` that raised, exited or answered no boolean is as `check/3`'s.

      iex> CodingAgentFramework.Usable.kept(nil, fn _ -> nil end, fn -> ["work"] end)
      {:ok, []}
  """
  @spec kept({module, term} | nil, part, (-> [String.t()])) ::
          {:ok, [String.t()]} | {:unknown, term}
  def kept(nil, _part, _mains), do: {:ok, []}

  def kept({module, opts}, part, mains) do
    shared =
      if Code.ensure_loaded?(module) and function_exported?(module, :share?, 2),
        do: asked(module, fn -> module.share?(opts, part) end),
        else: true

    case shared do
      true -> {:ok, []}
      false -> {:ok, mains.()}
      {:unknown, _} = unknown -> unknown
      other -> {:unknown, {:bad_answer, module, other}}
    end
  end

  defp asked(module, ask) do
    ask.()
  rescue
    e -> {:unknown, {:raised, module, Exception.message(e)}}
  catch
    :exit, reason -> {:unknown, {:exit, module, reason}}
  end
end
