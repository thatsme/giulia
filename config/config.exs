import Config

# =============================================================================
# ArcadeDB (L2 persistent graph storage)
# =============================================================================

config :giulia,
  arcadedb_url: System.get_env("ARCADEDB_URL",
    if(System.get_env("GIULIA_IN_CONTAINER") == "true",
      do: "http://arcadedb:2480",
      else: "http://localhost:2480")),
  arcadedb_db: System.get_env("ARCADEDB_DB", "giulia"),
  arcadedb_user: System.get_env("ARCADEDB_USER", "root"),
  arcadedb_password: System.get_env("ARCADEDB_PASSWORD", "playwithdata")

# =============================================================================
# Monitor interface (served by the monitor node only)
# =============================================================================

# Secrets (secret_key_base, signing salts) are drawn at each boot by
# Giulia.MonitorWeb.Endpoint.start_options/1, never configured.
config :giulia, Giulia.MonitorWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  pubsub_server: Giulia.PubSub,
  check_origin: :conn,
  render_errors: [formats: [html: Giulia.MonitorWeb.ErrorHTML], layout: false]

config :phoenix, :json_library, Jason

# Form values never written to a log: the projects page takes access tokens.
config :phoenix, :filter_parameters, ["password", "token"]

# =============================================================================
# Logging
# =============================================================================

config :logger,
  level: :info

# =============================================================================
# Nx / EXLA Configuration (Semantic Search)
# =============================================================================

config :nx, :default_backend, EXLA.Backend

# =============================================================================
# Live re-indexing (priv/config/live_reindex.json)
# =============================================================================

# The poller refreshes recently requested projects in the background. Off in
# tests, where it would refresh test projects under other tests; the tests of
# Giulia.Context.LiveReindex start their own instance.
config :giulia, live_reindex: [enabled: config_env() != :test]

# =============================================================================
# Vulnerability advisories of Hex packages (Giulia.Advisories.Database)
# =============================================================================

# The OSV dump of the Hex ecosystem, checked for a newer one every six hours.
# Off in tests, which start their own instance against a local server.
config :giulia,
  advisories: [
    enabled: config_env() != :test,
    url: "https://osv-vulnerabilities.storage.googleapis.com/Hex/all.zip"
  ]
