defmodule Giulia.AST.Delegate do
  @moduledoc """
  The call a `defdelegate` compiles to.

  `defdelegate name(args), to: Mod, as: other` defines `name/n` as a call to
  `Mod.other/n` (`as:` defaults to `name`). `call/1` returns that remote call
  as AST, so a walk that understands calls can treat the delegate like a
  function whose body is the call.
  """

  @doc """
  Returns `{:ok, name, call}` for a `defdelegate` node whose `to:` is a
  module alias, where `call` is `{{:., meta, [to, as]}, meta, args}` with the
  head's arguments as written (default values included). Returns `:skip` for
  anything else, including a `to:` that is not an alias.
  """
  @spec call(Macro.t()) :: {:ok, atom(), Macro.t()} | :skip
  def call({:defdelegate, meta, [head, opts]}) when is_list(opts) do
    with {name, _, args} when is_atom(name) and is_list(args) <- unguarded(head),
         {:__aliases__, _, _} = target <- option(opts, :to) do
      target_name = literal(option(opts, :as)) || name
      {:ok, name, {{:., meta, [target, target_name]}, meta, args}}
    else
      _ -> :skip
    end
  end

  def call(_node), do: :skip

  defp unguarded({:when, _, [head | _]}), do: head
  defp unguarded(head), do: head

  # Sourceror wraps keyword keys and literal values in `__block__`.
  defp option(opts, key), do: Enum.find_value(opts, fn {k, v} -> if literal(k) == key, do: v end)

  defp literal({:__block__, _, [value]}), do: value
  defp literal(value) when is_atom(value), do: value
  defp literal(_), do: nil
end
