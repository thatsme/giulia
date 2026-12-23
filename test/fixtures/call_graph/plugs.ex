defmodule CG.PlugHelpers do
  def imported_plug(conn, _opts), do: conn
end

defmodule CG.Pipeline do
  use Plug.Builder
  import CG.PlugHelpers

  plug :local_plug
  plug :with_opts, level: 1
  plug :imported_plug

  def local_plug(conn, _opts), do: conn
  defp with_opts(conn, _opts), do: conn
end

defmodule CG.Routes do
  use Plug.Router

  plug :before_match
  plug :match
  plug :dispatch

  get "/" do
    index(conn)
  end

  defp before_match(conn, _opts), do: conn
  defp index(conn), do: conn
end
