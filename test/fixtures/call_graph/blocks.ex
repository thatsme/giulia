defmodule CG.Blocks do
  def in_fn(xs), do: Enum.map(xs, fn x -> CG.Target.in_fn(x) end)
  def in_for(xs), do: for(x <- xs, do: CG.Target.in_for(x))

  def in_with(x) do
    with {:ok, y} <- b_with_step(x), do: CG.Target.in_with(y)
  end

  def in_rescue(x) do
    b_try(x)
  rescue
    _ -> CG.Target.in_rescue(x)
  after
    CG.Target.in_after(x)
  end

  defp b_with_step(x), do: {:ok, x}
  defp b_try(x), do: x
end
