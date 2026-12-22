defmodule CG.Captures do
  import CG.Util, only: [imported_cap: 1]

  def local(xs), do: Enum.map(xs, &c_local/1)
  def remote(xs), do: Enum.map(xs, &CG.Target.captured/1)
  def imported(xs), do: Enum.map(xs, &imported_cap/1)
  def partial(xs), do: Enum.map(xs, &c_partial(&1, 1))

  defp c_local(x), do: x
  defp c_partial(x, y), do: {x, y}
end
