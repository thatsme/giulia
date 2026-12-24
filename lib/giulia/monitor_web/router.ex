defmodule Giulia.MonitorWeb.Router do
  @moduledoc """
  Routes of the monitor interface. `Giulia.MonitorWeb.Endpoint` sends only
  `/ui` paths here; every other path goes to the daemon API.
  """

  use Phoenix.Router

  import Plug.Conn
  import Phoenix.Controller
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {Giulia.MonitorWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  scope "/ui", Giulia.MonitorWeb do
    pipe_through(:browser)

    live("/", MonitorLive)
    live("/requests", RequestsLive)
    live("/runtime", RuntimeLive)
    live("/storage", StorageLive)
    live("/config", ConfigLive)
    live("/projects", ProjectsLive)
  end
end
