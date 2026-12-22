defmodule CG.Guards do
  def single(x) when is_integer(x), do: g_single(x)
  def single(x), do: g_unguarded(x)

  def multi(x) when is_atom(x) when is_binary(x), do: g_multi(x)

  defp g_single(x), do: x
  defp g_unguarded(x), do: x
  defp g_multi(x), do: x
end
