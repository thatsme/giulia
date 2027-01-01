defmodule Giulia.Config.Relevance do
  @moduledoc """
  Relevance bucket definitions for noisy listing endpoints.

  Loaded once at first call from `priv/config/relevance.json` and cached
  in `:persistent_term`. Reads are free; writes only happen on the first
  call after boot.

  Editing the JSON and restarting the daemon picks up new buckets — no
  recompile, no per-project opt-in. Companion of `ScoringConfig`,
  `DispatchPatterns`, `DispatchInvariants`, `ScanConfig` — same
  persistence pattern, same loader shape.

  Public API:

    - `dead_code_categories/1` — for `?relevance=high|medium`, returns
      the set of dead-code `:category` atoms to retain. Returns `:all`
      (sentinel) for `"all"` or unrecognised values, signalling no filter.

    - `convention_severities/1` — for `?relevance=high|medium`, returns
      the set of severity strings to retain (`MapSet.t(String.t())`).
      Returns `:all` for `"all"` or unrecognised values.

    - `duplicate_threshold/2` — for `?relevance=high|medium`, returns
      `max(supplied_threshold, bucket_threshold)` so relevance can only
      tighten, never loosen. Returns `supplied_threshold` for `"all"` or
      unrecognised values.

    - `copies_min_size/0` — the size from which functions with the same
      code are listed by `/api/knowledge/code_copies`. An override file
      without it uses the shipped value.

  Unrecognised relevance values silently degrade to `"all"` (no filter)
  per design. The query-parameter parser at the protocol boundary may
  log a warning if it wishes; this module is policy-neutral.
  """

  @persistent_term_key {__MODULE__, :config}

  @spec current() :: map()
  def current do
    case :persistent_term.get(@persistent_term_key, :unset) do
      :unset ->
        cfg = load()
        :persistent_term.put(@persistent_term_key, cfg)
        cfg

      cfg ->
        cfg
    end
  end

  @spec reload() :: map()
  def reload do
    cfg = load()
    :persistent_term.put(@persistent_term_key, cfg)
    cfg
  end

  @spec dead_code_categories(String.t() | nil) :: :all | MapSet.t(atom())
  def dead_code_categories(bucket) when bucket in ["high", "medium"] do
    current().dead_code |> Map.fetch!(bucket) |> MapSet.new()
  end

  def dead_code_categories(_), do: :all

  @spec convention_severities(String.t() | nil) :: :all | MapSet.t(String.t())
  def convention_severities(bucket) when bucket in ["high", "medium"] do
    current().conventions |> Map.fetch!(bucket) |> MapSet.new()
  end

  def convention_severities(_), do: :all

  @spec duplicate_threshold(String.t() | nil, float()) :: float()
  def duplicate_threshold(bucket, supplied_threshold)
      when bucket in ["high", "medium"] and is_number(supplied_threshold) do
    bucket_threshold = current().duplicates |> Map.fetch!(bucket)
    max(supplied_threshold, bucket_threshold)
  end

  def duplicate_threshold(_, supplied_threshold), do: supplied_threshold

  @spec copies_min_size() :: pos_integer()
  def copies_min_size, do: current().code_copies_min_size

  defp load do
    path = Giulia.Config.Files.path("relevance.json")

    case File.read(path) do
      {:ok, body} -> parse!(body)
      {:error, reason} -> raise "Relevance: cannot read #{path}: #{inspect(reason)}"
    end
  end

  @doc false
  # The file's content as loaded; raises on an invalid file. Also used to
  # check an edit before it is saved (`Giulia.Config.Editor`).
  @spec parse!(String.t()) :: map()
  def parse!(body) do
    raw = Jason.decode!(body)

    %{
      dead_code: %{
        "high" => decode_atoms!(raw, "dead_code", "high"),
        "medium" => decode_atoms!(raw, "dead_code", "medium")
      },
      conventions: %{
        "high" => fetch_strings!(raw, "conventions", "high"),
        "medium" => fetch_strings!(raw, "conventions", "medium")
      },
      duplicates: %{
        "high" => fetch_number!(raw, "duplicates", "high"),
        "medium" => fetch_number!(raw, "duplicates", "medium")
      },
      code_copies_min_size: min_size!(raw)
    }
  end

  defp min_size!(%{"code_copies" => %{"min_size" => size}}) when is_integer(size) and size > 0,
    do: size

  defp min_size!(%{"code_copies" => value}) do
    raise "Relevance: code_copies.min_size must be a whole number above 0, got #{inspect(value)}"
  end

  defp min_size!(_raw) do
    "relevance.json"
    |> Giulia.Config.Files.default_path()
    |> File.read!()
    |> Jason.decode!()
    |> get_in(["code_copies", "min_size"])
  end

  # Closed set of dead_code :category atoms, as compile-time literals here so they
  # exist regardless of whether the classifier module has loaded yet — String.to_atom
  # would be load-order-fragile (the relevance config can build before the classifier
  # mints :genuine), and String.to_existing_atom would then RAISE at first use.
  @dead_code_categories %{
    "genuine" => :genuine,
    "uncategorized" => :uncategorized,
    "test_only" => :test_only,
    "library_public_api" => :library_public_api,
    "template_pending" => :template_pending
  }

  defp decode_atoms!(raw, key, bucket) do
    list = raw |> Map.fetch!(key) |> Map.fetch!(bucket)

    unless Enum.all?(list, &is_binary/1) do
      raise "Relevance: #{key}.#{bucket} must be a list of strings, got #{inspect(list)}"
    end

    Enum.map(list, fn s ->
      Map.get(@dead_code_categories, s) ||
        raise("Relevance: unknown dead_code category #{inspect(s)} in #{key}.#{bucket}")
    end)
  end

  defp fetch_strings!(raw, key, bucket) do
    list = raw |> Map.fetch!(key) |> Map.fetch!(bucket)

    unless Enum.all?(list, &is_binary/1) do
      raise "Relevance: #{key}.#{bucket} must be a list of strings, got #{inspect(list)}"
    end

    list
  end

  defp fetch_number!(raw, key, bucket) do
    val = raw |> Map.fetch!(key) |> Map.fetch!(bucket)

    unless is_number(val) do
      raise "Relevance: #{key}.#{bucket} must be a number, got #{inspect(val)}"
    end

    val * 1.0
  end
end
