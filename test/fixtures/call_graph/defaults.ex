defmodule CG.Defaults do
  def clause(a, b \\ 1), do: d_clause(a, b)

  def head(a, b \\ 2)
  def head(a, b) when is_integer(b), do: d_head_int(a, b)
  def head(a, b), do: d_head_other(a, b)

  def short(a), do: clause(a)

  # Default values are evaluated by the shorter arities that omit them.
  def two(a \\ dv_first(), b, c \\ dv_second()), do: d_two(a, b, c)

  def from_head(x, y \\ dv_head())
  def from_head(x, y), do: d_from_head(x, y)

  def captured(x, fun \\ &dv_capture/1), do: fun.(x)

  defp d_clause(a, b), do: {a, b}
  defp d_head_int(a, b), do: {a, b}
  defp d_head_other(a, b), do: {a, b}
  defp dv_first, do: 1
  defp dv_second, do: 2
  defp dv_head, do: 3
  defp dv_capture(x), do: x
  defp d_two(a, b, c), do: {a, b, c}
  defp d_from_head(x, y), do: {x, y}
end
