defmodule CG.Defaults do
  def clause(a, b \\ 1), do: d_clause(a, b)

  def head(a, b \\ 2)
  def head(a, b) when is_integer(b), do: d_head_int(a, b)
  def head(a, b), do: d_head_other(a, b)

  def short(a), do: clause(a)

  defp d_clause(a, b), do: {a, b}
  defp d_head_int(a, b), do: {a, b}
  defp d_head_other(a, b), do: {a, b}
end
