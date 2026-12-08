# Security policy

## Reporting a vulnerability

Please **do not open a public issue** for a security problem. Use GitHub's private
[security advisory form](https://github.com/Berman510/wintelefluxana/security/advisories/new)
for this repository, with:

- what an attacker could do, and under which conditions (local user, network, malicious file...),
- the steps or a proof of concept,
- the version (`VERSION` file in the release ZIP, or the commit).

You should get an answer within 7 days. Fixes are released through the normal automatic release
process; the advisory is published once a fixed release is available.

## Supported versions

Only the latest release is supported. Upgrade with `.\install.ps1 -Upgrade`.

## Scope

In scope: the scripts in this repository, the generated Telegraf configuration and dashboard, the
release ZIP and how it is built. Third-party components (Telegraf, the HWiNFO plugin, HWiNFO,
InfluxDB, Grafana) should be reported to their projects; tell us too if our pinned version is
affected, so we can update [`dependencies.json`](../src/dependencies.json).

How the project handles privileges, credentials and downloads: [docs/security.md](../docs/security.md).

## Never post secrets

When reporting anything (security or not), never include your `telegraf.conf` from
`C:\ProgramData\wintelefluxana`, InfluxDB passwords or tokens, Grafana tokens, or unredacted
hardware profiles (drive serial numbers). Use `-Redact` on the profile and incident-report scripts.
