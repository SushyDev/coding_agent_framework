defmodule CodingAgentFramework.Intake.SecretPosts do
  @moduledoc """
  Which of the two secrets each session posted last, since `Intake` started (F-878,
  `model/tla/HookSecret.tla`'s `seen`). A pure module: `Intake` keeps the value in memory while
  a previous secret is declared, and `Intake.secret_posts/2` answers it.

  Only an `http` hook's post says which secret the session itself holds. A command hook, a
  session's start hook or its waiter, reads the secret's file when it runs. So its post with the
  current secret says nothing here, and its post with the previous one counts, as any does.

  The last post decides. A session that posted the current secret shows `:previous` again after
  a later post with the previous one. That can happen after a resume, which keeps the session's
  id: the process it replaced still runs, or sent a post that is read late.

  It is bounded. A `SessionEnd` drops its session, `keep/2` drops every session that is not
  live, and a new session past 1,000 kept ones is not kept, so it shows as one that posted
  nothing.

      iex> alias CodingAgentFramework.Intake.SecretPosts
      iex> posts = SecretPosts.new() |> SecretPosts.add({"work", "s1"}, "Stop", :previous, 5)
      iex> posts
      %{{"work", "s1"} => %{secret: :previous, previous_at: 5}}
      iex> posts = SecretPosts.add(posts, {"work", "s1"}, :waiter, :current, 6)
      iex> posts[{"work", "s1"}].secret
      :previous
      iex> posts = SecretPosts.add(posts, {"work", "s1"}, "Stop", :current, 7)
      iex> posts
      %{{"work", "s1"} => %{secret: :current, previous_at: 5}}
      iex> SecretPosts.add(posts, {"work", "s1"}, "SessionEnd", :current, 8)
      %{}
  """

  alias CodingAgentFramework.Intake.Secrets

  # An instance runs far fewer sessions. It bounds what a client with a secret can grow.
  @cap 1_000

  @typedoc "A session, by its account and its id."
  @type key :: {String.t(), String.t()}
  @typedoc "Each session's last secret, and when it last posted the previous one, in ms, or nil."
  @type t :: %{key => %{secret: Secrets.which(), previous_at: integer | nil}}

  @doc "No session has posted."
  @spec new() :: t
  def new, do: %{}

  @doc """
  The posts with one more, at `at` (wall-clock ms): `event` is the hook's name or `:waiter`, and
  `which` the secret it held, or nil when the caller did not say. A post that names no session
  changes nothing.
  """
  @spec add(t, {String.t(), String.t() | nil}, String.t() | :waiter | nil, atom, integer) :: t
  def add(posts, {_account, nil}, _event, _which, _at), do: posts
  def add(posts, _key, _event, nil, _at), do: posts
  def add(posts, key, "SessionEnd", _which, _at), do: Map.delete(posts, key)

  def add(posts, _key, command, :current, _at) when command in [:waiter, "SessionStart"],
    do: posts

  def add(posts, key, _event, which, at) do
    case posts do
      %{^key => kept} -> %{posts | key => entry(kept, which, at)}
      _ when map_size(posts) >= @cap -> posts
      _ -> Map.put(posts, key, entry(%{previous_at: nil}, which, at))
    end
  end

  defp entry(_kept, :previous, at), do: %{secret: :previous, previous_at: at}
  defp entry(kept, :current, _at), do: %{secret: :current, previous_at: kept.previous_at}

  @doc """
  The posts of the `live` sessions alone: a session whose process was killed posts no
  `SessionEnd`.

      iex> alias CodingAgentFramework.Intake.SecretPosts
      iex> posts = SecretPosts.new() |> SecretPosts.add({"work", "s1"}, "Stop", :current, 5)
      iex> {map_size(SecretPosts.keep(posts, [{"work", "s1"}])), SecretPosts.keep(posts, [])}
      {1, %{}}
  """
  @spec keep(t, [key]) :: t
  def keep(posts, live), do: Map.take(posts, live)
end
