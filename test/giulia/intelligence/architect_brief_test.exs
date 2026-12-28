defmodule Giulia.Intelligence.ArchitectBriefTest do
  @moduledoc """
  Tests for Intelligence.ArchitectBrief — single-call project briefing.

  Pure functional module. Always returns {:ok, brief} on success.
  Each section is independently error-handled with fallbacks.
  """
  use ExUnit.Case, async: false

  alias Giulia.Intelligence.ArchitectBrief

  alias Giulia.Context.Indexer
  alias Giulia.Core.ContextManager

  # A small project of its own: the brief starts a project context for it
  # (the constitution section), and that context scans the project.
  setup do
    project =
      Path.join(System.tmp_dir!(), "giulia_brief_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# Brief fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule BriefFixture.A do\nend\n")

    on_exit(fn ->
      ContextManager.shutdown_project(project)
      wait_until_idle(project, 100)
      File.rm_rf!(project)
    end)

    %{test_path: project}
  end

  defp wait_until_idle(_project, 0), do: :ok

  defp wait_until_idle(project, attempts) do
    if Indexer.status(project).status in [:scanning, :building] do
      Process.sleep(100)
      wait_until_idle(project, attempts - 1)
    else
      :ok
    end
  end

  describe "build/1 basic contract" do
    test "returns {:ok, map()} for a valid project path", %{test_path: test_path} do
      assert {:ok, brief} = ArchitectBrief.build(test_path)
      assert is_map(brief)
    end

    test "includes all required sections", %{test_path: test_path} do
      {:ok, brief} = ArchitectBrief.build(test_path)

      assert Map.has_key?(brief, :brief_version)
      assert Map.has_key?(brief, :timestamp)
      assert Map.has_key?(brief, :project)
      assert Map.has_key?(brief, :topology)
      assert Map.has_key?(brief, :health)
      assert Map.has_key?(brief, :runtime)
      assert Map.has_key?(brief, :constitution)
    end

    test "brief_version is a string", %{test_path: test_path} do
      {:ok, brief} = ArchitectBrief.build(test_path)
      assert is_binary(brief.brief_version)
    end

    test "timestamp is ISO 8601", %{test_path: test_path} do
      {:ok, brief} = ArchitectBrief.build(test_path)
      assert is_binary(brief.timestamp)
      assert {:ok, _, _} = DateTime.from_iso8601(brief.timestamp)
    end
  end

  # Protects: a project that could not be checked does not look free of them.
  test "known vulnerabilities are one line, with the reason when unknown", %{test_path: path} do
    {:ok, brief} = ArchitectBrief.build(path)
    assert brief.vulnerabilities =~ ~r/^unknown; the project has no mix.lock/
  end

  describe "build/1 project section" do
    test "project section has expected shape", %{test_path: test_path} do
      {:ok, brief} = ArchitectBrief.build(test_path)
      project = brief.project

      assert is_map(project)
      # Should contain module/function counts from the index
      assert Map.has_key?(project, :module_count) or Map.has_key?(project, :modules)
    end
  end

  describe "build/1 with invalid path" do
    test "handles nonexistent project gracefully" do
      result = ArchitectBrief.build("/nonexistent/path/nowhere")
      # Should return {:ok, _} with fallback sections or {:error, _}
      case result do
        {:ok, brief} ->
          assert is_map(brief)

        {:error, reason} ->
          assert is_tuple(reason)
      end
    end
  end

  describe "build/1 topology section" do
    test "topology section is a map", %{test_path: test_path} do
      {:ok, brief} = ArchitectBrief.build(test_path)
      assert is_map(brief.topology)
    end
  end

  describe "build/1 health section" do
    test "health section is a map", %{test_path: test_path} do
      {:ok, brief} = ArchitectBrief.build(test_path)
      assert is_map(brief.health)
    end
  end
end
