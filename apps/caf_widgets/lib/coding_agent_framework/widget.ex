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
  - `source` is `"framework"`.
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
