defmodule Giulia.MonitorWeb.Endpoint do
  @moduledoc """
  HTTP endpoint of the monitor node: the monitor interface under `/ui`
  (LiveView, socket at `/live`) and, for every other path, the daemon API
  (`Giulia.Daemon.Endpoint`), unchanged.

  Started by `Giulia.Application` on the monitor only, in place of the
  plain Bandit endpoint the worker keeps. `secret_key_base`, the session
  signing salt (`:session_signing_salt`) and the LiveView signing salt are
  drawn at each boot and passed as start options: a restart invalidates
  open pages, which reconnect.

  The interface changes configuration, projects and tokens without a login, so
  the pages and the socket answer only to a known host
  (`Giulia.Daemon.KnownHost`), and the socket only to a page of the same host
  (`check_origin: :conn`).
  """

  use Phoenix.Endpoint, otp_app: :giulia

  alias Giulia.Daemon.KnownHost

  socket("/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: {__MODULE__, :session_options, []}]],
    longpoll: false
  )

  plug(Plug.Static, at: "/ui/assets", from: {:giulia, "priv/static/ui"}, gzip: false)

  plug(Plug.Static,
    at: "/ui/assets/phoenix",
    from: {:phoenix, "priv/static"},
    only: ~w(phoenix.min.js),
    gzip: false
  )

  plug(Plug.Static,
    at: "/ui/assets/phoenix_live_view",
    from: {:phoenix_live_view, "priv/static"},
    only: ~w(phoenix_live_view.min.js),
    gzip: false
  )

  plug(:dispatch)

  # Not a plug: the socket is answered before the first plug of this module.
  @impl Plug
  def call(%Plug.Conn{path_info: [part | _]} = conn, opts) when part in ["ui", "live"] do
    if KnownHost.known?(conn.host),
      do: super(conn, opts),
      else:
        conn
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.send_resp(403, KnownHost.refusal())
  end

  def call(conn, opts), do: super(conn, opts)

  defp dispatch(%Plug.Conn{path_info: ["ui" | _]} = conn, _opts) do
    # No Plug.Parsers in this endpoint: request bodies are left for the
    # daemon API. The page needs only its query string (?project=, ?focus=).
    conn
    |> Plug.Conn.fetch_query_params()
    |> Plug.Session.call(Plug.Session.init(session_options()))
    |> Giulia.MonitorWeb.Router.call(Giulia.MonitorWeb.Router.init([]))
  end

  defp dispatch(conn, _opts) do
    Giulia.Daemon.Endpoint.call(conn, Giulia.Daemon.Endpoint.init([]))
  end

  @doc """
  Start options: the secrets drawn for this boot, then `overrides`
  (`http: [port: ...]`, `server: true` when serving). The other settings
  are in `config/config.exs`.
  """
  @spec start_options(keyword()) :: keyword()
  def start_options(overrides) do
    Keyword.merge(
      [
        secret_key_base: random(64),
        session_signing_salt: random(16),
        live_view: [signing_salt: random(16)]
      ],
      overrides
    )
  end

  defp random(bytes), do: Base.url_encode64(:crypto.strong_rand_bytes(bytes), padding: false)

  @doc false
  @spec session_options() :: keyword()
  def session_options do
    [
      store: :cookie,
      key: "_giulia_monitor",
      signing_salt: config(:session_signing_salt),
      same_site: "Lax"
    ]
  end
end
