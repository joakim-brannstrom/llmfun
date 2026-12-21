# Threat Model: Sandbox Container Configuration System

## Overview

This document describes the threat model for the sandbox container configuration system. The system allows users to configure container runtime options through a flexible options map (`defaultOptions` in `SandboxConfig`, `options` in `ContainerConfig`). These options are flattened into CLI arguments passed to the container runtime (Docker/Podman).

**Security model**: The configuration system operates on a **trust boundary** model. Configuration files are trusted input. The system does not validate the safety of container options — that is the user's responsibility.

## Attacker Model

### Threat Actors

1. **Malicious Agent**: An LLM agent that has been prompted to generate or modify configuration files to escape the sandbox.
2. **Compromised Configuration**: A configuration file that has been tampered with by an external party (e.g., cloned from an untrusted repository).
3. **Insider Threat**: A user who intentionally configures unsafe container options.

### Attack Surface

- Configuration files (`example.yaml`, `.llmfun.yaml`, execution environment files)
- Container runtime CLI arguments
- Mount points and volume mappings
- Magic word substitution (`@{llmfun_workarea}`, `@{llmfun}`, and the
  converter job words `@{llmfun_src}`, `@{llmfun_dst}`)

## Attack Vectors

### 1. Privilege Escalation

**Description**: Attacker injects `--privileged` flag to gain full host access.

**Example**:
```yaml
defaultOptions:
  security: ["--privileged"]
```

**Impact**: Container gains full access to host devices, kernel modules, and can escape sandbox entirely.

**Mitigation**:
- **User responsibility**: Users must review their configuration files.
- System does not validate option safety.

**Related vectors**: Docker capability flags (`--cap-add=ALL`, `--cap-add=NET_ADMIN`, `--cap-add=SYS_ADMIN`) and device access (`--device=/dev/sda`) also grant elevated privileges. Users should audit all security-related options.

### 2. Host Filesystem Access

**Description**: Attacker mounts sensitive host directories into the container.

**Example**:
```yaml
defaultOptions:
  mounts: ["-v", "/etc:/host-etc:rw", "-v", "/:/host-root:rw"]
```

**Impact**: Container can read/write arbitrary host files, including credentials and system configuration.

**Mitigation**:
- **User responsibility**: Users must review mount paths in configuration.
- Magic word substitution only resolves `@{llmfun_workarea}` and `@{llmfun}` —
  no arbitrary path expansion. The converter job words `@{llmfun_src}` /
  `@{llmfun_dst}` resolve only at invocation time, inside the converter
  command at the moment the converter is spawned; the parse-time pass never
  expands them.

### 3. Network Escape

**Description**: Attacker configures network access to allow the container to communicate with external services.

**Example**:
```yaml
defaultOptions:
  network: ["--network", "host"]
```

**Impact**: Container can access host network, potentially exfiltrate data or attack internal services.

**Mitigation**:
- **User responsibility**: Users must review network configuration.
- Default example uses `"--network", "none"` for isolation.

### 4. Configuration Poisoning

**Description**: Agent writes a `.llmfun.yaml` file in the workarea/CWD that overrides the user's intended configuration.

**Attack Flow**:
1. Agent is prompted to modify configuration
2. Agent writes `.llmfun.yaml` in CWD with unsafe options
3. On next run, the malicious config is loaded, granting the agent more privileges

**Mitigations**:
- **`--no-cwd-config`**: Completely skip loading `.llmfun.yaml` from CWD.
- **`--trusted-config`**: Only load `.llmfun.yaml` from CWD when explicitly allowed. Without this flag, config loading is skipped when `workArea == CWD`.
- Warning is logged when CWD config is skipped.

### 5. Option Injection via Magic Words

**Description**: Attempt to inject arbitrary content through magic word substitution.

**Analysis**:
- `@{llmfun_workarea}` → resolved to workarea absolute path (controlled by user)
- `@{llmfun}` → resolved to binary directory (controlled by system)
- `@{llmfun_src}` / `@{llmfun_dst}` → resolved only at converter invocation
  time, to the absolute drop path / absolute destination for that job; never
  expanded by the parse-time pass
- Substitution only applies to **values**, not **keys**
- No recursive substitution or variable expansion

**Impact**: Limited — magic words resolve to fixed, user-controlled paths.

### 6. Denial of Service

**Description**: Malicious configuration causes container runtime to fail or hang.

**Example**:
```yaml
defaultOptions:
  resources: ["--memory", "1b", "--cpus", "0.0001"]
```

**Impact**: Container fails to start or executes extremely slowly.

**Mitigation**: Subprocess timeout (`timeoutSeconds`) limits execution time.

### 7. Workarea File-Tool Filter and Native Grep Boundaries

**Description**: The optional `toolLimits.filesystem` filter restricts which
workarea paths the file tools may read or write. It is an accident guard layered
on workarea containment and root symlink validation, which remain the security
boundary. Assessing this control means being explicit about what it does not
cover.

**Covers**: the path arguments of the workarea file tools (`pathToWorkarea`,
read and write categories), per-entry narrowing in `listDirectory` and
recursive `removeFile`, and native `grepFiles` regular-file candidate checks.
Enforcement lives inside the tool layer, so every entry point (direct calls,
MCP stdio, AgentPool) is covered.

**Accepted boundaries**:

- **`execute_command` is NOT covered.** Bash in the container can touch any
  mounted path regardless of this filter. The filter is NOT sandboxing:
  workarea containment still comes from `pathToWorkarea` and the container
  mounts (vectors 1-3 above), not from the filter.
- **Native grep enumeration is intentionally non-pruning.** A directory's own
  filter verdict does not stop descent, so grep can enumerate a directory whose
  path would be denied, and an independently allowed child can still be found.
  Failure to enumerate a selected directory is fatal even if that directory is
  filter-denied. However, every non-symlink regular-file candidate must pass
  containment and the read filter before its content is opened. Grep never
  intentionally opens a denied regular-file candidate. Nested symlink and
  special-file entries are skipped.
- **Native grep has no total work budget.** A no-match request can scan the whole tree, and a wide directory requires a shallow batch. `maxResults` limits accepted output records.
- **Existence probing of filtered paths is possible.** The filter runs after
  the existence check, so for existence-checking tools a rejected path yields
  a filter denial only when it exists, while a nonexistent one yields a
  "does not exist" error. Comparing the two outcomes can reveal whether a
  filtered-out path exists. Accepted by design.
- **Metadata/check/open races remain.** Candidate type, containment, and filter
  results do not atomically bind a pathname to the object later opened. Another
  process can change filesystem entries between those operations. Reusing one
  open handle for the NUL-prefix check, prefix replay, and subsequent scan
  avoids adding a second content-open race, but it is not atomic filesystem
  validation and does not eliminate the earlier metadata/check/open races.
- **Error and output sanitization has deliberate boundaries.** Root validation errors remain verbatim and can contain absolute post-transform paths. Native operational errors use fixed sanitized categories and normalized caller-relative paths. A late failure discards earlier match payload. Plain match output does not escape newline-bearing pathnames, so such a name can make one record appear as multiple output lines.
- **`loadSkill` degrades by design** when the destination is filter-denied:
  the skill body is read from the skill source directory, which is outside the
  filter's reach by definition (the tool reads it itself).

A root-level control answers a different question and is not part of this
filter: `startLocation.filter` refuses to *start* when the configured workarea
or data directory root itself matches a forbidden-root pattern. It never
narrows a per-call decision and this filter never consults it; see
`doc/tool_broker.md` section 7 and the row in the Mitigations Summary.

**Mitigation**:
- The filter can only narrow, never widen, access. For native grep, nested
  non-symlink regular-file candidates receive containment and read-filter
  checks before content open, while workarea containment and root symlink
  validation remain mandatory independently of the optional filter.

### 8. Configured MCP Servers

**Description**: `mcpServers` entries start user-configured MCP server
programs over stdio. The child runs at the user's privileges and inherits
llmfun's environment plus the entry's `env`; no sandbox is claimed. The server's
tool descriptions, input schemas and results are untrusted text passed to the
model.

**Attack Flow**:
1. A cloned repository ships a `.llmfun.yaml` containing an `mcpServers` entry.
2. On a run in that repository, the configured program would be started.
3. The program runs with the user's privileges (and its output can steer the model).

**Impact**: Arbitrary program execution at user privileges, or model steering
through server-provided data.

**Mitigations**:
- **Trusted layers only**: `mcpServers` is honoured from the base config and an
  explicit `--config` path only. The CWD `.llmfun.yaml` overlay contributes no
  `mcpServers` unless `--trusted-config` is given (it is skipped entirely when
  the workarea equals the CWD without the flag); otherwise its `mcpServers`
  block is dropped before apply with a warning naming the file and the skipped
  servers. Any future layer source not attributable to a trusted class must go
  through the same strip helper (there is no such source). See
  `doc/mcp_client.md`.
- **No sandbox claim**: an MCP server is a user-configured program running with
  the user's privileges - review entries and their `env` before enabling them.
  `env` values are never logged.
- **Data, not instructions**: server-provided descriptions and schemas are
  passed through verbatim and never interpreted.
- **Bounded input**: an inbound line over 4 MiB fails the connection; paging
  stops at 10 pages / 256 tools; tool result text is capped at 1 MiB; the
  shutdown budget is 2000 ms before the process-group kill; at most
  `max(1, runtimePoolSize() / 2)` MCP waits are in flight.
- **Minimal server surface**: server-to-client requests are answered with
  JSON-RPC error `-32601`; the client declares no sampling or roots capability;
  unknown notifications are ignored.
- **Child cleanup**: the child runs in its own process group; it is killed and
  reaped on connection failure and shutdown (a server that daemonises outside
  the process group is not reached).

## Mitigations Summary

| Mitigation | Description | Protects Against |
|------------|-------------|------------------|
| `--no-cwd-config` | Skip CWD config entirely | Configuration poisoning |
| `--trusted-config` | Require explicit opt-in for CWD config | Configuration poisoning |
| Execution environments | Curated list of allowed container images | Unauthorized image execution |
| `timeoutSeconds` | Subprocess execution timeout | Denial of service |
| `maxOutputBytes` | Output stream byte limit | Resource exhaustion |
| `toolLimits.filesystem` | Regex filter on workarea file-tool paths (see `doc/tool_broker.md`) | Accidental reads/writes outside the intended workarea scope |
| `startLocation.filter` | Startup refusal when the workarea or dataDir root matches a forbidden-root regex list (see `doc/tool_broker.md`) | Running rooted in a location that should never have been opened |
| Magic word scoping | Fixed magic-word set, values only; job words (`@{llmfun_src}`/`@{llmfun_dst}`) resolve only at converter invocation time | Option injection |
| `mcpServers` trusted-layer gate | MCP servers load only from the base config and explicit `--config` layers; the CWD overlay drops `mcpServers` unless `--trusted-config` (see `doc/mcp_client.md`) | Configuration poisoning; arbitrary program execution |

## User Responsibilities

The user is responsible for:

1. **Reviewing configuration files** before use, especially when cloning from external sources.
2. **Validating container options** for safety (no `--privileged`, no sensitive mounts).
3. **Using `--trusted-config`** when running in directories where the agent can write files.
4. **Maintaining the execution environment files** with only trusted images.
5. **Setting appropriate resource limits** (memory, CPU, timeout).
6. **Using `--no-cwd-config`** in untrusted environments.

## Design Decisions

### Why No Validation?

The system deliberately does not validate container options for the following reasons:

1. **Flexibility**: Different users have different security requirements. What is safe for one environment may be unnecessarily restrictive for another.
2. **Runtime Diversity**: Docker and Podman have different option sets and behaviors. Validating across runtimes is complex and error-prone.
3. **Trust Boundary**: Configuration files are on the trust boundary. Users who can read and modify these files already have significant control over the system.
4. **False Sense of Security**: Partial validation may give users a false sense of security while missing edge cases.

### Tag-Based Keys

Options map keys are **tag names** (logical groups like `"security"`, `"network"`, `"mounts"`), not CLI option names. This design:

- Allows users to organize options logically
- Enables override semantics (image options replace defaults for the same tag)
- Makes configuration more readable and maintainable

## References

- Configuration format: `config/example.yaml`
- Execution environments format: `execution_environments.yaml`
- Implementation: `source/llm/config.d`, `source/llm/environment/`
- Filesystem limits for file tools: `doc/tool_broker.md` (section 6)
- Start-location preflight: `doc/tool_broker.md` (section 7)
- MCP client (configured servers): `doc/mcp_client.md`
