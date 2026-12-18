defmodule Giulia.Enrichment.FunctionIndex do
  @moduledoc """
  Where a tool's `file:line` falls in a project's indexed functions, for
  enrichment sources that report locations rather than function names
  (Sobelow, coverage reports).

  A function's range runs from its first line (its first clause) to the
  line before the next function of the same file starts; the last function
  of a file runs to the end of the file. The index records no end lines,
  so a range can include the module-level lines that follow a function
  (attributes, documentation, a nested module's header).

  Paths in tool output are usually relative to the project; they are
  matched against the index's absolute paths.
  """

  alias Giulia.Context.Store.Query

  @type entry :: %{
          module: String.t(),
          function: String.t(),
          arity: non_neg_integer(),
          line_start: non_neg_integer(),
          line_end: non_neg_integer() | :infinity
        }

  @type t :: %{
          project: String.t(),
          files: %{String.t() => [entry()]},
          modules: %{String.t() => [String.t()]}
        }

  @type resolution ::
          {:function, entry()}
          | {:module, String.t()}
          | {:module_ambiguous, String.t()}

  @doc "The function ranges and module names of every indexed file of `project_path`."
  @spec build(String.t()) :: t()
  def build(project_path) do
    files =
      project_path
      |> Query.list_functions(nil)
      |> Enum.group_by(& &1.file)
      |> Map.new(fn {file, functions} ->
        {file, functions |> Enum.sort_by(& &1.line) |> with_end_lines()}
      end)

    modules =
      for {file, data} <- Giulia.Context.Store.all_asts(project_path), into: %{} do
        {file, Enum.map(data[:modules] || [], & &1.name)}
      end

    %{project: project_path, files: files, modules: modules}
  end

  @doc """
  The indexed path of `file` (absolute, or relative to the project), or
  `nil` when the index has no such file.
  """
  @spec indexed_path(t(), String.t() | nil) :: String.t() | nil
  def indexed_path(_index, nil), do: nil

  def indexed_path(index, file) do
    candidate = Path.expand(file, index.project)

    cond do
      Map.has_key?(index.modules, candidate) -> candidate
      Map.has_key?(index.files, candidate) -> candidate
      true -> nil
    end
  end

  @doc "The function ranges of an indexed file, in line order."
  @spec functions_in(t(), String.t() | nil) :: [entry()]
  def functions_in(index, file) do
    case indexed_path(index, file) do
      nil -> []
      path -> Map.get(index.files, path, [])
    end
  end

  @doc """
  What `file:line` belongs to: the one function whose range covers the
  line (several clauses of one name count as one); otherwise the file's
  module, flagged when the line falls in functions of different names.
  A missing line resolves to the module.
  """
  @spec resolve(t(), String.t() | nil, integer() | nil) :: resolution()
  def resolve(index, file, line) when is_integer(line) and line > 0 do
    candidates = Enum.filter(functions_in(index, file), &covers?(&1, line))

    case Enum.uniq_by(candidates, & &1.function) do
      [_one_name] -> {:function, hd(candidates)}
      [] -> {:module, module_of(index, file)}
      _several -> {:module_ambiguous, module_of(index, file)}
    end
  end

  def resolve(index, file, _line), do: {:module, module_of(index, file)}

  @doc """
  The module a file defines (its first), or a name derived from the file
  name when the file is not indexed (`config/prod.exs` → `"Prod"`).
  """
  @spec module_of(t(), String.t() | nil) :: String.t()
  def module_of(_index, nil), do: "Unknown"

  def module_of(index, file) do
    case index.modules[indexed_path(index, file)] do
      [first | _] -> first
      _ -> file |> Path.basename(".ex") |> Path.basename(".exs") |> Macro.camelize()
    end
  end

  defp covers?(entry, line),
    do: entry.line_start <= line and (entry.line_end == :infinity or line <= entry.line_end)

  defp with_end_lines(sorted) do
    sorted
    |> Enum.zip(tl(sorted ++ [nil]))
    |> Enum.map(fn {function, next} ->
      %{
        module: function.module,
        function: to_string(function.name),
        arity: function.arity,
        line_start: function.line,
        line_end: if(next, do: max(function.line, next.line - 1), else: :infinity)
      }
    end)
  end
end
