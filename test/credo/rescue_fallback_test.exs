Code.require_file("../../.credo/checks/rescue_fallback.ex", __DIR__)

defmodule Thatsme.Credo.Check.RescueFallbackTest do
  use Credo.Test.Case
  alias Thatsme.Credo.Check.RescueFallback

  setup_all do
    {:ok, _} = Application.ensure_all_started(:credo)
    :ok
  end

  defp check(code), do: code |> to_source_file() |> run_check(RescueFallback)

  test "flags nil fallback in implicit try" do
    """
    defmodule M do
      def f(x) do
        String.to_integer(x)
      rescue
        _ -> nil
      end
    end
    """
    |> check()
    |> assert_issue()
  end

  test "flags literal error tuple in explicit try" do
    """
    defmodule M do
      def f(x) do
        try do
          String.to_integer(x)
        rescue
          _ -> {:error, :failed}
        end
      end
    end
    """
    |> check()
    |> assert_issue()
  end

  test "flags multi-expression body ending in a literal" do
    """
    defmodule M do
      require Logger
      def f(x) do
        String.to_integer(x)
      rescue
        e ->
          Logger.warning(inspect(e))
          :error
      end
    end
    """
    |> check()
    |> assert_issue()
  end

  test "passes exception through in error tuple" do
    """
    defmodule M do
      def f(x) do
        {:ok, String.to_integer(x)}
      rescue
        e in ArgumentError -> {:error, e}
      end
    end
    """
    |> check()
    |> refute_issues()
  end

  test "allows reraise" do
    """
    defmodule M do
      def f(x) do
        String.to_integer(x)
      rescue
        e -> reraise e, __STACKTRACE__
      end
    end
    """
    |> check()
    |> refute_issues()
  end

  test "ignores functions without rescue" do
    """
    defmodule M do
      def f(x), do: String.to_integer(x)
    end
    """
    |> check()
    |> refute_issues()
  end
end
