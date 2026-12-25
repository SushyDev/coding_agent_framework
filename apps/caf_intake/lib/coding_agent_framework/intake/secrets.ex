defmodule CodingAgentFramework.Intake.Secrets do
  @moduledoc """
  The secrets a tree's endpoint accepts: the current one and, until a declared end, the one it
  replaced (F-878, `model/tla/HookSecret.tla`). A pure module: `Intake.secrets/3` reads the
  files and makes it, and `Endpoint` hands its `checker/2` to both plugs.

  A running Claude Code posts its `http` hooks with the secret its settings held when it
  started. So after a replacement the sessions that ran on post the previous one, and they are
  taken until `until`.

  Both secrets sit behind functions and `inspect` names neither, so no log line, crash report or
  process state shows one.

      iex> alias CodingAgentFramework.Intake.Secrets
      iex> secrets = Secrets.new("new", "old", ~U[2027-01-02 00:00:00Z])
      iex> before = fn -> ~U[2027-01-01 23:59:59Z] end
      iex> for given <- ["new", "old", "other"], do: Secrets.check(secrets, given, before)
      [{:ok, :current}, {:ok, :previous}, :refused]
      iex> Secrets.check(secrets, "old", fn -> ~U[2027-01-02 00:00:00Z] end)
      :refused
      iex> inspect(secrets)
      "#CodingAgentFramework.Intake.Secrets<until: ~U[2027-01-02 00:00:00Z], ...>"
  """

  @derive {Inspect, only: [:until]}
  @enforce_keys [:current]
  defstruct [:current, :previous, :until]

  @opaque t :: %__MODULE__{}
  @type which :: :current | :previous
  @type clock :: (-> DateTime.t())

  @doc "The one secret `current`, with no previous one."
  @spec new(String.t()) :: t
  def new(current) when is_binary(current), do: %__MODULE__{current: fn -> current end}

  @doc "The secret `current`, and `previous`, accepted until `until`."
  @spec new(String.t(), String.t(), DateTime.t()) :: t
  def new(current, previous, %DateTime{} = until)
      when is_binary(current) and is_binary(previous),
      do: %__MODULE__{current: fn -> current end, previous: fn -> previous end, until: until}

  @doc """
  Whether the secret was replaced: `false` when both are one secret, as in a replacement that
  stopped before its new secret was made, and `:unknown` with no previous one here, as in a
  start after the end, which does not read it.

      iex> alias CodingAgentFramework.Intake.Secrets
      iex> until = ~U[2027-01-02 00:00:00Z]
      iex> for old <- ["old", "new"], do: Secrets.replaced(Secrets.new("new", old, until))
      [true, false]
      iex> Secrets.replaced(Secrets.new("new"))
      :unknown
  """
  @spec replaced(t) :: boolean | :unknown
  def replaced(%__MODULE__{previous: nil}), do: :unknown
  def replaced(%__MODULE__{} = s), do: not same?(s.previous.(), s.current)

  @doc "The current secret itself, for what writes it into the hooks' settings."
  @spec current(t) :: String.t()
  def current(%__MODULE__{} = s), do: s.current.()

  @doc """
  Which secret `given` is, or `:refused`. With a previous one, `given` is compared with both,
  each in constant time, and `clock` is read at each call: the previous one ends without a
  restart. With none, `clock` is never read. A `given` that is no string raises here, before
  a call that would name the secret in its stacktrace.
  """
  @spec check(t, String.t(), clock) :: {:ok, which} | :refused
  def check(%__MODULE__{previous: nil} = s, given, _clock) when is_binary(given),
    do: if(same?(given, s.current), do: {:ok, :current}, else: :refused)

  def check(%__MODULE__{} = s, given, clock) when is_binary(given) do
    current? = same?(given, s.current)
    previous? = same?(given, s.previous)
    open? = DateTime.compare(clock.(), s.until) == :lt

    cond do
      current? -> {:ok, :current}
      previous? and open? -> {:ok, :previous}
      true -> :refused
    end
  end

  @doc """
  `check/3` as the function of a given secret that `Intake.Plug` and `Runs.Plug` take as their
  `secret:`. `clock` is the host's wall clock; a test gives its own.

      iex> alias CodingAgentFramework.Intake.Secrets
      iex> check = Secrets.checker(Secrets.new("s3"))
      iex> {check.("s3"), check.("s4")}
      {{:ok, :current}, :refused}
  """
  @spec checker(t, clock) :: (String.t() -> {:ok, which} | :refused)
  def checker(%__MODULE__{} = s, clock \\ &DateTime.utc_now/0), do: &check(s, &1, clock)

  defp same?(given, secret), do: Plug.Crypto.secure_compare(given, secret.())
end
