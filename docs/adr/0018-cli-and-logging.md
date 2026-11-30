# ADR-0018: CLI and logging

- **Status:** Accepted
- **Date:** 2025-09-18
- **Supersedes:** —
- **Superseded by:** —

## Context

Upstream's CLI supports `--version` and `--generate-docs <file>`, and logs
through the LSP connection. Because `zals` speaks stdio, stdout is reserved for
the protocol, so logs cannot go there. LSP clients often hide a server's stderr,
which makes debugging a launched server hard.

## Decision

Support these flags:

| Flag | Meaning |
| --- | --- |
| `--stdio` | Communicate over stdio (default) |
| `--log-file <path>` | Write server logs to a file |
| `--log-level <level>` | `error` \| `warn` \| `info` \| `debug` |
| `--venv <path>` | Virtual environment whose collections are searched; overrides `ansible.python.venvPath` ([ADR-0032](0032-workspace-wide-navigation.md)) |
| `--version` | Print version and exit |
| `show c` | Print the GPL-3.0 license notice and exit |
| `show w` | Print the GPL-3.0 no-warranty notice and exit |
| `-h`, `--help` | Print help and exit |

Logging behavior:

- Logs go to **stderr** by default, and to `--log-file` when given.
- Important messages are mirrored to the client via `window/logMessage` and
  `window/showMessage`.

`--generate-docs` is dropped (Tier 2).

`show c` and `show w` follow the notice convention the GPL v3 annex
recommends for programs with terminal interaction: both print the zals
copyright header followed by the standard redistribution (`c`) or
no-warranty (`w`) paragraphs. The copyright range runs from the first
release year (2026) to the current year, read from the system clock at
runtime; it collapses to a single year when both are the same.

## Consequences

- `--log-file` makes a client-launched server debuggable even when stderr is
  swallowed.
- stdout stays clean for the protocol.
- No config file is needed for v1; flags and LSP settings cover the cases.
- Dropping `--generate-docs` is consistent with the scope decision
  ([ADR-0002](0002-tier-1-feature-scope.md)).