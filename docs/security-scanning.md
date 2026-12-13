# Security scanning

What scans this repository and the third-party programs wintelefluxana installs, what each one does
not cover, and what to do with a finding. For the product's own security design see
[security.md](security.md).

## What runs

| Scan | Where | Covers | Fails the run |
|---|---|---|---|
| CodeQL (GitHub default setup) | every push and pull request | GitHub Actions workflows, C#, Python | no (alerts in the Security tab) |
| PSScriptAnalyzer | CI, `Unit tests and lint` | every PowerShell file | yes, any finding |
| Gitleaks | CI, `Secret scan (Gitleaks)` | the whole git history, and the release package | yes |
| GitHub secret scanning, push protection | GitHub | pushes and the repository | blocks the push |
| Dependabot version updates | GitHub | Actions (by commit SHA), Docker Compose images (by digest) | opens pull requests |
| Pinned components inventory | CI, `Pinned components inventory` | every pin has an advisory source; exceptions valid | yes |
| Known vulnerabilities in pinned components | `Security` workflow: Mondays, by hand, and on pull requests that change pins | Telegraf, the HWiNFO plugin, InfluxDB, Grafana, PresentMon, the test servers, Gitleaks | yes (AFFECTED or UNKNOWN, or a changed download) |

CodeQL does not analyze PowerShell, so most of the product's code is covered by PSScriptAnalyzer
and the tests, not by CodeQL. A green CodeQL check means the analysis ran, not that there are no
alerts: open alerts are listed under **Security > Code scanning**, and `gh api
repos/Berman510/wintelefluxana/code-scanning/alerts?state=open` lists them.

## Known vulnerabilities in pinned components

`tools/security/check_dependencies.py` looks up every component in
[src/dependencies.json](../src/dependencies.json) (and the Gitleaks version CI pins) in several
public sources, then evaluates each advisory's version ranges against the pinned release itself:

- the **GitHub Advisory Database** (reviewed advisories) for the component's package;
- the project's **own GitHub security advisories**. Their ranges are often open-ended
  (`>= 8.3.0-beta1`), with the fixes listed separately (`9.3.4, 9.2.10`). The pinned release counts
  as fixed when it is at or after a patched release of its own major.minor line, or newer than every
  patched release listed;
- **NVD**, by CPE. NVD's own matching is not used, because it also returns CVEs for other versions;
- **Bitnami's vulnerability database** (through OSV), which describes some products by release number;
- the **Go vulnerability database** (through OSV). Its entries for products whose releases are not
  Go module versions (Grafana) list every module version as affected, so a range without an end
  decides nothing there.

Records from all sources that share an ID or alias (CVE, GHSA, GO, BIT) are one issue. An issue
still undecided has each of its CVEs looked up in NVD. Then:

- **AFFECTED**: some source's range includes the pinned version. The check fails.
- **NOT AFFECTED**: at least one source has a usable range, and none includes the version.
- **UNKNOWN**: no source has a usable range (for example only Go pseudo-versions, a range that
  cannot be read, or "every version"). The check fails until someone reads the advisory. An UNKNOWN
  is never treated as "not affected".

Data that cannot be fetched or understood also fails the run: a failure of NVD, OSV or GitHub
never reads as "no vulnerabilities".

The workflow also downloads every pin again, compares it with the pinned SHA-256 (fails on a
mismatch), and runs **govulncheck** in binary mode on each Go program (Telegraf, the HWiNFO plugin,
InfluxDB 1 and 2, Grafana). govulncheck reports what is compiled in at three precisions:

- `symbol`: a vulnerable function is in the binary;
- `package` or `module`: only a dependency version matches.

None of the three shows that the code is reachable with attacker-controlled input. For example,
Telegraf contains every input plugin, but wintelefluxana's config enables only a few. These are
warnings, because only a new upstream build fixes them. They are listed first for what runs as
SYSTEM. Newer upstream releases of the same major version are warnings too.

Nothing is upgraded or merged automatically: updates go through a normal pull request
([updating a dependency](development.md#updating-a-dependency)). The workflow needs no
credentials (only the read-only `GITHUB_TOKEN`, against GitHub API rate limits). It sends only
public package names, versions, CPE names and advisory IDs.

Run it locally (Python 3.10 or later; `--download` and `--govulncheck` optional):

```powershell
py -3 tools\security\check_dependencies.py --inventory          # offline: what CI checks
py -3 tools\security\check_dependencies.py                      # advisories (network)
py -3 tools\security\check_dependencies.py --only grafana --download $env:TEMP\pins --govulncheck <path to govulncheck.exe>
py -3 -m unittest discover -s tools\security                     # its tests, offline
```

### What is not covered

- **PresentMon** (C++) and **InfluxDB 3** (Rust) have no package ecosystem. Only NVD and the
  projects' own GitHub advisories are checked. An issue published only elsewhere, such as Intel's
  security center, is not seen. The Rust code compiled into InfluxDB 3 is not checked.
- **The HWiNFO plugin** has no CPE. Advisories about it could come from GitHub only.
- **NVD's backlog**: a recent CVE that NVD has not analyzed has no CPE range yet. It is decided by
  the other sources, or it stays UNKNOWN.
- **Unreviewed GitHub advisories** (without package data) are not read.
- **The Docker Compose images** in `deploy/` are pinned by digest and updated by Dependabot. Their
  operating system packages are not scanned.
- **HWiNFO** is the user's own install, never pinned or shipped.
- **GitHub Actions** are pinned by commit SHA and updated by Dependabot. Dependabot alerts are off
  for this repository (see below).

## When the check fails

| Result | What to do |
|---|---|
| AFFECTED | Update the pin ([updating a dependency](development.md#updating-a-dependency)). If no fixed release exists yet, or the issue cannot apply to wintelefluxana, read the advisory and record the decision as an exception (below). |
| UNKNOWN | Read the advisory: which versions, which feature, which configuration. If it does not apply, add an exception that says what was checked. If the data was only incomplete and the checker can learn to read it, fix the checker instead (with a test). |
| A download changed | Do not update the hash to match. Find out why upstream changed a published file (republished release, compromised download) before trusting it. |
| Could not be checked | Usually a source was down: run the workflow again. If it keeps failing, the API may have changed. |
| `compiled-in` warning | Check whether upstream has a newer build. Priority: what runs as SYSTEM (Telegraf, the HWiNFO plugin, the local InfluxDB and Grafana), and `symbol` precision first. |

Exceptions are in `tools/security/vulnerability-exceptions.json`. Each needs:

- the component;
- the advisory ID or one of its aliases;
- a decision: `not-affected` or `accepted-risk`;
- a reason that says what was checked;
- `reviewed_on`, and `expires` at most 90 days later.

An expired exception fails the inventory check in CI, so every decision is looked at again.
Exceptions are added only in a pull request, after reading the advisory, and never to make a red
check green without that review.

## Settings only the repository owner can change

Checked on 2026-12-12; none of these were changed.

- **Dependabot alerts are off** (`vulnerability-alerts` returns 404). Dependabot security updates
  are off too. Turning alerts on (**Settings > Advanced Security > Dependabot alerts**) adds alerts
  for the Actions and Compose images that Dependabot already updates. It cannot see
  `src/dependencies.json`, which is why the check above exists.
- **CodeQL results do not block merges.** The `Master` ruleset requires the CI checks, but has no
  code scanning rule. To make new CodeQL alerts block a pull request:
  1. Open **Settings > Rules > Rulesets > Master** and add **Require code scanning results**.
  2. Choose tool **CodeQL**, alerts **Errors**, and security alerts **High or higher**.

  Then a pull request that introduces such an alert cannot merge until the alert is fixed or
  dismissed with a reason. The current state is 0 open alerts, so nothing would be blocked today.
- **`Pinned components inventory` is not a required check.** Add it to the ruleset's required
  status checks (next to `Traffic statistics tools`), so that a pin without an advisory source, or
  an expired exception, cannot merge.
- Keep the **Security** workflow *not* required: it depends on outside services, and a pull request
  should not be blocked because NVD is down. A failure e-mails the owner, and the next run (or a
  manual run) shows it again.
