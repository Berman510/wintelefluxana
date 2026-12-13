#!/usr/bin/env python3
"""Known vulnerabilities in the third-party components wintelefluxana pins (src/dependencies.json and CI tools).

  check_dependencies.py --inventory
      No network. tools/security/sources.json must list exactly the pinned components (every entry of
      src/dependencies.json, and each CI tool with its version found where it is pinned), each pin must be
      well formed (version in the URL, 64-hex SHA-256), and the exceptions file must be valid. Runs in CI.

  check_dependencies.py [--download DIR [--govulncheck PATH]] [--summary FILE]
      With current public data (the weekly Security workflow, and pull requests that change pins):
      - GitHub Advisory Database (reviewed advisories) for the component's package: each vulnerable range is
        evaluated here against the pinned release. Ranges written in Go pseudo-versions (commits, not
        releases) say nothing about a release and are set aside.
      - The project's own GitHub security advisories, for issues not in the global database. Their ranges are
        often open ('>= 8.3.0-beta1') with the fixes listed apart ('9.3.4, 9.2.10'): the pinned release counts
        as fixed when it is at or after a patched release of its own major.minor line, or newer than every
        patched release listed.
      - NVD, by CPE: every CVE NVD returns for the product, its version ranges evaluated here (NVD's own
        matching is not relied on: it returns CVEs for other versions too).
      - Bitnami's vulnerability database (through OSV), which describes some products by release number.
      - Go vulnerability database (through OSV), GO- entries. A range without an end there (the database's
        way of saying "every module version", used when releases are not module versions) decides nothing.
      Records from all sources are grouped into one issue when they share an ID or alias (CVE, GHSA, GO, BIT).
      An issue still undecided gets each of its CVEs looked up in NVD. An issue is AFFECTED when any source's
      range includes the pinned version, NOT AFFECTED only when at least one source has a usable range and
      none includes it, and UNKNOWN otherwise. AFFECTED and UNKNOWN fail (exit 1) until fixed or reviewed
      (tools/security/vulnerability-exceptions.json, with an expiry).
      - Newer upstream releases (same major version): warnings.
      - --download: every pinned download is fetched again and its SHA-256 compared with the pin (fails on a
        mismatch). --govulncheck: then govulncheck -mode=binary on each Go program. It reports each finding at
        the precision it can establish: "symbol" (a vulnerable function is compiled in), "package" or
        "module" (only the dependency version matches). None of these proves the code is reachable with
        attacker-controlled input. Warnings, listed first for components that run as SYSTEM, because only a
        new upstream build can fix them.
      Data that cannot be fetched or understood fails the run (fail closed): it is never read as "no
      vulnerabilities".

Only public package names, versions, CPE names and advisory IDs are sent (api.github.com, api.osv.dev,
services.nvd.nist.gov); nothing from the repository or from any PC. No credentials are needed; a read-only
GITHUB_TOKEN, when set, is sent to api.github.com only (rate limits).
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
DEPENDENCIES = ROOT / "src" / "dependencies.json"
SOURCES = HERE / "sources.json"
EXCEPTIONS = HERE / "vulnerability-exceptions.json"
UA = "wintelefluxana-security-check"
PRIVILEGE = {  # order in reports: what runs with the most rights first
    "system-service": "runs as LocalSystem (service)",
    "system-task-network": "runs as SYSTEM, can listen on the network",
    "system-task": "runs as SYSTEM (scheduled task)",
    "elevated-on-demand": "runs elevated on request",
    "test-only": "CI tests only, never installed",
    "ci-only": "CI only, never shipped",
}
SOURCE_KEYS = ("github_advisories", "go_vulndb", "nvd_cpe", "repository_advisories", "bitnami")
MAX_EXCEPTION_DAYS = 90
NVD_PAUSE = 6.5  # NVD allows 5 requests in 30 s without an API key
MAX_PAGES = 50


class Unknown(Exception):
    """Data that cannot be evaluated reliably."""


# ---------------------------------------------------------------- versions

PSEUDO = re.compile(r"(^|[-.])\d{14}-[0-9a-f]{12}$")
VERSION = re.compile(r"(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:\.(\d+))?(?:-([0-9A-Za-z.-]+))?")


def is_pseudo(v: str) -> bool:
    """A Go pseudo-version (a commit, such as 1.9.2-0.20260616075434-82ef13993059), not a release."""
    return bool(PSEUDO.search(v.strip().lstrip("v").split("+")[0]))


def parse_version(v: str) -> tuple:
    s = v.strip().lstrip("v").split("+")[0]
    m = VERSION.fullmatch(s)
    if not m:
        raise Unknown(f"version {v!r} cannot be compared")
    nums = tuple(int(x or 0) for x in m.groups()[:4])
    pre = m.group(5)
    pre_key = () if pre is None else tuple((0, int(p), "") if p.isdigit() else (1, 0, p) for p in pre.split("."))
    return (nums, 1 if pre is None else 0, pre_key)


def compare(a: str, b: str) -> int:
    x, y = parse_version(a), parse_version(b)
    return (x > y) - (x < y)


def in_range(version: str, constraint: str) -> bool | None:
    """A GitHub range such as '>= 13.0.0, < 13.0.2' (also 'A - B' and a bare version, as repository advisories
    write them) against a release; None when written in pseudo-versions."""
    m = re.fullmatch(r"\s*(\S+)\s+-\s+(\S+)\s*", constraint)
    if m:
        constraint = f">= {m.group(1)}, <= {m.group(2)}"
    elif re.fullmatch(r"\s*v?\d[\w.+-]*\s*", constraint):
        constraint = f"= {constraint.strip()}"
    parts = [p.strip() for p in constraint.split(",") if p.strip()]
    if not parts:
        raise Unknown(f"empty range {constraint!r}")
    ok = True
    for p in parts:
        m = re.fullmatch(r"(>=|<=|>|<|=)\s*(\S+)", p)
        if not m:
            raise Unknown(f"range {constraint!r} cannot be read")
        op, bound = m.groups()
        if is_pseudo(bound):
            return None
        c = compare(version, bound)
        ok = ok and {">=": c >= 0, "<=": c <= 0, ">": c > 0, "<": c < 0, "=": c == 0}[op]
    return ok


def patched_by(version: str, patched: str | None) -> bool:
    """A repository advisory's patched_versions ('9.3.4, 9.2.10'): the pinned release contains the fix when it is
    at or after a patched release of its own major.minor line, or newer than every patched release listed
    (fixes are carried forward). Unreadable entries are ignored, so they never clear an advisory."""
    vals = []
    for p in re.split(r"[,\s]+", patched or ""):
        try:
            vals.append((p, parse_version(p)))
        except Unknown:
            continue
    if not vals:
        return False
    mine = parse_version(version)
    if all(mine >= v for _, v in vals):
        return True
    return any(v[0][:2] == mine[0][:2] and mine >= v for _, v in vals)


def upper_bound(constraint: str) -> str | None:
    m = re.search(r"<\s*(\S+)", constraint)
    return m.group(1).rstrip(",") if m and not constraint.strip().startswith("<=") else None


# ---------------------------------------------------------------- one advisory, one source

def result(status: str, source: str, ident: str, severity: str | None = None, fix: str | None = None,
           why: str = "", aliases: list[str] | None = None, url: str = "", summary: str = "") -> dict:
    return {"status": status, "source": source, "id": ident, "severity": severity, "fix": fix, "why": why,
            "aliases": sorted(set(aliases or [])), "url": url, "summary": summary}


def eval_github(adv: dict, package: str | None, version: str, source: str = "GitHub", repository: bool = False) -> dict:
    """A GitHub advisory (global, or with repository True the project's own). package None: every row counts
    (projects without a package). Repository advisories name products freely ('SAML'): such rows count too,
    but never a row naming another Go module (influxdb/v2 in InfluxDB 1's repository)."""
    ident = adv.get("ghsa_id") or adv.get("id") or "?"
    aliases = [i["value"] for i in adv.get("identifiers") or [] if i.get("value") and i["value"] != ident]
    if adv.get("cve_id"):
        aliases.append(adv["cve_id"])
    def applies(v: dict) -> bool:
        name = ((v.get("package") or {}).get("name") or "").lower()
        return package is None or name == package.lower() or (repository and "/" not in name)

    rows = [v for v in adv.get("vulnerabilities") or [] if applies(v)]
    base = dict(severity=adv.get("severity"), aliases=aliases, url=adv.get("html_url") or "", summary=adv.get("summary") or "")
    if not rows:
        return result("unknown", source, ident, why="no affected-version rows for this package", **base)
    decided, hit_fix, affected, unreadable = False, None, False, []
    for row in rows:
        rng = row.get("vulnerable_version_range")
        if not rng:
            continue
        try:
            r = in_range(version, rng)
        except Unknown:
            unreadable.append(rng)
            continue
        if r is None:
            continue
        decided = True
        if r and repository and patched_by(version, row.get("patched_versions")):
            r = False   # an open range that its own patched versions close
        if r:
            affected = True
            hit_fix = row.get("first_patched_version") or row.get("patched_versions") or upper_bound(rng)
            if isinstance(hit_fix, dict):
                hit_fix = hit_fix.get("identifier")
    if affected:
        return result("affected", source, ident, fix=hit_fix, why=f"{version} is in a vulnerable range", **base)
    if decided and not unreadable:
        return result("not-affected", source, ident, why="outside every release range", **base)
    if unreadable:
        return result("unknown", source, ident, why=f"range {unreadable[0]!r} cannot be read", **base)
    return result("unknown", source, ident, why="its ranges are commits (pseudo-versions), not releases", **base)


def eval_osv(entry: dict, package: str, version: str, ecosystem: str = "Go", source: str = "Go vulnerability database",
             open_decides: bool = False) -> dict:
    """An OSV entry by its own ranges. open_decides False: a range without an end decides nothing (Go database)."""
    ident = entry.get("id", "?")
    decided, affected, fix = False, False, None
    for a in entry.get("affected") or []:
        pkg = a.get("package") or {}
        if pkg.get("name") != package or pkg.get("ecosystem") != ecosystem:
            continue
        for r in a.get("ranges") or []:
            if r.get("type") not in ("SEMVER", "ECOSYSTEM"):
                raise Unknown(f"{ident}: range type {r.get('type')!r}")
            events = r.get("events") or []
            if any(is_pseudo(str(next(iter(e.values()), ""))) for e in events):
                continue
            intro = None
            spans = []
            for e in events:
                if len(e) != 1:
                    raise Unknown(f"{ident}: event {e!r}")
                (k, v), = e.items()
                if k == "introduced":
                    intro = v
                elif k in ("fixed", "last_affected", "limit"):
                    if intro is not None:
                        spans.append((intro, k, v))
                        intro = None
                else:
                    raise Unknown(f"{ident}: event {k!r}")
            if intro is not None:
                spans.append((intro, None, None))
            for lo, kind, hi in spans:
                if kind is None and (not open_decides or compare(lo, "0") == 0):
                    continue  # "every version from here on": says nothing about releases
                decided = True
                inside = compare(version, lo) >= 0 and (kind is None or (kind == "last_affected" and compare(version, hi) <= 0)
                                                        or (kind in ("fixed", "limit") and compare(version, hi) < 0))
                if inside:
                    affected = True
                    fix = hi if kind == "fixed" else fix
    sev = (entry.get("database_specific") or {}).get("severity")
    url = f"https://pkg.go.dev/vuln/{ident}" if ident.startswith("GO-") else f"https://osv.dev/vulnerability/{ident}"
    base = dict(severity=sev.lower() if isinstance(sev, str) else None, aliases=entry.get("aliases") or [], url=url,
                summary=entry.get("summary") or "")
    if affected:
        return result("affected", source, ident, fix=fix, why=f"{version} is in its range", **base)
    if decided:
        return result("not-affected", source, ident, why="outside its ranges", **base)
    return result("unknown", source, ident, why="no range with an end (every version listed, no fixed version)", **base)


def eval_nvd(cve: dict, product: str, version: str) -> dict:
    """An NVD CVE, by the version ranges of its CPE configurations for vendor:product."""
    ident = cve.get("id", "?")
    severity = None
    for key in ("cvssMetricV40", "cvssMetricV31", "cvssMetricV30"):
        metrics = (cve.get("metrics") or {}).get(key)
        if metrics:
            severity = (metrics[0].get("cvssData") or {}).get("baseSeverity")
            break
    desc = next((d["value"] for d in cve.get("descriptions") or [] if d.get("lang") == "en"), "")
    base = dict(severity=severity.lower() if severity else None, url=f"https://nvd.nist.gov/vuln/detail/{ident}", summary=desc[:160])
    decided, affected, fix, unbounded = False, False, None, False
    for conf in cve.get("configurations") or []:
        for node in conf.get("nodes") or []:
            for m in node.get("cpeMatch") or []:
                p = m.get("criteria", "").split(":")
                if len(p) < 6 or f"{p[3]}:{p[4]}" != product or not m.get("vulnerable"):
                    continue
                exact = p[5]
                bounds = {k: v for k, v in m.items() if k.startswith("version")}
                if exact not in ("*", "-"):
                    decided = True
                    if compare(version, exact) == 0:
                        affected = True
                    continue
                if exact == "-":
                    continue
                if not bounds:
                    unbounded = True
                    continue
                decided = True
                ok = True
                if "versionStartIncluding" in bounds:
                    ok = ok and compare(version, bounds["versionStartIncluding"]) >= 0
                if "versionStartExcluding" in bounds:
                    ok = ok and compare(version, bounds["versionStartExcluding"]) > 0
                if "versionEndExcluding" in bounds:
                    ok = ok and compare(version, bounds["versionEndExcluding"]) < 0
                if "versionEndIncluding" in bounds:
                    ok = ok and compare(version, bounds["versionEndIncluding"]) <= 0
                if ok:
                    affected = True
                    fix = bounds.get("versionEndExcluding", fix)
    if affected:
        return result("affected", "NVD", ident, fix=fix, why=f"{version} is in its CPE range", **base)
    if decided:
        return result("not-affected", "NVD", ident, why="outside its CPE ranges", **base)
    why = "listed for every version of the product (no range)" if unbounded else f"no CPE range for {product}"
    return result("unknown", "NVD", ident, why=why, **base)


# ---------------------------------------------------------------- network

class Net:
    """HTTP with fail-closed errors. Tests replace it."""

    def __init__(self, token: str | None = None):
        self.token = token
        self.last_nvd = 0.0

    def _open(self, req: urllib.request.Request, tries: int = 4):
        for attempt in range(tries):
            try:
                return urllib.request.urlopen(req, timeout=120)
            except urllib.error.HTTPError as e:
                if e.code in (403, 429, 500, 502, 503, 504) and attempt < tries - 1:
                    time.sleep(10 * (attempt + 1))
                    continue
                raise Unknown(f"{req.full_url}: HTTP {e.code}") from e
            except (urllib.error.URLError, TimeoutError) as e:
                if attempt < tries - 1:
                    time.sleep(10 * (attempt + 1))
                    continue
                raise Unknown(f"{req.full_url}: {e}") from e
        raise Unknown(req.full_url)

    def github(self, path: str) -> list:
        """Every page of a GitHub REST list."""
        url = "https://api.github.com/" + path
        out: list = []
        for _ in range(MAX_PAGES):
            headers = {"User-Agent": UA, "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"}
            if self.token:
                headers["Authorization"] = f"Bearer {self.token}"
            with self._open(urllib.request.Request(url, headers=headers)) as resp:
                page = json.load(resp)
                link = resp.headers.get("Link") or ""
            if not isinstance(page, list):
                raise Unknown(f"{url}: not a list")
            out.extend(page)
            nxt = re.search(r'<([^>]+)>;\s*rel="next"', link)
            if not nxt:
                return out
            url = nxt.group(1)
        raise Unknown(f"{path}: more than {MAX_PAGES} pages")

    def osv(self, package: str, ecosystem: str = "Go") -> list:
        out: list = []
        body: dict[str, Any] = {"package": {"ecosystem": ecosystem, "name": package}}
        for _ in range(MAX_PAGES):
            req = urllib.request.Request("https://api.osv.dev/v1/query", data=json.dumps(body).encode(), method="POST",
                                         headers={"Content-Type": "application/json", "User-Agent": UA})
            with self._open(req) as resp:
                page = json.load(resp)
            out.extend(page.get("vulns") or [])
            if not page.get("next_page_token"):
                return out
            body["page_token"] = page["next_page_token"]
        raise Unknown(f"OSV {package}: more than {MAX_PAGES} pages")

    def nvd(self, params: dict) -> list:
        out: list = []
        start = 0
        for _ in range(MAX_PAGES):
            wait = self.last_nvd + NVD_PAUSE - time.monotonic()
            if wait > 0:
                time.sleep(wait)
            q = urllib.parse.urlencode({**params, "startIndex": start, "resultsPerPage": 2000})
            req = urllib.request.Request(f"https://services.nvd.nist.gov/rest/json/cves/2.0?{q}", headers={"User-Agent": UA})
            try:
                with self._open(req) as resp:
                    page = json.load(resp)
            finally:
                self.last_nvd = time.monotonic()
            items = [v["cve"] for v in page.get("vulnerabilities") or []]
            out.extend(items)
            start += len(items)
            if not items or start >= int(page.get("totalResults", 0)):
                return out
        raise Unknown(f"NVD {params}: more than {MAX_PAGES} pages")

    def download(self, url: str, dest: Path) -> str:
        h = hashlib.sha256()
        with self._open(urllib.request.Request(url, headers={"User-Agent": UA})) as resp, open(dest, "wb") as f:
            for chunk in iter(lambda: resp.read(1 << 20), b""):
                h.update(chunk)
                f.write(chunk)
        return h.hexdigest().upper()


# ---------------------------------------------------------------- inventory

def load_pins(root: Path = ROOT) -> dict[str, dict]:
    """Every pinned component: name -> {version, sha256, url, ...}."""
    deps = json.loads((root / "src" / "dependencies.json").read_text(encoding="utf-8"))["dependencies"]
    return {name: dict(d) for name, d in deps.items()}


def inventory_problems(sources: dict, pins: dict, exceptions: dict, root: Path = ROOT, today: dt.date | None = None) -> list[str]:
    problems: list[str] = []
    comps = sources.get("components") or {}
    for name, pin in pins.items():
        if name not in comps:
            problems.append(f"{name}: pinned in src/dependencies.json but not in tools/security/sources.json")
            continue
        if pin.get("version", "") not in pin.get("url", ""):
            problems.append(f"{name}: the download URL does not contain version {pin.get('version')!r}")
        if not re.fullmatch(r"[0-9A-Fa-f]{64}", pin.get("sha256", "")):
            problems.append(f"{name}: the SHA-256 is not 64 hexadecimal digits")
    for name, c in comps.items():
        if name not in pins:
            if not c.get("pinned_in"):
                problems.append(f"{name}: in sources.json but not pinned anywhere (no pinned_in)")
            else:
                text = (root / c["pinned_in"]).read_text(encoding="utf-8")
                found = sorted(set(re.findall(c.get("version_pattern", "^$"), text)))
                if len(found) != 1:
                    problems.append(f"{name}: expected one version in {c['pinned_in']}, found {found or 'none'}")
        if c.get("privilege") not in PRIVILEGE:
            problems.append(f"{name}: privilege must be one of {', '.join(PRIVILEGE)}")
        missing = [k for k in (*SOURCE_KEYS, "role", "installed", "upstream", "go_binary") if k not in c]
        if missing:
            problems.append(f"{name}: missing {', '.join(missing)}")
        if not any(c.get(k) for k in SOURCE_KEYS):
            problems.append(f"{name}: no advisory source at all")
        if not c.get("github_advisories") and not c.get("go_vulndb") and not c.get("coverage_note"):
            problems.append(f"{name}: no package advisory source, so a coverage_note must say what is not covered")
    problems.extend(exception_problems(exceptions, set(comps), today))
    return problems


def exception_problems(exceptions: dict, components: set[str], today: dt.date | None = None) -> list[str]:
    today = today or dt.date.today()
    out = []
    for i, e in enumerate(exceptions.get("exceptions") or []):
        where = f"exception {i + 1} ({e.get('id', '?')})"
        miss = [k for k in ("component", "id", "decision", "reason", "reviewed_on", "expires") if not e.get(k)]
        if miss:
            out.append(f"{where}: missing {', '.join(miss)}")
            continue
        if e["component"] not in components:
            out.append(f"{where}: unknown component {e['component']!r}")
        if e["decision"] not in ("not-affected", "accepted-risk"):
            out.append(f"{where}: decision must be not-affected or accepted-risk")
        if len(e["reason"].strip()) < 40:
            out.append(f"{where}: the reason must say what was checked")
        try:
            reviewed, expires = dt.date.fromisoformat(e["reviewed_on"]), dt.date.fromisoformat(e["expires"])
        except ValueError:
            out.append(f"{where}: dates must be YYYY-MM-DD")
            continue
        if (expires - reviewed).days > MAX_EXCEPTION_DAYS or expires < reviewed:
            out.append(f"{where}: expires must be within {MAX_EXCEPTION_DAYS} days of reviewed_on")
        if expires < today:
            out.append(f"{where}: expired on {expires}: review it again")
    return out


def version_of(name: str, comp: dict, pins: dict, root: Path = ROOT) -> str:
    if name in pins:
        return pins[name]["version"]
    text = (root / comp["pinned_in"]).read_text(encoding="utf-8")
    return re.findall(comp["version_pattern"], text)[0]


# ---------------------------------------------------------------- checking one component

SEVERITY = {"critical": 4, "high": 3, "moderate": 2, "medium": 2, "low": 1}


def group_issues(records: list[dict]) -> list[dict]:
    """Records that share an ID or alias are one issue. Each issue decided: affected > not-affected > unknown."""
    parent: dict[str, str] = {}

    def find(x: str) -> str:
        while parent.setdefault(x, x) != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    for r in records:
        for alias in r["aliases"]:
            parent[find(alias)] = find(r["id"])
        find(r["id"])
    groups: dict[str, list[dict]] = {}
    for r in records:
        groups.setdefault(find(r["id"]), []).append(r)
    issues = []
    for recs in groups.values():
        ids = sorted({i for r in recs for i in [r["id"], *r["aliases"]]},
                     key=lambda i: (not i.startswith("CVE-"), not i.startswith("GHSA-"), i))
        statuses = {r["status"] for r in recs}
        status = "affected" if "affected" in statuses else "not-affected" if "not-affected" in statuses else "unknown"
        sev = max((r["severity"] for r in recs if r["severity"]), key=lambda s: SEVERITY.get(s.lower(), 0), default=None)
        fixes = sorted({str(r["fix"]) for r in recs if r["status"] == "affected" and r["fix"]})
        why = "; ".join(f"{r['source']} {r['id']}: {r['why']}" for r in sorted(recs, key=lambda r: r["status"] != status))
        url = next((r["url"] for r in recs if r["status"] == status and r["url"]), recs[0]["url"])
        issues.append({"status": status, "id": ids[0], "aliases": ids[1:], "severity": sev, "fix": ", ".join(fixes) or None,
                       "why": why, "url": url, "records": recs})
    return sorted(issues, key=lambda i: (i["status"] != "affected", i["status"] != "unknown", i["id"]))


def check_component(name: str, comp: dict, version: str, net: Net) -> tuple[list[dict], list[str]]:
    """Every known issue for the component, decided; and the warnings."""
    warnings: list[str] = []
    records: list[dict] = []
    gh = comp.get("github_advisories")
    seen: set[str] = set()
    if gh:
        q = urllib.parse.urlencode({"ecosystem": gh["ecosystem"], "affects": gh["package"], "per_page": 100})
        for adv in net.github(f"advisories?{q}"):
            if not adv.get("withdrawn_at"):
                records.append(eval_github(adv, gh["package"], version))
                seen.add(adv.get("ghsa_id"))
    repo = comp.get("repository_advisories")
    if repo:
        for adv in net.github(f"repos/{repo}/security-advisories?state=published&per_page=100"):
            if adv.get("ghsa_id") not in seen and not adv.get("withdrawn_at"):
                records.append(eval_github(adv, (gh or {}).get("package"), version, source=f"{repo} advisories", repository=True))
    cpe = comp.get("nvd_cpe")
    if cpe:
        records += [eval_nvd(cve, cpe, version) for cve in net.nvd({"virtualMatchString": f"cpe:2.3:a:{cpe}:{version}"})]
    if comp.get("bitnami"):
        records += [eval_osv(e, comp["bitnami"], version, "Bitnami", "Bitnami", open_decides=True)
                    for e in net.osv(comp["bitnami"], "Bitnami") if not e.get("withdrawn")]
    if comp.get("go_vulndb"):
        records += [eval_osv(e, comp["go_vulndb"], version) for e in net.osv(comp["go_vulndb"])
                    if e.get("id", "").startswith("GO-") and not e.get("withdrawn")]
    issues = group_issues(records)
    if cpe:
        from_nvd = {r["id"] for r in records if r["source"] == "NVD"}
        extra = []
        for issue in issues:
            if issue["status"] == "unknown":
                for cve_id in [i for i in [issue["id"], *issue["aliases"]] if i.startswith("CVE-") and i not in from_nvd]:
                    extra += [eval_nvd(cve, cpe, version) for cve in net.nvd({"cveId": cve_id})]
        if extra:
            issues = group_issues(records + extra)
    up = comp.get("upstream")
    if up:
        newer = newest_release(net, up["repository"], version, up.get("same_major", True))
        if newer:
            warnings.append(f"{name}: {newer} is out upstream (pinned {version}); update by hand: docs/development.md#updating-a-dependency")
    return issues, warnings


def newest_release(net: Net, repo: str, version: str, same_major: bool) -> str | None:
    best = None
    major = parse_version(version)[0][0]
    for rel in net.github(f"repos/{repo}/releases?per_page=100"):
        if rel.get("draft") or rel.get("prerelease"):
            continue
        m = re.search(r"(\d+\.\d+(?:\.\d+)?)$", rel.get("tag_name") or "")
        if not m:
            continue
        v = m.group(1)
        if same_major and parse_version(v)[0][0] != major:
            continue
        if compare(v, version) > 0 and (best is None or compare(v, best) > 0):
            best = v
    return best


# ---------------------------------------------------------------- downloads and govulncheck

def fetch_pinned(name: str, pin: dict, comp: dict, net: Net, workdir: Path) -> tuple[Path | None, str | None]:
    """Download a pin again, compare its SHA-256, and extract the Go program (if any). (path, problem)."""
    d = workdir / name
    d.mkdir(parents=True, exist_ok=True)
    file = d / Path(urllib.parse.urlparse(pin["url"]).path).name
    got = net.download(pin["url"], file)
    if got != pin["sha256"].upper():
        return None, f"{name}: {pin['url']} now has SHA-256 {got}, not the pinned {pin['sha256'].upper()}"
    want = comp.get("go_binary")
    if not want:
        return None, None
    if pin.get("archive") == "none":
        return file, None
    with zipfile.ZipFile(file) as z:
        members = [m for m in z.namelist() if m.replace("\\", "/").endswith("/" + want) or m == want]
        if len(members) != 1:
            return None, f"{name}: expected one {want} in the archive, found {len(members)}"
        out = d / Path(want).name
        with z.open(members[0]) as src, open(out, "wb") as dst:  # one member by name: no path from the archive is used
            for chunk in iter(lambda: src.read(1 << 20), b""):
                dst.write(chunk)
    return out, None


def parse_govulncheck(stream: str) -> list[dict]:
    """govulncheck -format json output: one record per advisory, with the most precise trace seen."""
    dec = json.JSONDecoder()
    i, n = 0, len(stream)
    osv: dict[str, dict] = {}
    found: dict[str, dict] = {}
    rank = {"module": 0, "package": 1, "symbol": 2}
    while i < n:
        while i < n and stream[i].isspace():
            i += 1
        if i >= n:
            break
        obj, i = dec.raw_decode(stream, i)
        if "osv" in obj:
            osv[obj["osv"]["id"]] = obj["osv"]
        elif "finding" in obj:
            f = obj["finding"]
            frame = (f.get("trace") or [{}])[0]
            level = "symbol" if frame.get("function") else "package" if frame.get("package") else "module"
            prev = found.get(f["osv"])
            if prev is None or rank[level] > rank[prev["precision"]]:
                found[f["osv"]] = {"id": f["osv"], "precision": level, "module": frame.get("module"), "version": frame.get("version"),
                                   "fixed": f.get("fixed_version"), "function": frame.get("function")}
    for r in found.values():
        e = osv.get(r["id"], {})
        r["aliases"] = list(dict.fromkeys(e.get("aliases") or []))
        r["summary"] = e.get("summary") or ""
    return sorted(found.values(), key=lambda r: (-rank[r["precision"]], r["id"]))


def run_govulncheck(tool: str, exe: Path) -> list[dict]:
    p = subprocess.run([tool, "-mode=binary", "-format=json", str(exe)], capture_output=True, text=True, encoding="utf-8", timeout=900)
    if p.returncode not in (0, 3) or not p.stdout.strip():
        raise Unknown(f"govulncheck {exe.name}: exit {p.returncode}: {p.stderr.strip()[:300]}")
    return parse_govulncheck(p.stdout)


# ---------------------------------------------------------------- main

def excepted(r: dict, component: str, exceptions: dict) -> dict | None:
    ids = {r["id"], *r["aliases"]}
    for e in exceptions.get("exceptions") or []:
        if e.get("component") == component and e.get("id") in ids:
            return e
    return None


def main(argv: list[str] | None = None, net: Net | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--inventory", action="store_true", help="only check the inventory (no network)")
    ap.add_argument("--download", metavar="DIR", help="download every pin again, compare its SHA-256")
    ap.add_argument("--govulncheck", metavar="PATH", help="with --download: run govulncheck on the Go programs")
    ap.add_argument("--only", metavar="NAME", action="append", help="check these components only")
    ap.add_argument("--summary", metavar="FILE", help="append a Markdown report (GITHUB_STEP_SUMMARY)")
    a = ap.parse_args(argv)

    sources = json.loads(SOURCES.read_text(encoding="utf-8"))
    exceptions = json.loads(EXCEPTIONS.read_text(encoding="utf-8"))
    pins = load_pins()
    problems = inventory_problems(sources, pins, exceptions)
    if a.inventory or problems:
        for p in problems:
            print(f"INVENTORY: {p}")
        print(f"Inventory: {len(sources['components'])} components, {len(problems)} problems")
        return 1 if problems else 0

    net = net or Net(os.environ.get("GITHUB_TOKEN"))
    comps = sorted(sources["components"].items(), key=lambda kv: (list(PRIVILEGE).index(kv[1]["privilege"]), kv[0]))
    if a.only:
        comps = [kv for kv in comps if kv[0] in a.only]
    failures: list[str] = []
    warnings: list[str] = []
    md = ["## Known vulnerabilities in pinned components", ""]
    rows = ["| Component | Version | Runs | Issues checked | Affected | Unknown | Excepted |", "|---|---|---|---|---|---|---|"]
    details: list[str] = []
    for name, comp in comps:
        version = version_of(name, comp, pins)
        try:
            results, warn = check_component(name, comp, version, net)
        except Unknown as e:
            failures.append(f"{name} {version}: could not be checked: {e}")
            rows.append(f"| {name} | {version} | {PRIVILEGE[comp['privilege']]} | **not checked** | | | |")
            continue
        warnings.extend(warn)
        bad = [r for r in results if r["status"] in ("affected", "unknown")]
        ex = [(r, excepted(r, name, exceptions)) for r in bad]
        open_ = [r for r, e in ex if not e]
        for r in open_:
            failures.append(f"{name} {version}: {r['status'].upper()} {r['id']} ({', '.join(r['aliases']) or 'no aliases'}; "
                            f"severity {r['severity'] or 'not given'}; fixed in {r['fix'] or 'no fixed version listed'}; "
                            f"{r['why']}) {r['url']}")
        rows.append(f"| {name} | {version} | {PRIVILEGE[comp['privilege']]} | {len(results)} | "
                    f"{sum(r['status'] == 'affected' for r in open_)} | {sum(r['status'] == 'unknown' for r in open_)} | {len(bad) - len(open_)} |")
        if comp.get("coverage_note"):
            details.append(f"- **{name}**: {comp['coverage_note']}")
        print(f"{name} {version}: {len(results)} issues checked; {len(open_)} open, {len(bad) - len(open_)} excepted")

    vuln_rows: list[str] = []
    if a.download:
        work = Path(a.download)
        for name, comp in comps:
            if name not in pins:
                continue
            try:
                exe, problem = fetch_pinned(name, pins[name], comp, net, work)
            except (Unknown, zipfile.BadZipFile, OSError) as e:
                failures.append(f"{name}: download failed: {e}")
                continue
            if problem:
                failures.append(problem)
                continue
            print(f"{name}: download matches the pinned SHA-256")
            if exe and a.govulncheck:
                try:
                    found = run_govulncheck(a.govulncheck, exe)
                except (Unknown, subprocess.TimeoutExpired) as e:
                    failures.append(f"{name}: {e}")
                    continue
                for f in found:
                    msg = (f"{name} {pins[name]['version']} ({PRIVILEGE[comp['privilege']]}): {f['id']} "
                           f"({', '.join(f['aliases']) or 'no aliases'}) in {f['module']} {f['version']}, precision {f['precision']}"
                           f"{' (' + f['function'] + ')' if f['function'] else ''}; fixed in {f['fixed'] or 'no fixed version'}")
                    warnings.append("compiled-in: " + msg)
                    vuln_rows.append(f"| {name} | {comp['privilege']} | {f['id']} | {f['module']} {f['version']} | {f['precision']} | {f['fixed'] or '-'} |")

    for w in warnings:
        print(f"WARNING: {w}")
    for f in failures:
        print(f"FAIL: {f}")
    md += rows + [""]
    if failures:
        md += ["### Failures", ""] + [f"- {f}" for f in failures] + [""]
    if vuln_rows:
        md += ["### Code compiled into the programs (govulncheck, binary mode)", "",
               "Precision \"symbol\": a vulnerable function is compiled in; \"package\"/\"module\": only the dependency version matches. "
               "None of these shows the code is reachable with attacker-controlled input. Only a new upstream build fixes them.", "",
               "| Component | Runs | Advisory | Module | Precision | Fixed in |", "|---|---|---|---|---|---|"] + vuln_rows + [""]
    other = [w for w in warnings if not w.startswith("compiled-in: ")]
    if other:
        md += ["### Warnings", ""] + [f"- {w}" for w in other] + [""]
    md += ["### Coverage limits", ""] + details + [f"- {n}" for n in sources.get("not_covered", [])] + [""]
    if a.summary:
        with open(a.summary, "a", encoding="utf-8") as f:
            f.write("\n".join(md) + "\n")
    print(f"{len(failures)} failures, {len(warnings)} warnings")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
