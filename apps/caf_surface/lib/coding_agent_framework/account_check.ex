defmodule CodingAgentFramework.AccountCheck do
  @moduledoc ~S"""
  Whether the app lets a main session start on an account a move or a refresh would take it
  to (F-849), named in the config as data: `account_check: {module, opts}`, where `module`
  implements `check/3` and `opts` is plain data, as `usable`'s are.

  An account can be logged in and trust the agent's folder, and still not give a main session
  everything it needs. Only the app can tell, from what it reads in the account's own config
  folder. The `Mover` asks this check of the target before it stops the old process: at a
  move's begin, right before each stop request of a move, and at a refresh's or a switch's
  begin, on the session's own account too, since a restart can lose what the app looks for.
  A no fails the act `{:check, to, why}`, and the session runs on, untouched. Nothing after
  the stop asks it: the way back to the old account never does, since a main session that
  runs is better than one that does not.

  `check(request, opts, part)` gets:

  - `request`: `%{account, config_dir, agent, act, program}`, the target account's name and
    config folder, the session's name, `:move`, `:refresh` or `:switch`, and `%{release,
    model}` that will run on the target;
  - `opts`: the config's options;
  - `part`: the live lookup of a part's process by its key, as `Usable`'s callback gets it.

  It answers `:ok`, or `{:refused, reason}`, `reason` any term a person can read. It runs in a
  process of its own, bounded by the `Mover`'s `check_bound:` (10 s by default). A check that
  raises, exits, passes its bound or answers anything else refuses, each with its own reason
  (`CodingAgentFramework.Mover.Check`), and is never read as a yes.

      defmodule App.AccountCheck do
        @behaviour CodingAgentFramework.AccountCheck

        @impl true
        def check(%{config_dir: dir}, opts, _part) do
          if App.Signs.present?(dir, opts[:sign]),
            do: :ok,
            else: {:refused, "this account lacks a feature the main sessions need"}
        end
      end

      Config.new(..., account_check: {App.AccountCheck, sign: "..."})
  """

  @type part :: (atom -> pid | nil)

  @callback check(request :: map, opts :: term, part) :: :ok | {:refused, term}

  @doc """
  Whether `module` implements `check/3`.

      iex> CodingAgentFramework.AccountCheck.implemented?(Enum)
      false
  """
  @spec implemented?(module) :: boolean
  def implemented?(module) when is_atom(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :check, 3)

  @doc """
  The function the tree hands the `Mover` as its `account_check:`, or nil with no check
  declared. `part` is the live lookup of a part by its key, called when the check runs.

      iex> CodingAgentFramework.AccountCheck.function(nil, fn _ -> nil end)
      nil
  """
  @spec function({module, term} | nil, part) :: (map -> term) | nil
  def function(nil, _part), do: nil
  def function({module, opts}, part), do: &module.check(&1, opts, part)
end
