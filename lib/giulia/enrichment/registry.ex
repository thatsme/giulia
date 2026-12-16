defmodule Giulia.Enrichment.Registry do
  @moduledoc """
  Plugin registry for enrichment sources.

  Reads `priv/config/enrichment_sources.json` once per VM, caches the
  resolved configuration in `:persistent_term` for free reads. Adding
  a new tool is a JSON edit + daemon restart — no code change here.

  Each source entry carries:
    - `tool`        (string)  — atom-keyed identifier (`credo`, `dialyzer`, ...)
    - `module`      (string)  — implementing module name
    - `severity_map` (object, optional) — tool-specific category/check
      → severity (`info`/`warning`/`error`) overrides
    - `default_severity` (string, optional) — fallback severity when
      `severity_map` doesn't match. Defaults to `info`.

  Source modules call `severity_for/2` to translate a tool-emitted
  category/check string into the canonical severity, putting all
  tunable mappings in one JSON file rather than scattering them
  across `.ex` source per-tool.

  Mirrors the `Giulia.Knowledge.DispatchPatterns` / `ScoringConfig`
  loader pattern so consumers learn one mechanism, not five.
  """

  require Logger

  @config_file "config/enrichment_sources.json"
  @persistent_term_key {__MODULE__, :state}

  @typep state :: %{
           modules: %{atom() => module()},
           configs: %{atom() => map()}
         }

  @doc """
  Returns a map of `tool_name => source_module` for every registered
  source. Cached after first call. Backward-compatible API — only
  the module mapping is exposed here; per-source tunables go through
  `config_for/1` and `severity_for/2`.
  """
  @spec sources() :: %{atom() => module()}
  def sources, do: state().modules

  @doc """
  Returns the per-source config map for `tool` (severity_map,
  default_severity, plus any future tunables). Returns `%{}` when
  the tool is not registered.
  """
  @spec config_for(atom() | String.t()) :: map()
  def config_for(tool) when is_binary(tool) do
    case safe_to_atom(tool) do
      {:ok, atom} -> config_for(atom)
      :error -> %{}
    end
  end

  def config_for(tool) when is_atom(tool) do
    Map.get(state().configs, tool, %{})
  end

  @doc """
  Translate a tool-emitted category/check string into a canonical
  severity atom (`:info | :warning | :error`). Reads the source's
  `severity_map`; falls back to `default_severity`; falls back to
  `:info` if neither is configured.

  A category of a registered tool that has no `severity_map` entry is
  logged as a warning, once per tool and category, so a map that has
  drifted from the names the tool emits is visible.
  """
  @spec severity_for(atom(), String.t() | nil) :: :info | :warning | :error
  def severity_for(tool, category) when is_atom(tool) do
    cfg = config_for(tool)
    severity_map = Map.get(cfg, "severity_map", %{})

    raw =
      case category do
        c when is_binary(c) -> Map.get(severity_map, c)
        _ -> nil
      end

    default = Map.get(cfg, "default_severity", "info")

    if is_nil(raw) and is_binary(category) and cfg != %{},
      do: warn_unmapped(tool, category, default)

    normalize_severity(raw || default)
  end

  # Keyed on the tool atom and the category string: no atom is created.
  defp warn_unmapped(tool, category, default) do
    key = {__MODULE__, :unmapped, tool, category}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "Giulia.Enrichment.Registry: #{tool} category #{inspect(category)} has no " <>
          "severity_map entry — using default_severity #{inspect(default)}"
      )
    end
  end

  @doc """
  Look up the source module for a tool name. Accepts atom or string;
  returns `{:ok, module}` or `:error`.
  """
  @spec fetch_source(atom() | String.t()) :: {:ok, module()} | :error
  def fetch_source(tool) when is_binary(tool) do
    case safe_to_atom(tool) do
      {:ok, atom} -> fetch_source(atom)
      :error -> :error
    end
  end

  def fetch_source(tool) when is_atom(tool) do
    case Map.fetch(state().modules, tool) do
      {:ok, module} -> {:ok, module}
      :error -> :error
    end
  end

  @doc """
  Force-reload the registry from disk. Used by tests and after a
  config edit + daemon restart.
  """
  @spec reload() :: state()
  def reload do
    loaded = load()
    :persistent_term.put(@persistent_term_key, loaded)
    loaded
  end

  @doc false
  # Stricter than loading, which skips a malformed source with a warning:
  # an edit is refused unless every source names a module that exists and
  # defines tool_name/0 (`Giulia.Config.Editor`).
  @spec check!(String.t()) :: :ok
  def check!(body) do
    case Jason.decode!(body) do
      %{"sources" => entries} when is_list(entries) ->
        Enum.each(entries, &check_source!/1)

      _ ->
        raise "sources must be a list"
    end
  end

  defp check_source!(%{"tool" => tool, "module" => module_str})
       when is_binary(tool) and is_binary(module_str) do
    mod = Module.concat([module_str])

    unless Code.ensure_loaded?(mod) and function_exported?(mod, :tool_name, 0) do
      raise "source #{tool}: #{module_str} is not a module with tool_name/0"
    end
  end

  defp check_source!(entry),
    do: raise("each source needs string \"tool\" and \"module\", got #{inspect(entry)}")

  @spec state() :: state()
  defp state do
    case :persistent_term.get(@persistent_term_key, :unset) do
      :unset ->
        loaded = load()
        :persistent_term.put(@persistent_term_key, loaded)
        loaded

      cached ->
        cached
    end
  end

  defp load do
    path = Giulia.Config.Files.path(Path.basename(@config_file))

    with {:ok, content} <- File.read(path),
         {:ok, %{"sources" => entries}} when is_list(entries) <- Jason.decode(content) do
      Enum.reduce(entries, %{modules: %{}, configs: %{}}, fn entry, acc ->
        case entry do
          %{"tool" => tool, "module" => module_str}
          when is_binary(tool) and is_binary(module_str) ->
            mod = Module.concat([module_str])
            cfg = entry |> Map.delete("tool") |> Map.delete("module")

            # Key by the source module's OWN tool_name/0 literal — the canonical
            # atom (the same one ingest.ex uses), minting nothing. String.to_atom
            # on the config string would create an atom; to_existing_atom would be
            # load-order-fragile (mod may be unloaded). Skip malformed sources.
            if Code.ensure_loaded?(mod) and function_exported?(mod, :tool_name, 0) do
              tool_atom = mod.tool_name()

              %{
                modules: Map.put(acc.modules, tool_atom, mod),
                configs: Map.put(acc.configs, tool_atom, cfg)
              }
            else
              Logger.warning(
                "Giulia.Enrichment.Registry: #{module_str} (tool #{inspect(tool)}) " <>
                  "missing tool_name/0 — skipping"
              )

              acc
            end

          _ ->
            acc
        end
      end)
    else
      err ->
        Logger.error(
          "Giulia.Enrichment.Registry: #{@config_file} missing or malformed " <>
            "(got: #{inspect(err)}). No enrichment sources registered."
        )

        %{modules: %{}, configs: %{}}
    end
  end

  defp normalize_severity("info"), do: :info
  defp normalize_severity("warning"), do: :warning
  defp normalize_severity("error"), do: :error
  defp normalize_severity(:info), do: :info
  defp normalize_severity(:warning), do: :warning
  defp normalize_severity(:error), do: :error
  defp normalize_severity(_), do: :info

  defp safe_to_atom(string) do
    {:ok, String.to_existing_atom(string)}
  rescue
    ArgumentError -> :error
  end
end
