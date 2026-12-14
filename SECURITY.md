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
(file contents, LLM responses, HTTP query parameters) and must defend
against injection, resource exhaustion, and path traversal.

---

## Path Sandbox

Giulia can ONLY access files under the project root (the directory containing
`GIULIA.md`, the project constitution). All file operations go through
`Giulia.Core.PathSandbox`:

```elixir
PathSandbox.validate(sandbox, path)
# Expands to absolute path, verifies containment
# Rejects: "../", symlink escape, null bytes
```

The LLM cannot request files outside the sandbox. If a tool call tries to
read `/etc/passwd` or `~/.ssh/config`, the sandbox rejects it before any
I/O occurs.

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
| Anthropic API key | `ANTHROPIC_API_KEY` | For cloud provider |
| Groq API key | `GROQ_API_KEY` | For Groq provider |
| Gemini API key | `GEMINI_API_KEY` | For Gemini provider |
| Erlang cookie | `GIULIA_COOKIE` | For distributed Erlang auth |
| ArcadeDB password | `ARCADEDB_PASSWORD` | Giulia's HTTP auth to ArcadeDB. Must match `rootPassword` in ArcadeDB's `JAVA_OPTS`. |
| MCP key | `GIULIA_MCP_KEY` | For MCP bearer token auth. If unset or empty, MCP is disabled. `docker-compose.yml` sets a default value, so MCP is enabled out of the box — replace it (see Deployment Hardening). |

The Erlang distribution cookie authenticates inter-node communication.
Both worker and monitor must share the same cookie. Default is `giulia_dev` —
change this in production or multi-user environments.

---

## LLM Prompt Security (deprecated subsystem)

Giulia's REST and MCP surface never calls an LLM. The deprecated local-chat
subsystem (`POST /api/command`, removed in v0.4.0) does send project code to
LLM providers (Anthropic, Gemini, Groq, LM Studio) when it is used. Be aware:

- **Cloud providers** (Anthropic, Gemini, Groq): project source code is sent
  over HTTPS to external servers. Review provider data retention policies.
- **Local providers** (LM Studio, Ollama): all data stays on your machine.
- The **Provider Router** classifies tasks and selects the appropriate provider.
  High-intensity tasks go to cloud; micro-tasks stay local.

Giulia never sends data to any provider without an explicit tool call from
the inference engine. There is no background telemetry or analytics.

---

## HTTP API Security

The REST API (Bandit on port 4000) has no authentication. It is designed for
localhost access only.

Defenses against malicious input:

- **JSON body parsing**: Plug.Parsers with its default body size limit (8 MB)
- **Query parameter validation**: type checking and default fallbacks
- **SQL injection (ArcadeDB)**: parameterized queries via Req, never string interpolation
  of user input into SQL (except `escape/1` for graph write helpers)
- **Path traversal**: `?path=` values are translated by `PathMapper`; index and
  knowledge endpoints serve data only for projects that have been scanned, and a
  scan requires a project marker file (`mix.exs`, `GIULIA.md`, ...). Text search
  (`GET /api/search`) and the file tools of the deprecated subsystem go through
  `PathSandbox`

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
- Set `GIULIA_MCP_KEY` to a strong random value (e.g., `openssl rand -hex 24`) — do not use the default from docker-compose.yml in shared environments
- Do not expose EPMD (4369) or distribution ports (19100-19105, 19110-19115) publicly
- Review which LLM providers are enabled before processing sensitive code
- ArcadeDB REST API (port 2480) has its own auth — do not expose without password

---

## Scope

Giulia is designed as a single-developer local tool. Multi-user access control,
rate limiting, and session management are not in scope. The security model
assumes a single trusted operator on a trusted machine.

---

*Giulia — Copyright 2026 Alessio Battistutta — Apache License 2.0*
