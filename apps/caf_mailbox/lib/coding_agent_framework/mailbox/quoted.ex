defmodule CodingAgentFramework.Mailbox.Quoted do
  @moduledoc """
  The text of a report whose work ended in a turn that another message began (F-943). That turn's
  reply may speak to its sender alone, so the last reply to the brief stands before it. The report
  quotes both whole, so a reply that the parent has or gets by it is known again (F-1070).
  """

  @own "Its last reply to its brief:\n\n"
  @none "No reply to its brief."
  @lead "\n\nIts work then ended in a turn that another message began. That turn's reply"

  @doc """
  The report's text: the last reply to the brief, or nil, and the reply of the turn that ended the work.

      iex> CodingAgentFramework.Mailbox.Quoted.text(nil, "Done.")
      "No reply to its brief.\\n\\nIts work then ended in a turn that another message began. That turn's reply:\\n\\nDone."
  """
  @spec text(String.t() | nil, String.t()) :: String.t()
  def text(own, reply), do: own(own) <> @lead <> ":\n\n" <> reply

  @doc "As `text/2`, with the delivery `uuid` that holds the turn's reply named in its place."
  @spec named(String.t(), String.t()) :: String.t()
  def named(own, uuid), do: own(own) <> @lead <> " is the text of delivery #{uuid}."

  @doc """
  The two replies that `text/2` was made of, or nil for any other text.

      iex> alias CodingAgentFramework.Mailbox.Quoted
      iex> {Quoted.split(Quoted.text("It runs.", "Done.")), Quoted.split("Done.")}
      {{"It runs.", "Done."}, nil}
  """
  @spec split(String.t()) :: {String.t() | nil, String.t()} | nil
  def split(text) do
    case String.split(text, @lead <> ":\n\n", parts: 2) do
      [@none, reply] -> {nil, reply}
      [@own <> own, reply] -> {own, reply}
      _other -> nil
    end
  end

  @doc """
  Whether `text` is `reply`, or quotes it whole as the reply of the turn that ended the work,
  whitespace aside.

      iex> alias CodingAgentFramework.Mailbox.Quoted
      iex> report = Quoted.text("It runs.", "Done. All is green.")
      iex> {Quoted.holds?(report, "Done. All is green.\\n"), Quoted.holds?(report, "Done.")}
      {true, false}
  """
  @spec holds?(String.t(), String.t()) :: boolean
  def holds?(text, reply) do
    same? = &(String.trim(&1) == String.trim(reply))

    case split(text) do
      {_own, quoted} -> same?.(quoted) or same?.(text)
      nil -> same?.(text)
    end
  end

  defp own(nil), do: @none
  defp own(own), do: @own <> own
end
