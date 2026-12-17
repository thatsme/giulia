defmodule Giulia.Context.SearchCodeTest do
  @moduledoc """
  `SearchCode.execute/2` file-pattern filtering over a project's indexed
  file list. Protects the brace form (`*.{ex,exs}`), which previously
  matched no file because the plain `"*"` clause shadowed it.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Store
  alias Giulia.Core.PathSandbox
  alias Giulia.Context.SearchCode

  setup do
    sandbox =
      System.tmp_dir!()
      |> Path.join("giulia_search_#{System.unique_integer([:positive])}")
      |> PathSandbox.new()

    root = sandbox.root
    File.mkdir_p!(Path.join(root, "lib"))
    File.mkdir_p!(Path.join(root, "test"))

    files = [
      {Path.join([root, "lib", "target.ex"]), "defmodule Target do\nend\n"},
      {Path.join([root, "test", "target_test.exs"]), "defmodule TargetTest do\nend\n"},
      {Path.join(root, "notes.md"), "defmodule appears in prose too\n"}
    ]

    Enum.each(files, fn {path, content} -> File.write!(path, content) end)
    Store.put_project_files(root, Enum.map(files, &elem(&1, 0)))

    on_exit(fn ->
      Store.put_project_files(root, [])
      File.rm_rf!(root)
    end)

    %{sandbox: sandbox}
  end

  defp search(sandbox, params) do
    SearchCode.execute(Map.put_new(params, "pattern", "defmodule"), sandbox: sandbox)
  end

  test "brace pattern matches every listed extension", %{sandbox: sb} do
    assert {:ok, out} = search(sb, %{"file_pattern" => "*.{ex,exs}"})
    assert out =~ "lib/target.ex:1:"
    assert out =~ "test/target_test.exs:1:"
    refute out =~ "notes.md"
  end

  test "single-extension patterns keep their meaning", %{sandbox: sb} do
    assert {:ok, ex_only} = search(sb, %{})
    assert ex_only =~ "lib/target.ex:1:"
    refute ex_only =~ "target_test.exs"

    assert {:ok, exs_only} = search(sb, %{"file_pattern" => "*.exs"})
    assert exs_only =~ "test/target_test.exs:1:"
    refute exs_only =~ "lib/target.ex"
  end

  test "brace pattern naming no indexed extension finds nothing", %{sandbox: sb} do
    assert {:ok, "No matches found for 'defmodule'"} =
             search(sb, %{"file_pattern" => "*.{heex,eex}"})
  end

  test "max_results bounds the output, 0 returns no match", %{sandbox: sb} do
    assert {:ok, one} = search(sb, %{"file_pattern" => "*.{ex,exs}", "max_results" => "1"})
    assert length(String.split(one, "\n")) == 1

    assert {:ok, "No matches found for 'defmodule'"} =
             search(sb, %{"file_pattern" => "*.{ex,exs}", "max_results" => 0})
  end

  test "empty indexed file list finds nothing", %{sandbox: sb} do
    Store.put_project_files(sb.root, [])

    assert {:ok, "No matches found for 'defmodule'"} =
             search(sb, %{"file_pattern" => "*.{ex,exs}"})
  end

  # Protects against ReDoS: a backtracking-explosive pattern must stop at the
  # PCRE match limit instead of pinning a scheduler.
  test "catastrophic regex returns pattern_too_expensive", %{sandbox: sb} do
    path = Path.join([sb.root, "lib", "redos.ex"])
    File.write!(path, String.duplicate("a", 40) <> "!\n")
    Store.put_project_files(sb.root, [path])

    {micros, result} = :timer.tc(fn -> search(sb, %{"pattern" => "^(a+)+$"}) end)

    assert result == {:error, :pattern_too_expensive}
    assert micros < 5_000_000
  end

  test "ordinary regex still matches", %{sandbox: sb} do
    assert {:ok, out} = search(sb, %{"pattern" => "^defmodule\\s+Tar.et"})
    assert out =~ "lib/target.ex:1:"
  end

  test "nil pattern is rejected", %{sandbox: sb} do
    assert {:error, :invalid_params} = search(sb, %{"pattern" => nil})
  end
end
