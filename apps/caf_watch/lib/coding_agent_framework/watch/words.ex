defmodule CodingAgentFramework.Watch.Words do
  @moduledoc """
  Writes a `remedy` prompt's text in plain sentences, from the symptom row the `Watch` keeps
  (`docs/design.md`, "Metrics and healing"). A pure module: it reads the row's fields and
  answers text, and it reads no clock.

  The text has two sentences: what the symptom is, and why the healer left it to a person. A
  time is a UTC clock time and its day, never milliseconds. A kind, a reason or a reason's part
  these words do not know yet reads as a plain generic sentence, never the raw term. The raw
  kind, reason and remedy stay on the prompt as its `symptom` field
  (`CodingAgentFramework.Prompts`), so a tool still matches on them.

  A reason is the `Watch` row's `reason` column, as `Store.text/1` wrote the healer's term:
  an atom as its name (`"not_on_list"`), a tuple as a JSON list
  (`["refused",["lease",["deadline",1797078600000]]]`).

      iex> alias CodingAgentFramework.Watch.Words
      iex> Words.remedy(%{kind: "absent_main", target: "main-a", remedy: "resume",
      ...>   reason: ~s(["refused",["lease",["deadline",1797078600000]]])})
      "main-a is not running. Resuming it was refused: the Scheduler had no free slot before its wait ran out at 12:30 UTC on Dec 12."
  """

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc """
  The text of an asked symptom row's `remedy` prompt: its symptom, then its reason.

      iex> CodingAgentFramework.Watch.Words.remedy(%{kind: "lost_viewer", target: "d1",
      ...>   remedy: "reopen", reason: "not_on_list"})
      "d1's viewer is gone. Its remedy, reopening its viewer, is off the allowed list, so the healer does not take it alone."
  """
  @spec remedy(map) :: String.t()
  def remedy(%{kind: kind, target: target} = sym) do
    symptom(kind, target) <> " " <> reason(Map.get(sym, :reason), kind, Map.get(sym, :remedy))
  end

  @doc """
  The text of a `remedy` prompt a person answered `act`, while the act is the healer's to take
  (`act_status` nil) or its row in `Acts` is `claimed` or `acted`.

      iex> CodingAgentFramework.Watch.Words.acting(%{kind: "absent_main", target: "main-a",
      ...>   remedy: "resume", answered_by: "sam"}, nil)
      "main-a is not running. sam chose to act once: the healer takes it at its next check."
      iex> CodingAgentFramework.Watch.Words.acting(%{kind: "absent_main", target: "main-a",
      ...>   remedy: "resume", answered_by: "sam"}, "claimed")
      "main-a is not running. sam chose to act once: resuming it is under way."
  """
  @spec acting(map, String.t() | nil) :: String.t()
  def acting(%{kind: kind, target: target} = sym, act_status) do
    doing = doing(kind, Map.get(sym, :remedy))

    now =
      case act_status do
        nil -> "the healer takes it at its next check."
        "claimed" -> doing <> " is under way."
        "acted" -> doing <> " is done, and the healer checks whether it helped."
        _other -> doing <> " has ended."
      end

    symptom(kind, target) <>
      " #{Map.get(sym, :answered_by) || "a person"} chose to act once: " <> now
  end

  @doc """
  One sentence that says what a symptom kind means for its target. Every kind the healers
  record has its own; any other kind still reads as a sentence.

      iex> alias CodingAgentFramework.Watch.Words
      iex> Words.symptom("lost_viewer", "d1")
      "d1's viewer is gone."
      iex> Words.symptom("end_owed", "d1")
      "d1 should have ended and has not."
      iex> Words.symptom("absent_main", "main-a")
      "main-a is not running."
      iex> Words.symptom("stuck_background", "d1")
      "d1 reported, but a background command of it has been quiet for a long time."
      iex> Words.symptom("hooks_silent", "d1")
      "d1's hooks are silent: its newest tool call has no hook row."
      iex> Words.symptom("limited", "d1")
      "d1 is held at a usage limit."
      iex> Words.symptom("limit_menu", "d1")
      "d1 shows the usage limit menu."
      iex> Words.symptom("limit_reset", "d1")
      "d1's usage limit has reset, and it has not gone on."
      iex> Words.symptom("limit_far", "d1")
      "d1's usage limit resets far ahead, and another account has room."
      iex> Words.symptom("stuck_limit", "d1")
      "d1 went on after a usage limit too many times, and waits for a person."
      iex> Words.symptom("share_move", "d1")
      "d1's account is near its weekly limit, and another account has more room."
      iex> Words.symptom("share_stays", "app-main")
      "app-main could not move to the account agreed to, and stays where it is; the symptom says why."
      iex> Words.symptom("drain_blocked", "d1")
      "d1's move waits past its bound on what it started; the symptom names it."
      iex> Words.symptom("stuck_link", "host:mac")
      "The link to host mac is stuck at what this instance can't take: pass over the fact, or, for a lost store, update the instance."
      iex> Words.symptom("host_down", "host:mac")
      "The link to host mac is down, and stays down until a person starts it."
      iex> Words.symptom("host_unsure", "d1")
      "Nobody can say whether d1 still runs on its host: look there, then say that it does not."
      iex> Words.symptom("host_no_head", "d1")
      "d1 is over, and its host will not tell its last commit: look there, then say that nothing of it runs."
      iex> Words.symptom("host_head_held", "d1")
      "d1's last commit on its host is late; the symptom names what holds it."
      iex> Words.symptom("host_work", "d1")
      "d1 is over, and its work on its host was not all fetched or cleared away; the symptom says why."
      iex> Words.symptom("host_tree_gone", "d1")
      "d1's worktree is gone from its host, with what was not committed, before d1 was done."
      iex> Words.symptom("host_busy", "d1")
      "d1 is finished and does not end by itself on its host: the symptom says why, and an end ends it."
      iex> Words.symptom("mcp_dropped", "d1")
      "d1 shows a symptom of kind mcp_dropped."
  """
  @spec symptom(String.t(), String.t()) :: String.t()
  def symptom("lost_viewer", target), do: "#{target}'s viewer is gone."
  def symptom("end_owed", target), do: "#{target} should have ended and has not."
  def symptom("absent_main", target), do: "#{target} is not running."

  def symptom("stuck_background", target),
    do: "#{target} reported, but a background command of it has been quiet for a long time."

  def symptom("hooks_silent", target),
    do: "#{target}'s hooks are silent: its newest tool call has no hook row."

  def symptom("limited", target), do: "#{target} is held at a usage limit."
  def symptom("limit_menu", target), do: "#{target} shows the usage limit menu."

  def symptom("limit_reset", target),
    do: "#{target}'s usage limit has reset, and it has not gone on."

  def symptom("limit_far", target),
    do: "#{target}'s usage limit resets far ahead, and another account has room."

  def symptom("share_move", target),
    do: "#{target}'s account is near its weekly limit, and another account has more room."

  def symptom("stuck_limit", target),
    do: "#{target} went on after a usage limit too many times, and waits for a person."

  def symptom("share_stays", target),
    do:
      "#{target} could not move to the account agreed to, and stays where it is; " <>
        "the symptom says why."

  def symptom("drain_blocked", target),
    do: "#{target}'s move waits past its bound on what it started; the symptom names it."

  def symptom("host_down", target) do
    host = String.replace_prefix(target, "host:", "host ")
    "The link to #{host} is down, and stays down until a person starts it."
  end

  # A target alone does not say which of the two it is. The symptom's state does: a lost store has
  # `lost` where a fact has its number, and nobody can pass over one (F-928).
  def symptom("stuck_link", target) do
    host = String.replace_prefix(target, "host:", "host ")

    "The link to #{host} is stuck at what this instance can't take: " <>
      "pass over the fact, or, for a lost store, update the instance."
  end

  def symptom("host_unsure", target),
    do:
      "Nobody can say whether #{target} still runs on its host: look there, then say that it does not."

  def symptom("host_no_head", target),
    do:
      "#{target} is over, and its host will not tell its last commit: " <>
        "look there, then say that nothing of it runs."

  def symptom("host_head_held", target),
    do: "#{target}'s last commit on its host is late; the symptom names what holds it."

  def symptom("host_work", target),
    do:
      "#{target} is over, and its work on its host was not all fetched or cleared away; " <>
        "the symptom says why."

  def symptom("host_tree_gone", target),
    do:
      "#{target}'s worktree is gone from its host, with what was not committed, before #{target} was done."

  def symptom("host_busy", target),
    do:
      "#{target} is finished and does not end by itself on its host: " <>
        "the symptom says why, and an end ends it."

  def symptom(kind, target), do: "#{target} shows a symptom of kind #{kind}."

  @doc """
  One sentence that says why the healer left a symptom state to a person, from the row's
  stored `reason`, its `kind` and its `remedy`. Each reason shape a healer asks with has its
  own; any other reads as a generic sentence.

      iex> alias CodingAgentFramework.Watch.Words
      iex> Words.reason("not_on_list", "absent_main", "resume")
      "Its remedy, resuming it, is off the allowed list, so the healer does not take it alone."
      iex> Words.reason(~s(["cap",10,3600000]), "lost_viewer", "reopen")
      "The healer already acted 10 times within an hour, its cap, so reopening its viewer waits for a person."
      iex> Words.reason(~s(["again_within",3600000]), "absent_main", "resume")
      "It stopped again within an hour of its last resume, so this one waits for a person."
      iex> Words.reason("interrupted", "end_owed", "end")
      "A restart of the framework cut ending its process before it finished."
      iex> Words.reason(~s(["ended","unknown"]), "end_owed", "end")
      "Ending its process has an unknown outcome."
      iex> Words.reason(~s(["verify_failed","not_viewed"]), "lost_viewer", "reopen")
      "Reopening its viewer answered ok, but no viewer shows it."
      iex> Words.reason(~s(["refused","group_gone"]), "stuck_background", "end")
      "Ending its quiet command was refused: the command's process group was already gone."
      iex> Words.reason(~s(["unknown","agent_gone"]), "stuck_background", "end")
      "Ending its quiet command has an unknown outcome: the agent is gone."
      iex> Words.reason(~s(["left","1 process still runs."]), "end_owed", "end")
      "1 process still runs."
      iex> Words.reason("repeating", "lost_viewer", "reopen")
      "It was lost three times within its window, so the healer stopped reopening its viewer."
      iex> Words.reason(~s(["waited","left"]), "absent_main", "resume")
      "Resuming it waited for a usage limit's reset, and a person left it."
      iex> Words.reason(~s(["shrug",1]), "absent_main", "resume")
      "The healer left it to a person, for a reason these words do not name yet."
  """
  @spec reason(String.t() | nil, String.t(), String.t() | nil) :: String.t()
  def reason(stored, kind, remedy) do
    doing = doing(kind, remedy)
    sentence(decode(stored), kind, doing) || generic()
  end

  defp sentence("not_on_list", _kind, doing),
    do: "Its remedy, #{doing}, is off the allowed list, so the healer does not take it alone."

  defp sentence(["cap", cap, bound], _kind, doing) when is_integer(cap) and is_integer(bound),
    do:
      "The healer already acted #{times(cap)} within #{span(bound)}, its cap, so #{doing} " <>
        "waits for a person."

  defp sentence(["again_within", bound], _kind, _doing) when is_integer(bound),
    do:
      "It stopped again within #{span(bound)} of its last resume, so this one waits for a person."

  defp sentence("interrupted", _kind, doing),
    do: "A restart of the framework cut #{doing} before it finished."

  defp sentence(["ended", how], _kind, doing), do: ended(how, doing)

  defp sentence(["verify_failed", status], kind, doing),
    do: up(doing) <> " answered ok, but #{unhelped(kind, status)}."

  defp sentence(["refused", why], _kind, doing) do
    case why(why) do
      nil -> up(doing) <> " was refused, for a reason these words do not name yet."
      words -> up(doing) <> " was refused: #{words}."
    end
  end

  defp sentence(["unknown", why], _kind, doing) do
    case why(why) do
      nil -> up(doing) <> " has an unknown outcome."
      words -> up(doing) <> " has an unknown outcome: #{words}."
    end
  end

  defp sentence("repeating", _kind, doing),
    do: "It was lost three times within its window, so the healer stopped #{doing}."

  # What `Sessions` found in a stop's scope, as it says it (F-1016).
  defp sentence(["left", says], _kind, _doing) when is_binary(says), do: says

  defp sentence(["waited", "left"], _kind, doing),
    do: up(doing) <> " waited for a usage limit's reset, and a person left it."

  defp sentence(["waited", why], _kind, doing) do
    case why(why) do
      nil -> up(doing) <> " waited for a usage limit's reset, and was then refused."
      words -> up(doing) <> " waited for a usage limit's reset, and was then refused: #{words}."
    end
  end

  defp sentence(_unknown, _kind, _doing), do: nil

  defp generic, do: "The healer left it to a person, for a reason these words do not name yet."

  defp ended("failed", doing), do: up(doing) <> " failed."
  defp ended("unknown", doing), do: up(doing) <> " has an unknown outcome."
  defp ended("not_verified", doing), do: up(doing) <> " did not help."
  defp ended("interrupted", doing), do: "A restart of the framework cut #{doing} before it ended."
  defp ended(_how, doing), do: up(doing) <> " ended without helping."

  # What the verify read after an ok, by what each healer records as its reason.
  defp unhelped(_kind, "not_viewed"), do: "no viewer shows it"
  defp unhelped(_kind, "still_listed"), do: "Claude Code still lists its background task"
  defp unhelped(_kind, nil), do: "it has no agent row now"
  defp unhelped(_kind, status) when is_binary(status), do: "it still reads #{status}"
  defp unhelped(_kind, _status), do: "it did not help"

  # The act a kind's remedy is, as a gerund a sentence can hold.
  defp doing("lost_viewer", "reopen"), do: "reopening its viewer"
  defp doing("end_owed", "end"), do: "ending its process"
  defp doing("stuck_background", "end"), do: "ending its quiet command"
  defp doing(_kind, "resume"), do: "resuming it"
  defp doing(_kind, "reopen"), do: "reopening its viewer"
  defp doing(_kind, "end"), do: "ending it"
  defp doing(_kind, "press_stop"), do: "pressing stop on its limit menu"
  defp doing(_kind, "go_on"), do: "telling it to go on"
  defp doing(_kind, "move"), do: "moving it to another account"
  defp doing(_kind, nil), do: "its remedy"
  defp doing(_kind, remedy), do: "its remedy #{remedy}"

  @doc """
  A clause for a refusal's or an unknown outcome's reason, as the parts that act record it, or
  nil for one these words do not know. A reason stored as text is read as JSON first.

      iex> alias CodingAgentFramework.Watch.Words
      iex> Words.why(["lease", ["queue_full", 1797078600000]])
      "the Scheduler's queue was full; it may ask again after 12:30 UTC on Dec 12"
      iex> Words.why(~s(["lease",["allowance",1797078600000]]))
      "its account had no usage room until 12:30 UTC on Dec 12"
      iex> Words.why(["unchecked", 1797078600000])
      "its accounts could not be checked until 12:30 UTC on Dec 12"
      iex> Words.why(["not_stopped", "running"])
      "it was not stopped: it read running"
      iex> Words.why(["timeout", 5000])
      "no answer came within 5 seconds"
      iex> Words.why({:shrug, 1})
      nil
  """
  @spec why(term) :: String.t() | nil
  def why(stored) when is_binary(stored) do
    case decode(stored) do
      ^stored -> clause(stored)
      decoded -> clause(decoded)
    end
  end

  def why(why), do: clause(why)

  defp clause(["lease", why]), do: lease(why)
  defp clause("no_session"), do: "it has no session to resume"
  defp clause(["not_main", _kind]), do: "it is not a main session"

  defp clause(["not_stopped", status]) when is_binary(status),
    do: "it was not stopped: it read #{status}"

  defp clause(["running", _name]), do: "a start of it is already under way"

  defp clause(["account", account, _why]) when is_binary(account),
    do: "its account #{account} could not take it, and no other account had room"

  defp clause(["copy", _why]), do: "its conversation could not be copied to another account"
  defp clause(["moved", _state]), do: "its state moved on before the act"

  defp clause(["checkout", state]) when is_binary(state),
    do: "its project's checkout is not ready: it reads #{state}"

  defp clause(["unknown_project", project]) when is_binary(project),
    do: "its project #{project} is not configured"

  defp clause(["origin_mismatch", _path, _found]),
    do: "its checkout is a clone of another repository"

  defp clause(["allowance", at]) when is_integer(at),
    do: "its account has no usage room until #{at(at)}"

  # F-1074: no account but the main sessions' own, which are kept for them.
  defp clause(["kept_for_mains", nil]),
    do: "the main sessions' accounts are kept for them, and no other account can take it"

  defp clause(["kept_for_mains", at]) when is_integer(at),
    do: "the main sessions' accounts are kept for them, and no other has room until #{at(at)}"

  # F-932: a start picked again whose account checks could not tell until its bound.
  defp clause(["unchecked", at]) when is_integer(at),
    do: "its accounts could not be checked until #{at(at)}"

  defp clause(["login", _state]), do: "its account is logged out"

  defp clause(["not_prepared", account]) when is_binary(account),
    do: "its account #{account} is not set up"

  defp clause(["dialog", kind]) when is_binary(kind), do: "it waits on a #{kind} dialog"
  defp clause(["request", _why]), do: "its kept request could not be read"
  defp clause("group_gone"), do: "the command's process group was already gone"
  defp clause("agent_gone"), do: "the agent is gone"
  defp clause("stale"), do: "the latest sample was too old to tell"
  defp clause(["timeout", ms]) when is_integer(ms), do: "no answer came within #{span(ms)}"
  defp clause(["exit", _why]), do: "the process it asked stopped"

  defp clause(["no_viewer_command", _why]),
    do: "the command that opens its viewer could not be read"

  defp clause(["open", _answer]), do: "opening its viewer gave no clear answer"
  defp clause(_unknown), do: nil

  # The Scheduler's refusal of a lease (`Scheduler`'s module doc): `[reason, retry_at]`, or with
  # a kept place a third element; `retry_at` is wall-clock ms, or nil.
  defp lease([why, at, _place]), do: lease([why, at])

  defp lease(["deadline", at]) when is_integer(at),
    do: "the Scheduler had no free slot before its wait ran out at #{at(at)}"

  defp lease(["queue_full", at]) when is_integer(at),
    do: "the Scheduler's queue was full; it may ask again after #{at(at)}"

  defp lease(["allowance", at]) when is_integer(at),
    do: "its account had no usage room until #{at(at)}"

  defp lease(["caller_gone", _at]), do: "its request's caller stopped waiting"
  defp lease(["stopping", _at]), do: "the Scheduler was stopping"
  defp lease(["place_unknown", _at]), do: "the Scheduler did not know the place it had kept"

  defp lease([["pressure", level | _reading], _at]) when is_binary(level),
    do: "the host was still under #{level} pressure when its wait ran out"

  defp lease([["held", why], _at]) when is_binary(why),
    do: "the host was still held (#{why}) when its wait ran out"

  defp lease("scheduler_ended"), do: "the Scheduler ended while it waited"
  defp lease(["unknown", _why]), do: "the Scheduler's answer is unknown"
  defp lease(_why), do: "the Scheduler refused its lease"

  @doc """
  A wall-clock time in ms as a UTC clock time and its day.

      iex> CodingAgentFramework.Watch.Words.at(1797078600000)
      "12:30 UTC on Dec 12"
  """
  @spec at(integer) :: String.t()
  def at(ms) when is_integer(ms) do
    time = DateTime.from_unix!(div(ms, 1000))
    clock = Calendar.strftime(time, "%H:%M")
    "#{clock} UTC on #{Enum.at(@months, time.month - 1)} #{time.day}"
  end

  @doc """
  A length of time in ms in words, rounded down to its largest whole unit.

      iex> alias CodingAgentFramework.Watch.Words
      iex> Words.span(3_600_000)
      "an hour"
      iex> Words.span(1_800_000)
      "30 minutes"
      iex> Words.span(200)
      "under a second"
  """
  @spec span(integer) :: String.t()
  def span(ms) when ms >= 7_200_000, do: "#{div(ms, 3_600_000)} hours"
  def span(ms) when ms >= 3_600_000, do: "an hour"
  def span(ms) when ms >= 120_000, do: "#{div(ms, 60_000)} minutes"
  def span(ms) when ms >= 60_000, do: "a minute"
  def span(ms) when ms >= 2_000, do: "#{div(ms, 1_000)} seconds"
  def span(ms) when ms >= 1_000, do: "a second"
  def span(_ms), do: "under a second"

  defp times(1), do: "once"
  defp times(n), do: "#{n} times"

  # The stored text as JSON, or as it is when it is no JSON: an atom's name stays a string.
  defp decode(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, value} -> value
      {:error, _} -> text
    end
  end

  defp decode(other), do: other

  defp up(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp up(text), do: text
end
