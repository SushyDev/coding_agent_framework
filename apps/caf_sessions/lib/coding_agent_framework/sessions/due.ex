defmodule CodingAgentFramework.Sessions.Due do
  @moduledoc """
  A text too long for its way into a session, in a file that the session may read: each start grants
  the agent's due directory (`Sessions.due_dir/2`). `Mailbox` writes one for an agent here, and
  `Sessions.Node` for one of its host (F-142, F-1036). Nothing removes a file.
  """

  alias CodingAgentFramework.Sessions

  @doc """
  Writes `text` to the file `name` of agent `agent` under the framework home, whole or not at all: a
  reader never finds a part of it. The same call again writes the same file, so it is safe to repeat.
  """
  @spec write(Path.t(), String.t(), String.t(), String.t()) ::
          {:ok, Path.t()} | {:unknown, {:due_file, File.posix()}}
  def write(home, agent, name, text) do
    path = Path.join(Sessions.due_dir(home, agent), name <> ".md")

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path <> ".tmp", text),
         :ok <- File.rename(path <> ".tmp", path) do
      {:ok, path}
    else
      {:error, why} -> {:unknown, {:due_file, why}}
    end
  end

  @doc """
  The sentence that names the file. The path is in backticks, so a home with a space in it reads as one
  path (F-169's new-3). With no sender framed before it, it takes a capital.

      iex> CodingAgentFramework.Sessions.Due.line("/h/my home/due/d1/7.md", false)
      "A message for you is in `/h/my home/due/d1/7.md`; read it."
  """
  @spec line(Path.t(), boolean) :: String.t()
  def line(path, framed) do
    line = "message for you is in `#{path}`; read it."
    if framed, do: "a " <> line, else: "A " <> line
  end
end
