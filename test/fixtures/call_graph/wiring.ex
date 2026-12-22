defmodule CG.Delegates do
  defdelegate delegated(x), to: CG.Target
end

defmodule CG.Injector do
  defmacro __using__(_opts) do
    quote do
      import CG.Injected
    end
  end
end

defmodule CG.UseConsumer do
  use CG.Injector
  def run(x), do: injected(x)
end

defmodule CG.MultiClause do
  def m(:a), do: mc_a()
  def m(:b), do: mc_b()
  def m(_other), do: mc_other()

  defp mc_a, do: :a
  defp mc_b, do: :b
  defp mc_other, do: :other
end
