defmodule Giulia.Enrichment.Sources.SobelowTest do
  @moduledoc """
  `mix sobelow --format json` output into normalized findings: check and
  message from the type, severity from the confidence group, location
  resolved to a function or a module.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Store
  alias Giulia.Enrichment.Registry
  alias Giulia.Enrichment.Sources.Sobelow

  setup do
    project = Path.join(System.tmp_dir!(), "giulia_sobelow_#{System.unique_integer([:positive])}")
    File.mkdir_p!(project)
    Registry.reload()

    on_exit(fn ->
      Store.clear_asts(project)
      File.rm_rf!(project)
    end)

    loader = put_functions(project, "lib/app/loader.ex", "App.Loader", [{"read", 1, 10}, {"decode", 1, 20}])
    %{project: project, loader: loader}
  end

  defp put_functions(project, rel, module, funcs) do
    path = Path.join(project, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "# source\n")

    functions =
      for {name, arity, line} <- funcs,
          do: %{module: module, name: String.to_atom(name), arity: arity, line: line, type: :def}

    Store.put_ast(project, path, %{modules: [%{name: module, line: 1}], functions: functions})
    path
  end

  defp payload!(project, groups) do
    path = Path.join(project, "sobelow.json")
    File.write!(path, Jason.encode!(%{"findings" => groups, "total_findings" => 0}))
    path
  end

  describe "parse/2" do
    # Protects: a finding inside a function attaches to it, with the check
    # name, the confidence as severity and the variable in the message.
    test "a high-confidence finding in a function", %{project: project} do
      payload =
        payload!(project, %{
          "high_confidence" => [
            %{
              "type" => "Misc.BinToTerm: Unsafe `binary_to_term`",
              "file" => "lib/app/loader.ex",
              "line" => 24,
              "variable" => "binary"
            }
          ]
        })

      assert {:ok, [finding]} = Sobelow.parse(payload, project)

      assert %{
               scope: :function,
               module: "App.Loader",
               function: "decode",
               arity: 1,
               severity: :error,
               check: "Misc.BinToTerm",
               line: 24
             } = finding

      assert finding.message == "Misc.BinToTerm: Unsafe `binary_to_term` (variable `binary`)"
    end

    test "each confidence group maps to its severity", %{project: project} do
      entry = %{"type" => "SQL.Query: SQL injection", "file" => "lib/app/loader.ex", "line" => 12}

      payload =
        payload!(project, %{
          "high_confidence" => [entry],
          "medium_confidence" => [entry],
          "low_confidence" => [entry]
        })

      assert {:ok, findings} = Sobelow.parse(payload, project)
      assert Enum.map(findings, & &1.severity) == [:error, :warning, :info]
    end

    # Protects: configuration and pipeline findings have no function; they
    # are kept, attached to a module, not dropped.
    test "a finding outside the indexed functions attaches to a module", %{project: project} do
      payload =
        payload!(project, %{
          "medium_confidence" => [
            %{"type" => "Config.CSP: Missing Content-Security-Policy", "file" => "lib/app_web/router.ex", "line" => 9, "pipeline" => "browser"},
            %{"type" => "Config.HTTPS: HTTPS Not Enabled", "file" => "config/prod.exs", "line" => 0},
            %{"type" => "Config.Secrets: Hardcoded Secret", "file" => "lib/app/loader.ex"}
          ]
        })

      assert {:ok, [router, prod, loader]} = Sobelow.parse(payload, project)

      assert %{scope: :module, module: "Router", check: "Config.CSP"} = router
      assert router.message =~ "(pipeline `browser`)"
      assert %{scope: :module, module: "Prod"} = prod
      refute Map.has_key?(prod, :line)
      assert %{scope: :module, module: "App.Loader"} = loader
    end

    test "no findings, an empty group and malformed entries", %{project: project} do
      assert {:ok, []} = Sobelow.parse(payload!(project, %{}), project)
      assert {:ok, []} = Sobelow.parse(payload!(project, %{"high_confidence" => []}), project)

      assert {:ok, [finding]} =
               Sobelow.parse(payload!(project, %{"low_confidence" => ["text", %{}]}), project)

      assert %{check: "Unknown", scope: :module, module: "Unknown"} = finding
    end

    test "unreadable, non-JSON and wrongly shaped payloads are errors", %{project: project} do
      assert {:error, {:read_failed, :enoent}} =
               Sobelow.parse(Path.join(project, "missing.json"), project)

      text = Path.join(project, "sobelow.txt")
      File.write!(text, "SQL.Query: SQL injection - High Confidence")
      assert {:error, {:invalid_json, _}} = Sobelow.parse(text, project)

      shaped = Path.join(project, "other.json")
      File.write!(shaped, ~s({"issues": []}))
      assert {:error, {:invalid_format, _}} = Sobelow.parse(shaped, project)
    end
  end

  test "the sobelow source is registered" do
    Registry.reload()
    assert {:ok, Sobelow} = Registry.fetch_source("sobelow")
  end
end
