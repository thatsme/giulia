# The host name of the requests Plug.Test and Phoenix.ConnTest build.
System.put_env("GIULIA_ALLOWED_HOSTS", "www.example.com")

ExUnit.start(exclude: [:golden_fixture_drift])
