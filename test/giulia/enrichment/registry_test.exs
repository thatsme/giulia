defmodule Giulia.Enrichment.RegistryTest do
  use ExUnit.Case, async: false

  alias Giulia.Enrichment.Registry

  setup do
    # Reload so the registry reflects the on-disk config exactly.
    # Other tests in the suite may have populated :persistent_term.
    Registry.reload()
    :ok
  end

  describe "sources/0" do
    test "returns the credo source mapping" do
      sources = Registry.sources()
      assert Map.fetch(sources, :credo) == {:ok, Giulia.Enrichment.Sources.Credo}
    end
  end

  describe "fetch_source/1" do
    test "accepts atom and string forms" do
      assert {:ok, Giulia.Enrichment.Sources.Credo} = Registry.fetch_source(:credo)
      assert {:ok, Giulia.Enrichment.Sources.Credo} = Registry.fetch_source("credo")
    end

    test "returns :error for unregistered tools" do
      assert :error = Registry.fetch_source(:nonexistent_tool_zzz)
      assert :error = Registry.fetch_source("nonexistent_tool_zzz")
    end
  end

  describe "config_for/1" do
    test "returns the per-source config map" do
      cfg = Registry.config_for(:credo)
      assert is_map(cfg)
      assert Map.has_key?(cfg, "severity_map")
      assert Map.has_key?(cfg, "default_severity")
    end

    test "returns %{} for unregistered tools" do
      assert Registry.config_for(:nonexistent_tool_zzz) == %{}
      assert Registry.config_for("nonexistent_tool_zzz") == %{}
    end
  end

  describe "severity_for/2 — Credo mapping (driven by JSON config)" do
    test "Credo's misleadingly-named 'warning' category maps to :error" do
      assert Registry.severity_for(:credo, "warning") == :error
    end

    test "'design' and 'refactor' map to :warning" do
      assert Registry.severity_for(:credo, "design") == :warning
      assert Registry.severity_for(:credo, "refactor") == :warning
    end

    test "'readability' and 'consistency' map to :info" do
      assert Registry.severity_for(:credo, "readability") == :info
      assert Registry.severity_for(:credo, "consistency") == :info
    end

    test "unknown category falls back to default_severity" do
      assert Registry.severity_for(:credo, "frobnication") == :info
    end

    test "nil category falls back to default_severity" do
      assert Registry.severity_for(:credo, nil) == :info
    end

    test "unregistered tool falls back to :info" do
      assert Registry.severity_for(:nonexistent_tool_zzz, "anything") == :info
    end
  end

  describe "severity_for/2 — Dialyzer mapping (driven by JSON config)" do
    # The warning names dialyxir emits: the `warning/0` short name of each
    # module under dialyxir's lib/dialyxir/warnings/.
    @dialyxir_names ~w(
      app_call apply bin_construction call call_to_missing call_with_opaque
      call_without_opaque callback_arg_type_mismatch callback_info_missing
      callback_missing callback_not_exported callback_spec_arg_type_mismatch
      callback_spec_type_mismatch callback_type_mismatch contract_diff
      contract_range contract_subtype contract_supertype contract_with_opaque
      exact_eq extra_range fun_app_args fun_app_no_fun guard_fail guard_fail_pat
      improper_list_constr invalid_contract map_update missing_range
      neg_guard_fail no_return opaque_eq opaque_guard opaque_match opaque_neq
      opaque_type_test overlapping_contract pattern_match pattern_match_cov
      record_constr record_match record_matching unknown_behaviour
      unknown_function unknown_type unmatched_return unused_fun
    )

    # Protects: every name dialyxir emits has its own severity. 15 keys were
    # spelled in a long form (call_to_missing_function for call_to_missing)
    # and never matched, so those findings silently took default_severity.
    test "the severity_map has an entry for every dialyxir warning name, and no other" do
      map = Map.fetch!(Registry.config_for(:dialyzer), "severity_map")
      assert Enum.sort(Map.keys(map)) == Enum.sort(@dialyxir_names)
    end

    test "short names that used to fall through now map as intended" do
      assert Registry.severity_for(:dialyzer, "call_to_missing") == :error
      assert Registry.severity_for(:dialyzer, "pattern_match_cov") == :error
      assert Registry.severity_for(:dialyzer, "unused_fun") == :warning
    end

    # Usually deliberate iodata building in library code; a real bug only
    # occasionally, so neither :error nor :info.
    test "improper_list_constr maps to :warning" do
      assert Registry.severity_for(:dialyzer, "improper_list_constr") == :warning
    end

    # Protects: a name missing from the map is reported, once, instead of
    # silently taking default_severity.
    test "an unmapped name takes default_severity and is logged once" do
      name = "future_check_#{System.unique_integer([:positive])}"

      first =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Registry.severity_for(:dialyzer, name) == :warning
        end)

      second =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Registry.severity_for(:dialyzer, name) == :warning
        end)

      assert first =~ "dialyzer category #{inspect(name)} has no severity_map entry"
      refute second =~ name
    end

    test "a mapped name, a nil category and an unregistered tool log nothing" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Registry.severity_for(:dialyzer, "no_return")
          Registry.severity_for(:dialyzer, nil)
          Registry.severity_for(:nonexistent_tool_zzz, "anything")
        end)

      refute log =~ "severity_map entry"
    end
  end
end
