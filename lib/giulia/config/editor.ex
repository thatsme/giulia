defmodule Giulia.Config.Editor do
  @moduledoc """
  Editing the configuration files from the monitor interface: reading a
  file (the version in use and the shipped default), checking an edit,
  saving it as a local override, going back to the default, and applying
  the change on a node.

  A local override is a file of the same name in the override folder
  (`Giulia.Config.Files`); the shipped defaults are never written. An
  edit is checked in two layers before it is saved:

    1. it is JSON with the shape of the shipped default: every key of the
       default is present, with a value of the same type (a number for a
       number, a list for a list, …), and the elements of a list whose
       default elements all share a type have that type (only the type:
       the objects of a list, such as the enrichment sources or the
       dispatch patterns, each have fields of their own). In
       `scoring.json` no other key is accepted either: its loader turns
       keys into atoms, which are never freed;
    2. the file's own loader accepts it, as when the daemon reads it.

  `apply/1` makes a saved change take effect on the node it runs on:
  the loader reads the file again, the code digest is recomputed (it
  covers the file in use), and, by the file's effect:

    * `:read_at_request` (`relevance.json`, `otp_checks.json`) — answers
      use the new values from the next request;
    * `:metrics` (`scoring.json`, `dispatch_patterns.json`) — every
      project's metric cache is recomputed in the background
      (`Giulia.Knowledge.Store.recompute_metrics/0`);
    * `:rescan` (`dispatch_invariants.json`, `scan_defaults.json`) — the
      values shape the index itself: projects keep their current index
      until they are scanned again (`rescan/1`);
    * `:future_imports` (`enrichment_sources.json`) — only enrichment
      imports from now on;
    * `:live_reindex` (`live_reindex.json`) — the poller takes the new
      settings at once.

  The monitor interface saves on the worker and applies on both nodes.
  """

  alias Giulia.Config.Files

  @effects %{
    "relevance.json" => :read_at_request,
    "otp_checks.json" => :read_at_request,
    "scoring.json" => :metrics,
    "dispatch_patterns.json" => :metrics,
    "dispatch_invariants.json" => :rescan,
    "scan_defaults.json" => :rescan,
    "enrichment_sources.json" => :future_imports,
    "live_reindex.json" => :live_reindex
  }

  # Files whose loader makes atoms of the keys: only the default's keys.
  @closed ["scoring.json"]

  @type effect :: :read_at_request | :metrics | :rescan | :future_imports | :live_reindex
  @type failure ::
          {:error, {:unknown_file, term()}}
          | {:error, :no_override_dir}
          | {:error, {:invalid, String.t()}}
          | {:error, {:io, String.t()}}

  @doc "Every configuration file: name, effect of a change, and the version in use."
  @spec list() :: [%{name: String.t(), effect: effect(), source: :local | :default}]
  def list do
    for name <- Files.names(),
        do: %{name: name, effect: @effects[name], source: Files.source(name)}
  end

  @doc """
  The file `name`: the text in use and its source, the shipped default's
  text, its effect, and whether local overrides can be saved (an override
  folder is configured).
  """
  @spec read(String.t()) ::
          {:ok,
           %{
             name: String.t(),
             effect: effect(),
             source: :local | :default,
             text: String.t(),
             default_text: String.t(),
             writable: boolean()
           }}
          | failure()
  def read(name) do
    with :ok <- known(name),
         {:ok, text} <- read_file(Files.path(name)),
         {:ok, default_text} <- read_file(Files.default_path(name)) do
      {:ok,
       %{
         name: name,
         effect: @effects[name],
         source: Files.source(name),
         text: text,
         default_text: default_text,
         writable: Files.overrides_dir() != nil
       }}
    end
  end

  @doc "Check `text` as a new version of `name`, as `save/2` does before writing."
  @spec validate(String.t(), String.t()) :: :ok | failure()
  def validate(name, text) when is_binary(text) do
    with :ok <- known(name),
         {:ok, default_text} <- read_file(Files.default_path(name)),
         {:ok, edited} <- decode(text),
         :ok <- same_shape(Jason.decode!(default_text), edited, "", name in @closed) do
      loader_check(name, text)
    end
  end

  def validate(name, _text), do: with(:ok <- known(name), do: {:error, {:invalid, "no text"}})

  @doc """
  Save `text` as the local version of `name`, after `validate/2`. Written
  to a temporary file renamed into place, so a reader never sees half a
  file. Returns the file's effect; `apply/1` makes it take effect.
  """
  @spec save(String.t(), String.t()) :: {:ok, effect()} | failure()
  def save(name, text) do
    with :ok <- validate(name, text),
         path when is_binary(path) <- Files.local_path(name) || {:error, :no_override_dir},
         :ok <- write_atomically(path, text) do
      {:ok, @effects[name]}
    end
  end

  @doc "Remove the local version of `name`: the default is in use again. Returns the effect."
  @spec reset(String.t()) :: {:ok, effect()} | failure()
  def reset(name) do
    with :ok <- known(name),
         path when is_binary(path) <- Files.local_path(name) || {:error, :no_override_dir} do
      case File.rm(path) do
        :ok ->
          {:ok, @effects[name]}

        {:error, :enoent} ->
          {:ok, @effects[name]}

        {:error, reason} ->
          {:error, {:io, "cannot remove #{path}: #{:file.format_error(reason)}"}}
      end
    end
  end

  @doc """
  Make the version of `name` now in use take effect on this node: reload
  it, recompute the code digest and act on its effect (see the module
  doc).
  """
  @spec apply(String.t()) :: {:ok, effect()} | failure()
  def apply(name) do
    with :ok <- known(name) do
      reload(name)
      Giulia.Knowledge.CodeDigest.recompute()
      if @effects[name] == :metrics, do: Giulia.Knowledge.Store.recompute_metrics()
      {:ok, @effects[name]}
    end
  end

  @doc """
  Scan `projects` again, in full and without the cache (a configuration
  that shapes the index is not seen by a refresh of changed files).
  Returns each project with the scan's answer.
  """
  @spec rescan([String.t()]) :: [{String.t(), term()}]
  def rescan(projects) when is_list(projects) do
    for project <- projects, do: {project, Giulia.Context.Indexer.scan(project, force: true)}
  end

  # ---------------------------------------------------------------------------

  defp known(name) when is_map_key(@effects, name), do: :ok
  defp known(name), do: {:error, {:unknown_file, name}}

  defp read_file(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      {:error, reason} -> {:error, {:io, "cannot read #{path}: #{:file.format_error(reason)}"}}
    end
  end

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, value} ->
        {:ok, value}

      {:error, %Jason.DecodeError{position: position} = error} ->
        {line, column} = line_column(text, position)
        {:error, {:invalid, "line #{line}, column #{column}: #{Exception.message(error)}"}}
    end
  end

  defp line_column(text, position) do
    before = binary_part(text, 0, min(position, byte_size(text)))
    lines = String.split(before, "\n")
    {length(lines), String.length(List.last(lines)) + 1}
  end

  # Layer 1: every key of the default present, with a value of its type;
  # when `closed?`, no key the default does not have.
  defp same_shape(default, edited, at, closed?) when is_map(default) do
    extra = if is_map(edited) and closed?, do: Map.keys(edited) -- Map.keys(default), else: []

    cond do
      not is_map(edited) ->
        invalid("#{label(at)}: must be an object")

      extra != [] ->
        invalid("#{label(at)}: unknown key #{Enum.join(extra, ", ")}")

      true ->
        Enum.reduce_while(default, :ok, fn {key, value}, :ok ->
          case Map.fetch(edited, key) do
            {:ok, edited_value} ->
              continue(same_shape(value, edited_value, at <> "/" <> key, closed?))

            :error ->
              {:halt, invalid("#{at}/#{key}: missing (it is in the default)")}
          end
        end)
    end
  end

  defp same_shape(default, edited, at, closed?) when is_list(default) do
    cond do
      not is_list(edited) -> invalid("#{label(at)}: must be a list")
      homogeneous?(default) -> list_elements(hd(default), edited, at, closed?)
      true -> :ok
    end
  end

  defp same_shape(default, edited, at, _closed?) do
    if type(default) == type(edited),
      do: :ok,
      else: invalid("#{label(at)}: must be #{type(default)}, got #{type(edited)}")
  end

  # Each element has the type of the default's elements; the fields of an
  # object element are left to the loader.
  defp list_elements(model, edited, at, _closed?) do
    expected = type(model)

    edited
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {element, i}, :ok ->
      if type(element) == expected,
        do: {:cont, :ok},
        else: {:halt, invalid("#{at}[#{i}]: must be #{expected}, got #{type(element)}")}
    end)
  end

  defp continue(:ok), do: {:cont, :ok}
  defp continue(error), do: {:halt, error}

  # The model for a list's elements, when they all share a type.
  defp homogeneous?([]), do: false
  defp homogeneous?([first | rest]), do: Enum.all?(rest, &(type(&1) == type(first)))

  defp type(value) when is_number(value), do: "a number"
  defp type(value) when is_binary(value), do: "text"
  defp type(value) when is_boolean(value), do: "true or false"
  defp type(nil), do: "null"
  defp type(value) when is_list(value), do: "a list"
  defp type(value) when is_map(value), do: "an object"

  defp label(""), do: "the file"
  defp label(at), do: at

  defp invalid(message), do: {:error, {:invalid, message}}

  # Layer 2: the loader's own checks, as when the daemon reads the file.
  # They raise by design (a bad file stops the daemon at boot); here the
  # text is input to check, so the exception is the answer.
  defp loader_check(name, text) do
    check(name, text)
    :ok
  rescue
    e -> invalid(Exception.message(e))
  end

  defp check("scoring.json", text), do: Giulia.Knowledge.ScoringConfig.parse!(text)
  defp check("dispatch_invariants.json", text), do: Giulia.Config.DispatchInvariants.parse!(text)
  defp check("otp_checks.json", text), do: Giulia.Config.OtpChecks.parse!(text)
  defp check("relevance.json", text), do: Giulia.Config.Relevance.parse!(text)
  defp check("enrichment_sources.json", text), do: Giulia.Enrichment.Registry.check!(text)
  defp check("live_reindex.json", text), do: Giulia.Context.LiveReindex.check!(text)
  # Read at each use, no further checks than the shape.
  defp check(_name, _text), do: :ok

  defp reload("scoring.json"), do: Giulia.Knowledge.ScoringConfig.reload()
  defp reload("dispatch_invariants.json"), do: Giulia.Config.DispatchInvariants.reload()
  defp reload("otp_checks.json"), do: Giulia.Config.OtpChecks.reload()
  defp reload("relevance.json"), do: Giulia.Config.Relevance.reload()
  defp reload("enrichment_sources.json"), do: Giulia.Enrichment.Registry.reload()

  defp reload("live_reindex.json") do
    if GenServer.whereis(Giulia.Context.LiveReindex), do: Giulia.Context.LiveReindex.reload()
  end

  # dispatch_patterns.json and scan_defaults.json are read at each use.
  defp reload(_name), do: :ok

  defp write_atomically(path, text) do
    temporary = path <> ".saving-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(temporary, text),
         :ok <- File.rename(temporary, path) do
      :ok
    else
      {:error, reason} ->
        File.rm(temporary)
        {:error, {:io, "cannot write #{path}: #{:file.format_error(reason)}"}}
    end
  end
end
