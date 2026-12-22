defmodule CG.ImportOnly do
  import CG.Util, only: [imported_only: 1]
  def run(x), do: imported_only(x)
end

defmodule CG.ImportExcept do
  import CG.Util, except: [excluded: 1]
  def run(x), do: imported_except(x)
end

defmodule CG.Outer do
  def outer(x), do: __MODULE__.o_self(x)
  def o_self(x), do: x

  defmodule Inner do
    def inner(x), do: __MODULE__.i_self(x)
    def i_self(x), do: x
    def up(x), do: CG.Target.up(x)
  end

  def after_inner(x), do: o_after(x)
  defp o_after(x), do: x
end
