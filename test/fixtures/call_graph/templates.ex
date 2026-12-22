defmodule CG.Templates do
  use Phoenix.Component

  alias CG.TemplateTarget, as: TT

  def page(assigns) do
    ~H"""
    <.t_local value={@value} />
    <TT.t_remote />
    <p>{t_expr(@value)}</p>
    <p>{@value |> t_piped()}</p>
    """
  end

  def t_local(assigns), do: ~H"<span>{@value}</span>"

  defp t_expr(value), do: value
  defp t_piped(value), do: value
end

defmodule CG.TemplateTarget do
  use Phoenix.Component

  def t_remote(assigns), do: ~H"<b>remote</b>"
end
