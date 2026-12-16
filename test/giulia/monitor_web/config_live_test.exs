defmodule Giulia.MonitorWeb.ConfigLiveTest do
  @moduledoc """
  The configuration page: files with the version in use, a draft edited
  through the form or the JSON text, checks before saving, saving a local
  version and applying it, going back to the default, the rescan offer for
  files that shape the index, and a read-only page without an override
  folder.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Giulia.Config.{Files, Form}

  @endpoint Giulia.MonitorWeb.Endpoint

  setup do
    dir = Path.join(System.tmp_dir!(), "giulia_config_live_#{System.unique_integer([:positive])}")
    previous = System.get_env("GIULIA_CONFIG_DIR")
    System.put_env("GIULIA_CONFIG_DIR", dir)

    on_exit(fn ->
      if previous,
        do: System.put_env("GIULIA_CONFIG_DIR", previous),
        else: System.delete_env("GIULIA_CONFIG_DIR")

      File.rm_rf!(dir)
      Giulia.Config.Relevance.reload()
      Giulia.Knowledge.CodeDigest.recompute()
    end)

    start_supervised!({@endpoint, @endpoint.start_options(server: false)})
    %{conn: build_conn(), dir: dir}
  end

  defp open(conn, file), do: live(conn, "/ui/config?" <> URI.encode_query(%{"file" => file}))

  defp field_id(file, path) do
    {:ok, fields} = Form.fields(File.read!(Files.default_path(file)))
    Enum.find(fields, &(&1.path == path)).id
  end

  test "lists every file with the version in use; the menu marks Config", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/ui/config")

    for name <- Files.names(), do: assert(html =~ name)
    assert html =~ "Choose a file."
    assert html =~ ~r/class="current"[^>]*>\s*Config/
  end

  test "a file opens in the form, with its groups and values", %{conn: conn} do
    {:ok, _view, html} = open(conn, "scoring.json")

    assert html =~ "In use: <strong>default</strong>"
    assert html =~ "recomputed in the background"
    assert html =~ ~s(value="0.30")
  end

  test "a form edit is a draft until saved, and can be discarded", %{conn: conn} do
    {:ok, view, _html} = open(conn, "relevance.json")
    id = field_id("relevance.json", ["duplicates", "medium"])

    html = render_change(view, "form", %{"values" => %{id => "0.77"}})
    assert html =~ "unsaved changes"
    assert render_click(view, "validate") =~ "Valid: it can be saved."

    refute render_click(view, "discard") =~ "unsaved changes"
  end

  test "saving writes the local version and applies it", %{conn: conn, dir: dir} do
    {:ok, view, _html} = open(conn, "relevance.json")
    id = field_id("relevance.json", ["duplicates", "medium"])
    default = File.read!(Files.default_path("relevance.json"))

    render_change(view, "form", %{"values" => %{id => "0.77"}})
    html = render_click(view, "save")

    assert html =~ "Saved and applied."
    assert html =~ "In use: <strong>local version</strong>"
    saved = File.read!(Path.join(dir, "relevance.json"))
    prefix = :binary.longest_common_prefix([default, saved])
    suffix = :binary.longest_common_suffix([default, saved])

    # Only the edited value differs ("0.90" -> "0.77", after the common "0.").
    assert binary_part(saved, prefix, byte_size(saved) - prefix - suffix) == "77"
    assert binary_part(default, 0, prefix) =~ ~r/"medium": 0\.$/
    assert Giulia.Config.Relevance.duplicate_threshold("medium", 0.5) == 0.77
  end

  test "back to default removes the local version and applies the default", %{
    conn: conn,
    dir: dir
  } do
    File.mkdir_p!(dir)
    local = String.replace(File.read!(Files.default_path("relevance.json")), "0.90", "0.66")
    File.write!(Path.join(dir, "relevance.json"), local)
    {:ok, _} = Giulia.Config.Editor.apply("relevance.json")

    {:ok, view, html} = open(conn, "relevance.json")
    assert html =~ "local version"

    html = render_click(view, "reset")
    assert html =~ "In use: <strong>default</strong>"
    refute File.exists?(Path.join(dir, "relevance.json"))
    refute Giulia.Config.Relevance.duplicate_threshold("medium", 0.5) == 0.66
  end

  test "invalid JSON is refused with its line, and the form says so", %{conn: conn, dir: dir} do
    {:ok, view, _html} = open(conn, "live_reindex.json")

    render_change(view, "json", %{"text" => "{\n  \"enabled\": ,\n}"})
    assert render_click(view, "save") =~ "Not valid: line 2"
    refute File.exists?(Path.join(dir, "live_reindex.json"))

    render_click(view, "tab", %{"tab" => "form"})
    assert render(view) =~ "correct it in the JSON tab"
  end

  test "a value the loader refuses is not saved", %{conn: conn, dir: dir} do
    {:ok, view, _html} = open(conn, "live_reindex.json")
    id = field_id("live_reindex.json", ["poll_seconds"])

    render_change(view, "form", %{"values" => %{id => "0"}})
    assert render_click(view, "save") =~ "poll_seconds must be a positive integer"
    refute File.exists?(Path.join(dir, "live_reindex.json"))
  end

  test "a form value that is not a number is refused in the form", %{conn: conn} do
    {:ok, view, _html} = open(conn, "relevance.json")
    id = field_id("relevance.json", ["duplicates", "medium"])

    assert render_change(view, "form", %{"values" => %{id => "high"}}) =~ "is not a number"
  end

  test "a file that shapes the index offers a rescan", %{conn: conn} do
    project =
      Path.join(System.tmp_dir!(), "giulia_cfg_rescan_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule CfgFx.A do\nend\n")
    :ok = Giulia.Context.Indexer.scan(project)
    wait_until(fn -> project in Giulia.Monitor.Panels.projects() end)

    on_exit(fn ->
      wait_until(fn ->
        Giulia.Context.Indexer.status(project).status not in [:scanning, :building]
      end)

      File.rm_rf!(project)
    end)

    {:ok, view, _html} = open(conn, "scan_defaults.json")
    html = render_click(view, "save")

    assert html =~ "Rescan the projects to use it."
    assert html =~ "Rescan selected"

    assert render_submit(view, "rescan", %{"projects" => [project, "/not/listed"]}) =~
             "Rescan started: #{project}."
  end

  test "without an override folder the file is read-only", %{conn: conn} do
    System.delete_env("GIULIA_CONFIG_DIR")
    {:ok, view, html} = open(conn, "scoring.json")

    assert html =~ "can be read, not saved"
    assert render_click(view, "save") =~ "No override folder is configured."
  end

  test "an unknown file is reported", %{conn: conn} do
    {:ok, _view, html} = open(conn, "nope.json")
    assert html =~ "No configuration file named nope.json."
    refute html =~ "In use:"
  end

  defp wait_until(fun, attempts \\ 600) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(50) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end
end
