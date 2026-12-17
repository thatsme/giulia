defmodule Giulia.MonitorWeb.Layouts do
  @moduledoc """
  Root layout of the monitor interface. Scripts are served by
  `Giulia.MonitorWeb.Endpoint` from the Phoenix and LiveView packages and
  from `priv/static/ui` (Cytoscape.js and the page script); there is no
  asset build. Their addresses carry the daemon's build number (`?v=`), so
  a browser fetches them again after an upgrade instead of keeping the
  previous build's copies.
  """

  use Phoenix.Component

  @doc "The HTML document around every monitor page."
  @spec root(map()) :: Phoenix.LiveView.Rendered.t()
  def root(assigns) do
    assigns = assign(assigns, :v, Giulia.Version.build())

    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Phoenix.Controller.get_csrf_token()} />
        <title>Giulia monitor</title>
        <link rel="stylesheet" href={"/ui/assets/app.css?v=#{@v}"} />
        <script defer src={"/ui/assets/phoenix/phoenix.min.js?v=#{@v}"}>
        </script>
        <script defer src={"/ui/assets/phoenix_live_view/phoenix_live_view.min.js?v=#{@v}"}>
        </script>
        <script defer src={"/ui/assets/vendor/cytoscape.min.js?v=#{@v}"}>
        </script>
        <script defer src={"/ui/assets/app.js?v=#{@v}"}>
        </script>
      </head>
      <body>
        {@inner_content}
      </body>
    </html>
    """
  end
end
