import Config

# =============================================================================
# Runtime Configuration (loaded at runtime, not compile time)
# =============================================================================

# Logging level (default: info, set GIULIA_LOG_LEVEL=debug for verbose)
log_level =
  case System.get_env("GIULIA_LOG_LEVEL") do
    "debug" -> :debug
    "warning" -> :warning
    "error" -> :error
    _ -> :info
  end

config :logger, level: log_level
