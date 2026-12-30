# System tray app: design

Status: **Phase 1 is released (the PowerShell tray since 1.4.0, the compiled tray since 2.0.0;
[tray](tray.md)). Phase 2 (the broker) is not implemented and is conditional on a security proof of
concept.** Based on the first proposal in the [roadmap](roadmap.md#system-tray-app), the
external architecture and security review (2026-12-08), and the subsequent review of this design.
This document supersedes the original tray proposal and consolidates the follow-up review. It is
the implementation reference, not a claim that the broker has been audited or implemented.
Parameter, script and operation names and numeric limits remain proposals until validated against
the repository and real Windows behaviour. Record the final choices here as they land.

## Implementation direction

- **Proceed with Phase 1 now**, incorporating the status-output allowlist, safe launcher and
  documentation corrections below. Do not install a broker merely to implement health indicators.
- **Phase 2 is gated:** build a minimal real-Windows IPC proof of concept with no database access.
  Resolve server authentication, explicit pipe access rights, impersonation failure handling and
  broker identity before exposing privileged operations. See the [acceptance gate](#phase-2-security-proof-of-concept).
- **Do not start Phase 3** until the actual OS security boundary has passed its acceptance tests.
  If Windows PowerShell 5.1 or .NET Framework cannot meet the requirements, revisit the transport
  implementation or use a small compiled helper rather than weakening the boundary.
- Continue using the existing transactional installer, CI, regression tests and roadmap. Prefer
  small, reviewable changes over another redesign. Preserve existing CLI functionality.
- Update this design, the roadmap, tests and relevant user documentation with every phase. Keep
  documented facts, maintainer observations, automated test results and unverified proposals distinct.

## Contents

- [Implementation direction](#implementation-direction)
- [Goals](#goals)
- [Two separate parts: the tray and the broker](#two-separate-parts-the-tray-and-the-broker)
- [Security objective, stated precisely](#security-objective-stated-precisely)
- [Phase 1: the tray (no privileged part)](#phase-1-the-tray-no-privileged-part)
- [The broker (phases 2 to 4)](#the-broker-phases-2-to-4)
- [Phase 2 security proof of concept](#phase-2-security-proof-of-concept)
- [Grafana: convenience and restricted setups](#grafana-convenience-and-restricted-setups)
- [Installation, upgrade and removal](#installation-upgrade-and-removal)
- [Testing](#testing)
- [Phases](#phases)
- [Verified so far](#verified-so-far)
- [Decisions that differ from the review](#decisions-that-differ-from-the-review)
- [Open questions](#open-questions)
- [References](#references)

## Goals

A small menu in the notification area as a frontend to what wintelefluxana already does: health at a
glance, links to the dashboards, benchmarks and annotations, update notices. It must:

- run as the signed-in user, **never elevated**, and never see a database credential;
- be **optional**, and have no effect on collection when it is not installed, exits or crashes
  (it is a frontend, not the owner of the collector);
- stay **PowerShell** (WinForms `NotifyIcon`) for the first version: no compiled binary, no new
  runtime. Small `Add-Type` interop is acceptable where a Windows API is needed. Keep Authenticode
  signing of PowerShell scripts and modules on the future roadmap, independently of whether an
  `.exe` is developed. Release attestations are complementary, not a substitute for verifying the
  installed code. Evaluate signing providers and eligibility separately; signing is not a Phase 1
  blocker;
- keep everything it offers available without it (below).

| Tray item | Without the tray |
|---|---|
| Collector / HWiNFO / InfluxDB health | `scripts\Get-HwinfoStatus.ps1`; the dashboard's Pipeline status row |
| Open dashboard, open case display | the URLs `install.ps1` prints at the end |
| Start / stop benchmark | `scripts\Start-Benchmark.ps1`, `scripts\Stop-Benchmark.ps1` |
| Investigate recent incident | `scripts\Get-IncidentReport.ps1` (elevated) |
| Add annotation | `scripts\Add-Annotation.ps1` |
| Settings | run `install.ps1` again (wizard, or `-Upgrade` with changed options) |
| Check for updates | the official GitHub releases page; use the documented installer/upgrade workflow to install an update |

## Two separate parts: the tray and the broker

The most important decision: **installing the tray and installing the broker are separate choices.**

- **Tray** (unprivileged): health, dashboard and case-display links, version and update notices,
  an elevated "Settings" launcher. Needs no additional privileged process or IPC endpoint.
  Someone who wants only this gets only this.
- **Broker** (privileged, explicit opt-in): a protected process (SYSTEM is the provisional identity) the tray talks to for actions that need
  the database (benchmarks, annotations, a restricted incident summary). Installed only when asked
  for, with a short explanation of who may use it.

The tray works without the broker; menu items that need it are disabled with a one-line reason.

## Security objective, stated precisely

The existing design keeps database credentials and sensitive configuration readable only by
SYSTEM and Administrators (including the Telegraf config, protected install state and, with
`-Local`, the InfluxDB accounts file). Verify the actual credential source in the current code;
the ownership manifest is not itself intended to contain passwords or tokens. Two different goals
hide in that:

1. unprivileged processes cannot **obtain** credentials or authenticate to InfluxDB directly;
2. unprivileged processes cannot **read or write data**, even indirectly.

A broker deliberately relaxes the second. Any process running as an authorized user can call the
same broker operations as the tray; Windows cannot tell the tray from malware in the same session.
The objective becomes:

> Authorized unprivileged users may invoke explicitly defined, narrowly scoped monitoring
> operations. They cannot obtain database credentials, run arbitrary queries, reach other hosts or
> sessions, change privileged configuration, or run arbitrary privileged code.

The documentation must never claim that the broker stops user-session malware from using these
operations: it limits what that access can do. The promise about arbitrary queries applies to the
broker, not to separate access granted by Grafana or another authorized database client.

### Threat model

Assume an ordinary or authorized operator process is potentially hostile, can call the IPC API
without the tray, choose arbitrary input, open many connections, disconnect, replay requests,
create user-writable files, and attempt to impersonate another caller or the server. Treat user
profiles, environment variables, temporary directories and client-provided content as untrusted.
Reject remote callers. Trust elevated administrators, SYSTEM and the integrity of the installed
protected code. The broker is not a security boundary against a compromised administrator, kernel
or privileged collector. A denial of service by an ordinary local user may remain possible; fail
closed rather than enabling an unsafe fallback. Explicitly distinguish prevention of privilege
escalation and data disclosure from availability guarantees.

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
  # REQUIRED before enabling this output: explicit fieldinclude and taginclude lists
  # validated against the pinned Telegraf version. This is a shape example, not a
  # complete production configuration. Do not deploy it without the allowlists.
```

- **The folder:** created by the elevated installer, owned by Administrators/SYSTEM, readable by
  Users, writable only by SYSTEM and Administrators, checked for reparse points and unexpected
  content with the existing hardened-folder helpers, recorded in the manifest, removed on uninstall.
- **What is exposed:** only what the health display needs. Use `namepass` for measurement selection,
  `fieldinclude` and `taginclude` for explicit field/tag key allowlists. `tagpass` selects whole
  metrics by tag values; it does not strip unwanted tags. Examine the actual pinned-version
  output before choosing keys and values. An allowed key can still carry sensitive values (e.g.
  an output identifier containing an endpoint). Exclude or normalize such values. Account for
  global tags and plugin-local tag filtering behaviour. Never publish credentials, endpoint
  secrets, raw logs or unrelated host identifiers. Do not ship an unfiltered fallback.
- **Regression gate:** use the real pinned Telegraf to generate the status stream; assert exact
  permitted measurement names, field keys, tag keys and value shapes in every record, including
  after rotation and error conditions. Include synthetic sentinel secrets and unexpected tags and
  prove they never appear. Re-run on dependency changes. Confirm that output-specific filtering
  does not alter the normal InfluxDB telemetry stream.
- **Reading it:** the file is a stream of JSON records, not one document. The tray reads a bounded
  tail and tolerates partial last lines, rotation, a missing or stale file, restarts and counter
  resets. Open read-only with compatible file sharing; bound bytes and record count; reject
  malformed or future-dated timestamps, and distinguish an incomplete read from fresh telemetry.
  Do not keep handles open in a way that prevents Telegraf rotating the file. Set freshness from
  the actual collection/flush intervals, not file modification time alone. Ensure disk usage is
  bounded even when the tray is absent. A status-output failure must not stall the main collector.

Health is not a yes/no. States: healthy, degraded, stale, unavailable, unsupported, paused, waiting
for sign-in, HWiNFO shared memory possibly expired (Free version), unknown.

- **Collector:** service state, freshness of the internal metrics, uptime.
- **HWiNFO:** the existing shared-memory status helpers, freshness, and gathered readings
  **increasing** over a recent window (a cumulative count above zero proves nothing). The Free
  version's 12-hour limit is expected; nothing restarts HWiNFO to get around it.
- **InfluxDB:** recent successful writes, errors, buffer use and growth, dropped metrics, filtered to
  the InfluxDB output only: the file output succeeding must not make a down database look healthy,
  and an empty buffer alone proves nothing. Derive counter deltas only between comparable samples
  from the same output and collector generation. After a reset or when no recent write evidence
  exists, display unknown/stale rather than healthy. Account for the separate file output's own
  internal metrics and any effect on total buffering or counters; test with InfluxDB unavailable
  while file writes continue.

### Other phase 1 items

- **Dashboard links** come from a separate, admin-written public settings file with only approved,
  non-secret values (URLs, whether a case display exists, version). The install manifest stays
  admin-only. URL schemes and hosts are validated; nothing from it is run as a command.
- **Settings** launches the installed `install.ps1` elevated, with the normal UAC prompt, from the
  protected program folder only (never from a user-writable download folder). Use a fixed absolute
  trusted PowerShell executable and script path, protected working directory, and `-NoProfile`;
  do not allow public settings, user environment or caller arguments to choose what runs elevated.
  Verify that dependencies and every replaceable ancestor are protected. If a safe installed
  launcher is not available, provide manual upgrade/settings instructions instead. The elevation
  prompt must not be hidden or bypassed.
- **Updates:** compare the installed version with the latest release of the official repository;
  infrequent, cached, bounded timeouts, quiet while a game runs; show the version and notes; never
  download or install by itself. Treat release metadata and notes as untrusted display data; use
  the fixed official repository, validate versions and asset destinations, and do not execute
  release-note content. Use the existing trusted upgrade workflow with explicit user action and
  UAC. Release attestations (reported as available since 1.3.0) can establish publisher/build
  provenance when verified against the expected repository and workflow; checksums alone only
  verify bytes. Confirm the existing attestation verification path before claiming it is used.
- **Responsiveness:** nothing blocking on the UI thread; background work bounded, never overlapping;
  timers, runspaces and icons disposed. Idle CPU and memory measured.
- **Exit** stops only the tray: never Telegraf, HWiNFO, InfluxDB, Grafana, the broker or a benchmark.
- **Start at sign-in** as the intended user (not launched by SYSTEM into the session); one instance
  per user session. The installer may run elevated as a different admin: it must not assume its own
  HKCU belongs to the gaming user. Resolve the intended account by SID, offer an explicit choice
  when ambiguous, and validate that startup and single-instance controls are scoped to that user
  and session. The tray should refuse to run elevated. If an administrator deliberately selects
  another account, do not launch a tray under the administrator's token in that account's session.

## The broker (phases 2 to 4)

### Process

`scripts\Start-TrayBroker.ps1` (name provisional), started at boot by a project-owned scheduled task
under the chosen protected identity (provisionally SYSTEM). Task Scheduler is the **supervisor,
not the transport**: users cannot start, stop or change the task. Fixed absolute PowerShell and
script paths, fixed admin-protected working directory and module paths, no profiles (`-NoProfile`),
noninteractive execution, no user-writable configuration or dependency lookup, credentials only
from the project's protected credential source. Restart on failure with backoff, no overlapping
instances; explicitly configure a task lifetime suitable for a persistent server. Verify task
security descriptors and executable/dependency ACLs, not just task names. Do not accept
`$(Arg0)` or other Task Scheduler argument substitutions from users.

**Investigate least privilege during Phase 2**, before database handlers are implemented. Evaluate
whether a dedicated restricted local identity can access only its own database credentials,
benchmark/job state and audit files, host the pipe and run the task without administrator
membership, provisioning credentials or general service-control rights. Avoid granting access to
the entire SYSTEM-only credential store just to support the broker. If using a dedicated identity
requires a deliberately scoped exception to the existing credential ACL model, document and test
that change. Keep optional service control separate. If SYSTEM remains the practical initial
choice, record why, the residual risks, and a future migration path. Server authentication must
match the actual chosen identity; do not assume SYSTEM if the design changes.

The request inbox from the first proposal is **dropped**: moving a user-created file into a protected
folder does not make it trustworthy (open handles, hard links, junctions, replace races, ownership
not proving who wrote it).

### Transport: an authenticated local named pipe

`\\.\pipe\wintelefluxana-broker-v1`:

- **Local only:** created with `PIPE_REJECT_REMOTE_CLIENTS` through `CreateNamedPipe` (interop; the
  .NET Framework API used by Windows PowerShell has no option for it), plus an explicit deny for
  the NETWORK group in the pipe's access list.
- **First instance:** `FILE_FLAG_FIRST_PIPE_INSTANCE` on initial creation, so an existing pipe of
  that name (squatting) makes the broker fail loudly instead of sharing a name with an impostor.
  Keep at least one legitimate instance open for the entire normal broker lifetime, including
  listener/worker handoffs. Do not close the last instance between requests. Test startup, idle,
  reconnect and restart transitions. First-instance creation alone does not authenticate a server
  to its clients.
- **Explicit rights on both ends:** define the minimum server DACL and matching client desired
  access mask. `FILE_CREATE_PIPE_INSTANCE` shares a bit with `FILE_APPEND_DATA`; generic write
  and some convenient composite rights include it. Do not grant `GenericWrite`, `Write`,
  `ReadWrite` or `FullControl` blindly to clients. Test explicit data-read/data-write rights,
  only necessary attributes and synchronize rights, and `READ_CONTROL` if needed for server
  authentication. Do not grant `WRITE_DAC`, `WRITE_OWNER`, delete or instance creation. Test the
  .NET Framework `NamedPipeClientStream` constructor accepting `PipeAccessRights`; if it requests
  broader rights than intended or is unsuitable, use a reviewed native `CreateFile` wrapper.
  Verify the effective access masks, not just the enum names.
- **Who may connect:** SYSTEM, elevated administrators, and a local group created by the installer
  (provisional name `wintelefluxana Operators`), into which the installer offers to add the intended
  user. Never all of `BUILTIN\Users`. An existing group with that name that the installer did not
  create is not used and never deleted.
- **Client identity from the token, never from the message:** use identification-level client
  impersonation where sufficient. After reading a bounded message, acquire and inspect the actual
  client token for that message on the same thread; capture the user SID, enabled group memberships,
  elevation and impersonation level. Deny-only groups must not grant access. Do not pass an
  impersonated context across asynchronous runspace/thread transitions. If impersonation or token
  inspection fails, reject the request; never fall back to the process's SYSTEM identity. Always
  revert impersonation before authorization dispatch or privileged work. If reversion fails, fail
  closed and terminate the broker process (Microsoft's `RevertToSelf` guidance). Test the actual
  managed/native wrapper's failure behaviour. Reauthorize each request or use one request per
  authenticated connection. Membership in Administrators alone is insufficient for administrator
  operations: require an enabled administrator SID and appropriate elevated token.
- **Server identity (Phase 2 blocker):** the tray must authenticate the actual connected pipe before
  sending any operation or sensitive data. The proposed process check (`GetNamedPipeServerProcessId`,
  protected executable path and token identity) may be unavailable to a standard user:
  `OpenProcessToken` across accounts can require `SeDebugPrivilege`. Do not elevate the tray, grant
  it debug privilege, or weaken the check to a process name or PID. Investigate whether the OS-
  enforced owner/security descriptor of the connected pipe object can provide the required trust
  (e.g. `GetSecurityInfo` on the existing handle with `READ_CONTROL`, expected privileged owner SID,
  and verified DACL/instance-creation restrictions). This is a candidate to prove, not an accepted
  substitute yet; checking ownership here concerns authentication of a protected server object,
  not inferring who wrote a request file. If insufficient, investigate another authenticated local
  IPC mechanism or a protected-key challenge/response design with a reviewed trust anchor. Do not
  invent a custom authentication protocol casually. Fail closed if server identity cannot be
  established. Prove an unprivileged impostor cannot satisfy whichever check is selected.
- **Framing and limits:** versioned, length-prefixed messages; the length is checked before reading
  the body; strict UTF-8; bounded connect, read and write timeouts; a cap on clients and pending
  requests; a client that connects and sends nothing cannot block the broker. Use asynchronous or
  otherwise cancellable I/O with real deadlines on the supported runtime; do not assume setting
  `ReadTimeout` on a pipe implements a deadline. Bound header and body reads, response bytes,
  decoding depth, processing time and the number of waiting clients. Close failed connections.

### Requests

A small, typed protocol: `protocolVersion`, `requestId`, `action`, `parameters`. Unknown versions,
actions or fields, duplicate JSON keys (detected before parsing collapses them), wrong types,
oversized strings, out-of-range numbers, bad timestamps and unexpected nesting are refused. Define
byte order, framing length, allowed JSON types, property-name comparison rules (including case
variants), maximum depth and response/error schema. Use strict UTF-8 and reject duplicate keys
before `ConvertFrom-Json` or another parser can collapse them. Do not echo untrusted content or
raw privileged exceptions in responses.

Illustrative request (the caller identity is intentionally absent):

```json
{
  "protocolVersion": 1,
  "requestId": "60aa5ca2-55f8-4b24-8e78-936c9478b135",
  "action": "annotation.add",
  "parameters": {
    "title": "Changed GPU power limit",
    "text": "Reduced to 85%",
    "category": "hardware"
  }
}
```

Return a bounded structured success or failure with protocol version, request ID and a stable
error code where applicable. Only authorized result fields are serialized. Do not return a raw
PowerShell object, stack trace or arbitrary script output.

Never accepted from a client: commands, script or executable paths, output paths, credentials,
database URLs, queries, measurement or field names, environment variables, service or task names,
process ids, host names. Each action maps to a fixed handler. Existing CLI scripts are not exposed as
they are: the safe core is extracted into functions that both the CLI and the broker call. Use
fixed query templates, correctly escaped values, safe line protocol and explicit host constraints.
Do not interpolate untrusted strings into a PowerShell expression, query syntax, command line or
filesystem path. Escape annotation text appropriately at every rendering boundary (HTML, Markdown,
CSV and Grafana); do not treat accepted text as trusted markup.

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
  (it may need the gaming user's session); the first version uses the HWiNFO-sampled data. Use
  server-generated session IDs and timestamps, protected state and a maximum session/query duration
  (choose and test a suitable limit). Scope status and summaries to the initiating SID or an
  elevated admin; other operators may see only that the host is busy. Existing administrator CLI
  and broker operations must share a concurrency/ownership policy so they cannot corrupt the same
  session state.
- **Annotations:** `annotation.add`. Length limits, enumerated categories, server-side timestamp,
  line-protocol escaping, fixed measurement, rate limit, caller SID in the audit log. Annotation
  text stays untrusted wherever it is shown.
- **Incident summary** (later): a separate, deliberately small handler (counts, peaks, coverage,
  predefined findings, recent fixed window, this PC only). It retrieves less, rather than redacting
  a full report. No raw event messages, usernames, paths, serials, IP addresses, annotations,
  raw dumps or other hosts' data. Return explicit missing/failed evidence status; do not turn
  missing results into zero counts. Full reports and diagnostic bundles remain elevated CLI
  operations with a normal UAC launch from a trusted path if exposed in the tray.
- **Pause collection** (later, opt-in): maximum 30 minutes, automatic resume (also after a broker
  restart or reboot), who and why recorded, visible in the tray and on the dashboard. Repeated
  requests must not extend the pause indefinitely. Define an independently reliable expiry and
  recovery mechanism before enabling this capability; the tray exiting cannot prevent resume.
  Do not grant operators general service-control privileges. Audit intentional monitoring gaps.

### Robustness

Starting limits (to be checked against real behaviour): request 8 KiB; annotation title 128 and text
1,024 characters; 10 annotations per minute per user; one benchmark and one expensive query per PC;
incident window 60 minutes; 10 pending jobs; results kept 15 minutes. Rate limits per SID and overall,
not reset by reconnecting. Bound connection count, request/response size, execution and database
query duration, outstanding worker count, memory, result and audit storage. Set explicit limits
for these during the proof of concept. Reject excess work with a stable busy/rate-limit response;
back off on database failure. Cancellation must actually release resources. The collector is never
blocked by the broker.

Request ids are bound to the caller and the action: a retry after a lost response does not create a
second annotation or session; the same id with different parameters is refused. Longer operations
return a job id that only its owner (or an elevated admin) can read. Bind idempotency to the
caller SID, operation, canonical parameters and request ID, not just the supplied GUID. Persist
side-effect records where needed across restart; use stable database point identity and reconcile
ambiguous writes where practical. Test failure between database commit and local recording or
response. Do not promise exactly-once semantics where the database/state transition cannot be
made atomic. Expire idempotency records and results using documented bounded retention policies;
never let client-supplied paths or public outbox files become result storage.

Audit log (protected, rotated): time, caller SID, request id, operation, authorization and
execution outcome, duration, error category, broker version. Never credentials or full input text.
Audit authorization failures, rate-limit and validation failures, successful side effects, broker
startup/shutdown and unexpected errors. Bound audit growth and aggregate repetitive abuse events
so logging itself cannot become a disk-exhaustion mechanism. Protect audit and job state from
operator modification.

### Credentials

The broker uses the existing protected credentials and never returns them. Where the InfluxDB version
allows it, separate accounts: Telegraf (write), broker read, broker write, Grafana (read-only),
provisioning (admin), without claiming finer isolation than the InfluxDB version actually supports.
No credentials on child-process command lines, in inherited environment variables, IPC messages,
audit records or error messages: the broker calls PowerShell functions in its own process.
Do not read or use provisioning/admin database credentials for runtime operations. If the configured
InfluxDB version or remote deployment cannot provide suitable read/write credentials, disable the
affected broker operation with an actionable explanation rather than falling back to an admin
credential. Never return credentials even to elevated clients.

## Phase 2 security proof of concept

Build this independently of the database handlers. Use the actual supported Windows PowerShell
5.1/.NET Framework runtime, with the proposed native interop if required. A harmless `broker.version`,
`broker.capabilities` or `health.get` request is enough. The proof of concept must have no access
path to database credentials or database operations; do not install it by default in public builds.

### Required evidence

| Area | Acceptance criterion |
|---|---|
| Broker identity | Document the minimum required OS and file permissions; compare a restricted identity with SYSTEM. |
| Server authentication | An ordinary operator verifies the actual connected server without elevation or debug privilege; a fake server is rejected. |
| Explicit access masks | Authorized users connect and exchange framed data without acquiring instance-creation, ACL modification or ownership rights. |
| Local-only endpoint | A genuine remote connection fails; an unauthorized local account cannot connect. |
| Namespace ownership | A pre-existing impostor blocks startup safely; legitimate instances remain alive during normal listener transitions. |
| Caller authentication | Token user SID, enabled groups and elevation are accurate under different accounts, including split-token administrators. |
| Impersonation failure | Failed impersonation/token inspection rejects the operation; failed reversion terminates the broker; no privileged handler runs under an unverified token. |
| Bounded I/O | Slow, idle, malformed, oversized and disconnected clients cannot permanently block the listener or exhaust unbounded resources. |
| Task supervision | Non-admins cannot start, stop, replace or reconfigure the broker task or its code; restart after failure is bounded. |
| Lifecycle | Startup, orderly shutdown, rollback, restart and removal preserve the collector and unrelated resources. |

Use real standard-user, operator, unauthorized-user, non-elevated split-token administrator,
elevated-administrator and broker-identity processes. Attempt the operations directly, not just
through the UI. For failure branches that cannot safely be induced on a real system, combine
controlled fault injection with tests of the real API and document the distinction. If a hosted
runner cannot exercise a scenario, record it as pending and use an isolated Windows VM or physical
PC; a skipped security test is not a pass.

Record the Windows build, PowerShell/.NET versions, actual access masks, identity-check mechanism,
results and remaining limitations in [Verified so far](#verified-so-far). Do not add database
operations until all security-critical criteria are satisfied. If a candidate fails, record the
reason and select a safer implementation rather than granting more rights to the tray or accepting
unverified identity.

## Grafana: convenience and restricted setups

Already documented in [security](security.md) and [installation](installation.md): any Grafana user
who can query (an anonymous viewer too) can run their own read queries through the datasource, over
all collected telemetry, not only what the panels show. For the tray this means:

- **Convenience setup** (`-GrafanaAnonymous`, optionally `-GrafanaLan`): any process in the session
  (and with LAN access, any device on the network) can already read all telemetry through Grafana.
  The broker's read restrictions add little there; its write restrictions still matter.
- **Restricted setup** (Grafana sign-in required, anonymous access off): reduces unauthenticated
  access and makes the broker's narrow authorization useful. It does not guarantee that the broker
  is the only path to telemetry. Authenticated Viewers may still issue arbitrary datasource queries;
  an existing authenticated browser session or stored Grafana/API credentials may be usable by
  user-session processes. Review datasource permissions, accessible hosts and session handling.
  Do not equate Grafana authentication or read-only access with a query-level allowlist.

The installer explains this when the broker is offered, and never switches a signed-in Grafana to
anonymous on upgrade or repair. Preserve the recorded setting and regression-test both directions.

## Installation, upgrade and removal

- Provisional switches `-InstallTray` and `-InstallTrayBroker`, separate. Off for unattended installs
  unless given; the wizard offers the tray, and the broker separately with its explanation;
  operator pause off by default. Choices kept across upgrades; `-Switch:$false` respected.
  Enabling tray only creates no broker, pipe, operator group or additional privileged task.
  `-WhatIf` and `-GenerateOnly` retain their side-effect-free semantics. Explicit authorization
  and account selection are required for noninteractive broker installation.
- The manifest records: tray and broker installed or not, the broker task, the public settings file,
  the status folder, the operator group (and whether the installer created it), the sign-in start
  entry, the protocol version and the authorization policy. Record group SID and task identity,
  not merely display names; do not adopt a conflicting pre-existing group or task. Credentials
  never go in public files. Preserve the current manifest schema/migration guarantees.
- Upgrades go through the existing transactional installer: the broker is stopped and replaced as a
  unit, never left running against half-replaced scripts; rollback restores the previous tray and
  broker; a running tray survives an upgrade or is restarted in the correct unprivileged session.
  Preserve operator membership, Grafana authentication, session ownership, protocol compatibility
  and pending job state where safe. Validate ownership and protection before replacement. A failed
  upgrade must not leave a task pointing at missing, partially replaced or user-writable code.
- Uninstall removes only what the manifest says the project created: tray files and start entry,
  the broker task and process, status and job files, the public settings file, audit records per the
  existing data policy, and the operator group only if the installer created it. HWiNFO and its
  license are untouched. Remove group membership or startup entries only when recorded as managed
  by this installation. Never remove unrelated accounts, tasks, groups or user data. Stop and
  disable owned broker resources before removing their code. Define an explicit retention policy
  for diagnostic/audit data and active benchmarks.

## Testing

Mocked permission checks are unit tests only. The security boundary must be tested with distinct
real Windows identities (standard user, operator, unauthorized user, non-elevated administrator,
elevated administrator, SYSTEM or the selected broker identity), on a Windows runner where feasible
and an isolated real Windows installation. The following checklist is self-contained; no external
review transcript is needed. Track each test as passed, failed, skipped or pending, with evidence.

### Phase 1: tray and public status

- [x] Real Telegraf output contains only approved measurements, field/tag keys and values; synthetic
  secret and unexpected-tag sentinels are absent, including after rotation and failure.
- [ ] Ordinary users can read but not modify, replace, redirect or delete public status/settings.
- [x] Bounded tail reads tolerate rotation, partial JSON, stale/missing files, counter resets and
  service restarts without blocking the collector.
- [x] InfluxDB outage is not reported as healthy merely because file output succeeds; empty buffer
  and unavailable evidence are handled honestly.
- [ ] Tray runs as intended user without elevation, including alternate-admin installation and
  multiple sessions; one instance per session; no additional privileged broker for tray-only mode.
- [ ] UI remains responsive during timeout/failure; no overlapping timer work; clean shutdown;
  tray exit does not change collection or benchmark state.
- [ ] Dashboard links are validated; Settings launches only the protected trusted installer with
  normal UAC; update checks cannot initiate install or execute release content.
- [ ] Fresh install, upgrade, repair, rollback and uninstall preserve unrelated resources and
  HWiNFO; unattended defaults, `-WhatIf` and `-GenerateOnly` behave correctly.

### Phase 2: IPC security and authorization

- [ ] Complete every [proof-of-concept acceptance criterion](#phase-2-security-proof-of-concept).
- [ ] Verify the actual client and server access masks; no generic write, competing pipe instances,
  ACL/owner changes or spoofed server identity are possible for an ordinary caller.
- [ ] Remote and unauthorized local clients are rejected. Check group removal/token-refresh
  behaviour; document that existing logon tokens may retain membership until refreshed.
- [ ] JSON cannot forge caller SID, enabled group membership or elevation. Deny-only admin groups
  never grant privilege. Non-elevated administrators cannot call admin-only handlers.
- [ ] Same-thread impersonation and reversion are validated; fail closed on token or reversion
  errors; no authorization fallback to SYSTEM.
- [ ] Reject unsupported versions, actions, unknown or duplicate/case-variant keys, malformed
  UTF-8, invalid frame lengths, types, nesting, timestamps, IDs and out-of-range parameters.
- [ ] Partial messages, idle clients, lost connections, simultaneous clients, request floods,
  oversized responses and broker restarts remain bounded.
- [ ] Broker/task/modules/state/audit files and replaceable ancestors are protected, including
  reparse-point and unexpected-directory cases. Never test destructive paths outside isolated data.
- [ ] Unauthorized users cannot manage the broker task; lifecycle removes only recorded resources.
- [ ] No database actions or credentials exposed before the acceptance gate passes.

### Phases 3–4: operations and resilience

- [ ] Fixed handlers reject arbitrary commands, paths, queries, hosts, measurement names, PIDs,
  database destinations, credentials and other unsupported parameters.
- [ ] Benchmark ownership, status visibility, concurrent CLI/broker usage, one active session,
  interrupted session recovery and bounded queries work across restarts.
- [ ] Annotation escaping, rendering safety, per-user/global rate limits and cardinality limits.
- [ ] Duplicate IDs are idempotent; same ID with changed parameters rejected; retry after lost
  response and ambiguous write handled according to documented guarantees.
- [ ] Only job owner or elevated admin can read its result; no arbitrary output paths or public
  response files; retention and storage limits work.
- [ ] Restricted incident summary is local-only and bounded, contains only allowed aggregates,
  and accurately reports missing evidence. Full report/export denied to an operator.
- [ ] Database outage/slow query/timeout does not hang tray, block collector or leak credentials.
- [ ] Optional pause is off by default, limited, auditable and reliably resumes after expiry,
  broker failure or reboot; repeated requests cannot create an indefinite pause.
- [ ] Authenticated/anonymous Grafana modes and LAN exposure preserve intentional user settings.

### Performance and release validation

Measure idle tray and broker CPU, working set, status-file writes, polling, request latency,
operation overhead, audit growth, and effects on actual gaming FPS/frame times. Compare against
existing monitoring without tray/broker. Exercise release ZIP install, optional feature upgrade and
removal on a clean machine. Report actual results and variance; do not invent performance numbers.
Use measurements to decide whether PowerShell is lightweight enough. CI must distinguish real
integration results from mocks and unavailable physical tests.

## Phases

1. **Tray only, no broker:** health from the status file, HWiNFO status, links, version, update
   check, elevated Settings, start at sign-in, optional install and removal.
2. **Broker foundation (conditional):** first complete the security proof of concept and service
   identity investigation. Then implement the protected startup task, local-only authenticated
   pipe, operator group, protocol, authorization, limits, audit log and installer integration;
   only `broker.version`, `broker.capabilities` and `health.get`. Real-identity security acceptance
   tests must pass before any database operation is added.
3. **Benchmarks and annotations** through the broker (HWiNFO-sampled data first).
4. **Restricted incident summary** and optional bounded pause.
5. **Measurement, end-to-end validation, docs, screenshots, packaging.**

Each phase is complete only when tested on real Windows, not when mocked tests pass. The roadmap is
updated as phases land. Phase 1 is approved for implementation; Phase 2 is approved in principle
only, not approved for production deployment yet. Phases 3–5 follow their dependencies.

### Documentation and completion report

Update README, installation, security, operations, troubleshooting, benchmark, incident,
performance, development and roadmap documentation as applicable. Add a user-facing tray guide
and a separate protocol specification if the implementation warrants it. Document operator
permissions, same-user malware limitations, Grafana exposure, pause/expiry, audit retention,
update behaviour, HWiNFO Free/Pro limitations and measured overhead. Include actual screenshots
when available. Keep release packaging and tests aligned with optional components.

For each phase, report implemented changes, design deviations and rationale, actual Windows API
behaviour, authorization and lifecycle tests, CI results, performance evidence, unresolved issues
and remaining physical-machine validation. Do not mark security-critical items complete from mocks
alone. Review the roadmap's outstanding items rather than adding unrelated features.

## Verified so far

Maintainer observations recorded in the original design, on Windows 11, Windows PowerShell 5.1,
.NET Framework 4.x and Telegraf 1.40.4, dated 2026-12-08 (not independently rerun by the reviewer):

- `NamedPipeServerStream` accepts a `PipeSecurity`, and `RunAsClient` and
  `GetImpersonationUserName` exist. `PipeOptions` offers only `None`, `Asynchronous` and
  `WriteThrough`: no reject-remote or current-user option, hence the `CreateNamedPipe` interop.
- `PipeAccessRights` lists `CreateNewInstance` as its own right (hence explicit client rights).
- Telegraf 1.40.4's file output has `rotation_max_size` and `rotation_max_archives`.
- Anonymous Grafana's datasource-query exposure is already documented.

Follow-up review findings from published documentation, not runtime validation:

- Microsoft documents named-pipe ACLs, the overlap between generic write and instance creation,
  and security descriptor retrieval via `GetSecurityInfo`. Explicit client access rights are
  available through a .NET Framework `NamedPipeClientStream` overload. The selected exact access
  masks and local IPC implementation remain to be proven on Windows.
- Cross-account process-token inspection may require debug privilege. A non-elevated server
  authentication solution is still a Phase 2 blocker. The connected pipe's security descriptor
  is one candidate to investigate, not yet a verified mechanism.
- Microsoft directs applications to terminate if `RevertToSelf` fails. Validate the actual
  interop/managed failure behaviour and thread affinity.
- Telegraf documents `fieldinclude`/`taginclude` as key filters and `tagpass` as metric selection.
  The exact safe fields/tags and their values still require a pinned-version output test.
- PowerShell Authenticode signing is possible without a compiled application.

2026-12-09, phase 1 implementation (Windows 11, Windows PowerShell 5.1 and PowerShell 7.7, Telegraf 1.40.4):

- Telegraf's `internal` input tags include `host`, `version`, `go_version` and every global tag;
  `internal_agent` sums all outputs, so it cannot tell InfluxDB from the status file. The status
  output therefore keeps `fieldinclude`/`taginclude` allow-lists at output level, and health uses
  `internal_write` per output (`output=influxdb...`) and `internal_gather` per input alias.
- 2.0 (2026-12-28): with the 2.0 collector the output also passes `wtf_collector_health` (tag `source`; fields `readings`,
  `written`, `errors`, `poll_ms`, `state`). The same kind of test proves that its other tags and fields, and `wtf_sensor`,
  stay out; without the collector the lists are the 1.x ones.
- A test runs the real Telegraf binary with sentinel host, database, credentials and global tag,
  an unreachable InfluxDB output and a 2 KB rotation size: every file, including the rotated one,
  holds only the allowed measurements, tag keys and numeric fields, no sentinel, and the InfluxDB
  output's errors are visible (tests/Tray.Tests.ps1).
- Health logic: stale, missing, partial-line, rotated and future-dated input; counter resets give
  "unknown"; an InfluxDB outage with a working file output is "degraded" (unit tests).
- The tray started as a standard user (`runas /trustlevel:0x20000`): one process, a second launch
  exits; idle CPU 0.062 s over 60 s (0.0065 % of 16 logical CPUs), working set about 140 MB.
- The install lifecycle test (CI) adds the tray through an upgrade and checks Users read / admins
  change on both folders, a not-elevated sign-in task, the health a tray would show from the real
  service, survival of a rolled-back upgrade, removal with `-Tray:$false`, and removal by uninstall.

No broker implementation or privilege-boundary test is established yet. Append dated evidence as work progresses; do not change proposals to verified facts
without corresponding test results.

## Decisions that differ from the review

The original design adopted the first review's central recommendations: separate tray/broker
installation, no writable request inbox and authenticated local IPC. The follow-up review adds
an explicit Phase 2 gate, moves least-privilege evaluation into that gate, corrects field/tag
filtering and Grafana wording, and retains script signing as future work. The exact IPC identity
verification mechanism is intentionally not finalized. Record implementation deviations and their
rationale here rather than silently weakening a requirement.

**2026-12-09, pause and resume in phase 1.** Pausing and resuming collection was
added before the broker, as an elevated launch through UAC, the same way as Settings: the tray starts
`Set-Collection.ps1` from its admin-only folder only after `Find-TrayPathProblem`, and passes only
the action (`Pause`/`Resume`); the script takes every path from
`tray.json` next to it and the install manifest. Nothing privileged runs in the background, so the
phase 1 boundary holds; the cost is a UAC prompt per action, which the broker can remove later
without changing the menu. Whether a pause outlasts a restart is an install setting (below).
The paused span is written by Telegraf itself (`Get-CollectionEvent.ps1`, `inputs.exec`), so the
elevated script never handles InfluxDB credentials.

**2026-12-09, Settings is one item; "stay paused" is an install setting.** The
tray's **Settings...** opens the installer (`install.ps1 -ChangeSettings`, elevated through UAC after
the same path check) at "change the settings of this install", pre-filled from the manifest and
applied as an upgrade. "Stay paused after a restart" moved there from a tray-only preference: it
is recorded in the install manifest (`resumeAfterRestart`, default false, so a pause lasts until
Resume), which `Set-Collection.ps1` reads elevated. The tray no longer passes a restart flag, so
the elevated script's only input from the user session remains the action.

**2026-12-09, benchmarks from the tray ahead of the broker.** Starting and
stopping benchmark sessions, planned for phase 3 through the broker, was added the same way as
pause: an elevated launch through UAC, no background service and no IPC. The tray starts
`Invoke-TrayBenchmark.ps1` from its admin-only folder after `Find-TrayPathProblem`. Its only input
is the action and one request (name, notes, game process name, length, delay) as base64 JSON, so
nothing needs quoting; the elevated script decodes and validates it again with the same function
the tray uses (`Test-TrayBenchmarkRequest`: lengths, one line of text, a bare process name, ranges).
It runs the benchmark scripts from the setup folder recorded in `tray.json`, only if that folder
passes the same admin-only check. The sessions live in the user's profile (shared with the CLI)
when the elevated process is the tray's account (an administrator approving a prompt for their own
account); it refuses links in `%LOCALAPPDATA%\wintelefluxana` before writing there. When another
administrator approved the prompt (a standard account's tray), it writes in no profile: the sessions
and the outcome go to `%ProgramData%\wintelefluxana\users\<SID>` (`Initialize-TrayUserStore`: admin-only,
read for that account, no links), which the tray reads beside the profile.
(Since 2.0.1 every elevated benchmark uses that store, also when the tray's own account approved the prompt and when
`Start-Benchmark.ps1` runs elevated by hand: the account's other programs can change its profile. Sessions in the
profile are only read.)
Session state is the existing atomic session file, so the tray restores it after a tray restart,
reboot or crash; a running session older than the last boot is offered for finishing as
`interrupted`. A timed session keeps one elevated, hidden PowerShell waiting for its length; it
accepts no input. Deviation from this design: phase 3 actions before phase 2; mitigated by keeping
the phase 1 boundary (no privileged listener). Exact PresentMon capture was CLI-only then; sessions from
the tray capture frames too now ([tray](tray.md#benchmarks)).

## Open questions

| Phase | Question / required resolution |
|---|---|
| 1 | Which internal fields and tags are safe to expose? Inspect values in actual Telegraf 1.40.4 output and establish `fieldinclude`/`taginclude` plus regression tests. |
| 1 | Which sign-in startup mechanism safely targets the intended user when the installer uses another admin account? Test per-user task or Run key and Fast User Switching. |
| 1 | Is the installed Settings launcher and all its dependencies protected from user modification? Confirm the actual installed layout. |
| 2 — blocker | Can a non-elevated client authenticate the actual pipe server? Evaluate process-token inspection, OS-enforced pipe ownership/DACL or another trustworthy mechanism. No debug privilege or name-only check. |
| 2 — blocker | Which explicit server and client access masks permit I/O without instance creation or security descriptor modification? Test .NET Framework/native APIs. |
| 2 — blocker | Does identification-level impersonation support the required token checks on this runtime? Prove same-thread inspection and fail-closed reversion. |
| 2 — blocker | Can a restricted broker identity replace SYSTEM without broad access to the existing credential store? Document the decision and minimum rights. |
| 2 | How is the broker task security descriptor set and verified? Test actual Task Scheduler permissions, including inability of users to run or modify it. |
| 2 | How is operator membership refreshed or revoked? Document logon-token lifetime, reconnect/relogon behaviour and limits of immediate revocation. |
| 2 | What exact connection, worker, request/response and timeout limits work on PowerShell 5.1? Validate cancellation and bounded resources. |
| 3 | How do CLI and broker share session locking and idempotency across process failure and InfluxDB retries? |
| 4 | What independent expiry mechanism guarantees recovery from a bounded pause if the broker fails? Keep operator pause disabled until validated. |

## References

Official documentation for implementation and validation. Verify API availability on the actual
supported Windows/.NET Framework/PowerShell versions; current .NET examples may not apply to 5.1.

- [Named Pipe Security and Access Rights](https://learn.microsoft.com/en-us/windows/win32/ipc/named-pipe-security-and-access-rights)
- [Named Pipe Open Modes](https://learn.microsoft.com/en-us/windows/win32/ipc/named-pipe-open-modes)
- [CreateNamedPipeW](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-createnamedpipew)
- [NamedPipeClientStream constructors (.NET Framework 4.8.1)](https://learn.microsoft.com/en-us/dotnet/api/system.io.pipes.namedpipeclientstream.-ctor?view=netframework-4.8.1)
- [GetNamedPipeServerProcessId](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-getnamedpipeserverprocessid)
- [OpenProcessToken](https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-openprocesstoken)
- [GetSecurityInfo](https://learn.microsoft.com/en-us/windows/win32/api/aclapi/nf-aclapi-getsecurityinfo)
- [Impersonating a Named Pipe Client](https://learn.microsoft.com/en-us/windows/win32/ipc/impersonating-a-named-pipe-client)
- [RevertToSelf](https://learn.microsoft.com/en-us/windows/win32/api/securitybaseapi/nf-securitybaseapi-reverttoself)
- [Task Scheduler security hardening](https://learn.microsoft.com/en-us/windows/win32/taskschd/security-hardening)
- [PowerShell about_Signing](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_signing?view=powershell-5.1)
- [Telegraf metric filtering](https://docs.influxdata.com/telegraf/v1/configuration/filtering/)
- [Telegraf file output](https://docs.influxdata.com/telegraf/v1/output-plugins/file/)
- [Grafana security configuration and datasource permissions](https://grafana.com/docs/grafana/latest/setup-grafana/configure-security/)
