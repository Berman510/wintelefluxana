# System tray app: design

Status: **design, not implemented.** Written before any code so the security decisions stay
documented. Based on the first proposal in the [roadmap](roadmap.md#system-tray-app-planned) and an
external architecture and security review (2026-12-08). Names of parameters, scripts, operations and
the resource limits below are proposals: each is checked against the repository and real Windows
behaviour when it is built, and this document is updated with what was actually done.

## Contents

- [Goals](#goals)
- [Two separate parts: the tray and the broker](#two-separate-parts-the-tray-and-the-broker)
- [Security objective, stated precisely](#security-objective-stated-precisely)
- [Phase 1: the tray (no privileged part)](#phase-1-the-tray-no-privileged-part)
- [The broker (phases 2 to 4)](#the-broker-phases-2-to-4)
- [Grafana: convenience and restricted setups](#grafana-convenience-and-restricted-setups)
- [Installation, upgrade and removal](#installation-upgrade-and-removal)
- [Testing](#testing)
- [Phases](#phases)
- [Verified so far](#verified-so-far)
- [Decisions that differ from the review](#decisions-that-differ-from-the-review)
- [Open questions](#open-questions)

## Goals

A small menu in the notification area as a frontend to what wintelefluxana already does: health at a
glance, links to the dashboards, benchmarks and annotations, update notices. It must:

- run as the signed-in user, **never elevated**, and never see a database credential;
- be **optional**, and have no effect on collection when it is not installed, exits or crashes
  (it is a frontend, not the owner of the collector);
- stay **PowerShell** (WinForms `NotifyIcon`) for the first version: no compiled binary, no new
  runtime. Small `Add-Type` interop is acceptable where a Windows API is needed. Code signing only
  if an .exe comes later (Microsoft Trusted Signing; SignPath Foundation needs proof of adoption);
- keep everything it offers available without it (below).

| Tray item | Without the tray |
|---|---|
| Collector / HWiNFO / InfluxDB health | `scripts\Get-HwinfoStatus.ps1`; the dashboard's Pipeline status row |
| Open dashboard, open case display | the URLs `install.ps1` prints at the end |
| Start / stop benchmark | `scripts\Start-Benchmark.ps1`, `scripts\Stop-Benchmark.ps1` |
| Investigate recent incident | `scripts\Get-IncidentReport.ps1` (elevated) |
| Add annotation | `scripts\Add-Annotation.ps1` |
| Settings | run `install.ps1` again (wizard, or `-Upgrade` with changed options) |
| Check for updates | the one-line installer, or `install.ps1 -Upgrade` |

## Two separate parts: the tray and the broker

The most important decision: **installing the tray and installing the broker are separate choices.**

- **Tray** (unprivileged): health, dashboard and case-display links, version and update notices,
  an elevated "Settings" launcher. Needs nothing privileged: no SYSTEM process, no IPC endpoint.
  Someone who wants only this gets only this.
- **Broker** (privileged, explicit opt-in): a SYSTEM process the tray talks to for actions that need
  the database (benchmarks, annotations, a restricted incident summary). Installed only when asked
  for, with a short explanation of who may use it.

The tray works without the broker; menu items that need it are disabled with a one-line reason.

## Security objective, stated precisely

Today every credential is readable only by SYSTEM and Administrators (the Telegraf config, the
install manifest, and with `-Local` the InfluxDB accounts file). Two different goals hide in that:

1. unprivileged processes cannot **obtain** credentials or authenticate to InfluxDB directly;
2. unprivileged processes cannot **read or write data**, even indirectly.

A broker deliberately relaxes the second. Any process running as an authorized user can call the
same broker operations as the tray; Windows cannot tell the tray from malware in the same session.
The objective becomes:

> Authorized unprivileged users may invoke explicitly defined, narrowly scoped monitoring
> operations. They cannot obtain database credentials, run arbitrary queries, reach other hosts or
> sessions, change privileged configuration, or run arbitrary privileged code.

The documentation must never claim that the broker stops user-session malware from using these
operations: it limits what that access can do.

## Phase 1: the tray (no privileged part)

### Health without credentials

Telegraf already gathers its own statistics (`inputs.internal`). A second output writes a filtered
copy for the tray to read:

```toml
[[outputs.file]]
  files = ["C:/ProgramData/wintelefluxana/status/collector.json"]
  namepass = ["internal_agent", "internal_gather", "internal_write"]
  data_format = "json"
  rotation_max_size = "256KB"      # supported by the pinned Telegraf 1.40.4 (checked)
  rotation_max_archives = 1
```

- **The folder:** created by the elevated installer, owned by Administrators/SYSTEM, readable by
  Users, writable only by SYSTEM and Administrators, checked for reparse points and unexpected
  content with the existing hardened-folder helpers, recorded in the manifest, removed on uninstall.
- **What is exposed:** only what the health display needs. Every emitted field and tag is reviewed
  (filter with `fieldpass`/`tagpass`), so no endpoint details, credentials or log text leak.
- **Reading it:** the file is a stream of JSON records, not one document. The tray reads a bounded
  tail and tolerates partial last lines, rotation, a missing or stale file, restarts and counter
  resets.

Health is not a yes/no. States: healthy, degraded, stale, unavailable, unsupported, paused, waiting
for sign-in, HWiNFO shared memory possibly expired (Free version), unknown.

- **Collector:** service state, freshness of the internal metrics, uptime.
- **HWiNFO:** the existing shared-memory status helpers, freshness, and gathered readings
  **increasing** over a recent window (a cumulative count above zero proves nothing). The Free
  version's 12-hour limit is expected; nothing restarts HWiNFO to get around it.
- **InfluxDB:** recent successful writes, errors, buffer use and growth, dropped metrics, filtered to
  the InfluxDB output only: the file output succeeding must not make a down database look healthy,
  and an empty buffer alone proves nothing.

### Other phase 1 items

- **Dashboard links** come from a separate, admin-written public settings file with only approved,
  non-secret values (URLs, whether a case display exists, version). The install manifest stays
  admin-only. URL schemes and hosts are validated; nothing from it is run as a command.
- **Settings** launches the installed `install.ps1` elevated, with the normal UAC prompt, from the
  protected program folder only (never from a user-writable download folder).
- **Updates:** compare the installed version with the latest release of the official repository;
  infrequent, cached, bounded timeouts, quiet while a game runs; show the version and notes; never
  download or install by itself. Release attestations (since 1.3.0) give publisher provenance
  beyond the checksums.
- **Responsiveness:** nothing blocking on the UI thread; background work bounded, never overlapping;
  timers, runspaces and icons disposed. Idle CPU and memory measured.
- **Exit** stops only the tray: never Telegraf, HWiNFO, InfluxDB, Grafana, the broker or a benchmark.
- **Start at sign-in** as the intended user (not launched by SYSTEM into the session); one instance
  per user session. The installer may run elevated as a different admin: it must not assume its own
  HKCU belongs to the gaming user.

## The broker (phases 2 to 4)

### Process

`scripts\Start-TrayBroker.ps1` (name provisional), started at boot by a project-owned scheduled task
as SYSTEM. Task Scheduler is the **supervisor, not the transport**: users cannot start, stop or change
the task. Fixed, admin-protected script path and working directory, no profiles
(`-NoProfile`), no configuration from user-writable places, credentials only from the protected
manifest. Restart on failure, no overlapping instances. A less privileged service identity is a
documented follow-up; SYSTEM is a deliberate trade-off for now.

The request inbox from the first proposal is **dropped**: moving a user-created file into a protected
folder does not make it trustworthy (open handles, hard links, junctions, replace races, ownership
not proving who wrote it).

### Transport: an authenticated local named pipe

`\\.\pipe\wintelefluxana-broker-v1`:

- **Local only:** created with `PIPE_REJECT_REMOTE_CLIENTS` through `CreateNamedPipe` (interop; the
  .NET Framework API used by Windows PowerShell has no option for it), plus an explicit deny for
  the NETWORK group in the pipe's access list.
- **First instance:** `FILE_FLAG_FIRST_PIPE_INSTANCE`, so an existing pipe of that name (squatting)
  makes the broker fail loudly instead of sharing a name with an impostor.
- **Explicit rights:** clients get read, write, read attributes and synchronize, nothing generic:
  `CreateNewInstance` is its own right, and generic write includes it, which would let a client
  create competing server instances.
- **Who may connect:** SYSTEM, elevated administrators, and a local group created by the installer
  (provisional name `wintelefluxana Operators`), into which the installer offers to add the intended
  user. Never all of `BUILTIN\Users`. An existing group with that name that the installer did not
  create is not used and never deleted.
- **Client identity from the token, never from the message:** the broker reads the caller's SID,
  groups and elevation from its Windows token (identification-level impersonation only), stops
  impersonating before doing any work, and authorizes per operation. Membership in Administrators
  is not enough for administrator operations: the token must be elevated.
- **Server identity:** the tray checks that the pipe's server process (`GetNamedPipeServerProcessId`)
  runs as SYSTEM from the expected protected path, not only by process name, and refuses otherwise.
- **Framing and limits:** versioned, length-prefixed messages; the length is checked before reading
  the body; strict UTF-8; bounded connect, read and write timeouts; a cap on clients and pending
  requests; a client that connects and sends nothing cannot block the broker.

### Requests

A small, typed protocol: `protocolVersion`, `requestId`, `action`, `parameters`. Unknown versions,
actions or fields, duplicate JSON keys (detected before parsing collapses them), wrong types,
oversized strings, out-of-range numbers, bad timestamps and unexpected nesting are refused.

Never accepted from a client: commands, script or executable paths, output paths, credentials,
database URLs, queries, measurement or field names, environment variables, service or task names,
process ids, host names. Each action maps to a fixed handler. Existing CLI scripts are not exposed as
they are: the safe core is extracted into functions that both the CLI and the broker call.

### Who may do what

| Operation | Any user | Operator | Elevated admin |
|---|---|---|---|
| Health, HWiNFO status, links, update check (tray, no broker) | yes | yes | yes |
| Start / stop own benchmark, own summary | | yes | yes |
| Add annotation | | yes | yes |
| Restricted incident summary | | optional | yes |
| Full incident report, diagnostic export | | | yes (elevated CLI; the tray may offer a UAC launch) |
| Pause collection | | optional, off by default | yes |
| Change configuration, install updates | | | yes (elevated installer) |
| Read credentials | | | existing admin file access only; never through the broker |

### Operations (first set)

- **Broker:** `broker.version`, `broker.capabilities`, `health.get`.
- **Benchmarks:** `benchmark.start`, `.stop`, `.status`, `.summary`. This PC only; validated name and
  game; one active session per PC; the starting user's SID recorded, and only they or an elevated
  admin may stop it; queries bounded to the session's time range; sanitized summary; the existing
  recovery after interruption kept. Raw PresentMon capture is **not** run by the broker at first
  (it may need the gaming user's session); the first version uses the HWiNFO-sampled data.
- **Annotations:** `annotation.add`. Length limits, enumerated categories, server-side timestamp,
  line-protocol escaping, fixed measurement, rate limit, caller SID in the audit log. Annotation
  text stays untrusted wherever it is shown.
- **Incident summary** (later): a separate, deliberately small handler (counts, peaks, coverage,
  predefined findings, recent fixed window, this PC only). It retrieves less, rather than redacting
  a full report.
- **Pause collection** (later, opt-in): maximum 30 minutes, automatic resume (also after a broker
  restart or reboot), who and why recorded, visible in the tray and on the dashboard.

### Robustness

Starting limits (to be checked against real behaviour): request 8 KiB; annotation title 128 and text
1,024 characters; 10 annotations per minute per user; one benchmark and one expensive query per PC;
incident window 60 minutes; 10 pending jobs; results kept 15 minutes. Rate limits per SID and overall,
not reset by reconnecting. Database timeouts; the collector is never blocked by the broker.

Request ids are bound to the caller and the action: a retry after a lost response does not create a
second annotation or session; the same id with different parameters is refused. Longer operations
return a job id that only its owner (or an elevated admin) can read.

Audit log (protected, rotated): time, caller SID, request id, operation, authorization and
execution outcome, duration, error category, broker version. Never credentials or full input text.

### Credentials

The broker uses the existing protected credentials and never returns them. Where the InfluxDB version
allows it, separate accounts: Telegraf (write), broker read, broker write, Grafana (read-only),
provisioning (admin), without claiming finer isolation than the InfluxDB version actually supports.
No credentials on child-process command lines, in inherited environment variables, IPC messages,
audit records or error messages: the broker calls PowerShell functions in its own process.

## Grafana: convenience and restricted setups

Already documented in [security](security.md) and [installation](installation.md): any Grafana user
who can query (an anonymous viewer too) can run their own read queries through the datasource, over
all collected telemetry, not only what the panels show. For the tray this means:

- **Convenience setup** (`-GrafanaAnonymous`, optionally `-GrafanaLan`): any process in the session
  (and with LAN access, any device on the network) can already read all telemetry through Grafana.
  The broker's read restrictions add little there; its write restrictions still matter.
- **Restricted setup** (Grafana sign-in required): the broker's narrow operations are then the only
  credential-free way to the data, which is where its restrictions pay off.

The installer explains this when the broker is offered, and never switches a signed-in Grafana to
anonymous on upgrade or repair (it already keeps the choice).

## Installation, upgrade and removal

- Provisional switches `-InstallTray` and `-InstallTrayBroker`, separate. Off for unattended installs
  unless given; the wizard offers the tray, and the broker separately with its explanation;
  operator pause off by default. Choices kept across upgrades; `-Switch:$false` respected.
- The manifest records: tray and broker installed or not, the broker task, the public settings file,
  the status folder, the operator group (and whether the installer created it), the sign-in start
  entry, the protocol version and the authorization policy. Credentials never go in public files.
- Upgrades go through the existing transactional installer: the broker is stopped and replaced as a
  unit, never left running against half-replaced scripts; rollback restores the previous tray and
  broker; a running tray survives an upgrade or is restarted.
- Uninstall removes only what the manifest says the project created: tray files and start entry,
  the broker task and process, status and job files, the public settings file, audit records per the
  existing data policy, and the operator group only if the installer created it. HWiNFO and its
  license are untouched.

## Testing

Mocked permission checks are unit tests only. The security boundary is tested with real, distinct
Windows identities (standard user, operator, unauthorized user, non-elevated administrator, elevated
administrator, SYSTEM), on a Windows runner and on a real PC. The review's full list is the checklist:
authentication and authorization, pipe security (impostor server, squatting, competing instances,
impersonation level, partial and oversized frames, idle clients, disconnects, broker restart),
request validation, operation rules (escaping, rate limits, ownership, retries, incident window),
resource exhaustion, privileged file locations, tray behaviour (no elevation, no broker, stale and
rotating status, no UI blocking, clean exit), and the installer lifecycle (tray only, tray and broker,
upgrade, repair, rollback, uninstall, reboot, unrelated tasks and groups untouched, `-WhatIf`).
Resource use (idle tray and broker, polling, request latency, effect on frame times) is measured
before deciding whether PowerShell is fast enough.

## Phases

1. **Tray only, no broker:** health from the status file, HWiNFO status, links, version, update
   check, elevated Settings, start at sign-in, optional install and removal.
2. **Broker foundation:** the SYSTEM task, the pipe, local-only connections, identity checks both
   ways, the operator group, the protocol, authorization, limits, audit log, installer integration;
   only `broker.version`, `broker.capabilities` and `health.get`. Real-identity security tests pass
   before any database operation is added.
3. **Benchmarks and annotations** through the broker (HWiNFO-sampled data first).
4. **Restricted incident summary** and optional bounded pause.
5. **Measurement, end-to-end validation, docs, screenshots, packaging.**

Each phase is complete only when tested on real Windows, not when mocked tests pass. The roadmap is
updated as phases land.

## Verified so far

On this PC (Windows 11, Windows PowerShell 5.1, .NET Framework 4.x; Telegraf 1.40.4), 2026-12-08:

- `NamedPipeServerStream` accepts a `PipeSecurity`, and `RunAsClient` and
  `GetImpersonationUserName` exist. `PipeOptions` offers only `None`, `Asynchronous` and
  `WriteThrough`: no reject-remote or current-user option, hence the `CreateNamedPipe` interop.
- `PipeAccessRights` lists `CreateNewInstance` as its own right (hence explicit client rights).
- Telegraf 1.40.4's file output has `rotation_max_size` and `rotation_max_archives`.
- Anonymous Grafana's read-everything behaviour is already documented.

## Decisions that differ from the review

None so far. Any that come up during implementation are recorded here with the reason.

## Open questions

- Telegraf's file output and `fieldpass`/`tagpass`: which internal fields are safe to expose
  (review each field of the three measurements on the pinned version).
- Sign-in start mechanism for the intended user when the installer is elevated as another admin
  (a per-user scheduled task created with that user as principal, or the user's Run key).
- How the broker task's security descriptor is set and verified (Task Scheduler COM API), and that
  a standard user really cannot start, stop or change it.
- Token refresh: a user added to or removed from the operator group must sign out and in again;
  document it.
