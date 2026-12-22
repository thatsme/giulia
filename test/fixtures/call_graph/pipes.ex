defmodule CG.Pipes do
  alias CG.Target, as: T

  def local(x), do: x |> p_local()
  def remote(x), do: x |> CG.Target.remote_pipe(1)
  def aliased(x), do: x |> T.alias_pipe(1)
  def chain(x), do: x |> p_chain_a() |> CG.Target.chain_b(2)
  def no_parens(x), do: x |> p_no_parens

  defp p_local(x), do: x
  defp p_chain_a(x), do: x
  defp p_no_parens(x), do: x
end
