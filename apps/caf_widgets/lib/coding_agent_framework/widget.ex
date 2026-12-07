defmodule CodingAgentFramework.Widget do
  @moduledoc """
  Builds the one envelope every automated text in a session is shown as (F-449;
  `docs/design.md`, "Widgets"): `%{v: 1, kind, ref, at, source, data}`. A pure module.

  - `kind` is namespaced: `delivery.<row kind>` for a delivered row (`delivery.msg`,
    `delivery.report`, `delivery.reply`, `delivery.notice`, `delivery.answer`, …),
    `compact.summary`, and `injected.<block>` for a block Claude Code writes into a prompt. An
    app's own widgets use `show.*`; the framework never builds those.
  - `ref` is a delivery's uuid, or the record key its sender gave; nil when there is none.
  - `at` is a time in ms, or nil.
  - `source` is `"framework"`, or `"app"` for an app's `show.*` widget (`show/3`).
  - `data` is the kind's fields, each read from structure, never parsed from free text. A
    renderer that does not know a kind shows `data.text` when there is one.

        iex> CodingAgentFramework.Widget.new("injected.system_reminder", nil, nil, %{text: "Hi."})
        %{v: 1, kind: "injected.system_reminder", ref: nil, at: nil, source: "framework",
          data: %{text: "Hi."}}
  """

  @type t :: %{
          v: 1,
          kind: String.t(),
          ref: String.t() | nil,
          at: integer | nil,
          source: String.t(),
          data: map
        }

  @doc "A widget of `kind` with its `ref`, `at` and `data`."
  @spec new(String.t(), String.t() | nil, integer | nil, map) :: t
  def new(kind, ref, at, data) when is_binary(kind) and is_map(data),
    do: %{v: 1, kind: kind, ref: ref, at: at, source: "framework", data: data}

  # The most bytes of JSON an app's widget's `data` may take (F-478): a few KB, so a page of
  # entries stays small.
  @show_data 4_096
  # An app's kind: `show.` and lowercase words, as F-479 checks it.
  @show_kind ~r/\Ashow\.[a-z0-9_.]+\z/
  @max_kind 64

  @doc """
  The widget of one spec an app's rules gave a tool call (F-478): `%{kind: "show." <> _,
  data: map}` gives `{:ok, widget}`, with `ref` as the caller names it, `at` the call's
  result's time and `source` `"app"`. Any other spec is refused by name, with no part of the
  app's term past 64 bytes:

  - `{:bad_spec, :not_map}` for a spec that is no map, `{:bad_spec, :no_kind}` for one with no
    string `kind`;
  - `{:bad_kind, kind}` for a kind that is not `show.` and `[a-z0-9_.]+`, at most 64 bytes,
    `kind` cut to 64 bytes;
  - `{:bad_data, :not_map}`, `{:bad_data, :not_json}` for `data` that is not a map of JSON
    values (string or atom keys; strings, numbers, booleans, nil, lists and maps of them), and
    `{:bad_data, {:too_big, bytes}}` past 4,096 bytes of JSON.

      iex> alias CodingAgentFramework.Widget
      iex> {:ok, w} = Widget.show(%{kind: "show.image", data: %{path: "a.png"}}, "tu-1:0", 9)
      iex> {w.kind, w.ref, w.at, w.source, w.data}
      {"show.image", "tu-1:0", 9, "app", %{path: "a.png"}}
      iex> Widget.show(%{kind: "delivery.msg", data: %{}}, "tu-1:0", 9)
      {:refused, {:bad_kind, "delivery.msg"}}
      iex> Widget.show([1 | 2], "tu-1:0", 9)
      {:refused, {:bad_spec, :not_map}}
  """
  @spec show(term, String.t(), integer | nil) :: {:ok, t} | {:refused, term}
  def show(spec, ref, at) do
    with {:ok, kind} <- kind(spec),
         {:ok, data} <- data(spec) do
      {:ok, %{new(kind, ref, at, data) | source: "app"}}
    end
  end

  defp kind(%{kind: kind}) when is_binary(kind) do
    if show_kind?(kind),
      do: {:ok, kind},
      else: {:refused, {:bad_kind, cut(kind, @max_kind)}}
  end

  defp kind(spec) when is_map(spec), do: {:refused, {:bad_spec, :no_kind}}
  defp kind(_spec), do: {:refused, {:bad_spec, :not_map}}

  defp data(%{data: data}) do
    with {:ok, _json} <- show_data(data), do: {:ok, data}
  end

  defp data(_spec), do: {:refused, {:bad_data, :not_map}}

  @doc """
  Whether `kind` is an app's kind: `show.` and `[a-z0-9_.]+`, at most 64 bytes. `show/3` and
  an app's posted widget (`CodingAgentFramework.AppWidgets`) both check it here.

      iex> CodingAgentFramework.Widget.show_kind?("show.run")
      true
      iex> CodingAgentFramework.Widget.show_kind?("delivery.msg")
      false
  """
  @spec show_kind?(term) :: boolean
  def show_kind?(kind),
    do: is_binary(kind) and byte_size(kind) <= @max_kind and Regex.match?(@show_kind, kind)

  @doc """
  Checks an app widget's `data` and answers its JSON text: `{:ok, json}` for a map of JSON
  values (string or atom keys; strings, numbers, booleans, nil, lists and maps of them) of at
  most 4,096 bytes as JSON. Otherwise `{:refused, {:bad_data, why}}`, `why` as `show/3` names
  it. `show/3` and an app's posted widget (`CodingAgentFramework.AppWidgets`) both check it
  here.

      iex> CodingAgentFramework.Widget.show_data(%{run: 7})
      {:ok, ~s({"run":7})}
      iex> CodingAgentFramework.Widget.show_data(%{at: ~D[2026-12-07]})
      {:refused, {:bad_data, :not_json}}
  """
  @spec show_data(term) :: {:ok, String.t()} | {:refused, {:bad_data, term}}
  def show_data(data) when is_map(data) do
    with true <- json?(data),
         {:ok, text} <- encode(data) do
      if byte_size(text) <= @show_data,
        do: {:ok, text},
        else: {:refused, {:bad_data, {:too_big, byte_size(text)}}}
    else
      _ -> {:refused, {:bad_data, :not_json}}
    end
  end

  def show_data(_data), do: {:refused, {:bad_data, :not_map}}

  # A struct is a map to `is_map/1` but no JSON value: a date or a tuple inside one is refused
  # here, not sent to a panel as whatever its encoder makes of it.
  defp json?(v) when is_struct(v), do: false

  defp json?(v) when is_map(v),
    do: Enum.all?(v, fn {k, x} -> (is_binary(k) or is_atom(k)) and json?(x) end)

  defp json?(v) when is_list(v), do: list_json?(v)
  defp json?(v) when is_binary(v), do: String.valid?(v)
  defp json?(v) when is_number(v) or is_boolean(v) or is_nil(v), do: true
  defp json?(_v), do: false

  # `Enum` raises on an improper list, which an app's data may be.
  defp list_json?([]), do: true
  defp list_json?([v | rest]), do: json?(v) and list_json?(rest)
  defp list_json?(_tail), do: false

  defp encode(data) do
    {:ok, JSON.encode!(data)}
  rescue
    _ -> :error
  end

  @doc """
  `text` cut to at most `bytes` bytes, never inside a UTF-8 character: what a problem keeps of
  an app's text (F-478).

      iex> CodingAgentFramework.Widget.cut("show.héllo", 7)
      "show.h"
  """
  @spec cut(binary, non_neg_integer) :: binary
  def cut(text, bytes) when byte_size(text) <= bytes, do: text

  def cut(text, bytes) do
    head = binary_part(text, 0, bytes)
    if String.valid?(head), do: head, else: cut(head, bytes - 1)
  end

  @doc """
  The widget of a delivered `messages` row (`Mailbox.Table`), its kind given by the sender's
  frame (`report` for the answer to a brief, else the row's kind). `sender` is `%{from, kind,
  host, account}`: whose the row is and that agent's host and account (nil when it has no
  agent row). `data` is `uuid` (the row's, so a reply or an answer threads to it whatever its
  `ref`), `from`, `host`, `account`, `via`, `body` (the row's own text, never the frame),
  `delivered_at`, `quiet`, and `reply_to` (the uuid it replies to) when it has one. An
  answer has `ask` (the ask's uuid) in `reply_to`'s place, and `answer` adds its fields
  (`answer/3`). `ref` is the row's `ref` when its sender gave one, else its uuid.

      iex> row = %{uuid: "u1", ref: nil, kind: "msg", text: "Rebase.", via: "waiter",
      ...>   delivered_at: 7, quiet: false, reply_to: nil}
      iex> w = CodingAgentFramework.Widget.delivery(row, %{from: "app-main", kind: "msg",
      ...>   host: "h1", account: "work"})
      iex> {w.kind, w.ref, w.at, w.data.uuid, w.data.body, w.data.host}
      {"delivery.msg", "u1", 7, "u1", "Rebase.", "h1"}
  """
  @spec delivery(map, map) :: t
  def delivery(row, sender) do
    data = %{
      uuid: row.uuid,
      from: sender.from,
      host: sender.host,
      account: sender.account,
      via: row.via,
      body: row.text,
      delivered_at: row.delivered_at,
      quiet: row.quiet == true
    }

    data =
      cond do
        row.reply_to == nil -> data
        sender.kind == "answer" -> Map.put(data, :ask, row.reply_to)
        true -> Map.put(data, :reply_to, row.reply_to)
      end

    new("delivery." <> sender.kind, row.ref || row.uuid, row.delivered_at, data)
  end

  @doc """
  Adds an answer's own fields to its `delivery.answer` widget: `ask_id` (the ask's row id),
  `answered_by` and `answered_at` (who answered and the ms it was stored, F-468: with `ask_id`
  and the row's `uuid`, what its marker `[answer <ask id> <uuid>]` names), and per question, in order, `answers: [%{header, picked, notes}]` (`picked` the labels
  chosen, `notes` the person's own text, nil when empty). `header`, `picked` and `notes` of
  the first question are also at the top, the one-question ask's whole answer.

      iex> alias CodingAgentFramework.Widget
      iex> w = Widget.new("delivery.answer", "u2", nil, %{})
      iex> pairs = [{%{"header" => "Base"}, %{"labels" => ["Rebase"], "text" => ""}}]
      iex> w = Widget.answer(w, 7, pairs, %{by: "operator", at: 9})
      iex> {w.data.ask_id, w.data.answered_by, w.data.answered_at, w.data.picked, w.data.notes}
      {7, "operator", 9, ["Rebase"], nil}
  """
  @spec answer(t, integer, [{map, map}], %{by: String.t(), at: integer}) :: t
  def answer(widget, ask_id, pairs, answered) do
    answers =
      for {question, answer} <- pairs do
        notes = answer["text"]

        %{
          header: question["header"],
          picked: answer["labels"] || [],
          notes: if(is_binary(notes) and String.trim(notes) != "", do: notes)
        }
      end

    first = List.first(answers, %{header: nil, picked: [], notes: nil})

    extra = %{
      ask_id: ask_id,
      answers: answers,
      answered_by: answered.by,
      answered_at: answered.at
    }

    extra = Map.merge(extra, first)
    %{widget | data: Map.merge(widget.data, extra)}
  end
end
