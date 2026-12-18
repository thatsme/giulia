defmodule Giulia.Config.EditorTest do
  @moduledoc """
  Local overrides of the configuration files: which copy is read, the
  two-layer check of an edit (shape of the default, then the loader's own
  checks), saving, going back to the default, and a change taking effect.

  The override folder is a temporary one, set through GIULIA_CONFIG_DIR
  for each test and removed after it; loaders are reloaded from the
  defaults at the end so no other test sees an override.
  """
  use ExUnit.Case, async: false

  alias Giulia.Config.{Editor, Files}

  setup do
    dir = Path.join(System.tmp_dir!(), "giulia_overrides_#{System.unique_integer([:positive])}")
    previous = System.get_env("GIULIA_CONFIG_DIR")
    System.put_env("GIULIA_CONFIG_DIR", dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("GIULIA_CONFIG_DIR", previous),
        else: System.delete_env("GIULIA_CONFIG_DIR")

      File.rm_rf!(dir)
      Giulia.Config.Relevance.reload()
      Giulia.Knowledge.ScoringConfig.reload()
      Giulia.Knowledge.CodeDigest.recompute()
    end)

    %{dir: dir}
  end

  defp default_text(name), do: File.read!(Files.default_path(name))

  defp edit_json(name, fun) do
    name
    |> default_text()
    |> Jason.decode!()
    |> fun.()
    |> Jason.encode!(pretty: true)
  end

  describe "Files" do
    test "the default is read until a local file of that name exists", %{dir: dir} do
      assert Files.path("relevance.json") == Files.default_path("relevance.json")
      assert Files.source("relevance.json") == :default

      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "relevance.json"), default_text("relevance.json"))

      assert Files.path("relevance.json") == Path.join(dir, "relevance.json")
      assert Files.source("relevance.json") == :local
      assert Files.source("scoring.json") == :default
    end

    test "without an override folder there is no local path" do
      System.delete_env("GIULIA_CONFIG_DIR")

      assert Files.overrides_dir() == nil
      assert Files.local_path("scoring.json") == nil
      assert Files.path("scoring.json") == Files.default_path("scoring.json")
    end

    test "an empty GIULIA_CONFIG_DIR means no override folder" do
      System.put_env("GIULIA_CONFIG_DIR", "")
      assert Files.overrides_dir() == nil
    end
  end

  describe "list/0 and read/1" do
    test "lists every file with its effect and source" do
      list = Editor.list()

      assert Enum.map(list, & &1.name) == Files.names()
      assert Enum.all?(list, &(&1.source == :default))
      assert %{effect: :metrics} = Enum.find(list, &(&1.name == "scoring.json"))
      assert %{effect: :rescan} = Enum.find(list, &(&1.name == "scan_defaults.json"))
    end

    test "reads the text in use and the default" do
      {:ok, file} = Editor.read("otp_checks.json")

      assert file.text == default_text("otp_checks.json")
      assert file.default_text == file.text
      assert file.source == :default
      assert file.writable
    end

    test "an unknown or missing name is refused" do
      assert Editor.read("nope.json") == {:error, {:unknown_file, "nope.json"}}
      assert Editor.read("../scoring.json") == {:error, {:unknown_file, "../scoring.json"}}
      assert Editor.read(nil) == {:error, {:unknown_file, nil}}
    end

    test "without an override folder the file cannot be saved" do
      System.delete_env("GIULIA_CONFIG_DIR")
      assert {:ok, %{writable: false}} = Editor.read("scoring.json")
    end
  end

  describe "validate/2" do
    # Protects: the check never refuses the shipped files themselves.
    test "every shipped default passes" do
      for name <- Files.names() do
        assert Editor.validate(name, default_text(name)) == :ok, name
      end
    end

    test "invalid JSON is reported with its line and column" do
      text = "{\n  \"enabled\": true,\n  \"poll_seconds\": ,\n}"

      assert {:error, {:invalid, message}} = Editor.validate("live_reindex.json", text)
      assert message =~ "line 3, column"
    end

    test "empty text and no text are refused" do
      assert {:error, {:invalid, _}} = Editor.validate("relevance.json", "")
      assert {:error, {:invalid, "no text"}} = Editor.validate("relevance.json", nil)
    end

    test "a key of the default that is missing is named" do
      text =
        edit_json(
          "scoring.json",
          &update_in(&1, ["heatmap", "weights"], fn w -> Map.delete(w, "coupling") end)
        )

      assert {:error, {:invalid, "/heatmap/weights/coupling: missing" <> _}} =
               Editor.validate("scoring.json", text)
    end

    test "a value of another type than the default's is named" do
      text = edit_json("scoring.json", &put_in(&1, ["heatmap", "zones", "red_min"], "sixty"))

      assert {:error, {:invalid, "/heatmap/zones/red_min: must be a number, got text"}} =
               Editor.validate("scoring.json", text)
    end

    test "a whole object replaced by a list is named" do
      text = edit_json("scoring.json", &Map.put(&1, "heatmap", []))

      assert {:error, {:invalid, "/heatmap: must be an object"}} =
               Editor.validate("scoring.json", text)
    end

    test "an integer where the default has a decimal is accepted" do
      text = edit_json("scoring.json", &put_in(&1, ["heatmap", "weights", "centrality"], 1))
      assert Editor.validate("scoring.json", text) == :ok
    end

    test "scoring.json takes no key the default does not have" do
      text = edit_json("scoring.json", &put_in(&1, ["heatmap", "weights", "novel"], 0.1))

      assert {:error, {:invalid, "/heatmap/weights: unknown key novel"}} =
               Editor.validate("scoring.json", text)
    end

    test "other files take keys the default does not have" do
      text = edit_json("relevance.json", &Map.put(&1, "note", "kept as written"))
      assert Editor.validate("relevance.json", text) == :ok
    end

    test "list elements must have the type the default's elements share" do
      text =
        edit_json("dispatch_invariants.json", &Map.put(&1, "project_markers", ["mix.exs", 3]))

      assert {:error, {:invalid, "/project_markers[1]: must be text, got a number"}} =
               Editor.validate("dispatch_invariants.json", text)
    end

    test "an element of a list of objects must be an object" do
      sources = "enrichment_sources.json" |> default_text() |> Jason.decode!() |> Map.get("sources")

      text =
        edit_json("enrichment_sources.json", &Map.update!(&1, "sources", fn s -> s ++ [7] end))

      message = "/sources[#{length(sources)}]: must be an object, got a number"

      assert {:error, {:invalid, ^message}} =
               Editor.validate("enrichment_sources.json", text)
    end

    test "the loader's own checks apply after the shape" do
      text =
        edit_json("dispatch_invariants.json", fn json ->
          Map.update!(json, "implicit_functions", &[["only_a_name"] | &1])
        end)

      assert {:error, {:invalid, message}} = Editor.validate("dispatch_invariants.json", text)
      assert message =~ "implicit_functions entry must be [name, arity]"
    end

    test "live_reindex counts must be positive" do
      for value <- [0, -1] do
        text = edit_json("live_reindex.json", &Map.put(&1, "poll_seconds", value))

        assert {:error, {:invalid, "LiveReindex: poll_seconds must be a positive integer" <> _}} =
                 Editor.validate("live_reindex.json", text)
      end
    end

    test "an enrichment source must name an existing module" do
      text =
        edit_json("enrichment_sources.json", fn json ->
          update_in(json, ["sources"], fn [first | rest] ->
            [Map.put(first, "module", "Giulia.Enrichment.Sources.Nope") | rest]
          end)
        end)

      assert {:error, {:invalid, message}} = Editor.validate("enrichment_sources.json", text)
      assert message =~ "Giulia.Enrichment.Sources.Nope is not a module"
    end

    test "an unknown file is refused before anything else" do
      assert Editor.validate("nope.json", "{}") == {:error, {:unknown_file, "nope.json"}}
    end
  end

  describe "save/2, reset/1 and apply/1" do
    test "a valid edit is saved as the local version, byte for byte", %{dir: dir} do
      text = default_text("relevance.json") <> "\n"

      assert Editor.save("relevance.json", text) == {:ok, :read_at_request}
      assert File.read!(Path.join(dir, "relevance.json")) == text
      assert Files.source("relevance.json") == :local
      assert File.ls!(dir) == ["relevance.json"]
    end

    test "an invalid edit is not written", %{dir: dir} do
      assert {:error, {:invalid, _}} = Editor.save("relevance.json", "{")
      refute File.exists?(Path.join(dir, "relevance.json"))
    end

    test "without an override folder nothing is written" do
      System.delete_env("GIULIA_CONFIG_DIR")

      assert Editor.save("relevance.json", default_text("relevance.json")) ==
               {:error, :no_override_dir}

      assert Editor.reset("relevance.json") == {:error, :no_override_dir}
    end

    test "a saved change takes effect on apply, and the default again after reset" do
      text = edit_json("relevance.json", &put_in(&1, ["duplicates", "medium"], 0.77))
      default = Giulia.Config.Relevance.duplicate_threshold("medium", 0.5)

      {:ok, :read_at_request} = Editor.save("relevance.json", text)
      assert Giulia.Config.Relevance.duplicate_threshold("medium", 0.5) == default

      assert Editor.apply("relevance.json") == {:ok, :read_at_request}
      assert Giulia.Config.Relevance.duplicate_threshold("medium", 0.5) == 0.77

      assert Editor.reset("relevance.json") == {:ok, :read_at_request}
      assert Files.source("relevance.json") == :default
      {:ok, _} = Editor.apply("relevance.json")
      assert Giulia.Config.Relevance.duplicate_threshold("medium", 0.5) == default
    end

    # Protects: the code digest covers the file in use, so an override
    # invalidates caches built with the default at the next restart.
    test "the code digest follows the file in use" do
      before = Giulia.Knowledge.CodeDigest.recompute()
      text = edit_json("scoring.json", &put_in(&1, ["heatmap", "zones", "red_min"], 61))

      {:ok, :metrics} = Editor.save("scoring.json", text)
      {:ok, :metrics} = Editor.apply("scoring.json")
      refute Giulia.Knowledge.CodeDigest.current() == before

      {:ok, _} = Editor.reset("scoring.json")
      {:ok, _} = Editor.apply("scoring.json")
      assert Giulia.Knowledge.CodeDigest.current() == before
    end

    test "resetting a file with no local version is not an error" do
      assert Editor.reset("scoring.json") == {:ok, :metrics}
    end

    test "unknown names are refused" do
      assert Editor.save("nope.json", "{}") == {:error, {:unknown_file, "nope.json"}}
      assert Editor.reset("nope.json") == {:error, {:unknown_file, "nope.json"}}
      assert Editor.apply("nope.json") == {:error, {:unknown_file, "nope.json"}}
    end
  end

  describe "rescan/1" do
    test "each project gets the scan's answer; none is no work" do
      project =
        Path.join(System.tmp_dir!(), "giulia_rescan_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(project, "lib"))
      File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
      File.write!(Path.join(project, "lib/a.ex"), "defmodule RescanFx.A do\nend\n")
      on_exit(fn -> File.rm_rf!(project) end)

      assert [{^project, :ok}] = Editor.rescan([project])
      assert Editor.rescan([]) == []

      wait_until(fn ->
        match?(%{status: :idle, file_count: 1}, Giulia.Context.Indexer.status(project))
      end)
    end
  end

  defp wait_until(fun, attempts \\ 600) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(50) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end
end
