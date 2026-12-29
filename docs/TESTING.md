# Testing Guide — Giulia

## Quick Reference

### Recommended: Isolated test environment (`docker-compose.test.yml`)

Uses a dedicated compose file with its own network, its own ArcadeDB instance,
its own `giulia_test_*` / `arcadedb_test_*` volumes and `MIX_ENV=test` baked
in. It publishes no host ports, so the running worker and monitor can stay up.

```bash
# Run ALL tests (starts ArcadeDB, runs tests, exits)
docker compose -f docker-compose.test.yml run --rm giulia-test

# Run a single test file
docker compose -f docker-compose.test.yml run --rm giulia-test test/giulia/context/indexer_test.exs

# Run a specific test by line number
docker compose -f docker-compose.test.yml run --rm giulia-test test/giulia/context/indexer_test.exs:42

# Arguments are passed to `mix test`: trace (verbose), previously failed tests
docker compose -f docker-compose.test.yml run --rm giulia-test --trace
docker compose -f docker-compose.test.yml run --rm giulia-test --failed

# Clean up test containers and volumes when done
docker compose -f docker-compose.test.yml down -v
```

### Alternative: exec into the running worker (quick but less isolated)

Runs tests inside the running worker. Faster (no startup), but the worker's
CubDB state and ETS tables can cause flaky failures, and the test run competes
with the daemon for CPU.

**The worker must be running** (`docker compose up -d`). Replace
`/projects/Giulia` with the container path of your checkout: the folder mounted
at `/projects` comes from `GIULIA_PROJECTS_PATH` in `docker-compose.yml`.

```bash
# Run ALL tests
docker compose exec giulia-worker bash -c "cd /projects/Giulia && MIX_ENV=test mix test"

# Run a single test file
docker compose exec giulia-worker bash -c "cd /projects/Giulia && MIX_ENV=test mix test test/giulia/context/indexer_test.exs"
```

## Formatting

Do not run `mix format` in write mode on the whole project inside a container:
it rewrites every file it considers unformatted, and mixed line endings in a
working copy show up as unrelated changes. `.gitattributes` stores `.ex` and
`.exs` files with LF endings.

Check specific files instead, in the test container (the host may not be able
to compile the dependencies, see below):

```bash
docker compose -f docker-compose.test.yml run --rm --entrypoint sh giulia-test \
  -c "cd /projects/Giulia && mix format --check-formatted lib/giulia/context/indexer.ex"
```

On Git Bash for Windows, prefix the command with `MSYS_NO_PATHCONV=1` so the
container path is not rewritten.

## Verifying changes don't break tests

1. **During a change**: only the test files that the change affects.
2. **Comparisons with other tools** (`:xref`, `mix hex.audit`) come before the full
   suite, because their results can still change the code.
3. **Full suite once**, last, just before the push. It ends with 0 failures.
4. **A small fix after a clean full run** needs only its affected tests, unless it
   changes shared code: the compile tracer, the graph builder, the stores or the
   supervision tree. Then the full suite runs again.

A failing test counts as older than the change only if it also fails without the
change. That takes a run of that one test on the previous commit, not of the full
suite.

## Why Tests Only Work in Docker

1. **EXLA** (ML backend for Nx) doesn't compile on Windows — no precompiled binaries for `x86_64-windows`
2. The Docker image has a working Linux EXLA build with CPU target
3. Tests **must** run from the live-mounted volume, NOT from `/app` (baked-in image copy)

## Critical Rules

### Always use the mounted source path, never `/app`

The Dockerfile copies source into `/app` at build time. That's a **frozen snapshot**.
Live edits are mounted under `/projects/` (the folder comes from
`GIULIA_PROJECTS_PATH` in `docker-compose.yml`). For the exec approach, always
`cd` to the mounted path before running tests.

```bash
# WRONG — runs stale code from image build time
docker compose exec giulia-worker bash -c "MIX_ENV=test mix test"

# CORRECT — runs live code from the host mount
docker compose exec giulia-worker bash -c "cd /projects/Giulia && MIX_ENV=test mix test"
```

The isolated test environment (`docker-compose.test.yml`) handles this automatically
via `scripts/test-entrypoint.sh` (`cd /projects/Giulia && mix deps.get && exec mix test "$@"`).

### Always set `MIX_ENV=test` (exec approach only)

Without it, the app tries to start Bandit on port 4000, which conflicts with the running daemon.
`application.ex` leaves the HTTP endpoint out of the supervision tree when `MIX_ENV=test`:

```elixir
children =
  if Mix.env() == :test do
    all_children
  else
    all_children ++ [{Bandit, plug: Giulia.Daemon.Endpoint, port: port}]
  end
```

The isolated test environment sets `MIX_ENV=test` automatically.

## Test File Conventions

- Test files live under `test/giulia/` mirroring the `lib/giulia/` structure
- File naming: `lib/giulia/foo/bar.ex` → `test/giulia/foo/bar_test.exs`
- Adversarial tests: `test/giulia/foo/bar_adversarial_test.exs`
- Integration tests: `test/integration/` (full HTTP stack via Plug.Test)
- StreamData properties: `*_property_test.exs`; golden fixtures for extraction
  output: `test/fixtures/extraction/*.expected.exs`
- All tests use `use ExUnit.Case, async: true` unless they need shared state (GenServers, ETS)
- Use `Code.ensure_loaded!(Module)` before `function_exported?/3` checks — aliases don't trigger module loading

## Counting Tests

The last line of a full run gives the current totals, for example:

```
18 properties, 2601 tests, 0 failures (8 excluded)
```

Test files: `find test -name "*_test.exs" | wc -l`. A full run is expected to
end with 0 failures; any failure is a regression until the same test is seen to
fail on the previous commit.

## Call Graph Against the Compiled Code

`test/giulia/knowledge/call_graph_compiler_test.exs` compares the graph
builder's function-level call edges with the calls `:xref` reads from `.beam`
files (`E`, local and external calls). Corpus B compiles the fixtures in
`test/fixtures/call_graph/`, where every construct calls its own callee;
corpus A uses `lib/` and the test build's `ebin`. The test's header lists the
rules applied to both sides (self-edges, macros, functions generated by a
library's macros, Phoenix component names, `Plug.Router` route bodies, plugs,
functions injected by `use`, dynamic calls).

The test runs with the default suite. A difference that no rule covers fails
it, and so does a listed exception that no longer occurs. Exceptions are exact
pairs with a reason, in the test file; those marked "known gap" are calls the
graph does not have yet. To run it alone:

```bash
docker compose -f docker-compose.test.yml run --rm giulia-test \
  test/giulia/knowledge/call_graph_compiler_test.exs
```

## Integration Test Procedure

`test/integration/api_adversarial_test.exs` uses `Plug.Test` to simulate HTTP
requests without a TCP connection. It exercises the full stack:

```
HTTP Request → Plug.Router → GenServer → ETS → Business Logic → JSON Response
```

### How it works

The tests run against a dedicated three-file fixture project created in the
temp folder, not against a real checkout: several tests start rescans, and a
small project rescans in milliseconds. Each test's `setup` scans the fixture if
needed and waits until it is ready (status `idle`, graph built).

```elixir
import Plug.Test
alias Giulia.Daemon.Endpoint

@opts Endpoint.init([])
@project_path Path.join(System.tmp_dir!(), "giulia_api_adversarial_fixture")

# Simulate GET with query params
defp get(path, query_params \\ %{}) do
  query = URI.encode_query(query_params)
  full_path = if query == "", do: path, else: "#{path}?#{query}"
  :get |> conn(full_path) |> Endpoint.call(@opts)
end

# Simulate POST with JSON body
defp post(path, body) do
  :post
  |> conn(path, Jason.encode!(body))
  |> put_req_header("content-type", "application/json")
  |> Endpoint.call(@opts)
end
```

### What it covers

End-to-end paths through the index, knowledge, monitor and persistence
pipelines, and error propagation from bad HTTP input.

## Writing New Tests

### Template for pure function modules

```elixir
defmodule Giulia.Foo.BarTest do
  use ExUnit.Case, async: true

  alias Giulia.Foo.Bar

  describe "function_name/arity" do
    test "handles normal input" do
      assert Bar.function_name(input) == expected
    end

    test "handles edge case" do
      assert Bar.function_name(nil) == {:error, :invalid}
    end
  end
end
```

### Template for GenServer modules

```elixir
defmodule Giulia.Foo.ServerTest do
  use ExUnit.Case, async: false  # shared state

  setup do
    # Supervised by the test: stopped before on_exit runs, alive or not
    pid = start_supervised!({Giulia.Foo.Server, name: nil})
    %{pid: pid}
  end

  test "does something", %{pid: pid} do
    assert GenServer.call(pid, :something) == :ok
  end
end
```

### Template for adversarial tests

```elixir
defmodule Giulia.Foo.BarAdversarialTest do
  @moduledoc """
  Adversarial tests for Foo.Bar.

  Targets: nil inputs, huge inputs, malformed data, type confusion,
  concurrent access, boundary values.
  """
  use ExUnit.Case, async: true  # or false if shared state

  alias Giulia.Foo.Bar

  describe "function_name with malformed input" do
    test "nil input" do
      # Should not crash
      result = Bar.function_name(nil)
      assert match?({:error, _}, result) or result == :default
    end

    test "extremely large input" do
      big = String.duplicate("x", 100_000)
      result = Bar.function_name(big)
      assert is_binary(result) or match?({:error, _}, result)
    end
  end
end
```
