defmodule CG.PlugHelpers do
  def imported_plug(conn, _opts), do: conn
end

defmodule CG.ModulePlug do
  def init(opts), do: opts
  def call(conn, _opts), do: conn
end

defmodule CG.RoutePlug do
  def init(opts), do: opts
  def call(conn, _opts), do: conn
end

defmodule CG.ForwardPlug do
  def init(opts), do: opts
  def call(conn, _opts), do: conn
end

defmodule CG.Pipeline do
  use Plug.Builder
  import CG.PlugHelpers
  alias CG.ModulePlug, as: Aliased

  plug :local_plug
  plug :with_opts, level: 1
  plug :imported_plug
  plug Aliased, level: 1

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

  get "/to", to: CG.RoutePlug, init_opts: [level: 1]
  forward "/fwd", to: CG.ForwardPlug

  defp before_match(conn, _opts), do: conn
  defp index(conn), do: conn
end
