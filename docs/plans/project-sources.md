# Project sources: GitHub clones managed from the monitor and the REST API

**Status:** steps 1 to 3 implemented in builds 305 to 307; step 4 proposed.

**Baseline:** build 303.

## Summary

Giulia analyses folders that already exist under `/projects`. On a workstation
that folder is the developer's own source tree. On a shared server there is no
such tree: every project has to be cloned from GitHub, kept up to date, and,
for a private repository, read with a token.

The proposal adds one list of project sources, managed in two ways: a
**Projects** page in the monitor interface and a REST API on the worker. The
worker clones, updates and scans the listed projects.

| Concern | Decision |
|---|---|
| Where it applies | Shared servers only; off by default |
| Which folders it touches | Only clones it made itself, or adopted explicitly |
| Direction | GitHub to server; nothing is ever pushed |
| Token scope | Read-only, named, chosen per project |
| Token visibility | Written once, never shown or returned again |

## 1. Safety of existing source trees

An update discards local differences: `git fetch`, then `git reset --hard` to
the upstream branch. In a developer's working folder this would delete
uncommitted and unpushed work. Three rules prevent it:

1. The feature is off unless `GIULIA_MANAGED_PROJECTS=true` is set on the
   worker. When off, the page says so and offers no actions, and the worker
   refuses the operations.
2. Only folders listed in the project sources file are updated or deleted.
   Being a Git repository under `/projects` is not enough.
3. Adding a project whose folder already exists is refused. The one exception
   is adoption: the folder is a clone of the same repository, has no
   uncommitted changes and no commits missing from its upstream, and the
   request asks for it (`adopt`).

Every operation resolves the folder and checks that it lies directly under the
projects root, so a symbolic link cannot lead it elsewhere.

## 2. Stored data

Both files live under `GIULIA_HOME` (`/data`, a volume), not in `priv/config`
or `GIULIA_CONFIG_DIR`. A configuration file there takes part in the code
digest, and a new project must not invalidate the cached graphs of the others.

**`project_sources.json`**: one entry per project.

| Field | Meaning |
|---|---|
| `name` | Folder under `/projects`, unique without regard to letter case |
| `url` | `https://github.com/<owner>/<repository>.git` |
| `branch` | Optional; the repository's default branch when absent |
| `credential` | Name of a stored token, or absent for a public repository |

**`git_credentials.json`**: token by name. Mode `0600`, written to a temporary
file and renamed into place, as `Config.Editor` does.

The state of an entry (last update, commit, error) is held in memory and read
again from the clones after a restart.

## 3. Input rules

| Input | Accepted |
|---|---|
| Repository | `https://github.com/<owner>/<repository>`, with or without `.git`; no user, password, port, query or fragment |
| Folder name | `[A-Za-z0-9][A-Za-z0-9._-]*`, at most 100 characters |
| Branch | A name `git check-ref-format --branch` accepts, not starting with `-` |
| Token name | `[a-z0-9][a-z0-9_-]*`, at most 40 characters |

Clients address a project by path, and only the mapped prefix is compared
without regard to letter case. The page therefore states that the folder name
must match the name used on the workstations, letter case included.

## 4. REST API

Served by the worker. The page uses the same functions, so both follow the same
rules.

| Request | Effect | Answer |
|---|---|---|
| `GET /api/projects/sources` | Every source with its state | 200 |
| `PUT /api/projects/sources/:name` | Add a source, or change its `url`, `branch` or `credential` | 202, work goes on in the background |
| `POST /api/projects/sources/:name/update` | Update now | 202 |
| `DELETE /api/projects/sources/:name` | Stop updating; `?delete_files=true` also deletes the clone | 200 |
| `GET /api/projects/credentials` | Token names, the projects using each, result of the last use | 200, never a value |
| `PUT /api/projects/credentials/:name` | Store or replace a token | 204 |
| `DELETE /api/projects/credentials/:name` | Delete a token | 204; 409 while in use |

Body of a source:

```json
{ "url": "https://github.com/example/app", "branch": "main", "credential": "team", "adopt": false }
```

Only `url` is required. Body of a token: `{ "token": "..." }`.

`PUT` replaces the whole entry, and repeating the same request changes nothing.
Changing `url` to another repository is refused while the clone exists: the
source is removed with its files first.

| Error | Status |
|---|---|
| Feature off | 403 |
| Unknown source or token | 404 |
| Folder already exists; token in use; other repository | 409 |
| Input outside the rules, or an unknown token name | 422 |

A refused token or an unreachable repository is found in the background and is
part of the source's state, not of the answer to `PUT`.

The source endpoints are listed in endpoint discovery. The token endpoints are
documented in `API.md` only, and none of them is offered as an MCP tool.

## 5. Running Git

Git runs as an external command with an argument list, never through a shell,
with these settings:

- `GIT_TERMINAL_PROMPT=0`, so a missing token is an error and not a hang
- HTTPS as the only allowed protocol; submodules are not fetched
- `--` before positional arguments
- a time limit, after which the process is stopped

**The token** reaches Git through `GIT_ASKPASS` and an environment variable set
for that one process. It never appears in the command line, the remote URL,
`.git/config`, the daemon's own environment, logs or error messages. Git's
output is filtered for the token before it is stored or shown. The token is
supplied only for `github.com`.

A clone is made in a temporary folder beside its destination and renamed when
complete, so an interrupted clone leaves no half project.

## 6. Processes

A supervised process on the worker, `Giulia.Projects.Sources`, owns the list
and the schedule. Git work runs in supervised tasks:

- at most two at a time, and never two for the same project
- every project is updated every 5 minutes; after a failure the interval
  doubles, up to one hour, and a manual update resets it
- one project's failure does not delay the others

The process is not started on the monitor.

After a first clone, the project is scanned (`Context.Indexer.scan_started/2`).
After an update, a scan without `force` runs only if the commit changed, which
re-indexes the changed files while the current index keeps answering.

A repository without a project marker is kept and shown as cloned but not
analysable, with the list of accepted markers.

## 7. The page

`/ui/projects`, `MonitorWeb.ProjectsLive`, linked from the header menu. It
reaches the worker through `MonitorWeb.Remote`, like the other pages. A clone
can outlast a remote call, so actions return at once and progress arrives as
notices (`Monitor.Notices`).

**Projects**: name, repository, public or token name, branch, commit, last
update, and a state:

| State | Shown when |
|---|---|
| Cloning, updating, scanning | Work is in progress |
| Up to date | The last update succeeded |
| Access refused | GitHub rejected the token, or the repository is private and has none |
| Failed | Any other error, with its message and the next attempt |

GitHub answers "not found" for a private repository without access. The
message names both possibilities: a wrong address, or a missing permission.

**Actions**: add, update now, change token, remove. Removal asks whether to
delete the clone as well; the default keeps the files and only stops the
updates.

**Tokens**: name, the projects using it, and whether its last use worked. A
token can be added, replaced and deleted. Its value is accepted by a password
field, cleared from the page state after saving, and never sent back to a
browser. The page recommends a fine-grained token limited to the needed
repositories with *Contents: Read-only*, and notes that such a token covers one
owner, so repositories of two owners need two.

## 8. Risks

- **Adding a repository runs its code.** Analysis compiles the project, which
  executes its `mix.exs` and macros inside the worker container, where the
  token file is readable. Only trusted repositories may be added, and the page
  says so next to the add button.
- **Neither the page nor the API has a login.** Whoever reaches the monitor or
  the worker can add and remove projects, replace tokens and read the analysis
  of private projects. Both ports must be limited to trusted machines before
  the feature is enabled.
- **Requests from a web page.** A site open in a browser on a trusted machine
  could send requests to the API. State-changing requests are accepted only
  with `Content-Type: application/json` or without a body, and are refused
  when they carry an `Origin` header of another host. With DNS rebinding a page
  makes `Origin` and `Host` agree, so an unknown `Host` is refused too (build
  308).
- **Plain HTTP.** A token crosses the network unencrypted when it is entered,
  unless a TLS proxy or an SSH tunnel is in front.
- **A second updater.** A timer or script updating the same clones conflicts
  with this one and has to be removed when the feature is enabled.

Request logging and the request feed leave out the token field.

## 9. Steps

Each step is usable and tested on its own.

1. **Public repositories, REST API**: sources file, validation, clone, update
   and scan, with the source endpoints.
2. **The page** for public repositories.
3. **Private repositories**: token store, `GIT_ASKPASS`, access states, the
   token endpoints and the token part of the page.
4. **Adoption** of existing clones.

## 10. Acceptance

Tests use local repositories through a replaceable remote base address, so none
needs the network.

| Case | Expected |
|---|---|
| Feature off | No Git process starts; every operation is refused |
| Unlisted repository under `/projects` with uncommitted changes | Untouched by every update |
| Existing folder with the same name | Add is refused; files unchanged |
| Folder name `..`, `a/b`, `-x`, or empty; address with a user or another host | Refused before Git runs |
| Same `PUT` twice | One clone, one entry |
| Remote history rewritten | The clone follows it |
| Commit unchanged | No scan starts |
| One unreachable repository among three | The other two are updated |
| Clone interrupted | No folder remains under its final name |
| Wrong or missing token | "Access refused", with no prompt and no hang |
| Token search after a clone, an update and a failure | Found only in the token file |
| Any answer of the token endpoints | Contains no token value |
| State-changing request with a foreign `Origin` | Refused |
| Worker restarted | List, tokens and schedule are restored |

Documents that change with the feature: `ARCHITECTURE.md` (supervision tree,
Section 16), `API.md`, `CONFIGURATION.md` and `INSTALLATION.md`
(`GIULIA_MANAGED_PROJECTS`), `CHANGELOG.md`.

## 11. Open questions

1. Should removing a project also delete its cached index and its ArcadeDB
   history, or leave both to the existing retention?
2. Is a single update interval enough, or is one per project needed?
