---
name: docs-maintenance
description: Use when a WTFA change is visible to users (feature, default, parameter, requirement, compatibility, menu/wizard label, verification claim) or when editing README, docs/, release notes or website/content.json.
---

# Docs maintenance

- Facts live once (`AGENTS.md`). The website takes its text from `website/content.json` plus the docs; every claim there quotes its source verbatim (`source.quote`). Run `Import-Module ./tools/WebsiteContent.psm1; Test-WebsiteContent -Repo . -Schema` after any docs or content change; the **Website content** check enforces it.
- Where things go: installation steps and parameters `docs/installation.md`; storage contract `docs/data-model.md`; sensor tables `docs/sensor-mapping.md` (generated, kept current by tests); features `docs/features.md`; status and plans `docs/roadmap.md`; security model `docs/security.md`; troubleshooting `docs/troubleshooting.md`.
- Document verified behavior only. Say what was checked and on what (for example "checked on InfluxDB 1/2/3 by the integration test"); mark pre-release (2.0) behavior as such.
- Internal fixes need no docs change. Do not restate a fact in a second document; link to it.
- Neutral wording: what the software does, not who asked for it.
- Release notes carry a "### User-facing changes" list: in `docs/release-notes-<version>.md`, which the release build includes (needed for a major version), or added with `gh release edit`.
- Screenshots need a review entry and hash in `website/content.json`; no host names, user names, paths, serials, URLs or tokens.
