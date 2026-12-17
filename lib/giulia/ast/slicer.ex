defmodule Giulia.AST.Slicer do
  @moduledoc """
  Extracts focused code snippets from source: one function, or the lines
  around a given line.

  Uses Sourceror directly for AST traversal. No dependency on other AST
  sub-modules.
  """

  @doc """
  Extract only a specific function from source code.
  Returns the function source with minimal context.

  Use this for small models (3B) - 20 lines of context beats 200.
  """
  @spec slice_function(String.t(), atom(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, term()}
  def slice_function(source, function_name, arity) do
    with {:ok, ast} <- Sourceror.parse_string(source) do
      {_ast, result} = Macro.prewalk(ast, nil, fn
        # Standard: def foo(args)
        {def_type, _meta, [{name, _, args} | _]} = node, nil
        when def_type in [:def, :defp] and is_atom(name) and name != :when ->
          if matches_function?(name, args, function_name, arity) do
            {node, Macro.to_string(node)}
          else
            {node, nil}
          end

        # With when clause: def foo(args) when guard
        {def_type, _meta, [{:when, _, [{name, _, args} | _]} | _]} = node, nil
        when def_type in [:def, :defp] and is_atom(name) ->
          if matches_function?(name, args, function_name, arity) do
            {node, Macro.to_string(node)}
          else
            {node, nil}
          end

        node, acc ->
          {node, acc}
      end)

      case result do
        nil -> {:error, :function_not_found}
        func_source -> {:ok, func_source}
      end
    end
  end

  defp matches_function?(name, args, target_name, target_arity) do
    name_matches = name == target_name or to_string(name) == to_string(target_name)
    arity_matches = length(args || []) == target_arity
    name_matches and arity_matches
  end

  @doc """
  Slice source to only include lines around an error location.
  Useful for sending error context to small models.
  """
  @spec slice_around_line(String.t(), non_neg_integer(), non_neg_integer()) :: String.t()
  def slice_around_line(source, line, context_lines \\ 10)

  def slice_around_line(source, line, context_lines) when is_binary(source) do
    safe_line = if is_integer(line), do: line, else: 1
    safe_context = if is_integer(context_lines), do: context_lines, else: 10

    lines = String.split(source, "\n")
    total_lines = length(lines)

    start_line = max(0, safe_line - safe_context - 1)
    end_line = min(total_lines - 1, safe_line + safe_context - 1)

    lines
    |> Enum.slice(start_line..end_line)
    |> Enum.with_index(start_line + 1)
    |> Enum.map_join("\n", fn {content, num} ->
      marker = if num == safe_line, do: ">>> ", else: "    "
      "#{marker}#{num}: #{content}"
    end)
  end

  def slice_around_line(_, _, _), do: ""
end
