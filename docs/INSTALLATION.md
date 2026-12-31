# Installation Guide

## Prerequisites

- **Docker Desktop** with Compose v2 plugin (`docker compose`, NOT `docker-compose` v1 standalone). The v1 binary fails on Windows with "driver not connecting" errors.
- **Git**
- **8 GB+ RAM** recommended. The worker container is limited to 4 GB, the monitor to 2 GB.

## Clone and Build

```bash
git clone https://github.com/thatsme/giulia.git
cd giulia

# Build the Docker image
docker compose build

# Full rebuild (no cache) -- use when dependencies change or builds are broken
docker compose build --no-cache
```

## ArcadeDB Setup

ArcadeDB runs as an **external standalone container**, not managed by Giulia's compose file. Start it separately:

```bash
docker run -d --name arcadedb --restart unless-stopped \
  -p 2480:2480 -p 2424:2424 \
  -e JAVA_OPTS="-Darcadedb.server.rootPassword=playwithdata" \
  -v arcadedb_databases:/home/arcadedb/databases \
  arcadedata/arcadedb:26.12.1
```

The worker container connects to ArcadeDB via `ARCADEDB_URL=http://host.docker.internal:2480` (the default). This uses Docker Desktop's host gateway to reach the ArcadeDB container from inside the Giulia network.

The defaults match the command above. For an ArcadeDB on another host or with another root password, set `ARCADEDB_URL` and `ARCADEDB_PASSWORD` in `.env`. With a wrong address or password the worker still runs, but saves nothing to ArcadeDB; `GET /api/knowledge/verify_l3` shows whether the data arrived.

Verify ArcadeDB is running:

```bash
curl http://localhost:2480/api/v1/server
```

## Start the Daemon

```bash
# Start both worker (port 4000) and monitor (port 4001)
docker compose up -d

# Start the worker only (no monitor)
docker compose up -d giulia-worker

# Check logs
docker compose logs -f

# Stop all containers
docker compose down
```

## Verify

```bash
# Health check
curl http://localhost:4000/health

# Worker logs
docker compose logs -f giulia-worker

# Monitor logs (if running)
docker compose logs -f giulia-monitor
```

## Environment Variables

`docker-compose.yml` defines these in its `x-common-env` anchor (both containers) or per service. Variables marked *host* are read by Docker Compose itself, from the shell or an `.env` file.

| Variable | Default | Description |
|---|---|---|
| `GIULIA_PROJECTS_PATH` | `..` | *Host.* Host folder mounted at `/projects` in both containers: the parent folder of the projects to analyse |
| `GIULIA_WORKSPACE_PATH` | `./workspace` | *Host.* Host folder mounted at `/workspace` |
| `GIULIA_HOST_PROJECTS_PATH` | (empty) | The same folder as `GIULIA_PROJECTS_PATH`, written as clients send it (for example `C:/code` on Windows, `/home/me/code` on Linux), so host paths in requests are translated to `/projects`. Needed only when clients send host paths; container paths (`/projects/<name>`) always work |
| `GIULIA_PATH_MAPPING` | (empty) | Additional host→container prefixes beyond `/projects`, written `host=container` and separated by `;`. Example: `/opt/vendor=/vendor;/srv/code=/projects`. The longest matching prefix wins |
| `GIULIA_HOST_HOME` | (empty) | Host home folder, used to report the host path of `REPORT_RULES.md` |
| `GIULIA_COOKIE` | `giulia_dev` | Erlang distribution cookie for node authentication. **Change this before connecting to non-trivial nodes or exposing over a network.** |
| `GIULIA_MCP_KEY` | (empty) | Bearer token for `/mcp`. The MCP server starts only when it is set to a non-empty value, so MCP is off until a key is set (for example `openssl rand -hex 24`, in `.env` or the environment) |
| `GIULIA_ALLOWED_HOSTS` | (empty) | Host names, separated by commas, by which the monitor interface and the project endpoints may be opened, for example `giulia.internal`. `localhost` and IP addresses are always accepted, any other name is refused with 403 |
| `GIULIA_ROLE` | `worker` or `monitor` | Container role. Determines which OTP children start |
| `GIULIA_PORT` | `4000` (worker), `4001` (monitor) | HTTP API port |
| `GIULIA_CONNECT_NODE` | `worker@giulia-worker.local` | Target node for auto-connect (monitor only) |
| `GIULIA_WORKER_NODE_NAME` | `worker` | Name part of the worker's long node name (`<name>@giulia-worker.local`) |
| `GIULIA_MONITOR_NODE_NAME` | `monitor` | Name part of the monitor's long node name (`<name>@giulia-monitor.local`) |
| `GIULIA_IN_CONTAINER` | `true` | Signals that Giulia is running inside Docker |
| `GIULIA_LOG_LEVEL` | (Logger default) | Logger level |
| `ARCADEDB_URL` | `http://host.docker.internal:2480` (worker, set by the compose file) | ArcadeDB REST API endpoint. Only the worker uses ArcadeDB; the monitor does not connect to it |
| `ARCADEDB_PASSWORD` | `playwithdata` (worker, set by the compose file) | Password of the ArcadeDB root user |
| `MIX_ENV` | `dev` | Elixir environment of the daemon |
| `MIX_BUILD_PATH`, `MIX_DEPS_PATH` | `/tmp/giulia_build`, `/tmp/giulia_deps` | The daemon's own build and deps folders (volumes `giulia_build`, `giulia_deps`). Analysed projects are compiled in separate per-project folders |
| `XLA_TARGET` | `cpu` | EXLA compilation target |
| `GIULIA_HOME` | `/data` | Data folder; holds the list of managed projects |
| `GIULIA_MANAGED_PROJECTS` | `false` (worker, set by the compose file) | `true`: the worker clones and updates projects from GitHub itself. See [Managed projects](#managed-projects) |

## Managed projects

The recommended way to give Giulia its projects: it clones them from GitHub itself,
updates them every 5 minutes and scans them. The answers describe the newest pushed
commit; the [README](../README.md#how-projects-reach-giulia) compares this with
mounted local folders. The feature is off by default, because `/projects` may be a
developer's own source tree. Give the clones an empty folder of their own
(`GIULIA_PROJECTS_PATH`).

1. Limit access to ports 4000 and 4001 to trusted machines. The API has no login,
   and analysing a project compiles it, which runs its code in the worker container.
   Only trusted repositories may be added.
2. Remove any timer or script that updates the same folders.
3. Set `GIULIA_MANAGED_PROJECTS=true` in `.env` and recreate the worker with
   `docker compose up -d giulia-worker`.
   A server or proxy opened by a host name also needs that name in
   `GIULIA_ALLOWED_HOSTS`.
4. Add projects on the monitor's *Projects* page (`/ui/projects`) or with
   `PUT /api/projects/sources/:name` ([API.md](API.md#project-sources)).

### Private repositories

A private repository is read with an access token, stored on the *Projects* page or
with `PUT /api/projects/credentials/:name` ([API.md](API.md#access-tokens)) and then
chosen for the project.

- **Token.** A fine-grained GitHub token limited to the needed repositories, with the
  single permission *Contents: Read-only*. Such a token covers the repositories of one
  owner; projects of two owners need two tokens.
- **Entering it.** Ports 4000 and 4001 speak plain HTTP, so a token entered over the
  network can be read on the way. An SSH tunnel avoids that:
  `ssh -L 4001:localhost:4001 <server>`, then `http://localhost:4001/ui/projects`.
- **Storage.** `git_credentials.json` in the `giulia_data` volume, readable by the
  daemon's user only. The volume is mounted in both containers, and the code of an
  analysed project runs as that user: any added project could read the stored tokens.
- **Expiry.** An expired or revoked token shows as *access refused* on its projects.
  Storing a new one under the same name tries them again at once.
- **Private dependencies.** The token is used for the project's repository only. A
  project whose own Git dependencies are private cannot be compiled, so the answers
  that need compiled modules are missing for it.

### Freeing disk space

*Pause* on the *Projects* page deletes a project's clone, index, compiled files and
dependencies and keeps it in the list; *Resume* clones and scans it again.

### Saving the list of projects

The list of projects and the tokens are in the `giulia_data` volume only: they are lost
with it. *Save projects* on the *Projects* page (or `GET /api/projects/sources/save`)
writes the list to a file, and *Load projects from a file* adds its projects again
([API.md](API.md#get-apiprojectssourcessave)). The file holds the names of the tokens,
not the tokens: store each one again under its name, and the projects waiting for it
start. One token for all repositories of an owner means one to store.

Folders that already exist under `/projects`
are never changed and cannot be added.

## Node Configuration (Distributed Erlang)

The worker and monitor form a two-node Erlang cluster. Both nodes must share the same cookie.

### Ports

| Service | HTTP | EPMD (host) | Distribution Range |
|---|---|---|---|
| Worker | 4000 | 4369 | 19100-19105 |
| Monitor | 4001 | 4370 (mapped from 4369) | 19110-19115 |

The monitor maps EPMD to host port 4370 to avoid collision with the worker's 4369 mapping. Inside the Docker network, both containers use port 4369 in their own namespace -- no conflict.

### Node Names

- Worker: `worker@giulia-worker.local` (override with `GIULIA_WORKER_NODE_NAME`)
- Monitor: `monitor@giulia-monitor.local` (override with `GIULIA_MONITOR_NODE_NAME`)

## Connecting External BEAM Apps

You can connect Giulia to any running BEAM application for runtime introspection.

1. Start your app with distributed Erlang enabled and the same cookie:

```bash
iex --name myapp@192.168.1.50 --cookie giulia_dev -S mix
```

2. Mount your app's source code in Giulia's Docker volume (via the `GIULIA_PROJECTS_PATH` env var or docker-compose volumes).

3. Connect Giulia to your app:

```bash
curl -X POST http://localhost:4000/api/runtime/connect \
  -H "Content-Type: application/json" \
  -d '{"node":"myapp@192.168.1.50","cookie":"giulia_dev"}'
```

4. Query with fused static + runtime data:

```bash
# Hot spots: PID -> Module -> Property Graph fusion
curl "http://localhost:4000/api/runtime/hot_spots?path=/projects/MyApp&node=myapp@192.168.1.50"
```

The remote app must be reachable from inside the Docker container. For apps on the host machine, use `host.docker.internal` as the hostname.

## MCP Setup (AI Assistants)

Giulia exposes a native MCP (Model Context Protocol) server that allows AI assistants to call analysis tools directly.

### 1. Enable MCP

MCP is off until a key is set: the compose file passes `GIULIA_MCP_KEY` through from the environment and has no default. Generate a key and put it in `.env` next to `docker-compose.yml` (or in the environment):

```bash
echo "GIULIA_MCP_KEY=$(openssl rand -hex 24)" >> .env
```

Restart the containers after setting the key (`docker compose up -d`). The MCP server starts automatically when the key is present and not empty.

### 2. Configure the Client

Create `.mcp.json` in your project root (or in the Giulia project root for self-analysis):

```json
{
  "mcpServers": {
    "giulia": {
      "type": "http",
      "url": "http://localhost:4000/mcp",
      "headers": {
        "Authorization": "Bearer glx-your-secret-key-here"
      }
    }
  }
}
```

### 3. Connect

Connect from the MCP client (most clients connect on start or through an MCP command). Once connected, 76 analysis tools and 5 resource templates are available as native tool calls.

### 4. Verify

After connecting, the AI assistant can call `discovery_categories` (no parameters) to verify the connection is working. It should return 7 categories with tool counts.

See [API.md](API.md#mcp) for the full MCP reference, including tool naming conventions and parameter mapping.

---

## Running Without Docker (Development Only)

If you have Elixir installed locally (note: EXLA will not compile on Windows):

```bash
iex -S mix
```

This starts a standalone daemon (`GIULIA_ROLE` unset) on port 4000.

## Full Rebuild

When things go wrong (corrupted state, dependency issues, stale images):

```bash
# Stop everything
docker compose down

# Rebuild from scratch
docker compose build --no-cache

# Clear corrupted CubDB caches (run for each affected project)
# (cubdb_worker for the worker, cubdb_monitor for the monitor)
rm -rf /path/to/project/.giulia/cache/cubdb_worker/*

# Restart
docker compose up -d
```

## Test Environment

Tests run inside Docker using a dedicated compose file with its own ArcadeDB instance and fresh volumes:

```bash
# Run all tests
docker compose -f docker-compose.test.yml run --rm giulia-test

# Run a single test file
docker compose -f docker-compose.test.yml run --rm giulia-test test/giulia/context/scan_log_test.exs

# Clean up test containers and volumes
docker compose -f docker-compose.test.yml down -v
```

See [TESTING.md](TESTING.md) for the full testing guide.

## Troubleshooting

### Port already in use

If port 4000 is already bound:

```bash
# Find what is using the port
# Linux/macOS:
lsof -i :4000
# Windows:
netstat -ano | findstr :4000

# Stop the conflicting process, or change GIULIA_PORT in docker-compose.yml
```

### EXLA will not compile on Windows

EXLA requires a C compiler toolchain that is not available on Windows. Always compile inside Docker. Tests must also run inside Docker for this reason.

### CubDB corruption

CubDB files can become corrupted across container restarts. Symptoms include startup crashes or missing index data. To fix:

```bash
# Remove the corrupted cache for the affected project
rm -rf /path/to/project/.giulia/cache/cubdb_worker/*

# Restart -- Giulia will do a cold scan and rebuild the cache
docker compose restart giulia-worker
```

ArcadeDB (L3) keeps build history independently of CubDB, so that history survives a cleared cache.

### Monitor cannot connect to worker

The monitor waits for the worker health check to pass before starting. If it keeps restarting:

1. Check worker health: `curl http://localhost:4000/health`
2. Verify both containers share the same cookie (`GIULIA_COOKIE`).
3. Check that EPMD is reachable: `docker compose exec giulia-monitor epmd -names`
