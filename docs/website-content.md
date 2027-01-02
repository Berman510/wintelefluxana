# Website content

The project website is built in a separate repository. It takes every product fact it shows
(requirements, install commands, defaults, menu names, compatibility, verification status, docs and
screenshots) from a **published release of this repository**, not from its own copy. This page is
the contract between the two: what this repository publishes, how the website finds and checks it,
and how it must be shown.

## Contents

- [Who owns what](#who-owns-what)
- [What a release publishes](#what-a-release-publishes)
- [website/content.json](#websitecontentjson)
- [The Documentation section](#the-documentation-section)
- [How the content is checked](#how-the-content-is-checked)
- [Finding and verifying the content of a release](#finding-and-verifying-the-content-of-a-release)
- [Rendering requirements](#rendering-requirements)
- [Changing product content](#changing-product-content)
- [Docs-only and website-only changes](#docs-only-and-website-only-changes)
- [Migration](#migration)
- [Duplication review (2026-12-12)](#duplication-review-2026-12-12)

## Who owns what

| Content | Owner | Where |
|---|---|---|
| Product facts: requirements, platforms, install paths, commands, defaults, uninstall options, tray menu, exit codes, capabilities, verification status | this repository | [`website/content.json`](../website/content.json), each fact quoting the doc or code it comes from |
| Versions, download URLs, pinned components and their licenses | this repository, derived | generated at release from `src/VERSION` and `src/dependencies.json` (`derived.json`); never typed by hand |
| Technical documentation | this repository | `README.md`, `docs/*.md` |
| Screenshots, with provenance and review status | this repository | `docs/images/*.png`, recorded in `website/content.json` |
| Beginner presentation: page layout, wording around the facts, navigation, glossary | website repository | its pages, which take facts from the content above rather than restating them |
| Hosting, privacy policy, analytics and site operations | website repository | unchanged |

No new fact is typed in two places. If the website needs a fact that is not in `content.json`, it is
added here (with its source), in the pull request that changes the product.

## What a release publishes

Each release from 1.13.0 publishes three more assets next to the package, built by
[`tools/Build-Release.ps1`](../tools/Build-Release.ps1):

| Asset | What it is |
|---|---|
| `website-content-<version>.zip` | Everything the website may use, under one folder `website-content/`: `content.json`, `content.schema.json`, `derived.json`, `README.md`, `LICENSE`, the docs `content.json` lists, and its screenshots. Nothing else: no scripts, configuration, test data or diagnostics. Text files have LF line ends; entries are in a fixed order with a fixed time, so the bytes depend only on the files and the version. |
| `website-content-<version>.zip.sha256` | Its SHA-256, in `sha256sum` format. |
| `website-content-<version>.manifest.json` | Which release and commit it came from, and the SHA-256 and size of every file in the ZIP, with each screenshot's provenance and review status. |

The ZIP and the manifest carry a [build provenance attestation](security.md) from the release
workflow, like the package. The release checks that its rebuilt website ZIP is byte-for-byte the
one the CI run of the same tree built, as it does for the package. Only files matching
`content.json`, `content.schema.json`, `derived.json`, `README.md`, `LICENSE`, `docs/*.md` and
`docs/images/*.png` can enter it; the export refuses anything else, and anything over 5 MB.

Why a release asset rather than reading the Git tag: an asset is attested by the release workflow,
lists exactly what may be used, and has a hash for every file, so the website can prove what it
renders. A tag can be moved, carries no attestation, and exposes the whole tree (scripts,
fixtures, tools), which the website would then have to filter itself.

### Example manifest

Shortened (most files and screenshots left out) from a local export of this branch as version
1.12.3; a real release has its own commit and hashes:

```json
{
  "schema": 1,
  "kind": "wintelefluxana-website-content",
  "contentSchema": 1,
  "appVersion": "1.12.3",
  "tag": "v1.12.3",
  "sourceCommit": "fdd07ad2487bfd89325d34eaeccab2f6721a762c",
  "contentRevision": 0,
  "archive": {
    "name": "website-content-1.12.3.zip",
    "sha256": "b1e40c267f08368fb5f47b80a4ec902a6918f0ef502f5e1415d3e3291c7b0676",
    "bytes": 2355721,
    "root": "website-content/"
  },
  "files": [
    {
      "path": "LICENSE",
      "sha256": "3f8db397f9c154b660bf3c58c8feeea46a970dff9583748b05a80744011b3b2b",
      "bytes": 1065,
      "mediaType": "text/plain"
    },
    {
      "path": "content.json",
      "sha256": "f9377f315174103b6c9c362bc32b8ab884eb2a5d7a240e9cd150e9a7c9dbf52e",
      "bytes": 39654,
      "mediaType": "application/json"
    },
    {
      "path": "docs/images/cpu.png",
      "sha256": "25f6f7696b84453fe9b19270cfae494a7524b8336d936f46163c8b419d960923",
      "bytes": 247822,
      "mediaType": "image/png"
    }
  ],
  "screenshots": [
    {
      "path": "docs/images/cpu.png",
      "sha256": "25f6f7696b84453fe9b19270cfae494a7524b8336d936f46163c8b419d960923",
      "provenance": {
        "kind": "owner-live-dashboard",
        "description": "The owner's live Grafana dashboard in kiosk mode (host picker and title hidden), cropped to whole rows."
      },
      "review": {
        "agent": {
          "status": "reviewed",
          "date": "2026-12-12",
          "notes": "Same bytes as the website's assets/img/live-cpu.png, reviewed for host names, user names, paths, addresses, serial numbers, URLs and tokens (none found). Shows hardware models, game names and dates."
        },
        "owner": {
          "status": "approved",
          "date": "2026-12-12"
        }
      }
    }
  ],
  "documentation": {
    "baseUrl": "https://github.com/Berman510/wintelefluxana/blob/v1.12.3/",
    "sourceUrl": "https://github.com/Berman510/wintelefluxana/tree/fdd07ad2487bfd89325d34eaeccab2f6721a762c"
  },
  "compatibility": {
    "contentSchema": 1,
    "rule": "A consumer accepts only content schemas it knows. Additive fields keep the schema number; a renamed, removed or re-typed field increases it."
  }
}
```

`derived.json` holds `appVersion`, `tag`, `docsBaseUrl`, the release's `downloads` (ZIP,
checksum, `get.ps1`) and `pinnedComponents` (name, version, license, homepage), all generated.

## website/content.json

Defined by [`website/content.schema.json`](../website/content.schema.json) (JSON Schema 2020-12,
schema 1). Sections:

| Section | What | Checked against |
|---|---|---|
| `product` | name, repository, license, tagline, summary | its quote in README |
| `requirements` | what a user needs | quotes; `docs` links resolve to a heading |
| `thirdParty` | HWiNFO64, LibreHardwareMonitor, PawnIO: vendor, whether it is needed, not bundled, 12-hour free limit, license note, links | quote in README |
| `platforms` | supported and planned platforms; tested pinned versions | quotes; `pinned` equals `src/dependencies.json` |
| `installPaths` | setup's three choices, which one is recommended, for whom | the exact label and description in `src/app/Wtf.Wizard/Wording.cs` (setup window) and `src/scripts/Install-Wizard.ps1` (console) |
| `commands` | copy-paste commands with their purpose and whether they need an elevated window | the quoted doc contains the text; every `-Parameter` exists in the named script (PowerShell's parser) |
| `defaults` | default settings | parameter defaults read from the script's `param` block; behaviour defaults by quote |
| `uninstallOptions` | what uninstall removes or keeps, and the flag that changes it | quote of the table row in installation.md |
| `trayMenu` | tray menu items and submenus | the exact label in `src/app/Wtf.Tray/TrayMenu.cs` |
| `exitCodes` | installer exit codes worth explaining | quotes |
| `capabilities` | feature cards: title, summary, `available` / `optional` / `planned`, docs link | quotes; links |
| `verification` | what has been tested on real hardware and in CI | quotes of operations.md and performance.md |
| `roadmap` | the website's roadmap lists: `recent`, `next` (priority order), `later`; one-line items `{text, source}` | quotes of roadmap.md; text rules below |
| `compatibility` | the website's compatibility tables `pc`, `software`, `stack`: rows `{item, level, label, notes, source}`, `level` `ok` (tested), `partial` (automated tests, recorded or synthetic data) or `none` (untested or expected) | quotes of operations.md, for the Linux edition also linux.md; text rules below |
| `screenshots` | file, SHA-256, alt text, provenance, agent and owner review | the file's bytes hash to the recorded value |
| `docs` | the docs the website may link to or render; those with `site` are the pages of its [Documentation section](#the-documentation-section) | tracked, allowed paths, each listed once; every guide is on the website or known not to be |

Text in `roadmap` and `compatibility` is one line (no line breaks, control or direction characters),
with inline `**bold**`, `` `code` `` and Markdown links only, whose target is
`docs/<name>.md#anchor`, `README.md#anchor` (the heading must exist) or
`https://github.com/Berman510/wintelefluxana/...`. No raw HTML, no stray `*`, `` ` ``, `[` or `]`.
Labels have no links. Links point to docs, never to website pages: the website maps them.

Every claim carries `source: { file, quote }`. The quote must appear in that file (whitespace and
line wrapping aside), and the file must be a shipped doc or the code that implements it. A quote is
the evidence, not the website text: the website shows `text`, `summary` or `meaning`, written for
beginners, and the quote proves the fact behind it is still what the product does.

## The Documentation section

The website shows the guides of this folder as pages of its own, made from the Markdown files. Which ones, in which order and
under which heading is decided in one place: the `docs` list of `content.json`.

```json
{ "path": "docs/alerting.md", "title": "Alerting",
  "site": { "group": "Analyze", "description": "Get a message when a part runs hot or readings stop." } }
```

- `group` is `Set up`, `Use`, `Analyze`, `Reference` or `Releases`. Within a group the order is that of the list.
- `description` is one line for the overview page, up to 160 characters.
- **A new guide** needs an entry with `site`. Without one the check fails and names the file, so a guide cannot be forgotten.
  A page for people who work on this project is added to `NotOnSiteRx` in `tools/WebsiteContent.psm1` instead.
- **A changed guide** needs nothing more. The website describes released versions, so it shows the change with the next release:
  it takes that release's content, makes the pages again, and proposes them in a pull request of its own.
- A link from one guide to another stays on the website. A link to a page that is not there goes to GitHub, at the release's tag.

## How the content is checked

[`tools/WebsiteContent.psm1`](../tools/WebsiteContent.psm1) `Test-WebsiteContent` returns every
inconsistency (empty = consistent). It runs:

- in the **Website content** CI job on every pull request, also docs-only ones, because a doc edit
  can break a quote (a required check);
- in `Build-Release.ps1`, which refuses to export inconsistent content, so no release can ship it;
- in the Pester suite (`tests/WebsiteContent.Tests.ps1`), with negative cases for each check.

Run it locally:

```powershell
Import-Module .\tools\WebsiteContent.psm1
Test-WebsiteContent -Repo $PWD -Schema      # -Schema needs PowerShell 7
```

What it cannot check: whether a summary is a fair paraphrase of its quote. That is review, as for
any doc. What it does check is that the facts a summary rests on (labels, defaults, parameters,
versions, screenshots) are still true of the code.

## Finding and verifying the content of a release

For the website repository, with its own read-only `GITHUB_TOKEN`; this repository gets no
credentials or write access to it.

1. **Which release.** `gh release view --repo Berman510/wintelefluxana --json tagName,isDraft,isPrerelease`
   gives the latest published release (drafts and prereleases are never "latest"). Use its tag
   `vX.Y.Z`. To pin, use an exact tag instead.
2. **Download** `website-content-X.Y.Z.manifest.json`, `website-content-X.Y.Z.zip` and its
   `.sha256` from `https://github.com/Berman510/wintelefluxana/releases/download/vX.Y.Z/`.
   A release before 1.13.0 has none: keep the current manual content.
3. **Attestation.**
   ```
   gh attestation verify website-content-X.Y.Z.zip --repo Berman510/wintelefluxana --signer-workflow Berman510/wintelefluxana/.github/workflows/release.yml
   gh attestation verify website-content-X.Y.Z.manifest.json --repo Berman510/wintelefluxana --signer-workflow Berman510/wintelefluxana/.github/workflows/release.yml
   ```
4. **Hashes and identity.** The ZIP's SHA-256 equals `archive.sha256` and the `.sha256` file;
   `kind` is `wintelefluxana-website-content`; `appVersion` is `X.Y.Z` and `tag` is `vX.Y.Z`;
   `git ls-remote https://github.com/Berman510/wintelefluxana refs/tags/vX.Y.Z^{}` (or the tag
   itself when it is lightweight) gives `sourceCommit`.
5. **Schema.** `contentSchema` is one the website's renderer knows (1). Otherwise stop and keep the
   last good content: never render a schema it does not know.
6. **Files.** Extract; the ZIP holds exactly the paths in `files`, all under `website-content/`,
   with no `..`, absolute paths or links; each file's SHA-256 and size match. Use no file not
   listed.
7. **Lock.** Record tag, `sourceCommit` and `archive.sha256` in a lock file in the website
   repository, so a rebuild uses the same content and a change shows up as a reviewable diff.

## Rendering requirements

- **Keep the beginner presentation.** Render the facts into the website's own pages and wording.
  Do not replace pages with the raw README. The website may add explanation (glossary, what a
  term means) but not new product facts; anything it states about the product comes from
  `content.json`, `derived.json` or the docs.
- **Status words as given.** `capabilities[].status`: `available`, `optional` (off by default or
  needs extra hardware) or `planned` (shown as planned, never as available).
  `verification[].realHardware`: `tested`, `partial` or `not-tested`; show `not-tested` plainly
  rather than leaving the row out.
- **Screenshots.** Use them only by their recorded hash, with their `alt` text. Show
  `provenance.kind` where it matters (for example "staged test data"). Describe a screenshot as approved by the owner only when
  `review.owner.status` is `approved` (all 17 were approved on 2026-12-12; a changed image goes back
  to `pending`).
- **Links.** Rewrite relative links in docs to `documentation.baseUrl` (`.../blob/vX.Y.Z/`) so they
  point to the documented release, not to `master`.
- **Versions.** Show the version from `derived.json`; download links from `downloads`; the
  pinned component list from `pinnedComponents`.
- **HWiNFO.** Show `thirdParty[hwinfo].licenseNote` and its links wherever HWiNFO is mentioned as
  a requirement; never describe HWiNFO as included.
- **Commands** are copied exactly (`text`), and say when they need an elevated PowerShell
  (`elevated`).

## Changing product content

A pull request that changes what a user sees or does (a feature, a default, a parameter, a menu
name, a requirement, a compatibility claim) updates the docs and `website/content.json` in the
same pull request; the CI job fails when a claim no longer matches. Internal fixes that change no
documented behaviour need neither. A screenshot that changes needs a new review (`review.agent`,
and `review.owner` reset to `pending`) and its new hash. See [CONTRIBUTING](../.github/CONTRIBUTING.md)
and [AGENTS.md](../AGENTS.md).

## Docs-only and website-only changes

Phase 1 (this contract): website content is published with each application release. A change
to `docs/` or `website/` alone does not bump `src/VERSION` and builds no release; it runs only the
short CI jobs (including **Website content**) and reaches the website with the next release.
Fixes that should not wait for a release are rare (a wrong requirement, a broken command); for
them, release a PATCH version as usual.

Phase 2 (proposed, needs the owner's agreement; the website repository already accepts it): a
manually started job in the release workflow publishes `website-vX.Y.Z-rN` as a **prerelease**
(so it never becomes latest) with the same three asset names (`website-content-X.Y.Z.*`),
`appVersion` X.Y.Z, `tag` vX.Y.Z and `contentRevision` N. It is allowed only when nothing under
`src/` differs from `vX.Y.Z` and the commit descends from `vX.Y.Z`. Its assets get the same build
provenance attestation from `release.yml`, so the website's verification does not change. The
website takes the highest N for the latest stable release. At a release tag `contentRevision` is 0
(phase 1 exports set it to 0 too).

## Migration

1. **This pull request** adds the contract, the checks and the export, and builds the assets
   with every release. The website repository changes nothing yet.
2. **Release 1.13.0** is the first with `website-content-1.13.0.*`. The website repository adds
   the retrieval and verification steps above in a pull request of its own, reads the facts from
   the content into its existing pages, and replaces its hand-maintained source map and release
   checklist with the lock file. Its daily `data-release="version"` check can use
   `derived.json` instead of scraping.
3. **Screenshots.** The website uses the `docs/images` files by hash. Its own captures that the
   docs do not have (for example extra wizard pages) move into `docs/images` here, with their
   reviews, when a doc uses them; until then the website keeps them as its own presentation
   assets, not as product facts.
4. **Beginner text.** Wording that is presentation stays in the website repository. Wording that
   states a product fact (and is not already in the docs) moves into `content.json`, here.
5. **Stays in the website repository:** the privacy policy, hosting, analytics, the traffic
   statistics pipeline and site operations.

Until a release has the assets, the website keeps its current content: nothing breaks in between.

## Duplication review (2026-12-12)

Content the website repository maintained by hand, and where it comes from now:

| Website content | Duplicated from | Now |
|---|---|---|
| Install and upgrade commands (get-started) | README "Quick start", installation.md | `commands` (checked: parameters exist) |
| Requirements and HWiNFO licensing | README, installation.md "Prerequisites" | `requirements`, `thirdParty` |
| Wizard choices and the recommendation | Install-Wizard.ps1, installation.md | `installPaths` (checked: exact labels) |
| Feature descriptions (features page) | README "Features", features.md | `capabilities` |
| Tray menu (features, how-it-works) | tray.md, Start-Tray.ps1 | `trayMenu` (checked: exact labels) |
| Defaults: retention, intervals, address | install.ps1, installation.md | `defaults` (checked: parameter defaults) |
| Uninstall choices | installation.md "Uninstall" | `uninstallOptions` |
| Compatibility and pinned versions | operations.md "Supported setups", dependencies.json | `platforms`, `derived.json` |
| Verification status | operations.md "What has been verified, and how", performance.md | `verification` |
| Troubleshooting and FAQ answers | troubleshooting.md, installation.md | the docs themselves, linked by release |
| Roadmap | roadmap.md | the doc, linked by release |
| Release version markers | releases/latest redirect | `derived.json` |
| Screenshots (17 identical files) | docs/images | `screenshots`, by hash |
| Privacy policy, hosting, statistics | (website only) | stays in the website repository |

One inconsistency was found and fixed here: installation.md said InfluxDB and Grafana are best run
on another machine, while the installer and README recommend installing them on the PC for a
first install (1.12.1).
