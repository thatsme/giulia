defmodule Giulia.Knowledge.CodeCopies do
  @moduledoc """
  Functions of a project with the same code: equal fingerprints
  (`Giulia.AST.BodyFingerprint`), computed when each file is indexed. A group
  is exact; there is no score.
  """

  alias Giulia.Context.Store
  alias Giulia.Knowledge.TestFiles

  @type member :: %{
          module: String.t(),
          function: String.t(),
          arity: non_neg_integer(),
          file: String.t(),
          line: non_neg_integer(),
          end_line: non_neg_integer()
        }
  @type group :: %{
          copies: pos_integer(),
          size: pos_integer(),
          where: String.t(),
          module_names: [String.t()],
          members: [member()]
        }

  @doc """
  The groups of functions of at least `min_size` with the same code, by copies
  times size. `total` counts them all and `groups` holds the first `max`.
  Groups only in tests are left out and counted in `tests_only_left_out`,
  unless `all` is true.
  """
  @spec find(String.t(), keyword()) :: %{
          min_size: pos_integer(),
          total: non_neg_integer(),
          count: non_neg_integer(),
          tests_only_left_out: non_neg_integer(),
          groups: [group()]
        }
  def find(project_path, opts) do
    min_size = Keyword.fetch!(opts, :min_size)

    groups =
      project_path
      |> Store.all_asts()
      |> Enum.flat_map(fn {file, data} -> with_body(file, data[:functions] || [], min_size) end)
      |> Enum.group_by(fn {_file, function} -> function.body.hash end)
      |> Map.values()
      |> Enum.filter(&match?([_, _ | _], &1))
      |> Enum.map(&group(&1, project_path))

    {left_out, listed} =
      if opts[:all], do: {[], groups}, else: Enum.split_with(groups, &(&1.where == "tests"))

    shown = listed |> Enum.sort_by(&rank/1) |> Enum.take(Keyword.fetch!(opts, :max))

    %{
      min_size: min_size,
      total: length(listed),
      count: length(shown),
      tests_only_left_out: length(left_out),
      groups: shown
    }
  end

  # The modules of a multi-type `defimpl` list the same function of the source:
  # it counts once.
  defp with_body(file, functions, min_size) do
    functions
    |> Enum.filter(&match?(%{body: %{size: size}} when size >= min_size, &1))
    |> Enum.uniq_by(&{&1.name, &1.arity, &1.line})
    |> Enum.map(&{file, &1})
  end

  defp group([{_file, %{body: body}} | _] = functions, project_path) do
    %{
      copies: length(functions),
      size: body.size,
      where: where(functions, project_path),
      module_names: body.module_names,
      members: functions |> Enum.map(&member/1) |> Enum.sort_by(&{&1.module, &1.line})
    }
  end

  defp member({file, function}) do
    %{
      module: function.module,
      function: Atom.to_string(function.name),
      arity: function.arity,
      file: file,
      line: function.line,
      end_line: function.body.end_line
    }
  end

  defp where(functions, project_path) do
    functions
    |> Enum.map(fn {file, _function} ->
      file |> Path.relative_to(project_path) |> TestFiles.test_file?()
    end)
    |> Enum.uniq()
    |> case do
      [true] -> "tests"
      [false] -> "product"
      _ -> "both"
    end
  end

  defp rank(%{copies: copies, size: size, members: [first | _]}),
    do: {-copies * size, -size, first.module, first.function, first.line}
end
