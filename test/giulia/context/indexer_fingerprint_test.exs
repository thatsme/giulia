defmodule Giulia.Context.IndexerFingerprintTest do
  @moduledoc """
  Change detection stays correct while files change under a scan: the
  fingerprint stored with each AST describes the exact version parsed,
  deleted files leave the index, and a file that fails to parse keeps
  counting as changed.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.{Freshness, Indexer, Store}

  setup do
    project =
      Path.join(System.tmp_dir!(), "giulia_fingerprint_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    # No mix.exs: the scan skips the compile step and stays quick.
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")

    on_exit(fn ->
      wait_until(fn -> Indexer.status(project).status not in [:scanning, :building] end)
      File.rm_rf!(project)
    end)

    %{project: project}
  end

  defp source(n, version), do: "defmodule Fp.M#{n}.V#{version} do\n  def v, do: #{version}\nend\n"

  defp scan(project, opts) do
    :ok = Indexer.scan(project, opts)
    wait_until(fn -> Indexer.status(project).status in [:scanning, :building] end, 50)
    wait_until(fn -> Indexer.status(project).status not in [:scanning, :building] end)
    Giulia.Persistence.Writer.flush_now(project)
  end

  defp l2(project, key) do
    {:ok, db} = Giulia.Persistence.Store.get_db(project)
    CubDB.get(db, key)
  end

  defp module_names(project) do
    project
    |> Store.all_asts()
    |> Enum.flat_map(fn {_f, ast} -> Enum.map(ast.modules, & &1.name) end)
  end

  # Protects R1/R2: files rewritten continuously during a scan. Whatever
  # version each AST was parsed from, the hash stored with it is that
  # version's hash; a fingerprint taken from a second read would sometimes
  # belong to the other version, and the index would then claim to be
  # current while holding the old AST.
  test "the stored hash always belongs to the version that was parsed", %{project: project} do
    files = for n <- 1..60, do: {n, Path.join(project, "lib/m#{n}.ex")}
    for {n, path} <- files, do: File.write!(path, source(n, 1))

    writer =
      spawn_link(fn ->
        Stream.cycle([2, 1])
        |> Enum.each(fn v ->
          # Atomic replace (as most editors save): a read sees one version
          # or the other, never a truncated file.
          for {n, path} <- files do
            File.write!(path <> ".tmp", source(n, v))
            File.rename!(path <> ".tmp", path)
          end
        end)
      end)

    scan(project, force: true)
    Process.unlink(writer)
    Process.exit(writer, :kill)

    mismatched =
      for {n, path} <- files,
          {:ok, %{modules: [%{name: name}]}} = Store.get_ast(project, path),
          version = if(String.ends_with?(name, ".V2"), do: 2, else: 1),
          l2(project, {:content_hash, path}) != :crypto.hash(:sha256, source(n, version)),
          do: Path.basename(path)

    assert mismatched == [], "AST and stored hash from different versions: #{inspect(mismatched)}"
    assert Enum.all?(files, fn {_n, path} -> is_integer(l2(project, {:read_at, path})) end)
  end

  # Protects B1: a deleted file leaves L1, L2 and the freshness report
  # after a non-forced scan, instead of staying indexed forever.
  test "a non-forced scan removes a deleted file from the index", %{project: project} do
    keep = Path.join(project, "lib/keep.ex")
    gone = Path.join(project, "lib/gone.ex")
    File.write!(keep, "defmodule Fp.Keep do\nend\n")
    File.write!(gone, "defmodule Fp.Gone do\nend\n")
    scan(project, force: true)
    assert "Fp.Gone" in module_names(project)

    File.rm!(gone)
    scan(project, [])

    refute "Fp.Gone" in module_names(project)
    assert "Fp.Keep" in module_names(project)
    assert l2(project, {:ast, gone}) == nil
    assert l2(project, {:content_hash, gone}) == nil
    assert l2(project, {:ast, keep}) != nil
    Freshness.invalidate(project)
    assert %{deleted: 0, stale: 0} = Freshness.report(project)
  end

  # Protects: a file that fails to parse keeps its previous AST and is
  # still reported changed, so the next scan retries it.
  test "a file that fails to parse stays reported as changed", %{project: project} do
    path = Path.join(project, "lib/broken.ex")
    File.write!(path, "defmodule Fp.Broken do\nend\n")
    scan(project, force: true)

    File.write!(path, "defmodule Fp.Broken do\n  def (\n")
    scan(project, [])

    assert {:ok, %{modules: [%{name: "Fp.Broken"}]}} = Store.get_ast(project, path)
    Freshness.invalidate(project)
    assert %{changed: 1} = Freshness.report(project)
  end

  test "an unreadable path that is not missing keeps its previous AST", %{project: project} do
    path = Path.join(project, "lib/a.ex")
    File.write!(path, "defmodule Fp.A do\nend\n")
    scan(project, force: true)

    # A directory where the file was: the read fails with :eisdir, not :enoent.
    File.rm!(path)
    File.mkdir_p!(path)
    scan(project, [])

    assert {:ok, _} = Store.get_ast(project, path)
  end

  defp wait_until(fun, attempts \\ 300) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(50) && wait_until(fun, attempts - 1)
      true -> :timeout
    end
  end
end
