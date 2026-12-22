defmodule Giulia.AST.Pipe do
  @moduledoc """
  The call on the right of `|>`, with the piped value as its first argument.

  `value |> f(a)` calls `f/2`, but its AST holds `f(a)`: a walk that reads
  the right-hand call as written counts one argument short. `piped_call/1`
  gives the call a placeholder first argument, so the length of its argument
  list is the arity the compiler sees.
  """

  @doc """
  Returns the right-hand side of a pipe with the placeholder `:__piped__`
  prepended to its arguments. A name without parentheses (`value |> f`)
  becomes a call with that one argument. Anything else, such as a block or
  a literal, is returned unchanged.
  """
  @spec piped_call(Macro.t()) :: Macro.t()
  def piped_call({{:., _, _} = target, meta, args}) when is_list(args),
    do: {target, meta, [:__piped__ | args]}

  def piped_call({name, meta, args}) when is_atom(name) and is_list(args),
    do: {name, meta, [:__piped__ | args]}

  def piped_call({name, meta, ctx}) when is_atom(name) and is_atom(ctx),
    do: {name, meta, [:__piped__]}

  def piped_call(other), do: other
end
