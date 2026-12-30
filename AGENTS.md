# Notes for coding agents

Read [CONTRIBUTING](.github/CONTRIBUTING.md) and [development](docs/development.md) first; this
file adds what agents tend to miss.

- **Product facts live here, once.** The project website takes requirements, commands, defaults,
  menu names, compatibility, verification status, docs and screenshots from each release's
  `website-content-<version>` assets, built from [`website/content.json`](website/content.json)
  and the docs ([website content](docs/website-content.md)). When a change is visible to users
  (a feature, default, parameter, menu or wizard label, requirement, compatibility or verification
  claim), update the docs and `website/content.json` in the same pull request. Every claim there
  quotes its doc or code (`source.quote`, verbatim); `Test-WebsiteContent` and the **Website
  content** CI check fail when a quote, default, parameter, label, pinned version or screenshot
  hash no longer matches. Internal fixes need no content change.
- **Never add a second copy of a fact.** No product text in the website repository, no
  hand-typed version numbers or download URLs (the export derives them), no new doc that restates
  another.
- **Screenshots** are reviewed before use: no host or user names, paths, addresses, serial
  numbers, URLs or tokens. A changed image needs a new review entry and hash in
  `website/content.json`, with `review.owner.status` back to `pending`.
- **Releases.** A change to `src/VERSION` releases on merge; from 1.14.0 on the release then waits
  for two approvals ([the signed package](docs/development.md#the-signed-package)). Docs-only and
  `website/`-only changes need no version bump and build no release.
- **Do not** add credentials, cloud permissions or write access to other repositories to this
  repository's workflows, and do not change the website repository from here. Two exceptions, both
  signing with Azure Artifact Signing behind the `release-signing` environment:
  [`signed-msi.yml`](.github/workflows/signed-msi.yml) signs a release's scripts, `wintelefluxana.exe`,
  `Wtf.Collector.exe` and Windows Installer package, and nothing else
  (`tests/ReleaseSigning.Tests.ps1` holds its shape), and
  [`sign-collector.yml`](.github/workflows/sign-collector.yml) signs the 2.0 collector through its
  `sign` job and does nothing else in Azure ([signing](docs/development.md#signing-the-20-collector);
  `tests/CollectorSigning.Tests.ps1` holds its shape). Do not give any other workflow, job or
  environment that identity, and do not widen these two. `sign-collector.yml` is on `master` as well
  only because GitHub starts manual workflows from the default branch; its jobs run on `2.0-beta`
  only. Keep the copies identical.
- Run `.\tests\Invoke-Tests.ps1 -Analyze` before opening a pull request.
