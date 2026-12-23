defmodule CG.UsingTarget do
  def remote(x), do: x
  def aliased(x), do: x
  def imported(x), do: x
  def replaced(x), do: x
end

defmodule CG.Template do
  alias CG.UsingTarget, as: Outer

  defmacro __using__(_opts) do
    quote do
      import CG.UsingTarget, only: [imported: 1]

      def generated(x), do: CG.UsingTarget.remote(x)
      def with_alias(x), do: Outer.aliased(x)
      def with_import(x), do: imported(x)
      def with_callback(x), do: own(x)
      def overridden(x), do: CG.UsingTarget.replaced(x)

      defoverridable overridden: 1
    end
  end
end

defmodule CG.TemplateUser do
  use CG.Template

  def own(x), do: x
  def overridden(x), do: x
end
