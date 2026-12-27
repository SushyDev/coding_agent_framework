defmodule CodingAgentFramework.HostRules do
  @moduledoc """
  An app's rule that reads the instance, for a call on another host (F-891, unit 8f). The node asks
  over the link (`CodingAgentFramework.Link.Reads`), the app's `pre_tool_use` runs at the instance,
  and the node takes its decision. Functions of both sides, and no process.
  `model/tla/LinkRead.tla` has the rules of the question.

  - The instance answers only a run that its own row of the agent names, by host and fence. An older
    run is refused, as its calls to the framework's tools are.
  - The call runs only on an answer. Each other end is a deny, whose text says what the agent can do.
  - The rule may run and its answer be lost, so it must only read. The agent may send its call again,
    and then the rule runs again.

  **Bounds.** A question waits for the link and for one of 8 places, within the hook's own time.
  Its input and the decision have at most 256 KiB each (`Link.Reads.longest/0`), so a call that writes
  a larger file is denied, and its agent is told to write in parts.
  """

  alias CodingAgentFramework.{Intake, Link}

  @kind "rule"
  # Rules of one host that may be with the instance at a time. Not measured.
  @places 8
  @fields ~w(agent account session_id cwd tool_name tool_input tool_use_id)a
  @opts ~w(updated_input additional_context)a
  @words %{"allow" => :allow, "ask" => :ask, "pass" => :pass}

  @no_state "This rule reads state that this host does not have, so the call is denied here. " <>
              "Do not repeat it. Tell your main agent what you need."
  @no_answer "The rule for this call runs at the instance, and no answer came in time. So the call " <>
               "is denied and did not run. You may send it again. If it is denied again, tell your " <>
               "main agent."
  @too_large "The rule for this call runs at the instance, and the call is too large to send there: " <>
               "the limit is 256 KiB. So it is denied and did not run. To write a large file, write " <>
               "it in parts: the first part in this call, and each other part in a call of its own."
  @old_run "A newer run of this agent was started, so this one's call is denied. Do not repeat it."
  @failed "The rule for this call failed at the instance, so the call is denied and did not run. " <>
            "Do not repeat it. Tell your main agent."

  @doc "What a node may ask: the `asks:` of its `CodingAgentFramework.Link.Reads`."
  @spec asks :: map
  def asks, do: %{@kind => %{places: @places, wait: true}}

  @doc """
  What an instance answers one host: the `answers:` of its `CodingAgentFramework.Link.Reads`. `rule`
  is the app's `pre_tool_use`, or nil when it has none, and `fence` gives the fence that the instance
  knows of an agent on that host.

      iex> rule = fn %{agent: "d1", tool_input: %{"command" => "land it"}} -> {:deny, "not yet"} end
      iex> %{"rule" => answer} = CodingAgentFramework.HostRules.answers(rule, fn "d1" -> 2 end)
      iex> of = %{"agent" => "d1", "tool_input" => %{"command" => "land it"}, "fence" => 2}
      iex> answer.(of)
      {:ok, %{word: "deny", reason: "not yet"}}
      iex> answer.(%{of | "fence" => 1})
      {:refused, %{rule: "old_run"}}
      iex> CodingAgentFramework.HostRules.answers(nil, fn _ -> 2 end)
      %{}
  """
  @spec answers((map -> term) | nil, (String.t() -> integer | nil)) :: map
  def answers(nil, _fence), do: %{}

  def answers(rule, fence) do
    %{
      @kind => fn %{"agent" => agent, "fence" => n} = of ->
        if is_integer(n) and fence.(agent) == n,
          do: of |> event() |> rule.() |> word(),
          else: {:refused, %{rule: "old_run"}}
      end
    }
  end

  defp event(of), do: Map.new(@fields, &{&1, of[Atom.to_string(&1)]})

  defp word(plain) when plain in [:allow, :ask, :pass], do: {:ok, %{word: plain}}
  defp word({:deny, reason}) when is_binary(reason), do: {:ok, %{word: "deny", reason: reason}}

  defp word({:deny, reason, opts}) when is_binary(reason),
    do: with_opts(%{word: "deny", reason: reason}, opts)

  defp word({plain, opts}) when plain in [:allow, :ask, :pass],
    do: with_opts(%{word: plain}, opts)

  defp word(_), do: {:refused, %{rule: "bad_answer"}}

  # A key that `Intake` does not know is no decision there either.
  defp with_opts(word, opts) do
    if Keyword.keyword?(opts) and Keyword.keys(opts) -- @opts == [],
      do: {:ok, Map.put(word, :opts, Map.new(opts))},
      else: {:refused, %{rule: "bad_answer"}}
  end

  @doc """
  The decision of the instance on `event`, asked over `reads` within `ms`: what the app's
  `pre_tool_use` answered, or a deny. `fence` is the agent's fence here, nil when the instance did
  not order its run.
  """
  @spec ask(GenServer.server(), Intake.tool_event(), integer | nil, pos_integer) :: term
  def ask(_reads, _event, nil, _ms), do: {:deny, @no_state}

  def ask(reads, event, fence, ms) do
    of = event |> Map.take(@fields) |> Map.put(:fence, fence)
    decision(Link.Reads.ask(reads, @kind, of, ms))
  end

  @doc """
  The decision that an answer of `CodingAgentFramework.Link.Reads.ask/4` stands for.

      iex> alias CodingAgentFramework.HostRules
      iex> HostRules.decision({:ok, %{"word" => "allow", "opts" => %{"updated_input" => %{"a" => 1}}}})
      {:allow, [updated_input: %{"a" => 1}]}
      iex> {:deny, "The rule for this call runs" <> _} = HostRules.decision({:unknown, :cut})
      iex> :ok
      :ok
  """
  @spec decision(Link.Reads.answer()) :: term
  def decision({:ok, %{"word" => "deny", "reason" => reason, "opts" => opts}}),
    do: {:deny, reason, opts(opts)}

  def decision({:ok, %{"word" => "deny", "reason" => reason}}), do: {:deny, reason}

  def decision({:ok, %{"word" => word, "opts" => opts}}) when is_map_key(@words, word),
    do: {@words[word], opts(opts)}

  def decision({:ok, %{"word" => word}}) when is_map_key(@words, word), do: @words[word]
  def decision({:refused, :unknown_read}), do: {:deny, @no_state}
  def decision({:refused, {:too_large, _, _}}), do: {:deny, @too_large}
  def decision({:refused, {:said, %{"read" => "too_large"}}}), do: {:deny, @too_large}
  def decision({:refused, {:said, %{"rule" => "old_run"}}}), do: {:deny, @old_run}
  def decision({:refused, {:said, _}}), do: {:deny, @failed}
  # A word that this release does not know is no allow.
  def decision({:ok, _}), do: {:deny, @failed}
  def decision({no, _}) when no in [:refused, :unknown], do: {:deny, @no_answer}

  defp opts(map), do: for(key <- @opts, value = map[Atom.to_string(key)], do: {key, value})
end
