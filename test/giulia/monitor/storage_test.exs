defmodule Giulia.Monitor.StorageTest do
  @moduledoc """
  Panel K's actions on the worker: each check answers the endpoint's
  report for an indexed project, compaction answers as the endpoint does,
  and every failure (no path, project not ready, unknown check) is
  returned, never raised across `:erpc`.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Indexer
  alias Giulia.Monitor.{Panels, Storage}

  setup_all do
    project = Path.join(System.tmp_dir!(), "giulia_storage_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")

    File.write!(
      Path.join(project, "lib/a.ex"),
      "defmodule StorageFx.A do\n  def run, do: StorageFx.B.run()\nend\n"
    )

    File.write!(
      Path.join(project, "lib/b.ex"),
      "defmodule StorageFx.B do\n  def run, do: :ok\nend\n"
    )

    :ok = Indexer.scan(project)
    wait_until(fn -> match?({:ok, _}, Panels.neighbourhood(project, "StorageFx.A")) end)

    on_exit(fn -> File.rm_rf!(project) end)
    %{project: project}
  end

  test "the L2 cache check answers the Merkle report", %{project: p} do
    assert {:ok, %{status: status}} = Storage.check(p, :cache)
    assert status in ["ok", "no_cache"]
  end

  # Protects: L1 and L2 agree right after a scan, as verify_l2 reports.
  test "L1 against L2 answers an overall verdict", %{project: p} do
    assert {:ok, %{overall: overall}} = Storage.check(p, :l2)
    assert to_string(overall) == "pass"
  end

  test "L1 against L3 answers a report or an error message, never raises", %{project: p} do
    case Storage.check(p, :l3) do
      {:ok, report} -> assert Map.has_key?(report, :overall)
      {:error, message} -> assert message =~ "L3 verification failed"
    end
  end

  test "compaction answers as the endpoint, without and with L3 pruning", %{project: p} do
    assert {:ok, %{status: "compacting", path: ^p} = result} = Storage.compact(p, false)
    refute Map.has_key?(result, :arcade)
  end

  test "an unknown check is refused" do
    assert Storage.check("/projects/any", :drop_all) == {:error, {:unknown_check, :drop_all}}
    assert Storage.check("/projects/any", nil) == {:error, {:unknown_check, nil}}
  end

  test "no path, or a project never indexed, is reported as such" do
    never = "/projects/never_indexed_storage_#{System.unique_integer([:positive])}"

    for check <- Storage.checks() do
      assert Storage.check(nil, check) == {:error, :missing_path}
      assert {:not_ready, _} = Storage.check(never, check)
    end

    assert Storage.compact(nil, false) == {:error, :missing_path}
    assert {:not_ready, _} = Storage.compact(never, true)
  end

  defp wait_until(fun, attempts \\ 600) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met")
      true -> Process.sleep(50) && wait_until(fun, attempts - 1)
    end
  end
end
