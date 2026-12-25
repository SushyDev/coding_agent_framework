defmodule CodingAgentFramework.Waits.Kind do
  @moduledoc """
  A kind of wait the embedding app declares (F-888), named in the config as data:
  `wait_kinds: %{"landing" => {App.Landing, opts}}`. An agent then holds a wait with
  `on: %{"landing" => "stack-7"}`. `opts` is plain data, what a config file could hold.

  An app's kind is a read, as the framework's own are (`CodingAgentFramework.Waits.Kinds`). It is
  read when the agent asks, when `Waits` starts, and at each interval (30 s). It names no cue: the
  framework hears of no topic of the app's own. So a wake may come up to 30 s after the end.

  Each call runs in a process of its own, 5 s at most. A kind that hangs or raises has no answer
  for its own keys, and delays no other kind. One read is given all open keys of its kind. So one
  slow key leaves the others of that kind unanswered too, unless `c:read/2` reads with `each/3`.

      defmodule App.Landing do
        @behaviour CodingAgentFramework.Waits.Kind

        @impl true
        def needs, do: []

        @impl true
        def take(%{"landing" => stack}, opts) do
          case App.Stacks.state(opts[:db], stack) do
            nil -> {:refused, {:no_stack, stack}}
            {:landed, sha} -> {:ended, "Landed as \#{sha}."}
            _under_way -> {:ok, stack}
          end
        end

        @impl true
        def read(marks, opts) do
          Map.new(marks, fn {stack, _mark} ->
            case App.Stacks.state(opts[:db], stack) do
              nil -> {stack, :gone}
              {:landed, sha} -> {stack, {:ended, "Landed as \#{sha}."}}
              _under_way -> {stack, :open}
            end
          end)
        end
      end

  **A state that a read alone cannot judge needs a value from the asker.** "The app was restarted"
  is one: a read sees a start, and not whether it is the new one. So its `needs/0` is `["since"]`,
  the start the asker wants to see replaced. An ask without it is refused `{:needs, ["since"]}`.
  The key then holds that value, since a later read is given the key alone:

      def needs, do: ["since"]
      def take(%{"app-start" => _app, "since" => since}, opts), do: ...
      # reads the start now: `{:ok, since}` while it is `since`, else `{:ended, text}`
  """

  @typedoc "What a read says of one key. `Waits` has the meaning of each."
  @type says ::
          :open
          | {:open, mark :: String.t() | nil}
          | {:open, mark :: String.t() | nil, said :: String.t()}
          | {:ended, String.t()}
          | :gone
          | {:unknown, term}

  @doc """
  The values an ask's `on` must carry beside the kind's own, by name; `[]` for none. Read when the
  config is checked and when `Waits` starts.
  """
  @callback needs() :: [String.t()]

  @doc """
  The key to wait by, made from the ask's `on` after one read of the thing. The key is a text that
  names one thing for good, and holds all that `c:read/2` needs. JSON gives `on` its values, so
  each may be of any type.
  """
  @callback take(on :: map, opts :: term) ::
              {:ok, String.t()} | {:ended, String.t()} | {:refused, term} | {:unknown, term}

  @doc """
  What became of each open key, given as `%{key => mark}`. A key the answer leaves out has no
  answer. A `mark` is the text of the last `{:open, mark}` for that key, nil before the first.
  """
  @callback read(marks :: %{String.t() => String.t() | nil}, opts :: term) ::
              %{String.t() => says} | {:unknown, term}

  @doc """
  Why `module` cannot be a kind beside `kinds`, the names of every other kind, or nil: it lacks a
  callback, or its `needs/0` raises, is no list of names, or names a kind. An `on` that names two
  kinds is refused at each ask, so such a need could never be met.

      iex> CodingAgentFramework.Waits.Kind.problem(Enum, ["run"])
      {:not_wait_kind, Enum}
  """
  @spec problem(module, [String.t()]) :: nil | term
  def problem(module, kinds) when is_atom(module) do
    if Code.ensure_loaded?(module) and
         Enum.all?([needs: 0, take: 2, read: 2], fn {f, n} -> function_exported?(module, f, n) end),
       do: bad_needs(module, module.needs(), kinds),
       else: {:not_wait_kind, module}
  rescue
    e -> {:raised, module, Exception.message(e)}
  end

  defp bad_needs(module, needs, kinds) do
    names? = is_list(needs) and Enum.all?(needs, &(is_binary(&1) and &1 != ""))
    clash = if names?, do: Enum.filter(needs, &(&1 in kinds)), else: needs
    if clash != [], do: {:needs, module, clash}
  end

  @doc """
  Reads each key in a process of its own, all at once, for a `c:read/2` that costs a call per key.
  `fun` takes a key and its mark, and answers what `c:read/2` says of it. One that raises, or takes
  over `timeout` ms, is `{:unknown, reason}` of that key alone. Keep `timeout` below the 5 s of the
  whole read.

      iex> says = fn "a", _mark -> :open; "b", _mark -> raise "oops" end
      iex> CodingAgentFramework.Waits.Kind.each(%{"a" => nil, "b" => nil}, 4_000, says)
      %{"a" => :open, "b" => {:unknown, {:raised, "oops"}}}
  """
  @spec each(%{key => mark}, pos_integer, (key, mark -> says)) :: %{key => says}
        when key: String.t(), mark: String.t() | nil
  def each(marks, timeout, fun) do
    opts = [max_concurrency: map_size(marks), timeout: timeout, on_timeout: :kill_task]
    says = Task.async_stream(marks, fn {key, mark} -> one(fun, key, mark) end, opts)

    Map.new(Enum.zip(marks, says), fn
      {{key, _mark}, {:ok, says}} -> {key, says}
      {{key, _mark}, {:exit, why}} -> {key, {:unknown, why}}
    end)
  end

  defp one(fun, key, mark) do
    fun.(key, mark)
  rescue
    e -> {:unknown, {:raised, Exception.message(e)}}
  end

  @doc "The app's declared kinds as `Waits`' `kinds:` takes them."
  @spec all(%{String.t() => {module, term}}) :: map
  def all(declared) do
    Map.new(declared, fn {name, {module, opts}} ->
      {name, %{needs: module.needs(), take: &module.take(&1, opts), read: &module.read(&1, opts)}}
    end)
  end
end
