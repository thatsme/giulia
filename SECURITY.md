# Security Policy

## Reporting a Vulnerability

Please do NOT open a public GitHub issue for security vulnerabilities.

Contact: development@securtel.net
Expected response: within 72 hours
Coordinated disclosure: 90 days before public disclosure requested

---

## Design Philosophy

Giulia is a **local development tool**. It runs on the developer's machine,
accessible only on localhost. There is no authentication layer by design —
the threat model assumes the operator controls the host.

This does NOT mean security is ignored. Giulia handles untrusted input
(file contents, HTTP query parameters and bodies, MCP tool arguments) and must defend
against injection, resource exhaustion, and path traversal.

---

## Path Sandbox

Text search (`GET /api/search` and its MCP tool) reads files only under the
project root (the directory containing `mix.exs` or `GIULIA.md`). Its file
reads go through `Giulia.Core.PathSandbox`:

```elixir
PathSandbox.validate(sandbox, path)
# Expands to absolute path, verifies containment
# Rejects: "../", symlink escape, null bytes
```

A search that would read `/etc/passwd` or `~/.ssh/config` is rejected by
the sandbox before any I/O occurs.

---

## Atom Safety

Erlang atoms are never garbage collected. Creating atoms from untrusted input
is a memory leak that eventually crashes the VM.

Giulia enforces:

- **HTTP query parameters** (`?node=`) are validated against `name@host` format
  before conversion via `safe_to_node_atom/1`
- **Function/module names** from tool calls use `String.to_existing_atom/1`
  (only atoms already known to the VM from compilation)
- **Integer parsing** uses `Integer.parse/1` (returns tagged tuple) instead of
  `String.to_integer/1` (raises on invalid input)

See `Giulia.Daemon.Helpers.safe_to_node_atom/1` for the implementation.

---

## Secrets Management

No hardcoded secrets, salts, or keys in source code.

All external credentials are resolved through environment variables:

| Secret | Variable | Required |
|--------|----------|----------|
| Erlang cookie | `GIULIA_COOKIE` | For distributed Erlang auth |
| ArcadeDB password | `ARCADEDB_PASSWORD` | Giulia's HTTP auth to ArcadeDB. Must match `rootPassword` in ArcadeDB's `JAVA_OPTS`. |
| GitHub tokens | none: stored through the projects page or the API in `git_credentials.json` (mode `0600`) | For private repositories only. The code of an analysed project runs as the same user and can read them. |
| MCP key | `GIULIA_MCP_KEY` | For MCP bearer token auth. If unset or empty, MCP is disabled. `docker-compose.yml` sets no default, so MCP is off until a key is set. |

The Erlang distribution cookie authenticates inter-node communication.
Both worker and monitor must share the same cookie. Default is `giulia_dev` —
change this in production or multi-user environments.

---

## No Outbound LLM Calls

Giulia calls no language model and sends no project code to any external
service. The only outbound connections are ArcadeDB (L3, configured by
`ARCADEDB_URL`), the embedding model download from Hugging Face at first
start, `mix deps.get` in the xref compile of an analysed project, and, with
`GIULIA_MANAGED_PROJECTS=true`, Git fetches of the listed repositories from
GitHub. There
is no background telemetry or analytics.

---

## HTTP API Security

The REST API (Bandit on port 4000) has no authentication. It is designed for
localhost access only.

### Requests from web pages

A page open in a browser that reaches Giulia can send requests to it. The monitor
interface, and the endpoints that manage projects and tokens
(`/api/projects/sources`, `/api/projects/credentials`), defend against this:

- a change is accepted only as JSON or without a body, and never with the `Origin`
  of another host;
- the `Host` must be `localhost`, an IP address or a name in `GIULIA_ALLOWED_HOSTS`.
  This stops DNS rebinding, where a page's own domain name is made to resolve to
  Giulia's address and `Origin` and `Host` agree. The attack needs a domain name, so
  IP addresses are accepted.

**Known limit:** the other endpoints check neither. A page using DNS rebinding can
read the analysis of indexed projects and send their other requests: start a scan of
a project already present, compact a cache, ingest tool findings, or connect the
runtime inspector to a node. These endpoints do not add a repository, change the
configuration files or return a token.

### Input

Defenses against malicious input:

- **JSON body parsing**: Plug.Parsers with its default body size limit (8 MB)
- **Query parameter validation**: type checking and default fallbacks
- **SQL injection (ArcadeDB)**: parameterized queries via Req, never string interpolation
  of user input into SQL (except `escape/1` for graph write helpers)
- **Path traversal**: `?path=` values are translated by `PathMapper`; index and
  knowledge endpoints serve data only for projects that have been scanned, and a
  scan requires a project marker file (`mix.exs`, `GIULIA.md`, ...). Text search
  (`GET /api/search`) goes through `PathSandbox`

---

## MCP Authentication

The MCP endpoint (`/mcp`) is the only authenticated endpoint. It requires a
Bearer token matching the `GIULIA_MCP_KEY` environment variable.

- **Token comparison**: uses `Plug.Crypto.secure_compare/2` (constant-time) to
  prevent timing attacks
- **Missing key**: if `GIULIA_MCP_KEY` is not set, the MCP server does not start
  and `/mcp` returns 401 with "MCP not configured"
- **Missing header**: requests without `Authorization: Bearer <token>` are rejected
  with 401 before reaching the MCP transport layer
- **Implementation**: `Giulia.Daemon.Plugs.McpAuth` — authentication runs before
  the Anubis StreamableHTTP transport processes any MCP frames

The MCP key is a shared secret between the Giulia daemon and the AI assistant
client. It is not designed for multi-tenant access control — it prevents
accidental exposure when the port is reachable beyond localhost.

---

## Distributed Erlang

The worker and monitor communicate via Erlang distribution (ports 4369, 19100-19105, 19110-19115).

Security considerations:

- **Cookie authentication**: both nodes must share `GIULIA_COOKIE`
- **Network scope**: distribution ports should NOT be exposed to untrusted networks
- **Remote node access**: `POST /api/runtime/connect` accepts a node name and
  optional cookie. The node name is validated against `name@host` format before
  atom conversion.

If you expose Giulia's ports beyond localhost (e.g., for remote development),
use a VPN or SSH tunnel. Never expose EPMD (4369) or distribution ports
(19100-19105, 19110-19115) to the public internet.

---

## Deployment Hardening

- Bind to localhost only — do not expose port 4000 to untrusted networks
- Change `GIULIA_COOKIE` from the default `giulia_dev`
- Change the ArcadeDB root password from the default `playwithdata` — set it in both places: ArcadeDB's `JAVA_OPTS` (`-Darcadedb.server.rootPassword=...`) and Giulia's `ARCADEDB_PASSWORD` env var
- Set `GIULIA_MCP_KEY` to a strong random value (e.g., `openssl rand -hex 24`) when MCP is wanted; leave it empty to keep MCP off
- Do not expose EPMD (4369) or distribution ports (19100-19105, 19110-19115) publicly
- ArcadeDB REST API (port 2480) has its own auth — do not expose without password

---

## Scope

Giulia is designed as a single-developer local tool. Multi-user access control,
rate limiting, and session management are not in scope. The security model
assumes a single trusted operator on a trusted machine.

---

*Giulia — Copyright 2026 Alessio Battistutta — Apache License 2.0*
