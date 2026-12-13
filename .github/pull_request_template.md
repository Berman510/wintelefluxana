## What and why

<!-- What changes, and which problem it solves. Link issues. -->

## How it was tested

- [ ] `.\tests\Invoke-Tests.ps1 -Analyze` passes
- [ ] Integration tests (`.\tests\Invoke-Integration.ps1`) if InfluxDB/Grafana interaction changed
- [ ] Tried on real hardware (which?) / synthetic data only

## Checklist

- [ ] No secrets, host names, serial numbers or personal data in code, fixtures or screenshots
- [ ] Docs updated (`docs/`, README if user-facing) and `docs/roadmap.md` if a roadmap item moved
- [ ] User-facing change: `website/content.json` updated to match ([website content](../docs/website-content.md)); not needed for internal fixes
- [ ] Dependency changes go through `dependencies.json` (version, URL, SHA-256, license)
- [ ] Installer changes keep `-WhatIf` side-effect free and only touch what the manifest records
