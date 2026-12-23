defmodule Giulia.AST.SourceTree do
  @moduledoc """
  The text and syntax tree of source files, read and parsed once for an
  analysis that walks the same files in several steps.

  `attach/1` adds both to the entries of an index (`%{file_path => data}`);
  `source/2` and `tree/2` return them from an entry. An entry without them is
  read from disk, so a step also works on a plain index entry.

  The tree is the one `Sourceror.parse_string/1` builds, literals wrapped in
  `:__block__`, without the comments: attaching them is most of the cost of
  that function, and no analysis reads them. Attached entries hold whole
  trees in memory and are meant for the duration of one analysis, not for
  the index.
  """

  @key :source_tree

  @type entries :: %{String.t() => map()}

  @doc "The entries, each with the text and tree of its file."
  @spec attach(entries()) :: entries()
  def attach(entries) do
    entries
    |> Task.async_stream(
      fn {path, _data} -> {path, load(path)} end,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.reduce(entries, fn {:ok, {path, loaded}}, acc ->
      Map.update!(acc, path, &Map.put(&1, @key, loaded))
    end)
  end

  @doc "The text of the file at `path`, from its entry when attached."
  @spec source(String.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def source(_path, %{@key => {source, _tree}}), do: source
  def source(path, _data), do: File.read(path)

  @doc "The syntax tree of the file at `path`, from its entry when attached."
  @spec tree(String.t(), map()) :: {:ok, Macro.t()} | {:error, term()}
  def tree(_path, %{@key => {_source, tree}}), do: tree
  def tree(path, _data), do: path |> load() |> elem(1)

  defp load(path) do
    source = File.read(path)
    {source, with({:ok, text} <- source, do: parse(text))}
  end

  defp parse(text) do
    Code.string_to_quoted(text,
      literal_encoder: &{:ok, {:__block__, &2, [&1]}},
      token_metadata: true,
      unescape: false,
      columns: true,
      emit_warnings: false
    )
  rescue
    # Text that is not valid UTF-8 raises instead of returning an error.
    error in UnicodeConversionError -> {:error, error}
  end
end
