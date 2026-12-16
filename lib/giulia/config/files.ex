defmodule Giulia.Config.Files do
  @moduledoc """
  Where each `priv/config/*.json` file is read from.

  The shipped defaults are in the application's `priv/config` (in the
  containers, the copy built into the image). A file of the same name in
  the local override folder takes their place: `GIULIA_CONFIG_DIR`, the
  folder `docker-compose.yml` mounts into both containers (by default
  `config.local/` in the repository, which git ignores). Without the
  variable there are no overrides.

  Every loader resolves its file here, and so does
  `Giulia.Knowledge.CodeDigest`, so the digest covers the file in use.
  """

  @files ~w(
    scoring.json
    dispatch_patterns.json
    dispatch_invariants.json
    scan_defaults.json
    enrichment_sources.json
    otp_checks.json
    relevance.json
    live_reindex.json
  )

  @doc "The configuration files, by name."
  @spec names() :: [String.t()]
  def names, do: @files

  @doc "The file `name` in use: the local override when there is one, else the default."
  @spec path(String.t()) :: String.t()
  def path(name) do
    case local_path(name) do
      nil -> default_path(name)
      local -> if File.regular?(local), do: local, else: default_path(name)
    end
  end

  @doc "The shipped default of `name`."
  @spec default_path(String.t()) :: String.t()
  def default_path(name), do: Path.join([to_string(:code.priv_dir(:giulia)), "config", name])

  @doc "Where the local override of `name` is (or would be); `nil` without an override folder."
  @spec local_path(String.t()) :: String.t() | nil
  def local_path(name) do
    case overrides_dir() do
      nil -> nil
      dir -> Path.join(dir, name)
    end
  end

  @doc "`:local` when the override of `name` is in use, else `:default`."
  @spec source(String.t()) :: :local | :default
  def source(name), do: if(path(name) == default_path(name), do: :default, else: :local)

  @doc "The local override folder (`GIULIA_CONFIG_DIR`), or `nil` when none is set."
  @spec overrides_dir() :: String.t() | nil
  def overrides_dir do
    case System.get_env("GIULIA_CONFIG_DIR") do
      blank when blank in [nil, ""] -> nil
      dir -> dir
    end
  end
end
