defmodule CodingAgentFramework.Store.Hushed do
  @moduledoc """
  What a crash of a process that holds a person's text, a call's input or a secret may say: what
  was raised by its name, and the places of the stack without their arguments.

  A process takes it with `@before_compile`, which runs each `handle_*` callback it has through
  `run/1`, and shows its message in `format_status/1` by `tag/1`:

      @before_compile CodingAgentFramework.Store.Hushed
  """

  @callbacks [handle_call: 3, handle_cast: 2, handle_info: 2, handle_continue: 2]

  defmacro __before_compile__(env) do
    for {name, arity} <- @callbacks, Module.defines?(env.module, {name, arity}) do
      args = Macro.generate_arguments(arity, __MODULE__)

      quote do
        defoverridable [{unquote(name), unquote(arity)}]
        @impl true
        def unquote(name)(unquote_splicing(args)),
          do: unquote(__MODULE__).run(fn -> super(unquote_splicing(args)) end)
      end
    end
  end

  @doc """
  Runs `fun`. A crash in it goes on as one that holds no value: what was raised, and the arguments
  that a stack may have, can be such a text. Its kind and its places stay.

      iex> CodingAgentFramework.Store.Hushed.run(fn -> raise "a text" end)
      ** (ErlangError) Erlang error: RuntimeError
  """
  @spec run((-> answer)) :: answer when answer: term
  def run(fun) do
    fun.()
  catch
    class, reason when class in [:error, :exit] ->
      places =
        for {m, f, a, at} <- __STACKTRACE__,
            do: {m, f, if(is_list(a), do: length(a), else: a), Keyword.take(at, [:file, :line])}

      :erlang.raise(class, tag(reason), places)
  end

  @doc """
  The name of a message, or of what was raised, and nothing it holds.

      iex> CodingAgentFramework.Store.Hushed.tag({:post, "work", "a text"})
      :post
      iex> CodingAgentFramework.Store.Hushed.tag("a text")
      :hidden
  """
  @spec tag(term) :: atom
  def tag(%struct{}), do: struct
  def tag(atom) when is_atom(atom), do: atom
  def tag(tuple) when is_tuple(tuple) and is_atom(elem(tuple, 0)), do: elem(tuple, 0)
  def tag(_), do: :hidden
end
