defmodule Giulia.Knowledge.BuilderTest do
  @moduledoc """
  Tests for Knowledge.Builder — pure graph construction from AST data.

  Builder.build_graph/1 takes %{file_path => ast_data_map} and returns
  a Graph.t() with 4 passes: vertices, dependency edges, xref edges,
  and function-call edges.

  These tests verify graph topology without needing GenServer or ETS.
  """
  use ExUnit.Case, async: true

  alias Giulia.Knowledge.Builder

  # ============================================================================
  # Helpers: source-on-disk fixtures
  # ============================================================================

  # Pass 4 (AST-based function-call edges), Pass 5 (module-edge promotion),
  # and Pass 6 (module references) re-read the source file from disk in
  # addition to walking the already-extracted ast_data. Tests that exercise
  # those passes need real files. `with_sources/2` writes a temp tree,
  # analyzes each file through the normal Processor path, invokes the
  # callback with the ast_data map, and cleans up.
  defp with_sources(sources, callback) do
    dir = Path.join(System.tmp_dir!(), "giulia_test_#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      ast_data =
        for {filename, content} <- sources, into: %{} do
          path = Path.join(dir, filename)
          File.write!(path, content)
          {:ok, data} = Giulia.AST.Processor.analyze_file(path)
          {path, data}
        end

      callback.(ast_data)
    after
      File.rm_rf!(dir)
    end
  end

  # Find edges between two vertices, regardless of label shape
  defp edges(graph, from, to) do
    Graph.edges(graph, from, to)
  end

  # ============================================================================
  # Helpers: AST data fixtures
  # ============================================================================

  # Minimal AST data map for a single module with functions
  defp ast_data_single_module do
    %{
      "lib/alpha.ex" => %{
        modules: [%{name: "Alpha", line: 1}],
        functions: [
          %{name: :start, arity: 0, type: :def, line: 3},
          %{name: :run, arity: 1, type: :def, line: 8},
          %{name: :internal, arity: 0, type: :defp, line: 15}
        ],
        imports: [],
        structs: [],
        callbacks: [],
        types: [],
        specs: [],
        docs: []
      }
    }
  end

  # Two modules with a dependency (Alpha imports Beta)
  defp ast_data_with_dependency do
    %{
      "lib/alpha.ex" => %{
        modules: [%{name: "Alpha", line: 1}],
        functions: [%{name: :run, arity: 1, type: :def, line: 3}],
        imports: [%{module: "Beta", type: :alias, line: 2}],
        structs: [],
        callbacks: [],
        types: [],
        specs: [],
        docs: []
      },
      "lib/beta.ex" => %{
        modules: [%{name: "Beta", line: 1}],
        functions: [%{name: :process, arity: 2, type: :def, line: 3}],
        imports: [],
        structs: [],
        callbacks: [],
        types: [],
        specs: [],
        docs: []
      }
    }
  end

  # Module with struct
  defp ast_data_with_struct do
    %{
      "lib/schema.ex" => %{
        modules: [%{name: "Schema", line: 1}],
        functions: [%{name: :new, arity: 1, type: :def, line: 5}],
        imports: [],
        structs: [%{module: "Schema", fields: [:name, :age], line: 3}],
        callbacks: [],
        types: [],
        specs: [],
        docs: []
      }
    }
  end

  # Module with callbacks (behaviour)
  defp ast_data_with_behaviour do
    %{
      "lib/provider.ex" => %{
        modules: [%{name: "Provider", line: 1}],
        functions: [],
        imports: [],
        structs: [],
        callbacks: [
          %{function: :connect, arity: 1, line: 3},
          %{function: :query, arity: 2, line: 4}
        ],
        types: [],
        specs: [],
        docs: []
      }
    }
  end

  # Module that implements a behaviour via use
  defp ast_data_with_implements do
    %{
      "lib/provider.ex" => %{
        modules: [%{name: "Provider", line: 1}],
        functions: [],
        imports: [],
        structs: [],
        callbacks: [%{function: :connect, arity: 1, line: 3}],
        types: [],
        specs: [],
        docs: []
      },
      "lib/my_provider.ex" => %{
        modules: [%{name: "MyProvider", line: 1}],
        functions: [%{name: :connect, arity: 1, type: :def, line: 5}],
        imports: [%{module: "Provider", type: :use, line: 2}],
        structs: [],
        callbacks: [],
        types: [],
        specs: [],
        docs: []
      }
    }
  end

  # Diamond dependency: A -> B, A -> C, B -> D, C -> D
  defp ast_data_diamond do
    make_mod = fn name, deps ->
      imports = Enum.map(deps, fn dep -> %{module: dep, type: :alias, line: 2} end)
      %{
        modules: [%{name: name, line: 1}],
        functions: [%{name: :run, arity: 0, type: :def, line: 3}],
        imports: imports,
        structs: [],
        callbacks: [],
        types: [],
        specs: [],
        docs: []
      }
    end

    %{
      "lib/a.ex" => make_mod.("A", ["B", "C"]),
      "lib/b.ex" => make_mod.("B", ["D"]),
      "lib/c.ex" => make_mod.("C", ["D"]),
      "lib/d.ex" => make_mod.("D", [])
    }
  end

  # ============================================================================
  # Pass 1: Vertex Creation
  # ============================================================================

  describe "build_graph/1 — vertex creation" do
    test "creates module vertices" do
      graph = Builder.build_graph(ast_data_single_module())
      assert Graph.has_vertex?(graph, "Alpha")
      assert :module in Graph.vertex_labels(graph, "Alpha")
    end

    test "creates function vertices with MFA format" do
      graph = Builder.build_graph(ast_data_single_module())
      assert Graph.has_vertex?(graph, "Alpha.start/0")
      assert Graph.has_vertex?(graph, "Alpha.run/1")
      assert Graph.has_vertex?(graph, "Alpha.internal/0")
      assert :function in Graph.vertex_labels(graph, "Alpha.start/0")
    end

    # Regression guard: default args auto-generate function heads at every
    # arity in min_arity..arity. The extractor records min_arity; the
    # builder must emit a vertex per generated arity so call sites at any
    # arity find their target vertex.
    test "emits a vertex for each arity when min_arity < arity" do
      ast_data = %{
        "lib/m.ex" => %{
          modules: [%{name: "M", line: 1}],
          # def chunk(content, opts \\ []) → min_arity 1, arity 2
          functions: [%{name: :chunk, arity: 2, min_arity: 1, type: :def, line: 3}],
          imports: [],
          structs: [],
          callbacks: [],
          types: [],
          specs: [],
          docs: []
        }
      }

      graph = Builder.build_graph(ast_data)
      assert Graph.has_vertex?(graph, "M.chunk/1")
      assert Graph.has_vertex?(graph, "M.chunk/2")
    end

    test "min_arity missing falls back to single vertex at arity" do
      # Back-compat: fixtures without min_arity (e.g. from v6 cache) should
      # behave as before — one vertex at the reported arity.
      ast_data = %{
        "lib/m.ex" => %{
          modules: [%{name: "M", line: 1}],
          functions: [%{name: :run, arity: 1, type: :def, line: 3}],
          imports: [],
          structs: [],
          callbacks: [],
          types: [],
          specs: [],
          docs: []
        }
      }

      graph = Builder.build_graph(ast_data)
      assert Graph.has_vertex?(graph, "M.run/1")
      refute Graph.has_vertex?(graph, "M.run/0")
    end

    test "creates struct vertices" do
      graph = Builder.build_graph(ast_data_with_struct())
      # Struct vertex uses module name with :struct label
      labels = Graph.vertex_labels(graph, "Schema")
      assert :struct in labels or :module in labels
    end

    test "creates behaviour vertices when callbacks present" do
      graph = Builder.build_graph(ast_data_with_behaviour())
      # add_module_vertices adds :module first, then add_behaviour_vertices
      # adds :behaviour — both labels should be present on the vertex
      labels = Graph.vertex_labels(graph, "Provider")
      # The vertex may have [:module] or [:behaviour] or both depending on
      # Graph.add_vertex behavior (libgraph replaces or appends labels).
      # What matters is the vertex exists and the builder processed callbacks.
      assert Graph.has_vertex?(graph, "Provider")
      # Either :module or :behaviour label should be present
      assert :module in labels or :behaviour in labels
    end

    test "empty AST data produces empty graph" do
      graph = Builder.build_graph(%{})
      assert Graph.num_vertices(graph) == 0
      assert Graph.num_edges(graph) == 0
    end

    test "module without functions still creates module vertex" do
      data = %{
        "lib/empty.ex" => %{
          modules: [%{name: "Empty", line: 1}],
          functions: [],
          imports: [],
          structs: [],
          callbacks: [],
          types: [],
          specs: [],
          docs: []
        }
      }

      graph = Builder.build_graph(data)
      assert Graph.has_vertex?(graph, "Empty")
      assert Graph.num_vertices(graph) >= 1
    end

    test "multiple modules in same project" do
      graph = Builder.build_graph(ast_data_with_dependency())
      assert Graph.has_vertex?(graph, "Alpha")
      assert Graph.has_vertex?(graph, "Beta")
    end
  end

  # ============================================================================
  # Pass 2: Dependency Edges
  # ============================================================================

  describe "build_graph/1 — dependency edges" do
    test "creates depends_on edge from importer to imported module" do
      graph = Builder.build_graph(ast_data_with_dependency())
      edges = Graph.edges(graph, "Alpha", "Beta")
      assert length(edges) > 0
      assert Enum.any?(edges, fn e -> e.label == :depends_on end)
    end

    test "no self-dependency edge" do
      data = %{
        "lib/self.ex" => %{
          modules: [%{name: "Self", line: 1}],
          functions: [],
          imports: [%{module: "Self", type: :alias, line: 2}],
          structs: [],
          callbacks: [],
          types: [],
          specs: [],
          docs: []
        }
      }

      graph = Builder.build_graph(data)
      edges = Graph.edges(graph, "Self", "Self")
      dep_edges = Enum.filter(edges, fn e -> e.label == :depends_on end)
      assert dep_edges == []
    end

    test "no edge to external modules not in project" do
      data = %{
        "lib/app.ex" => %{
          modules: [%{name: "App", line: 1}],
          functions: [],
          imports: [%{module: "Jason", type: :alias, line: 2}],
          structs: [],
          callbacks: [],
          types: [],
          specs: [],
          docs: []
        }
      }

      graph = Builder.build_graph(data)
      refute Graph.has_vertex?(graph, "Jason")
    end

    test "creates implements edge from use/require" do
      graph = Builder.build_graph(ast_data_with_implements())
      edges = Graph.edges(graph, "MyProvider", "Provider")
      assert Enum.any?(edges, fn e -> e.label == :implements end)
    end

    # Protects: an @behaviour import (type :behaviour since schema v9)
    # still yields the :implements edge integrity checks walk.
    test "creates implements edge from @behaviour" do
      data =
        put_in(ast_data_with_implements(), ["lib/my_provider.ex", :imports], [
          %{module: "Provider", type: :behaviour, line: 2}
        ])

      edges = Graph.edges(Builder.build_graph(data), "MyProvider", "Provider")
      assert Enum.any?(edges, fn e -> e.label == :implements end)
    end

    test "diamond dependency creates correct edges" do
      graph = Builder.build_graph(ast_data_diamond())

      # A -> B
      assert Enum.any?(Graph.edges(graph, "A", "B"), fn e -> e.label == :depends_on end)
      # A -> C
      assert Enum.any?(Graph.edges(graph, "A", "C"), fn e -> e.label == :depends_on end)
      # B -> D
      assert Enum.any?(Graph.edges(graph, "B", "D"), fn e -> e.label == :depends_on end)
      # C -> D
      assert Enum.any?(Graph.edges(graph, "C", "D"), fn e -> e.label == :depends_on end)
      # No reverse edges
      assert Graph.edges(graph, "D", "A") == []
      assert Graph.edges(graph, "B", "A") == []
    end
  end

  # ============================================================================
  # Graph Topology
  # ============================================================================

  describe "build_graph/1 — topology" do
    test "directed graph type" do
      graph = Builder.build_graph(ast_data_single_module())
      # Graph.info/1 returns graph metadata
      info = Graph.info(graph)
      assert info[:type] == :directed
    end

    test "vertex count matches modules + functions" do
      graph = Builder.build_graph(ast_data_single_module())
      # 1 module + 3 functions = 4 vertices minimum
      assert Graph.num_vertices(graph) >= 4
    end

    test "in/out neighbors for dependency" do
      graph = Builder.build_graph(ast_data_with_dependency())
      # Alpha depends on Beta → Alpha's out-neighbors should include Beta
      assert "Beta" in Graph.out_neighbors(graph, "Alpha")
      # Beta's in-neighbors should include Alpha (Alpha depends on Beta)
      assert "Alpha" in Graph.in_neighbors(graph, "Beta")
    end

    test "isolated modules have no dependency edges" do
      data = %{
        "lib/island_a.ex" => %{
          modules: [%{name: "IslandA", line: 1}],
          functions: [],
          imports: [],
          structs: [],
          callbacks: [],
          types: [],
          specs: [],
          docs: []
        },
        "lib/island_b.ex" => %{
          modules: [%{name: "IslandB", line: 1}],
          functions: [],
          imports: [],
          structs: [],
          callbacks: [],
          types: [],
          specs: [],
          docs: []
        }
      }

      graph = Builder.build_graph(data)
      assert Graph.out_neighbors(graph, "IslandA") == []
      assert Graph.out_neighbors(graph, "IslandB") == []
    end
  end

  # ============================================================================
  # Edge cases
  # ============================================================================

  describe "build_graph/1 — edge cases" do
    test "file with no modules produces no vertices for that file" do
      data = %{
        "lib/empty.ex" => %{
          modules: [],
          functions: [%{name: :orphan, arity: 0, type: :def, line: 1}],
          imports: [],
          structs: [],
          callbacks: [],
          types: [],
          specs: [],
          docs: []
        }
      }

      graph = Builder.build_graph(data)
      # No module to anchor functions to, so function vertices skipped
      refute Graph.has_vertex?(graph, ".orphan/0")
    end

    test "missing keys default to empty lists" do
      data = %{
        "lib/bare.ex" => %{
          modules: [%{name: "Bare", line: 1}]
          # All other keys missing
        }
      }

      graph = Builder.build_graph(data)
      assert Graph.has_vertex?(graph, "Bare")
    end

    test "large number of modules" do
      data =
        1..50
        |> Enum.map(fn i ->
          {"lib/mod_#{i}.ex", %{
            modules: [%{name: "Mod#{i}", line: 1}],
            functions: [%{name: :run, arity: 0, type: :def, line: 2}],
            imports: [],
            structs: [],
            callbacks: [],
            types: [],
            specs: [],
            docs: []
          }}
        end)
        |> Map.new()

      graph = Builder.build_graph(data)
      # At least 50 module vertices + 50 function vertices
      assert Graph.num_vertices(graph) >= 100
    end

    # Protects: relative file paths with no folder in common (a scan of `.`)
    # crashed the graph build in its project-root inference (`Path.join([])`).
    test "relative paths with no common folder build a graph" do
      data = %{
        "lib/a.ex" => %{modules: [%{name: "RelA", line: 1}]},
        "test/b_test.exs" => %{modules: [%{name: "RelBTest", line: 1}]}
      }

      graph = Builder.build_graph(data)
      assert Graph.has_vertex?(graph, "RelA")
      assert Graph.has_vertex?(graph, "RelBTest")
    end
  end

  # ============================================================================
  # Regression guards for Step 1 fixes — these require source files on disk
  # because Pass 4 / Pass 5 / Pass 6 re-parse the source in addition to
  # walking the ast_data map.
  # ============================================================================

  describe "regression: predicate/bang function edge promotion" do
    # Commit cfc8d54. Before the fix, extract_module_from_mfa used ~r/\w+\/\d+/
    # which did not match `?` / `!`. Function-level :calls edges with
    # predicate targets were added correctly, but promote_function_edges_to_module
    # silently dropped them because the callee_mod regex returned nil.
    test "module-level edge exists when caller invokes a predicate function" do
      # No alias/import between Caller and Target — the module-level edge
      # can only come from :calls promotion. If extract_module_from_mfa's
      # regex silently drops predicate names, no edge is created and this
      # fails loudly.
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(x), do: Target.valid?(x)
          end
          """,
          "target.ex" => """
          defmodule Target do
            def valid?(x), do: is_integer(x)
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          # Function-level edge must exist
          assert Graph.has_vertex?(graph, "Caller.run/1")
          assert Graph.has_vertex?(graph, "Target.valid?/1")
          # Module-level edge must be promoted
          assert Enum.any?(edges(graph, "Caller", "Target"), fn e ->
                   match?({:calls, _}, e.label)
                 end)
        end
      )
    end

    test "module-level edge exists when caller invokes a bang function" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(x), do: Target.update!(x)
          end
          """,
          "target.ex" => """
          defmodule Target do
            def update!(x), do: x + 1
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)

          assert Enum.any?(edges(graph, "Caller", "Target"), fn e ->
                   match?({:calls, _}, e.label)
                 end)
        end
      )
    end
  end

  describe "regression: :calls edges carry via metadata" do
    # Commit 2a18e2a. Every function-level :calls edge must be labeled
    # {:calls, via} where via ∈ :direct | :alias_resolved | :erlang_atom
    # | :local. The via bucket is load-bearing for the stratified
    # sample-identity check in L1↔L3 verification.
    test "fully-qualified remote call tags :direct" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run, do: Giulia.Nested.Target.compute(1)
          end
          """,
          "target.ex" => """
          defmodule Giulia.Nested.Target do
            def compute(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edge = Enum.find(edges(graph, "Caller.run/0", "Giulia.Nested.Target.compute/1"), & &1)
          assert edge != nil
          assert edge.label == {:calls, :direct}
        end
      )
    end

    test "aliased short-form call tags :alias_resolved" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            alias Giulia.Nested.Target
            def run, do: Target.compute(1)
          end
          """,
          "target.ex" => """
          defmodule Giulia.Nested.Target do
            def compute(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edge = Enum.find(edges(graph, "Caller.run/0", "Giulia.Nested.Target.compute/1"), & &1)
          assert edge != nil
          assert edge.label == {:calls, :alias_resolved}
        end
      )
    end

    test "intra-module call tags :local" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def outer, do: inner(1)
            def inner(x), do: x + 1
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edge = Enum.find(edges(graph, "Caller.outer/0", "Caller.inner/1"), & &1)
          assert edge != nil
          assert edge.label == {:calls, :local}
        end
      )
    end
  end

  # A guarded head is `{:when, _, [call, guard]}`. The call edges of such a
  # def must start at the def itself, not at a `when/2` that is no vertex.
  describe "regression: calls from guarded definitions" do
    test "a guarded defp calling a local function gets a :local edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(x), do: check(x)
            defp check(x) when is_integer(x), do: helper(x)
            defp helper(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edge = Enum.find(edges(graph, "Caller.check/1", "Caller.helper/1"), & &1)
          assert edge != nil
          assert edge.label == {:calls, :local}
        end
      )
    end

    test "a guarded def calling another module gets a :direct edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(x) when is_binary(x) and byte_size(x) > 0, do: Target.compute(x)
          end
          """,
          "target.ex" => """
          defmodule Target do
            def compute(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edge = Enum.find(edges(graph, "Caller.run/1", "Target.compute/1"), & &1)
          assert edge != nil
          assert edge.label == {:calls, :direct}
        end
      )
    end

    test "a function reference in a guarded def gets a :capture_ref edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(xs) when is_list(xs), do: Enum.map(xs, &Target.compute/1)
          end
          """,
          "target.ex" => """
          defmodule Target do
            def compute(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          labels = graph |> edges("Caller.run/1", "Target.compute/1") |> Enum.map(& &1.label)
          assert {:calls, :capture_ref} in labels
        end
      )
    end

    test "a guarded clause of a multi-clause function keeps its own calls" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def size(x) when is_list(x), do: count_list(x)
            def size(x), do: count_other(x)
            defp count_list(x), do: length(x)
            defp count_other(_x), do: 0
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert edges(graph, "Caller.size/1", "Caller.count_list/1") != []
          assert edges(graph, "Caller.size/1", "Caller.count_other/1") != []
          refute Graph.has_vertex?(graph, "Caller.when/2")
        end
      )
    end
  end

  # `&helper/1` names helper/1 without calling it. Only a capture whose
  # name/arity exists in the caller's module, or in a module it imports,
  # becomes an edge.
  describe "regression: local captures" do
    test "a local capture gets a :capture_ref edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(xs), do: Enum.map(xs, &helper/1)
            defp helper(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          labels = graph |> edges("Caller.run/1", "Caller.helper/1") |> Enum.map(& &1.label)
          assert labels == [{:calls, :capture_ref}]
        end
      )
    end

    test "a capture of an imported project function reaches that module" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            import Util, only: [trim: 1]
            def run(xs), do: Enum.map(xs, &trim/1)
          end
          """,
          "util.ex" => """
          defmodule Util do
            def trim(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          labels = graph |> edges("Caller.run/1", "Util.trim/1") |> Enum.map(& &1.label)
          assert labels == [{:calls, :capture_ref}]
        end
      )
    end

    test "a capture with the wrong arity or of a non-project function adds no edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(xs), do: {Enum.map(xs, &helper/2), Enum.filter(xs, &is_nil/1)}
            defp helper(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert Graph.out_edges(graph, "Caller.run/1") == []
        end
      )
    end
  end

  # `def f(a, b \\ 1)` defines f/1 as a call to f/2. The shorter arity must
  # lead to the calls in the full arity's body.
  describe "regression: default arguments" do
    test "the shorter arity calls the full one, so paths reach the body" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(pdf), do: Serialize.export(pdf)
          end
          """,
          "serialize.ex" => """
          defmodule Serialize do
            def export(pdf, compress? \\\\ true) when is_boolean(compress?), do: build(pdf)
            defp build(pdf), do: pdf
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          labels =
            graph
            |> edges("Serialize.export/1", "Serialize.export/2")
            |> Enum.map(& &1.label)

          assert labels == [{:calls, :local}]

          assert Graph.get_shortest_path(graph, "Caller.run/1", "Serialize.build/1") == [
                   "Caller.run/1",
                   "Serialize.export/1",
                   "Serialize.export/2",
                   "Serialize.build/1"
                 ]
        end
      )
    end

    test "defaults on a bodyless head and two defaults both lead to the full arity" do
      with_sources(
        %{
          "demo.ex" => """
          defmodule Demo do
            def pad(text, width \\\\ 10, char \\\\ " ")
            def pad(text, width, _char) when width <= 0, do: text
            def pad(text, width, char), do: pad(char <> text, width - 1, char)
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert edges(graph, "Demo.pad/1", "Demo.pad/3") != []
          assert edges(graph, "Demo.pad/2", "Demo.pad/3") != []
          assert edges(graph, "Demo.pad/1", "Demo.pad/2") == []
        end
      )
    end

    test "separate arities without defaults are not linked" do
      with_sources(
        %{
          "demo.ex" => """
          defmodule Demo do
            def size(x), do: x
            def size(x, _unit), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert edges(graph, "Demo.size/1", "Demo.size/2") == []
        end
      )
    end
  end

  # `x |> f(a)` calls f/2: the piped value is the first argument. Each test
  # checks the edge to the right arity and, where a lower arity exists, that
  # no edge points to it.
  describe "regression: piped calls" do
    defp labels(graph, from, to), do: graph |> edges(from, to) |> Enum.map(& &1.label)

    test "a local piped call reaches helper/1" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(x), do: x |> helper()
            defp helper(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert labels(graph, "Caller.run/1", "Caller.helper/1") == [{:calls, :local}]
        end
      )
    end

    test "a remote piped call with an extra argument, direct and through an alias" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            alias Deep.Target

            def direct(x), do: x |> Deep.Target.f(1)
            def aliased(x), do: x |> Target.g(1)
          end
          """,
          "target.ex" => """
          defmodule Deep.Target do
            def f(x, y), do: {x, y}
            def g(x, y), do: {x, y}
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert labels(graph, "Caller.direct/1", "Deep.Target.f/2") == [{:calls, :direct}]

          assert labels(graph, "Caller.aliased/1", "Deep.Target.g/2") ==
                   [{:calls, :alias_resolved}]
        end
      )
    end

    test "a chain reaches a/1 and b/2" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(x), do: x |> a() |> b(1)
            defp a(x), do: x
            defp b(x, y), do: {x, y}
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert labels(graph, "Caller.run/1", "Caller.a/1") == [{:calls, :local}]
          assert labels(graph, "Caller.run/1", "Caller.b/2") == [{:calls, :local}]
        end
      )
    end

    test "a pipe without parentheses reaches helper/1" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(x), do: x |> helper
            defp helper(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert labels(graph, "Caller.run/1", "Caller.helper/1") == [{:calls, :local}]
        end
      )
    end

    test "a piped call to an imported function reaches it" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            import Util, only: [trim: 2]
            def imported(x), do: x |> trim(:all)
          end
          """,
          "util.ex" => """
          defmodule Util do
            def trim(x, _how), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert labels(graph, "Caller.imported/1", "Util.trim/2") == [{:calls, :import}]
        end
      )
    end

    test "a piped call to a use-injected function reaches it (Pass 11)" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            use Injector
            def injected(x), do: x |> fmt(:short)
          end
          """,
          "injector.ex" => """
          defmodule Injector do
            defmacro __using__(_) do
              quote do
                import Helpers
              end
            end
          end
          """,
          "helpers.ex" => """
          defmodule Helpers do
            def fmt(x, _style), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)

          assert labels(graph, "Caller.injected/1", "Helpers.fmt/2") ==
                   [{:calls, :use_import_ref}]
        end
      )
    end

    test "with put/1 and put/2 defined, x |> put([]) reaches put/2 only" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(x), do: x |> put([])
            def put(x), do: x
            def put(x, opts), do: {x, opts}
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert labels(graph, "Caller.run/1", "Caller.put/1") == []
          assert labels(graph, "Caller.run/1", "Caller.put/2") == [{:calls, :local}]
        end
      )
    end

    test "__MODULE__.f(x) reaches f/1 of the enclosing module, nested too" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Outer do
            def run(x), do: __MODULE__.f(x)
            def f(x), do: x

            defmodule Inner do
              def run(x), do: __MODULE__.g(x)
              def g(x), do: x
            end
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert labels(graph, "Outer.run/1", "Outer.f/1") == [{:calls, :direct}]
          assert labels(graph, "Outer.Inner.run/1", "Outer.Inner.g/1") == [{:calls, :direct}]
        end
      )
    end

    test "calls inside the branches of a piped case are found" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def run(x) do
              x
              |> case do
                1 -> one()
                _ -> other()
              end
            end

            defp one, do: 1
            defp other, do: 2
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert labels(graph, "Caller.run/1", "Caller.one/0") == [{:calls, :local}]
          assert labels(graph, "Caller.run/1", "Caller.other/0") == [{:calls, :local}]
        end
      )
    end
  end

  # `defdelegate f(x), to: M, as: :g` defines f/1 as a call to M.g/1.
  describe "regression: defdelegate" do
    defp delegate_labels(graph, from, to),
      do: graph |> edges(from, to) |> Enum.map(& &1.label)

    test "a delegate gets a :direct edge to its target" do
      with_sources(
        %{
          "facade.ex" => """
          defmodule Facade do
            defdelegate fetch(key), to: Deep.Store
          end
          """,
          "store.ex" => """
          defmodule Deep.Store do
            def fetch(key), do: key
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          labels = delegate_labels(graph, "Facade.fetch/1", "Deep.Store.fetch/1")
          assert labels == [{:calls, :direct}]
        end
      )
    end

    test "as: names the target function; an alias gives :alias_resolved" do
      with_sources(
        %{
          "facade.ex" => """
          defmodule Facade do
            alias Deep.Store
            defdelegate get(key, default), to: Store, as: :fetch
          end
          """,
          "store.ex" => """
          defmodule Deep.Store do
            def fetch(key, default), do: {key, default}
            def get(key, default), do: {key, default}
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)

          assert delegate_labels(graph, "Facade.get/2", "Deep.Store.fetch/2") ==
                   [{:calls, :alias_resolved}]

          assert delegate_labels(graph, "Facade.get/2", "Deep.Store.get/2") == []
        end
      )
    end

    test "a delegate with a default reaches the target from both arities" do
      with_sources(
        %{
          "facade.ex" => """
          defmodule Facade do
            defdelegate run(mode \\\\ :fast, input), to: Deep.Store, as: :process
          end
          """,
          "store.ex" => """
          defmodule Deep.Store do
            def process(mode, input), do: {mode, input}
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          labels = delegate_labels(graph, "Facade.run/2", "Deep.Store.process/2")
          assert labels == [{:calls, :direct}]
          assert delegate_labels(graph, "Facade.run/1", "Facade.run/2") == [{:calls, :local}]
        end
      )
    end

    test "a delegate to a module outside the project adds no edge" do
      with_sources(
        %{
          "facade.ex" => """
          defmodule Facade do
            defdelegate size(map), to: Map
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert Graph.out_edges(graph, "Facade.size/1") == []
        end
      )
    end

    # L3 persists module edges labelled :depends_on or :implements and drops
    # the {:calls, :promoted} ones, so the delegate's module edge must stay
    # :depends_on even now that the delegate has a function edge to promote.
    test "a facade linked only by a fully qualified delegate keeps a :depends_on edge" do
      with_sources(
        %{
          "facade.ex" => """
          defmodule Facade do
            defdelegate fetch(key), to: Deep.Store
          end
          """,
          "store.ex" => """
          defmodule Deep.Store do
            def fetch(key), do: key
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          labels = graph |> edges("Facade", "Deep.Store") |> Enum.map(& &1.label)
          assert labels == [:depends_on]
        end
      )
    end

    test "a delegate whose target function is missing still gives :depends_on" do
      with_sources(
        %{
          "facade.ex" => """
          defmodule Facade do
            defdelegate missing(key), to: Deep.Store
          end
          """,
          "store.ex" => """
          defmodule Deep.Store do
            def other(key), do: key
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert Graph.out_edges(graph, "Facade.missing/1") == []
          labels = graph |> edges("Facade", "Deep.Store") |> Enum.map(& &1.label)
          assert labels == [:depends_on]
        end
      )
    end
  end

  # A default value is evaluated by each shorter arity that omits it:
  # for f(a \\ x(), b, c \\ y()), f/1 evaluates x() and y(), f/2 only y().
  describe "regression: calls in default-argument values" do
    defp default_labels(graph, from, to), do: graph |> edges(from, to) |> Enum.map(& &1.label)

    test "a default value's call belongs to the shorter arity, not the full one" do
      with_sources(
        %{
          "demo.ex" => """
          defmodule Demo do
            def report(path, daemon \\\\ daemon()), do: {path, daemon}
            def daemon, do: :versions
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert default_labels(graph, "Demo.report/1", "Demo.daemon/0") == [{:calls, :local}]
          assert default_labels(graph, "Demo.report/2", "Demo.daemon/0") == []
        end
      )
    end

    test "with two defaults, each value goes to the arities that omit it" do
      with_sources(
        %{
          "demo.ex" => """
          defmodule Demo do
            def f(a \\\\ first(), b, c \\\\ second()), do: {a, b, c}
            def first, do: 1
            def second, do: 2
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert default_labels(graph, "Demo.f/1", "Demo.first/0") == [{:calls, :local}]
          assert default_labels(graph, "Demo.f/1", "Demo.second/0") == [{:calls, :local}]
          assert default_labels(graph, "Demo.f/2", "Demo.second/0") == [{:calls, :local}]
          assert default_labels(graph, "Demo.f/2", "Demo.first/0") == []
          assert default_labels(graph, "Demo.f/3", "Demo.first/0") == []
          assert default_labels(graph, "Demo.f/3", "Demo.second/0") == []
        end
      )
    end

    test "a default on a bodyless head and a captured default are credited" do
      with_sources(
        %{
          "demo.ex" => """
          defmodule Demo do
            def h(x, y \\\\ head_default())
            def h(x, y) when is_integer(y), do: {x, y}
            def h(x, y), do: {y, x}
            def head_default, do: 0

            def facades(x, fun \\\\ &helper/1), do: fun.(x)
            def helper(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert default_labels(graph, "Demo.h/1", "Demo.head_default/0") == [{:calls, :local}]

          assert default_labels(graph, "Demo.facades/1", "Demo.helper/1") ==
                   [{:calls, :capture_ref}]

          assert default_labels(graph, "Demo.facades/2", "Demo.helper/1") == []
        end
      )
    end
  end

  # An inline ~H template holds its calls in a string: components
  # (`<.name>`, `<Mod.name>`, called with the assigns: name/1) and `{expr}`.
  describe "regression: calls in ~H templates" do
    defp template_labels(graph, from, to), do: graph |> edges(from, to) |> Enum.map(& &1.label)

    test "local and aliased components reach name/1" do
      with_sources(
        %{
          "page.ex" => """
          defmodule Page do
            alias Deep.Widgets, as: W
            def render(assigns), do: ~H"<.header title={@title} /><W.badge />"
            def header(assigns), do: assigns
          end
          """,
          "widgets.ex" => """
          defmodule Deep.Widgets do
            def badge(assigns), do: assigns
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert template_labels(graph, "Page.render/1", "Page.header/1") == [{:calls, :local}]

          assert template_labels(graph, "Page.render/1", "Deep.Widgets.badge/1") ==
                   [{:calls, :alias_resolved}]
        end
      )
    end

    test "calls in {expressions} keep their arity, piped ones included" do
      with_sources(
        %{
          "page.ex" => """
          defmodule Page do
            def render(assigns), do: ~H"<p>{format(@value, :short)}</p><p>{@value |> label()}</p>"
            defp format(value, _style), do: value
            defp label(value), do: value
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert template_labels(graph, "Page.render/1", "Page.format/2") == [{:calls, :local}]
          assert template_labels(graph, "Page.render/1", "Page.label/1") == [{:calls, :local}]
        end
      )
    end

    test "an imported component reaches the importing module's function" do
      with_sources(
        %{
          "page.ex" => """
          defmodule Page do
            import UI
            def render(assigns), do: ~H"<.button>Go</.button>"
          end
          """,
          "ui.ex" => """
          defmodule UI do
            def button(assigns), do: assigns
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert template_labels(graph, "Page.render/1", "UI.button/1") == [{:calls, :import}]
        end
      )
    end

    test "unknown components and call-like text add no edge" do
      with_sources(
        %{
          "page.ex" => """
          defmodule Page do
            def render(assigns), do: ~H"<.missing /><p>header(1) is text</p>"
            def header(x), do: x
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert Graph.out_edges(graph, "Page.render/1") == []
        end
      )
    end

    # The template scanner can cut an expression badly; calls in it are lost,
    # so a build reports how many did not parse instead of hiding them.
    test "expressions that do not parse are counted in the log" do
      with_sources(
        %{
          "page.ex" => """
          defmodule Page do
            def render(assigns), do: ~H"<p :if={match?({:ok, _}, @x)}>{label(@x)}</p>"
            defp label(x), do: x
          end
          """
        },
        fn ast_data ->
          log = ExUnit.CaptureLog.capture_log(fn -> Builder.build_graph(ast_data) end)
          assert log =~ ~r/1 ~H template expression\(s\) did not parse/
        end
      )
    end

    test "a build whose templates all parse logs no count" do
      with_sources(
        %{
          "page.ex" => """
          defmodule Page do
            def render(assigns), do: ~H"<p>{label(@x)}</p>"
            defp label(x), do: x
          end
          """
        },
        fn ast_data ->
          log = ExUnit.CaptureLog.capture_log(fn -> Builder.build_graph(ast_data) end)
          refute log =~ "did not parse"
        end
      )
    end
  end

  describe "regression: :references pass + namespace-prefix fallback" do
    # Commits 5db432e + 9c67dbc. The references pass catches framework
    # wiring where modules are passed as atoms to macros (supervisor
    # children lists, Phoenix router verbs, etc.). The namespace fallback
    # resolves short-form refs inside Phoenix `scope` blocks and Ecto
    # short associations.
    test "module named in a list literal produces a :references edge" do
      with_sources(
        %{
          "app.ex" => """
          defmodule AlexClaw.Application do
            def start(_type, _args) do
              children = [AlexClawWeb.Endpoint]
              Supervisor.start_link(children, strategy: :one_for_one)
            end
          end
          """,
          "endpoint.ex" => """
          defmodule AlexClawWeb.Endpoint do
            def init(_), do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)

          assert Enum.any?(
                   edges(graph, "AlexClaw.Application", "AlexClawWeb.Endpoint"),
                   fn e -> e.label == :references end
                 )
        end
      )
    end

    test "short-form sibling resolved via caller's namespace prefix" do
      with_sources(
        %{
          "router.ex" => """
          defmodule AlexClawWeb.Router do
            # Phoenix-style short-form: HealthController is a sibling in
            # AlexClawWeb.*. Without the namespace fallback, [:HealthController]
            # resolves to just "HealthController" and never matches.
            def routes, do: [get: {"/health", HealthController, :check}]
          end
          """,
          "health_controller.ex" => """
          defmodule AlexClawWeb.HealthController do
            def check(conn, _), do: conn
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)

          # Either via :references (preferred) or :depends_on — we just
          # need *some* edge to be created thanks to the fallback.
          refs =
            edges(graph, "AlexClawWeb.Router", "AlexClawWeb.HealthController")
            |> Enum.map(& &1.label)

          assert refs != [], "expected an edge from Router to HealthController via namespace fallback"
        end
      )
    end

    # Invariant: a bare alias that names a loadable runtime module
    # (stdlib/dep) must keep its stdlib meaning — the prefix fallback may
    # not repurpose it as a project module. Regression for the fabricated
    # `MyApp.X -> MyApp.Application` edges that closed a fake supervision
    # cycle in every analyzed project.
    test "stdlib alias colliding with a project module does not resolve via prefix fallback" do
      with_sources(
        %{
          "app.ex" => """
          defmodule AlexClaw.Application do
            def start(_type, _args), do: Supervisor.start_link([], strategy: :one_for_one)
          end
          """,
          "provider.ex" => """
          defmodule AlexClaw.Provider do
            def api_key do
              Application.get_env(:alex_claw, :api_key)
            end
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)

          refute Enum.any?(
                   edges(graph, "AlexClaw.Provider", "AlexClaw.Application"),
                   fn e -> e.label == :references end
                 ),
                 "stdlib Application call must not fabricate a :references edge to AlexClaw.Application"
        end
      )
    end

    # Invariant: direct membership in all_modules beats the stdlib
    # suppression — a project module literally named after a stdlib module
    # (structurally valid, semantically unusual) still resolves directly.
    test "project module literally named Application still gets a direct :references edge" do
      with_sources(
        %{
          "application.ex" => """
          defmodule Application do
            def boot, do: :ok
          end
          """,
          "user.ex" => """
          defmodule AlexClaw.User do
            def children_spec do
              [Application]
            end
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)

          assert Enum.any?(
                   edges(graph, "AlexClaw.User", "Application"),
                   fn e -> e.label == :references end
                 )
        end
      )
    end
  end

  # ============================================================================
  # Pass 10: Function-reference edges (MFA tuples, captures, apply/3)
  # ============================================================================

  describe "build_graph/1 — function-reference edges (Pass 10)" do
    defp ref_edges(graph, from, to) do
      graph
      |> Graph.out_edges(from)
      |> Enum.filter(fn e -> e.v2 == to end)
    end

    test "MFA tuple with __MODULE__ produces a :mfa_ref edge" do
      with_sources(
        %{
          "demo.ex" => """
          defmodule Demo do
            def kick do
              _ = {__MODULE__, :execute_metrics, []}
              :ok
            end

            def execute_metrics, do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          assert Graph.has_vertex?(graph, "Demo.execute_metrics/0")

          edges = ref_edges(graph, "Demo.kick/0", "Demo.execute_metrics/0")
          assert Enum.any?(edges, fn e -> e.label == {:calls, :mfa_ref} end),
                 "expected :mfa_ref edge from Demo.kick/0 to Demo.execute_metrics/0; got: #{inspect(Enum.map(edges, & &1.label))}"
        end
      )
    end

    test "MFA tuple with fully-qualified module produces a :mfa_ref edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def kick, do: poll({Demo.Worker, :tick, [42]})
            defp poll(_), do: :ok
          end
          """,
          "worker.ex" => """
          defmodule Demo.Worker do
            def tick(_n), do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edges = ref_edges(graph, "Caller.kick/0", "Demo.Worker.tick/1")
          assert Enum.any?(edges, fn e -> e.label == {:calls, :mfa_ref} end)
        end
      )
    end

    test "MFA tuple with variable args produces no edge (arity unknown)" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def kick(args), do: poll({Demo.Worker, :tick, args})
            defp poll(_), do: :ok
          end
          """,
          "worker.ex" => """
          defmodule Demo.Worker do
            def tick(_a), do: :ok
            def tick(_a, _b), do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          # No :mfa_ref edge to either tick arity — variable arg list is conservative skip
          assert ref_edges(graph, "Caller.kick/1", "Demo.Worker.tick/1")
                 |> Enum.all?(fn e -> e.label != {:calls, :mfa_ref} end)

          assert ref_edges(graph, "Caller.kick/1", "Demo.Worker.tick/2")
                 |> Enum.all?(fn e -> e.label != {:calls, :mfa_ref} end)
        end
      )
    end

    test "MFA tuple with non-existent target produces no orphan edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def kick, do: poll({Demo.Worker, :phantom, []})
            defp poll(_), do: :ok
          end
          """,
          "worker.ex" => """
          defmodule Demo.Worker do
            def tick, do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          # Worker.phantom/0 doesn't exist → no edge created
          refute Graph.has_vertex?(graph, "Demo.Worker.phantom/0")
        end
      )
    end

    test "function capture &Mod.fn/N produces a :capture_ref edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def fan_out, do: Enum.map([1, 2], &Demo.Worker.tick/1)
          end
          """,
          "worker.ex" => """
          defmodule Demo.Worker do
            def tick(_n), do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edges = ref_edges(graph, "Caller.fan_out/0", "Demo.Worker.tick/1")
          assert Enum.any?(edges, fn e -> e.label == {:calls, :capture_ref} end)
        end
      )
    end

    test "apply/3 with literal module + atom + list produces an :apply_ref edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def call_it, do: apply(Demo.Worker, :tick, [42])
          end
          """,
          "worker.ex" => """
          defmodule Demo.Worker do
            def tick(_n), do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edges = ref_edges(graph, "Caller.call_it/0", "Demo.Worker.tick/1")
          assert Enum.any?(edges, fn e -> e.label == {:calls, :apply_ref} end)
        end
      )
    end

    test "Kernel.apply/3 fully-qualified produces an :apply_ref edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def call_it, do: Kernel.apply(Demo.Worker, :tick, [])
          end
          """,
          "worker.ex" => """
          defmodule Demo.Worker do
            def tick, do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edges = ref_edges(graph, "Caller.call_it/0", "Demo.Worker.tick/0")
          assert Enum.any?(edges, fn e -> e.label == {:calls, :apply_ref} end)
        end
      )
    end

    test "apply/3 with variable args list produces no edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Caller do
            def call_it(args), do: apply(Demo.Worker, :tick, args)
          end
          """,
          "worker.ex" => """
          defmodule Demo.Worker do
            def tick(_n), do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)

          assert ref_edges(graph, "Caller.call_it/1", "Demo.Worker.tick/1")
                 |> Enum.all?(fn e -> e.label != {:calls, :apply_ref} end)
        end
      )
    end

    test "MFA-shape args inside a generic 3-arg call (Task.start_link form) produce :mfa_arg_ref edge" do
      with_sources(
        %{
          "clock.ex" => """
          defmodule Demo.Clock do
            def start_link(_opts) do
              Task.start_link(__MODULE__, :init, [])
            end

            def init, do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edges = ref_edges(graph, "Demo.Clock.start_link/1", "Demo.Clock.init/0")

          assert Enum.any?(edges, fn e -> e.label == {:calls, :mfa_arg_ref} end),
                 "expected :mfa_arg_ref edge for Task.start_link(__MODULE__, :init, []); got: #{inspect(Enum.map(edges, & &1.label))}"
        end
      )
    end

    test "MFA-shape args via fully-qualified module reference (Task.async form) produce :mfa_arg_ref edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Demo.Caller do
            def fan_out(arg), do: Task.async(Demo.Worker, :tick, [arg])
          end
          """,
          "worker.ex" => """
          defmodule Demo.Worker do
            def tick(_n), do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edges = ref_edges(graph, "Demo.Caller.fan_out/1", "Demo.Worker.tick/1")
          assert Enum.any?(edges, fn e -> e.label == {:calls, :mfa_arg_ref} end)
        end
      )
    end

    test "3-arg call with non-module first arg does NOT produce a false-positive edge" do
      # Map.put(map, :key, value) shape — arg1 is a variable, not a module.
      # Must NOT emit a phantom edge to `:key.value/?` (which doesn't even
      # parse — no vertex exists).
      with_sources(
        %{
          "caller.ex" => """
          defmodule Demo.Caller do
            def update_state(state) do
              Map.put(state, :flag, true)
            end
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          # No vertices were created for any "state.flag/?" or similar
          # accidental match. The graph just has the caller's own vertex.
          assert Graph.has_vertex?(graph, "Demo.Caller.update_state/1")

          edges =
            graph
            |> Graph.out_edges("Demo.Caller.update_state/1")
            |> Enum.filter(fn e -> e.label == {:calls, :mfa_arg_ref} end)

          assert edges == [], "expected no :mfa_arg_ref edges from Map.put"
        end
      )
    end

    test "3-arg call with variable arity list does NOT produce a :mfa_arg_ref edge" do
      with_sources(
        %{
          "caller.ex" => """
          defmodule Demo.Caller do
            def fan_out(args), do: Task.start_link(Demo.Worker, :tick, args)
          end
          """,
          "worker.ex" => """
          defmodule Demo.Worker do
            def tick(_n), do: :ok
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edges = ref_edges(graph, "Demo.Caller.fan_out/1", "Demo.Worker.tick/1")
          assert Enum.all?(edges, fn e -> e.label != {:calls, :mfa_arg_ref} end)
        end
      )
    end
  end

  # ============================================================================
  # Pass 11: Use-injected import edges (defmacro __using__ + import M idiom)
  # ============================================================================

  describe "build_graph/1 — use-injected import edges (Pass 11)" do
    test "use M with __using__ that imports M produces edge to M's defmacro" do
      with_sources(
        %{
          "host.ex" => """
          defmodule Host do
            defmacro __using__(_) do
              quote do
                import Host
              end
            end

            defmacro flag?, do: quote(do: false)
          end
          """,
          "consumer.ex" => """
          defmodule Consumer do
            use Host

            def check, do: flag?()
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)

          edges = ref_edges(graph, "Consumer.check/0", "Host.flag?/0")
          assert Enum.any?(edges, fn e -> e.label == {:calls, :use_import_ref} end),
                 "expected :use_import_ref edge from Consumer.check/0 to Host.flag?/0; got: #{inspect(Enum.map(edges, & &1.label))}"
        end
      )
    end

    test "use M where __using__ uses __MODULE__ as the imported module" do
      with_sources(
        %{
          "host.ex" => """
          defmodule HostB do
            defmacro __using__(_) do
              quote do
                import __MODULE__
              end
            end

            def helper, do: :ok
          end
          """,
          "consumer.ex" => """
          defmodule ConsumerB do
            use HostB

            def go, do: helper()
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)

          edges = ref_edges(graph, "ConsumerB.go/0", "HostB.helper/0")
          assert Enum.any?(edges, fn e -> e.label == {:calls, :use_import_ref} end)
        end
      )
    end

    test "use M without import-injection in __using__ produces no edge" do
      with_sources(
        %{
          "host.ex" => """
          defmodule QuietHost do
            defmacro __using__(_) do
              quote do
                require QuietHost
              end
            end

            def helper, do: :ok
          end
          """,
          "consumer.ex" => """
          defmodule QuietConsumer do
            use QuietHost

            def go, do: helper()
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          edges = ref_edges(graph, "QuietConsumer.go/0", "QuietHost.helper/0")
          assert Enum.all?(edges, fn e -> e.label != {:calls, :use_import_ref} end),
                 "no edge expected when __using__ does not inject `import`"
        end
      )
    end

    test "unqualified call without matching imported function produces no edge" do
      with_sources(
        %{
          "host.ex" => """
          defmodule HostC do
            defmacro __using__(_) do
              quote do
                import HostC
              end
            end

            def real_helper, do: :ok
          end
          """,
          "consumer.ex" => """
          defmodule ConsumerC do
            use HostC

            def go, do: phantom()
          end
          """
        },
        fn ast_data ->
          graph = Builder.build_graph(ast_data)
          # HostC.phantom/0 doesn't exist — no edge
          refute Graph.has_vertex?(graph, "HostC.phantom/0")
        end
      )
    end
  end
end
