defmodule Giulia.Persistence.WriterTest do
  use ExUnit.Case

  alias Giulia.Persistence.{Store, Writer}

  @test_dir System.tmp_dir!() |> Path.join("giulia_writer_test_#{:rand.uniform(100_000)}")

  setup do
    File.mkdir_p!(@test_dir)

    # Create a fake source file for content hashing
    test_file = Path.join(@test_dir, "test.ex")
    File.write!(test_file, "defmodule Test do\nend\n")

    on_exit(fn ->
      Store.close(@test_dir)
      File.rm_rf!(@test_dir)
    end)

    %{test_file: test_file}
  end

  describe "persist_ast/3" do
    test "batches writes and flushes to CubDB", %{test_file: test_file} do
      {:ok, db} = Store.open(@test_dir)
      ast_data = %{modules: [%{name: "Test", line: 1}], functions: []}

      Writer.persist_ast(@test_dir, test_file, ast_data)
      :ok = Writer.flush_now(@test_dir)

      # Verify data landed in CubDB
      assert CubDB.get(db, {:ast, test_file}) == ast_data
      assert CubDB.get(db, {:content_hash, test_file}) != nil
      assert CubDB.get(db, {:meta, :schema_version}) != nil
      assert CubDB.get(db, {:meta, :build}) != nil
    end
  end

  describe "persist_graph/2" do
    test "persists graph as compressed ETF wrapped in code-digest envelope" do
      {:ok, db} = Store.open(@test_dir)
      graph = Graph.new(type: :directed) |> Graph.add_vertex("A")

      Writer.persist_graph(@test_dir, graph)
      binary = await_value(db, {:graph, :serialized}, &is_binary/1)
      assert is_binary(binary)
      assert %{digest: digest, payload: restored} = :erlang.binary_to_term(binary)
      assert is_binary(digest) and byte_size(digest) == 12
      assert Graph.num_vertices(restored) == 1
    end
  end

  describe "persist_metrics/2" do
    test "persists metric map wrapped in code-digest envelope" do
      {:ok, db} = Store.open(@test_dir)
      metrics = %{heatmap: %{}, dead_code: []}

      Writer.persist_metrics(@test_dir, metrics)

      assert %{digest: digest, payload: ^metrics} =
               await_value(db, {:metrics, :cached}, &is_map/1)
      assert is_binary(digest) and byte_size(digest) == 12
    end
  end
  # persist_graph/metrics/embeddings write from a fire-and-forget task, so
  # there is no reply to wait on: poll CubDB until the key matches, bounded.
  defp await_value(db, key, match?, attempts \\ 250) do
    value = CubDB.get(db, key)

    cond do
      match?.(value) -> value
      attempts > 0 ->
        Process.sleep(20)
        await_value(db, key, match?, attempts - 1)

      true -> flunk("CubDB key #{inspect(key)} never matched; last value: #{inspect(value)}")
    end
  end
end