#!/usr/bin/env python3
"""Keeps a lasting record of this repository's GitHub traffic and adoption indicators.

GitHub keeps clone and view counts for 14 days only. This tool reads them every day (with the
repository's stars, forks, issues, release asset downloads and workflow runs), merges each reading
into CSV files on the traffic-stats branch, and writes a README, SVG charts and weekly reports there.

Two steps, so the privileged token never meets the write permission:

  collect  reads the GitHub API and writes one observation (JSON, no credentials) to a file.
           TRAFFIC_READ_TOKEN (Administration: read) is used for the traffic endpoints only;
           GITHUB_READ_TOKEN (optional, the workflow token) for everything else.
  update   merges an observation into a checkout of the traffic-stats branch and regenerates the
           reports. No network, no token. Refuses any other branch, repository or file layout.
  status   lists the days missing from the record.

Standard library only (Python 3.9+). See tools/traffic/README.md.
"""
import argparse
import csv
import datetime as dt
import html
import io
import json
import os
import re
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SCHEMA_VERSION = 1
API_ROOT = "https://api.github.com"
STATS_BRANCH = "traffic-stats"
REPO_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})/[A-Za-z0-9._-]{1,100}$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
TIME_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
MAX_RUN_PAGES = 10            # 1000 runs: the most the runs listing returns with a `created` filter
WORKFLOW_WINDOW_DAYS = 14     # the same span as GitHub's traffic window
METRICS = ("clones", "views")

TRAFFIC_FIELDS = ["date"] + [m + s for m in METRICS for s in ("", "_uniques", "_provisional", "_observed_at")]
WINDOW_FIELDS = ["observed_at", "metric", "first_date", "last_date", "count", "uniques"]
REPOSITORY_FIELDS = ["date", "stars", "forks", "subscribers", "open_issues", "latest_release",
                     "latest_release_published", "observed_at"]
RELEASE_FIELDS = ["observed_at", "release_id", "release_tag", "release_published", "prerelease",
                  "asset_id", "asset_name", "asset_kind", "asset_created", "download_count"]
WORKFLOW_FIELDS = ["date", "workflow", "runs", "completed", "succeeded", "failed", "cancelled", "observed_at"]
COVERAGE_FIELDS = ["date", "provisional", "observed_at"]
OBSERVATION_FIELDS = ["observed_at", "releases", "assets", "releases_complete",
                      "workflow_runs", "workflow_runs_total", "workflow_runs_complete"]
FAILED_CONCLUSIONS = {"failure", "timed_out", "startup_failure"}

DATA_FILES = {"traffic": ("data/traffic-daily.csv", TRAFFIC_FIELDS), "windows": ("data/traffic-window.csv", WINDOW_FIELDS),
              "repository": ("data/repository-daily.csv", REPOSITORY_FIELDS),
              "releases": ("data/release-downloads.csv", RELEASE_FIELDS),
              "workflows": ("data/workflow-daily.csv", WORKFLOW_FIELDS),
              "coverage": ("data/workflow-coverage.csv", COVERAGE_FIELDS),
              "observations": ("data/observations.csv", OBSERVATION_FIELDS)}
CHARTS = ("clones", "visitors", "downloads", "stars-forks", "ci-activity")
# Everything the traffic-stats branch may hold (besides .git). Anything else is refused.
ALLOWED_DIRS = {"data", "charts", "reports", "reports/weekly"}
ALLOWED_FILE = re.compile(r"^(README\.md|data/metadata\.json|%s|charts/(%s)\.svg|reports/weekly/\d{4}-W\d{2}\.md)$" % (
    "|".join(re.escape(p) for p, _ in DATA_FILES.values()), "|".join(re.escape(c) for c in CHARTS)))


class CollectError(Exception):
    """A collection failure, with a message that is safe to print (never a credential)."""


# ------------------------------------------------------------------ time helpers
def utc_now():
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0)


def iso(t):
    return t.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_time(s):
    if not isinstance(s, str) or not TIME_RE.match(s):
        raise ValueError("not a UTC timestamp: %r" % (s,))
    return dt.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)


def parse_date(s):
    if not isinstance(s, str) or not DATE_RE.match(s):
        raise ValueError("not a date: %r" % (s,))
    return dt.date.fromisoformat(s)


def days(first, last):
    d = first
    while d <= last:
        yield d
        d += dt.timedelta(days=1)


# ------------------------------------------------------------------ GitHub API (read only)
class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Redirects are never followed: a request (and its Authorization header) goes to one URL only."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


def _api_url_ok(url):
    u = urllib.parse.urlsplit(url)
    return u.scheme == "https" and u.netloc == "api.github.com" and not u.username and not u.password


def _default_transport(url, headers, timeout):
    if not _api_url_ok(url):
        raise CollectError("refusing to send a request outside %s" % API_ROOT)
    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with _OPENER.open(req, timeout=timeout) as r:
            return r.status, dict(r.headers.items()), r.read()
    except urllib.error.HTTPError as e:      # includes a redirect, which _NoRedirect leaves unfollowed
        return e.code, dict(e.headers.items()) if e.headers else {}, e.read() or b""


class GitHub:
    """GET requests with bounded retries. Error messages never contain the token or headers."""

    def __init__(self, token=None, transport=None, sleep=time.sleep, attempts=4, timeout=30, label="GitHub API"):
        self._token = token
        self._transport = transport or _default_transport
        self._sleep = sleep
        self._attempts = attempts
        self._timeout = timeout
        self.label = label
        self.calls = 0

    def _url(self, path, params):
        url = path if "://" in path else API_ROOT + path + ("?" + urllib.parse.urlencode(params) if params else "")
        if not _api_url_ok(url):
            raise CollectError("%s: refusing a URL outside %s" % (self.label, API_ROOT))
        return url

    def get(self, path, params=None, allow_404=False):
        url = self._url(path, params)
        headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
                   "User-Agent": "wintelefluxana-traffic-stats"}
        if self._token:
            headers["Authorization"] = "Bearer " + self._token
        where = urllib.parse.urlsplit(url).path
        last = None
        for attempt in range(1, self._attempts + 1):
            self.calls += 1
            try:
                status, rh, body = self._transport(url, headers, self._timeout)
            except CollectError:
                raise
            except (urllib.error.URLError, OSError, TimeoutError) as e:
                last = "network error (%s)" % type(e).__name__
                self._sleep(min(2 ** attempt, 30))
                continue
            rh = {k.lower(): v for k, v in rh.items()}
            if status == 200:
                try:
                    return json.loads(body.decode("utf-8")), rh
                except (ValueError, UnicodeDecodeError):
                    raise CollectError("%s: malformed JSON from %s" % (self.label, where))
            if 300 <= status < 400:
                raise CollectError("%s: HTTP %d for %s: redirects are not followed (was the repository renamed "
                                   "or transferred?)" % (self.label, status, where))
            if status == 404 and allow_404:
                return None, rh
            if status == 401:
                raise CollectError("%s: HTTP 401 for %s: the token is missing, expired or revoked (rotate it)" % (self.label, where))
            wait = None
            if status in (403, 429):
                if rh.get("retry-after", "").isdigit():
                    wait = int(rh["retry-after"])
                elif rh.get("x-ratelimit-remaining") == "0" and rh.get("x-ratelimit-reset", "").isdigit():
                    wait = int(rh["x-ratelimit-reset"]) - int(time.time()) + 1
                if wait is None and b"rate limit" in (body or b"").lower():
                    wait = 60
                if wait is None and status == 403:
                    raise CollectError("%s: HTTP 403 for %s: the token lacks the permission this endpoint needs" % (self.label, where))
                if wait is not None and wait > 120:
                    raise CollectError("%s: rate limited for %s; retry after %d s" % (self.label, where, wait))
            elif status == 404:
                raise CollectError("%s: HTTP 404 for %s: not found, or not visible to this token" % (self.label, where))
            elif status < 500:
                raise CollectError("%s: HTTP %d for %s" % (self.label, status, where))
            last = "HTTP %d" % status
            self._sleep(max(1, min(wait if wait is not None else 2 ** attempt, 120)))
        raise CollectError("%s: %s for %s after %d attempts" % (self.label, last, where, self._attempts))

    def get_paged(self, path, params, key=None, max_pages=20):
        """Every page of a list endpoint (Link: rel="next"). Returns (items, complete, total_count):
        complete is False when the page limit cut the listing short; total_count is the API's own
        count of matches when it gives one."""
        items, url, p, pages, total = [], path, dict(params or {}), 0, None
        while url:
            data, rh = self.get(url, p)
            p = None
            got = data.get(key) if key else data
            if not isinstance(got, list):
                raise CollectError("%s: unexpected response shape for %s" % (self.label, urllib.parse.urlsplit(path).path))
            if key and pages == 0 and isinstance(data.get("total_count"), int):
                total = data["total_count"]
            items.extend(got)
            pages += 1
            m = re.search(r'<([^>]+)>;\s*rel="next"', rh.get("link", ""))
            url = m.group(1) if m else None
            if url and pages >= max_pages:
                return items, False, total
        return items, True, total


# ------------------------------------------------------------------ collection
def asset_kind(name):
    n = name.lower()
    if re.match(r"^wintelefluxana-\d+\.\d+\.\d+\.zip$", n):
        return "versioned-zip"
    if n == "wintelefluxana.zip":
        return "generic-zip"
    if n.endswith(".ps1"):
        return "bootstrap-script"
    if n.endswith(".sha256") or "sha256sums" in n:
        return "checksum"
    if "sbom" in n or n.endswith(".cdx.json") or n.endswith(".spdx.json"):
        return "sbom"
    if n.endswith(".zip"):
        return "other-zip"
    return "other"


def _day(ts):
    # GitHub's daily buckets start at midnight UTC; anything else is left as is and fails validation.
    return ts[:10] if isinstance(ts, str) and re.match(r"^\d{4}-\d{2}-\d{2}T00:00:00Z$", ts) else ts


def collect(repo, traffic_api, read_api, now=None):
    """One observation: everything read at one time, trimmed to what is kept (no URLs, no users)."""
    if not REPO_RE.match(repo or ""):
        raise CollectError("not a repository name: %r" % (repo,))
    now = now or utc_now()
    info, _ = read_api.get("/repos/" + repo)
    if not isinstance(info, dict) or str(info.get("full_name", "")).lower() != repo.lower():
        raise CollectError("the API answered for %r, not %s: was the repository renamed?" % (
            info.get("full_name") if isinstance(info, dict) else None, repo))
    clones, _ = traffic_api.get("/repos/%s/traffic/clones" % repo, {"per": "day"})
    views, _ = traffic_api.get("/repos/%s/traffic/views" % repo, {"per": "day"})
    issues, _ = read_api.get("/search/issues", {"q": "repo:%s is:issue is:open" % repo, "per_page": 1})
    latest, _ = read_api.get("/repos/%s/releases/latest" % repo, allow_404=True)
    releases, releases_complete, _ = read_api.get_paged("/repos/%s/releases" % repo, {"per_page": 100})
    start = (now.date() - dt.timedelta(days=WORKFLOW_WINDOW_DAYS)).isoformat()
    runs, runs_complete, runs_total = read_api.get_paged("/repos/%s/actions/runs" % repo,
                                                         {"created": ">=" + start, "per_page": 100},
                                                         key="workflow_runs", max_pages=MAX_RUN_PAGES)
    unique = {}
    for r in runs:                       # pages can shift while they are read: one entry per run ID
        unique.setdefault(r.get("id"), r)
    # The listing is capped (1000 results for a `created` filter), possibly without a next link:
    # it is complete only if it holds as many runs as the API says match.
    runs_complete = runs_complete and runs_total is not None and len(unique) >= runs_total
    obs = {
        "schema_version": SCHEMA_VERSION,
        "repository": repo,
        "observed_at": iso(now),
        "traffic": {m: {"count": d.get("count"), "uniques": d.get("uniques"),
                        "days": [{"date": _day(x.get("timestamp")), "count": x.get("count"), "uniques": x.get("uniques")}
                                 for x in d.get(m) or []]}
                    for m, d in (("clones", clones), ("views", views))},
        "repository_info": {
            "stars": info.get("stargazers_count"), "forks": info.get("forks_count"),
            "subscribers": info.get("subscribers_count"), "open_issues": issues.get("total_count"),
            "latest_release": (latest or {}).get("tag_name"),
            "latest_release_published": (latest or {}).get("published_at"),
        },
        "releases": [{"id": r.get("id"), "tag": r.get("tag_name"), "published": r.get("published_at"),
                      "prerelease": bool(r.get("prerelease")),
                      "assets": [{"id": a.get("id"), "name": a.get("name"), "created": a.get("created_at"),
                                  "download_count": a.get("download_count")} for a in r.get("assets") or []]}
                     for r in releases if not r.get("draft")],
        "releases_complete": releases_complete,
        "workflow_runs": {
            "since": start, "complete": runs_complete, "total_count": runs_total,
            "runs": [{"id": r.get("id"), "workflow": r.get("name"), "created": r.get("created_at"),
                      "status": r.get("status"), "conclusion": r.get("conclusion")} for r in unique.values()],
        },
    }
    validate_observation(obs, repo)
    return obs


def _int(v, what, minimum=0):
    if isinstance(v, bool) or not isinstance(v, int) or v < minimum:
        raise ValueError("%s is not a count: %r" % (what, v))
    return v


def validate_observation(obs, repo):
    """Raises ValueError for anything unexpected: a bad reading never reaches the record."""
    try:
        _validate(obs, repo)
    except (KeyError, TypeError, AttributeError, IndexError) as e:
        raise ValueError("malformed observation (%s)" % type(e).__name__)


def _validate(obs, repo):
    if not isinstance(obs, dict) or obs.get("schema_version") != SCHEMA_VERSION:
        raise ValueError("unknown observation schema")
    if obs.get("repository") != repo:
        raise ValueError("observation is for %r, not %s" % (obs.get("repository"), repo))
    t = parse_time(obs.get("observed_at"))
    for metric in METRICS:
        m = obs["traffic"][metric]
        _int(m.get("count"), metric + " count")
        _int(m.get("uniques"), metric + " uniques")
        seen = {}
        for d in m["days"]:
            day = parse_date(d.get("date"))
            if day > t.date():
                raise ValueError("%s reported for a future day %s" % (metric, day))
            c, u = _int(d.get("count"), metric), _int(d.get("uniques"), metric + " uniques")
            if u > c:
                raise ValueError("%s on %s: more unique than total" % (metric, day))
            if day in seen and seen[day] != (c, u):
                raise ValueError("%s reported twice for %s with different counts" % (metric, day))
            seen[day] = (c, u)
    ri = obs["repository_info"]
    for k in ("stars", "forks", "open_issues"):
        _int(ri.get(k), k)
    if ri.get("subscribers") is not None:
        _int(ri.get("subscribers"), "subscribers")
    if not isinstance(obs.get("releases_complete"), bool):
        raise ValueError("releases_complete missing")
    asset_ids = set()
    for r in obs["releases"]:
        _int(r.get("id"), "release id", 1)
        if not isinstance(r.get("tag"), str):
            raise ValueError("release without a tag")
        for a in r["assets"]:
            if _int(a.get("id"), "asset id", 1) in asset_ids:
                raise ValueError("asset %d listed twice" % a["id"])
            asset_ids.add(a["id"])
            _int(a.get("download_count"), "download count")
            if not isinstance(a.get("name"), str):
                raise ValueError("asset without a name")
            if a.get("created") is not None and parse_time(a["created"]) > t:
                raise ValueError("asset %d created after the observation" % a["id"])
    wr = obs["workflow_runs"]
    parse_date(wr.get("since"))
    if not isinstance(wr.get("complete"), bool):
        raise ValueError("workflow_runs.complete missing")
    if wr.get("total_count") is not None:
        _int(wr["total_count"], "workflow run total")
    ids = set()
    for r in wr["runs"]:
        if _int(r.get("id"), "run id", 1) in ids:
            raise ValueError("workflow run %d listed twice" % r["id"])
        ids.add(r["id"])
        parse_time(r.get("created"))
        if not isinstance(r.get("workflow"), str):
            raise ValueError("workflow run without a name")


# ------------------------------------------------------------------ CSV storage
def text_cell(s):
    """A text value as stored: never read as a spreadsheet formula."""
    s = "" if s is None else str(s).replace("\r", " ").replace("\n", " ")
    return "'" + s if s[:1] in ("=", "+", "-", "@", "\t") else s


def read_rows(path, fields):
    if not os.path.exists(path):
        return []
    with open(path, newline="", encoding="utf-8") as f:
        r = csv.DictReader(f)
        if r.fieldnames != fields:
            raise ValueError("%s has columns %s, expected %s" % (os.path.basename(path), r.fieldnames, fields))
        rows = list(r)
    for row in rows:
        if None in row or any(v is None for v in row.values()):
            raise ValueError("%s has a row with the wrong number of cells" % os.path.basename(path))
    return rows


def rows_text(fields, rows):
    buf = io.StringIO()
    w = csv.DictWriter(buf, fieldnames=fields, lineterminator="\n")
    w.writeheader()
    for row in rows:
        w.writerow({k: row.get(k, "") for k in fields})
    return buf.getvalue()


# ------------------------------------------------------------------ merging (pure, deterministic)
def is_provisional(day, observed_at):
    # Today's counts are partial and yesterday's may still be revised: both are reconciled later.
    return day >= parse_time(observed_at).date() - dt.timedelta(days=1)


def merge_traffic(existing, obs):
    """Upsert by UTC date and metric: the newest observation of a day's clones (or views) replaces
    older ones, up or down. An older observation processed late never replaces newer values, but
    can fill a metric that is still missing for that day. Other days are kept."""
    by_date = {r["date"]: dict(r) for r in existing}
    t = obs["observed_at"]
    for metric in METRICS:
        for d in obs["traffic"][metric]["days"]:
            row = by_date.setdefault(d["date"], dict({k: "" for k in TRAFFIC_FIELDS}, date=d["date"]))
            if row[metric + "_observed_at"] > t:
                continue
            row[metric], row[metric + "_uniques"] = str(d["count"]), str(d["uniques"])
            row[metric + "_provisional"] = "1" if is_provisional(parse_date(d["date"]), t) else "0"
            row[metric + "_observed_at"] = t
    return [by_date[k] for k in sorted(by_date)]


def merge_windows(existing, obs):
    """GitHub's own 14-day totals (count and rolling uniques), one row per observation and metric."""
    rows = {(r["observed_at"], r["metric"]): r for r in existing}
    for metric in METRICS:
        m = obs["traffic"][metric]
        dates = sorted(d["date"] for d in m["days"])
        rows[(obs["observed_at"], metric)] = {"observed_at": obs["observed_at"], "metric": metric,
                                              "first_date": dates[0] if dates else "", "last_date": dates[-1] if dates else "",
                                              "count": str(m["count"]), "uniques": str(m["uniques"])}
    return [rows[k] for k in sorted(rows)]


def merge_repository(existing, obs):
    by_date = {r["date"]: r for r in existing}
    t = obs["observed_at"]
    date = t[:10]
    if date in by_date and by_date[date]["observed_at"] > t:
        return [by_date[k] for k in sorted(by_date)]
    ri = obs["repository_info"]
    by_date[date] = {"date": date, "stars": str(ri["stars"]), "forks": str(ri["forks"]),
                     "subscribers": "" if ri.get("subscribers") is None else str(ri["subscribers"]),
                     "open_issues": str(ri["open_issues"]), "latest_release": text_cell(ri.get("latest_release")),
                     "latest_release_published": ri.get("latest_release_published") or "", "observed_at": t}
    return [by_date[k] for k in sorted(by_date)]


def merge_releases(existing, obs):
    """Cumulative download counters, one snapshot per observation and asset ID (IDs, not names)."""
    rows = {(r["observed_at"], r["asset_id"]): r for r in existing}
    t = obs["observed_at"]
    for r in obs["releases"]:
        for a in r["assets"]:
            rows[(t, str(a["id"]))] = {"observed_at": t, "release_id": str(r["id"]), "release_tag": text_cell(r["tag"]),
                                       "release_published": r.get("published") or "",
                                       "prerelease": "1" if r.get("prerelease") else "0", "asset_id": str(a["id"]),
                                       "asset_name": text_cell(a["name"]), "asset_kind": asset_kind(a["name"]),
                                       "asset_created": a.get("created") or "", "download_count": str(a["download_count"])}
    return [rows[k] for k in sorted(rows, key=lambda k: (k[0], int(k[1])))]


def merge_observations(existing, obs):
    rows = {r["observed_at"]: r for r in existing}
    wr = obs["workflow_runs"]
    rows[obs["observed_at"]] = {"observed_at": obs["observed_at"], "releases": str(len(obs["releases"])),
                                "assets": str(sum(len(r["assets"]) for r in obs["releases"])),
                                "releases_complete": "1" if obs["releases_complete"] else "0",
                                "workflow_runs": str(len(wr["runs"])),
                                "workflow_runs_total": "" if wr.get("total_count") is None else str(wr["total_count"]),
                                "workflow_runs_complete": "1" if wr["complete"] else "0"}
    return [rows[k] for k in sorted(rows)]


def merge_workflows(existing, coverage, obs):
    """Runs per UTC day and workflow, and the days a complete listing covered. Each covered day is
    replaced as a whole (runs can be deleted, so a day can drop to zero), unless a newer observation
    already covered it. An incomplete listing changes nothing. Returns (workflow rows, coverage rows)."""
    wr = obs["workflow_runs"]
    t = obs["observed_at"]
    key = lambda r: (r["date"], r["workflow"])
    if not wr["complete"]:
        return sorted(existing, key=key), sorted(coverage, key=lambda r: r["date"])
    cov = {r["date"]: dict(r) for r in coverage}
    queried = [d.isoformat() for d in days(parse_date(wr["since"]), parse_time(t).date())]
    replace = {d for d in queried if not (d in cov and cov[d]["observed_at"] > t)}
    agg = {}
    for r in wr["runs"]:
        day = r["created"][:10]
        if day not in replace:
            continue
        a = agg.setdefault((day, r["workflow"]), {"runs": 0, "completed": 0, "succeeded": 0, "failed": 0, "cancelled": 0})
        a["runs"] += 1
        if r.get("status") == "completed":
            a["completed"] += 1
            c = r.get("conclusion")
            if c == "success":
                a["succeeded"] += 1
            elif c in FAILED_CONCLUSIONS:
                a["failed"] += 1
            elif c == "cancelled":
                a["cancelled"] += 1
    rows = [r for r in existing if r["date"] not in replace]
    for (day, wf), a in agg.items():
        rows.append(dict({"date": day, "workflow": text_cell(wf), "observed_at": t}, **{k: str(v) for k, v in a.items()}))
    for d in replace:
        cov[d] = {"date": d, "provisional": "1" if is_provisional(parse_date(d), t) else "0", "observed_at": t}
    return sorted(rows, key=key), [cov[k] for k in sorted(cov)]


def merge(data, obs):
    workflows, coverage = merge_workflows(data["workflows"], data["coverage"], obs)
    return {"traffic": merge_traffic(data["traffic"], obs), "windows": merge_windows(data["windows"], obs),
            "repository": merge_repository(data["repository"], obs), "releases": merge_releases(data["releases"], obs),
            "workflows": workflows, "coverage": coverage,
            "observations": merge_observations(data["observations"], obs)}


# ------------------------------------------------------------------ figures used by the reports
def num(v):
    return int(v) if v not in ("", None) else None


def series(rows, field, prov_field=None):
    """{date: value} for the rows that have a value; with prov_field, completed (final) days only."""
    return {parse_date(r["date"]): num(r[field]) for r in rows
            if num(r[field]) is not None and not (prov_field and r[prov_field] == "1")}


def missing_dates(rows, field):
    """Days without a value between the first and the last day that has one (never-observed days)."""
    have = sorted(parse_date(r["date"]) for r in rows if r[field] != "")
    if not have:
        return []
    present = set(have)
    return [d.isoformat() for d in days(have[0], have[-1]) if d not in present]


def runs_per_day(workflows, coverage):
    """Runs per day, for completed days a complete listing covered. A covered day without runs is a
    zero; an uncovered or provisional day is missing, never zero."""
    out = {parse_date(r["date"]): 0 for r in coverage if r["provisional"] == "0"}
    for r in workflows:
        d = parse_date(r["date"])
        if d in out:
            out[d] += int(r["runs"])
    return out


def moving_average(values, first, last, n=7):
    out = {}
    for d in days(first, last):
        win = [values.get(d - dt.timedelta(days=i)) for i in range(n)]
        if all(v is not None for v in win):
            out[d] = sum(win) / n
    return out


def window_sum(values, end, n):
    present = [values[d] for d in (end - dt.timedelta(days=i) for i in range(n)) if d in values]
    return sum(present), len(present)


def download_change(releases, since, until=None, observations=()):
    """Downloads between two observations: the last at or before `since` (the baseline) and the
    last at or before `until`. Never spread over days. Per asset ID:
      in both          the difference; a counter that went down is a reset and left out
      only at the end  if the asset was created after the baseline, it is counted from zero;
                       otherwise its growth is unknown and left out
      only at the start  removed (deleted or replaced): left out
    `complete` is False when either observation's release listing was cut short."""
    times = sorted({r["observed_at"] for r in releases})
    base_t = max((x for x in times if x <= since), default=None)
    end_t = max((x for x in times if until is None or x <= until), default=None)
    out = {"total": 0, "kinds": {}, "from": base_t, "to": end_t, "measured": False, "resets": 0, "removed": 0,
           "unknown": 0, "new_assets": 0, "complete": True}
    if base_t is None or end_t is None or end_t <= base_t:
        return out
    out["measured"] = True
    inc = {r["observed_at"] for r in observations if r["releases_complete"] == "0"}
    out["complete"] = base_t not in inc and end_t not in inc
    base = {r["asset_id"]: r for r in releases if r["observed_at"] == base_t}
    end = {r["asset_id"]: r for r in releases if r["observed_at"] == end_t}
    for aid, e in end.items():
        b = base.get(aid)
        if b is not None:
            delta = int(e["download_count"]) - int(b["download_count"])
            if delta < 0:
                out["resets"] += 1
                continue
        elif e["asset_created"] and e["asset_created"] > base_t:
            delta = int(e["download_count"])
            out["new_assets"] += 1
        else:
            out["unknown"] += 1
            continue
        out["kinds"][e["asset_kind"]] = out["kinds"].get(e["asset_kind"], 0) + delta
        out["total"] += delta
    out["removed"] = len(set(base) - set(end))
    return out


def describe_change(ch):
    if not ch["measured"]:
        return "not measured (no observation before the period)"
    kinds = ", ".join("%s %d" % kv for kv in sorted(ch["kinds"].items())) or "none"
    notes = []
    if ch["new_assets"]:
        notes.append("%d asset(s) published in the period counted from zero" % ch["new_assets"])
    for k, label in (("resets", "counter(s) that went down left out"), ("removed", "asset(s) removed or replaced left out"),
                     ("unknown", "asset(s) without an earlier reading left out")):
        if ch[k]:
            notes.append("%d %s" % (ch[k], label))
    if not ch["complete"]:
        notes.append("the release listing was incomplete: partial")
    return "%d (%s) between the observations at %s and %s%s" % (
        ch["total"], kinds, ch["from"], ch["to"], "; " + "; ".join(notes) if notes else "")


# ------------------------------------------------------------------ SVG charts (standard library only)
COLORS = ["#2563eb", "#dc2626", "#059669", "#d97706", "#7c3aed", "#0891b2", "#4b5563"]


def esc(s):
    return html.escape(str(s), quote=True)


def _fmt(v):
    return str(int(round(v))) if abs(v - round(v)) < 1e-9 or v >= 10 else "%.1f" % v


def svg_chart(title, panels, first, last, events=(), note=""):
    """Stacked panels with their own y axes, over the same days. Missing days are gaps, not zero."""
    width, left, right, ph, gap, top = 900, 64, 16, 150, 46, 40
    height = top + len(panels) * (ph + gap) + (22 if note else 6)
    span = max((last - first).days, 1)
    x = lambda d: left + (width - left - right) * (d - first).days / span
    out = ['<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d" font-family="sans-serif" font-size="11">'
           % (width, height, width, height),
           '<rect width="100%" height="100%" fill="#ffffff"/>',
           '<text x="%d" y="22" font-size="15" font-weight="bold">%s</text>' % (left, esc(title))]
    for i, p in enumerate(panels):
        y0 = top + i * (ph + gap) + 16
        vals = [v for _, s, _ in p["series"] for v in s.values()]
        top_value = max(vals) if vals and max(vals) > 0 else 1
        vmax = top_value * 1.1
        y = lambda v, y0=y0, vmax=vmax: y0 + ph - ph * v / vmax
        out.append('<text x="%d" y="%d" font-weight="bold">%s</text>' % (left, y0 - 6, esc(p["title"])))
        out.append('<rect x="%d" y="%d" width="%d" height="%d" fill="none" stroke="#d1d5db"/>' % (left, y0, width - left - right, ph))
        for frac in (0, 0.5, 1):
            v = top_value * frac
            out.append('<text x="%d" y="%.1f" text-anchor="end" fill="#6b7280">%s</text>' % (left - 6, y(v) + 4, esc(_fmt(v))))
        for ev_date, label in events:
            if first <= ev_date <= last:
                out.append('<line x1="%.1f" y1="%d" x2="%.1f" y2="%d" stroke="#9ca3af" stroke-dasharray="3,3"/>' % (x(ev_date), y0, x(ev_date), y0 + ph))
                if i == 0:
                    out.append('<text x="%.1f" y="%d" fill="#6b7280" font-size="10">%s</text>' % (x(ev_date) + 3, y0 + 11, esc(label)))
        lx = left + 4
        for j, (label, s, dashed) in enumerate(p["series"]):
            color = COLORS[j % len(COLORS)]
            seg = []
            for d in list(days(first, last)) + [None]:
                if d is not None and d in s:
                    seg.append("%.1f,%.1f" % (x(d), y(s[d])))
                    continue
                if len(seg) == 1:
                    cx, cy = seg[0].split(",")
                    out.append('<circle cx="%s" cy="%s" r="2.5" fill="%s"/>' % (cx, cy, color))
                elif seg:
                    out.append('<polyline fill="none" stroke="%s" stroke-width="1.5"%s points="%s"/>'
                               % (color, ' stroke-dasharray="5,3"' if dashed else "", " ".join(seg)))
                seg = []
            out.append('<text x="%d" y="%d" fill="%s">%s</text>' % (lx, y0 + ph + 14, color, esc(label)))
            lx += 8 + 7 * len(label)
        out.append('<text x="%d" y="%d" fill="#6b7280">%s</text>' % (left, y0 + ph + 28, esc(first.isoformat())))
        out.append('<text x="%d" y="%d" fill="#6b7280" text-anchor="end">%s</text>' % (width - right, y0 + ph + 28, esc(last.isoformat())))
    if note:
        out.append('<text x="%d" y="%d" fill="#6b7280">%s</text>' % (left, height - 8, esc(note)))
    out.append("</svg>")
    return "\n".join(out) + "\n"


# ------------------------------------------------------------------ Markdown reports
def md(s):
    """Externally sourced text in Markdown: one line, no markup, no HTML."""
    s = "" if s is None else str(s).replace("\r", " ").replace("\n", " ")
    s = s[1:] if s[:2] in ("'=", "'+", "'-", "'@") else s
    return re.sub(r"([\\`*_{}\[\]()<>#|!~])", r"\\\1", s)


def pct(new, old):
    if old in (None, 0) or new is None:
        return "n/a"
    return "%+.0f%%" % (100.0 * (new - old) / old)


def week_start(d):
    return d - dt.timedelta(days=d.weekday())


def final_series(traffic, workflows, coverage):
    """The completed-day series the reports use, by label."""
    return [("Clones", series(traffic, "clones", "clones_provisional")),
            ("Sum of daily unique cloners (not unique people)", series(traffic, "clones_uniques", "clones_provisional")),
            ("Views", series(traffic, "views", "views_provisional")),
            ("Sum of daily unique visitors (not unique people)", series(traffic, "views_uniques", "views_provisional")),
            ("Workflow runs (our own automation)", runs_per_day(workflows, coverage))]


def weekly_reports(traffic, workflows, coverage, releases, observations):
    """One report per completed ISO week (Monday to Sunday, UTC) with any recorded day. Each metric
    has its own count of recorded days; a change is given only when both weeks are complete for it."""
    metrics = final_series(traffic, workflows, coverage)
    all_days = [d for _, s in metrics for d in s]
    if not all_days:
        return {}
    last = max(all_days)
    reports = {}
    w = week_start(min(all_days))
    while w + dt.timedelta(days=6) <= last:
        prev = w - dt.timedelta(days=7)
        week_days = lambda start: [start + dt.timedelta(days=i) for i in range(7)]
        rows, any_data = [], False
        for label, s in metrics:
            cur_d = [d for d in week_days(w) if d in s]
            prev_d = [d for d in week_days(prev) if d in s]
            any_data = any_data or bool(cur_d)
            cur_v = sum(s[d] for d in cur_d) if cur_d else None
            prev_v = sum(s[d] for d in prev_d) if prev_d else None
            change = pct(cur_v, prev_v) if len(cur_d) == 7 and len(prev_d) == 7 else "n/a (incomplete week)"
            show = lambda v: "-" if v is None else str(v)
            rows.append("| %s | %s | %d/7 | %s | %d/7 | %s |" % (label, show(cur_v), len(cur_d), show(prev_v), len(prev_d), change))
        if any_data:
            iy, iw, _ = w.isocalendar()
            end = w + dt.timedelta(days=7)
            ch = download_change(releases, w.isoformat() + "T23:59:59Z", end.isoformat() + "T23:59:59Z", observations)
            lines = ["# Week %d-W%02d (%s to %s, UTC)" % (iy, iw, w, w + dt.timedelta(days=6)), "",
                     "| Metric | This week | Days recorded | Previous week | Days recorded | Change |",
                     "|---|---|---|---|---|---|"] + rows + [
                     "", "A day counts as recorded when a completed (no longer provisional) value exists for that metric. "
                     "A change is shown only when both weeks have all 7 days of that metric.", "",
                     "Release asset downloads: %s." % describe_change(ch), "",
                     "Download counters are read once a day, at the time of each observation, so this is the change "
                     "between two readings (from the last reading on the week's Monday or before, to the last on the "
                     "next Monday or before), not an exact Monday-to-Monday total.", "",
                     "Clones and downloads include automated clients (our own CI among them); views are page views, not "
                     "installations. Daily unique counts cannot be added up into a number of people.", ""]
            reports["%d-W%02d.md" % (iy, iw)] = "\n".join(lines)
        w += dt.timedelta(days=7)
    return reports


def render(data, events, repo):
    """Every generated file (path -> text) from the merged data. Deterministic: no clock reads."""
    traffic, windows, repository, releases, workflows, coverage, observations = (
        data[k] for k in ("traffic", "windows", "repository", "releases", "workflows", "coverage", "observations"))
    obs_times = [r["observed_at"] for r in observations]
    tdates = [parse_date(r["date"]) for r in traffic]
    final = sorted(set(series(traffic, "clones", "clones_provisional")) | set(series(traffic, "views", "views_provisional")))
    files = {}
    meta = {"schema_version": SCHEMA_VERSION, "repository": repo,
            "collection_started": obs_times[0] if obs_times else None,
            "latest_observation": obs_times[-1] if obs_times else None, "observations": len(obs_times),
            "traffic_first_date": min(tdates).isoformat() if tdates else None,
            "traffic_last_date": max(tdates).isoformat() if tdates else None,
            "traffic_last_final_date": final[-1].isoformat() if final else None,
            "missing_clone_dates": missing_dates(traffic, "clones"),
            "missing_view_dates": missing_dates(traffic, "views"),
            "files": {"traffic-daily.csv": "clones, unique cloners, views, unique visitors per UTC day; each metric "
                                           "with the reading that set it and whether it is still provisional",
                      "traffic-window.csv": "GitHub's own 14-day totals and rolling unique counts, per observation",
                      "repository-daily.csv": "stars, forks, watchers, open issues (without pull requests), latest release",
                      "release-downloads.csv": "cumulative download counter per release asset ID, per observation",
                      "workflow-daily.csv": "this repository's own workflow runs per UTC day (context for clone counts)",
                      "workflow-coverage.csv": "days a complete listing of runs covered (a covered day without rows had no runs)",
                      "observations.csv": "one row per observation: how many releases, assets and runs it listed, "
                                          "and whether those listings were complete"}}
    files["data/metadata.json"] = json.dumps(meta, indent=2, sort_keys=True) + "\n"

    ev = list(events)
    clones, cu = series(traffic, "clones"), series(traffic, "clones_uniques")
    views, vu = series(traffic, "views"), series(traffic, "views_uniques")
    runs_day = runs_per_day(workflows, coverage)
    if tdates:
        a, b = min(tdates), max(tdates)
        files["charts/clones.svg"] = svg_chart("Daily git clones (all clients, automated included)", [
            {"title": "Clones per day", "series": [("clones", clones, False), ("7-day average", moving_average(clones, a, b), True)]},
            {"title": "Unique cloners per day (not addable across days)", "series": [("unique cloners", cu, False)]}], a, b, ev,
            "Missing days are gaps. Today and yesterday are provisional.")
        files["charts/visitors.svg"] = svg_chart("Repository page views", [
            {"title": "Views per day", "series": [("views", views, False), ("7-day average", moving_average(views, a, b), True)]},
            {"title": "Unique visitors per day (not addable across days)", "series": [("unique visitors", vu, False)]}], a, b, ev,
            "Page views on github.com; they do not mean installations.")
        ca = min([a] + list(runs_day))
        cb = max([b] + list(runs_day))
        files["charts/ci-activity.svg"] = svg_chart("Our own workflow runs next to clone traffic", [
            {"title": "Workflow runs per completed day (this repository)", "series": [("runs", runs_day, False)]},
            {"title": "Clones per day", "series": [("clones", clones, False)]}], ca, cb, ev,
            "Context only: CI checkouts are one likely source of clones, not a count to subtract.")
    if repository:
        rd = [parse_date(r["date"]) for r in repository]
        files["charts/stars-forks.svg"] = svg_chart("Stars and forks", [
            {"title": "Stars", "series": [("stars", series(repository, "stars"), False)]},
            {"title": "Forks", "series": [("forks", series(repository, "forks"), False)]}], min(rd), max(rd), ev)
    if releases:
        per_kind, last_by_day = {}, {}
        for r in releases:
            last_by_day.setdefault(r["observed_at"][:10], {}).setdefault(r["observed_at"], []).append(r)
        for day, by_t in last_by_day.items():
            for r in by_t[max(by_t)]:
                k = parse_date(day)
                per_kind.setdefault(r["asset_kind"], {})
                per_kind[r["asset_kind"]][k] = per_kind[r["asset_kind"]].get(k, 0) + int(r["download_count"])
        od = [parse_date(d) for d in last_by_day]
        files["charts/downloads.svg"] = svg_chart("Release asset downloads (cumulative counters of the assets listed)", [
            {"title": "Downloads to date, by kind of asset", "series": [(k, v, False) for k, v in sorted(per_kind.items())]}],
            min(od), max(od), ev, "Downloads are not installations: one install fetches several assets; clients may be automated.")

    for name, text in weekly_reports(traffic, workflows, coverage, releases, observations).items():
        files["reports/weekly/" + name] = text
    files["README.md"] = _readme(repo, meta, data, files)
    return files


def _readme(repo, meta, data, files):
    traffic, windows, repository, releases, workflows, coverage, observations = (
        data[k] for k in ("traffic", "windows", "repository", "releases", "workflows", "coverage", "observations"))
    L = ["# Traffic and adoption record: %s" % md(repo), "",
         "Generated daily by `tools/traffic/traffic_stats.py` on the default branch (see its README there). "
         "This branch holds data and generated reports only.", ""]
    if not observations:
        return "\n".join(L + ["No observation yet.", ""])
    miss = lambda k: (", ".join(meta[k][:30]) + (" ..." if len(meta[k]) > 30 else "")) if meta[k] else "none"
    L += ["## Collection", "",
          "- Collection started: %s" % meta["collection_started"],
          "- Latest observation: %s" % meta["latest_observation"],
          "- Observations: %d" % meta["observations"],
          "- Traffic days recorded: %s to %s; final up to %s (the last two days of each reading are provisional until a "
          "later reading)" % (meta["traffic_first_date"] or "-", meta["traffic_last_date"] or "-", meta["traffic_last_final_date"] or "-"),
          "- Days without clone data: %s" % miss("missing_clone_dates"),
          "- Days without view data: %s" % miss("missing_view_dates"),
          "", "A day without data was never observed (a gap); a zero is stored only when GitHub reported zero.", ""]
    fs = final_series(traffic, workflows, coverage)[:4]
    if meta["traffic_last_final_date"]:
        end = parse_date(meta["traffic_last_final_date"])
        L += ["## Traffic", "", "Completed days only, up to %s (UTC). Each cell gives the days that had data." % end, "",
              "| | Last 7 days | Last 30 days | All recorded days |", "|---|---|---|---|"]
        for label, s in fs:
            s7, n7 = window_sum(s, end, 7)
            s30, n30 = window_sum(s, end, 30)
            L.append("| %s | %d (%d/7 days) | %d (%d/30 days) | %d (%d days) |" % (label, s7, n7, s30, n30, sum(s.values()), len(s)))
        for w in [w for w in windows if w["observed_at"] == meta["latest_observation"]]:
            L += ["", "GitHub's own %s total for %s to %s: %s, with %s unique (unique across those days, as GitHub counts them)."
                  % (w["metric"], w["first_date"] or "-", w["last_date"] or "-", w["count"], w["uniques"])]
        L.append("")
    if repository:
        r = repository[-1]
        L += ["## Repository", "", "As of %s:" % r["observed_at"], "",
              "- Stars: %s" % r["stars"], "- Forks: %s" % r["forks"],
              "- Watchers: %s" % (r["subscribers"] or "not reported"),
              "- Open issues (pull requests not counted): %s" % r["open_issues"],
              "- Latest release: %s (%s)" % (md(r["latest_release"]) or "none", r["latest_release_published"] or "-"), ""]
    latest_obs = observations[-1]
    if releases:
        latest_t = releases[-1]["observed_at"]
        by_release = {}
        for r in releases:
            if r["observed_at"] == latest_t:
                k = by_release.setdefault((r["release_published"], r["release_tag"]), {})
                k[r["asset_kind"]] = k.get(r["asset_kind"], 0) + int(r["download_count"])
        L += ["## Release downloads", "",
              "Download counters as of %s, by kind of asset, for the 10 newest releases. One installation fetches several "
              "assets (the one-line installer downloads `get.ps1`, then a ZIP), and automated clients download too: these "
              "are not installations." % latest_t]
        if latest_obs["observed_at"] == latest_t and latest_obs["releases_complete"] == "0":
            L += ["", "**Partial:** the release listing was cut short at this observation, so some releases are missing."]
        L += ["", "| Release | Published | ZIP (versioned) | ZIP (generic) | get.ps1 | Checksums | SBOM | Other |",
              "|---|---|---|---|---|---|---|---|"]
        for (pub, tag), k in sorted(by_release.items(), reverse=True)[:10]:
            L.append("| %s | %s | %d | %d | %d | %d | %d | %d |" % (md(tag), pub[:10] or "-", k.get("versioned-zip", 0), k.get("generic-zip", 0),
                     k.get("bootstrap-script", 0), k.get("checksum", 0), k.get("sbom", 0), k.get("other", 0) + k.get("other-zip", 0)))
        ch = download_change(releases, iso(parse_time(latest_t) - dt.timedelta(days=7)), latest_t, observations)
        L += ["", "Change over about the last week: %s." % describe_change(ch), ""]
    if coverage:
        rpd = runs_per_day(workflows, coverage)
        if rpd:
            end_d = max(rpd)
            week = {end_d - dt.timedelta(days=i) for i in range(7)} & set(rpd)
            per_wf = {}
            for r in workflows:
                if parse_date(r["date"]) in week:
                    a = per_wf.setdefault(r["workflow"], [0, 0, 0])
                    a[0] += int(r["runs"]); a[1] += int(r["failed"]); a[2] += int(r["cancelled"])
            L += ["## Our own automation", "",
                  "Workflow runs in this repository on %d completed day(s) up to %s. CI checkouts are likely one source "
                  "of the clone counts above. This is context, not a number to subtract: what remains would not be a "
                  "count of people." % (len(week), end_d), "",
                  "| Workflow | Runs | Failed | Cancelled |", "|---|---|---|---|"]
            ranked = sorted(per_wf.items(), key=lambda kv: (-kv[1][0], kv[0]))
            for wf, a in ranked[:10]:
                L.append("| %s | %d | %d | %d |" % ((md(wf),) + tuple(a)))
            if len(ranked) > 10:
                rest = [sum(a[i] for _, a in ranked[10:]) for i in range(3)]
                L.append("| %d other workflows | %d | %d | %d |" % ((len(ranked) - 10,) + tuple(rest)))
            if not ranked:
                L.append("| (no runs) | 0 | 0 | 0 |")
            L.append("")
    if latest_obs["workflow_runs_complete"] == "0":
        L += ["The latest listing of workflow runs was incomplete (%s of %s listed), so it was not recorded." % (
              latest_obs["workflow_runs"], latest_obs["workflow_runs_total"] or "unknown"), ""]
    charts = ["charts/%s.svg" % c for c in CHARTS if "charts/%s.svg" % c in files]
    if charts:
        L += ["## Charts", ""] + ["![%s](%s)" % (p[7:-4], p) for p in charts] + [""]
    weeks = sorted((p for p in files if p.startswith("reports/weekly/")), reverse=True)
    if weeks:
        L += ["## Weekly reports", ""] + ["- [%s](%s)" % (p[15:-3], p) for p in weeks[:12]] + [""]
    L += ["## What these numbers are not", "",
          "- Clones are full clones as GitHub counts them, by anyone or anything: automated clients, mirrors and most "
          "likely our own CI among them.",
          "- Page views and visitors are views of the repository on github.com, not installations.",
          "- Daily unique counts cannot be added into a number of people: the same person or bot is counted again on "
          "each day. Sums of them are labelled as such.",
          "- wintelefluxana does not phone home, so the number of installations or active users is unknown, and none is "
          "estimated here.",
          "- GitHub keeps traffic for 14 days: a day that no reading covered within that time stays missing (a gap, "
          "never zero).", ""]
    return "\n".join(L)


# ------------------------------------------------------------------ the record on disk (untrusted)
def check_tree(data_dir):
    """The checkout must hold only the files this tool writes: regular files, no links, no
    executables, nothing else (no scripts, workflows or hooks). Checked before anything is read."""
    if os.path.islink(data_dir) or not os.path.isdir(data_dir):
        raise ValueError("refusing %s: not a plain directory" % data_dir)
    problems = []

    def walk(path, rel):
        with os.scandir(path) as it:
            for e in sorted(it, key=lambda e: e.name):
                r = (rel + "/" if rel else "") + e.name
                if r == ".git":
                    if e.is_symlink() or not e.is_dir(follow_symlinks=False):
                        problems.append(".git is not a plain directory")
                    continue
                st = os.lstat(e.path)
                junction = getattr(e, "is_junction", lambda: False)()
                if stat.S_ISLNK(st.st_mode) or junction:
                    problems.append("%s is a link" % r)
                elif stat.S_ISDIR(st.st_mode):
                    if r in ALLOWED_DIRS:
                        walk(e.path, r)
                    else:
                        problems.append("%s/ is not expected" % r)
                elif not stat.S_ISREG(st.st_mode):
                    problems.append("%s is not a regular file" % r)
                elif not ALLOWED_FILE.match(r):
                    problems.append("%s is not expected" % r)
                elif os.name != "nt" and st.st_mode & 0o111:
                    problems.append("%s is executable" % r)
    walk(data_dir, "")
    if problems:
        raise ValueError("refusing %s: %s" % (data_dir, "; ".join(problems[:10])))


def load(data_dir):
    return {k: read_rows(os.path.join(data_dir, *p.split("/")), f) for k, (p, f) in DATA_FILES.items()}


def read_events(path):
    if not path or not os.path.exists(path):
        return []
    out = []
    with open(path, newline="", encoding="utf-8") as f:
        for r in csv.DictReader(f):
            out.append((parse_date(r["date"]), r["label"][:40]))
    return sorted(out)


def check_target(data_dir, repo, branch=STATS_BRANCH):
    """The folder must be a checkout of `branch` whose origin is `repo` on github.com."""
    if branch != STATS_BRANCH:
        raise ValueError("refusing to write to branch %r: only %s holds statistics" % (branch, STATS_BRANCH))

    def git(*a):
        r = subprocess.run(["git", "-C", data_dir] + list(a), capture_output=True, text=True)
        return r.stdout.strip() if r.returncode == 0 else None
    if os.path.realpath(git("rev-parse", "--show-toplevel") or "") != os.path.realpath(data_dir):
        raise ValueError("refusing to write: %s is not the top of a git checkout" % data_dir)
    head = git("symbolic-ref", "--short", "HEAD")
    if head != branch:
        raise ValueError("refusing to write: %s is on %r, not %s" % (data_dir, head, branch))
    url = (git("config", "--get", "remote.origin.url") or "").rstrip("/")
    m = re.match(r"^(?:https://github\.com/|git@github\.com:)([^/]+/[^/]+?)(?:\.git)?$", url)
    if not m or m.group(1).lower() != repo.lower():
        raise ValueError("refusing to write: origin of %s is not github.com/%s" % (data_dir, repo))


def write_files(data_dir, files):
    root = os.path.realpath(data_dir)
    for rel in sorted(files):
        if not ALLOWED_FILE.match(rel):
            raise ValueError("refusing to write %s: not a statistics file" % rel)
        path = os.path.join(root, *rel.split("/"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        real = os.path.realpath(path)
        if os.path.islink(path) or not real.startswith(root + os.sep) or (os.sep + ".git" + os.sep) in real[len(root):] + os.sep:
            raise ValueError("refusing to write %s: it resolves outside the checkout" % rel)
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(files[rel])


def update(data_dir, obs, repo, events=(), branch=STATS_BRANCH, git_check=True):
    if git_check:
        check_target(data_dir, repo, branch)
    elif branch != STATS_BRANCH:
        raise ValueError("refusing to write to branch %r: only %s holds statistics" % (branch, STATS_BRANCH))
    validate_observation(obs, repo)
    if os.path.lexists(data_dir):
        check_tree(data_dir)
    data = merge(load(data_dir), obs)          # everything is read, merged and rendered before anything is written
    files = {p: rows_text(f, data[k]) for k, (p, f) in DATA_FILES.items()}
    files.update(render(data, list(events), repo))
    write_files(data_dir, files)
    return data


# ------------------------------------------------------------------ command line
def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("collect", help="read the GitHub API and write one observation")
    c.add_argument("--repo", required=True)
    c.add_argument("--out", required=True)
    u = sub.add_parser("update", help="merge an observation into a checkout of the traffic-stats branch")
    u.add_argument("--repo", required=True)
    u.add_argument("--observation", required=True)
    u.add_argument("--data-dir", required=True)
    u.add_argument("--events")
    u.add_argument("--branch", default=STATS_BRANCH)
    u.add_argument("--no-git-check", action="store_true", help="for a local dry run into a scratch folder")
    s = sub.add_parser("status", help="list the days missing from the record")
    s.add_argument("--data-dir", required=True)
    a = ap.parse_args(argv)
    try:
        if a.cmd == "collect":
            token = os.environ.get("TRAFFIC_READ_TOKEN", "").strip()
            if not token:
                raise CollectError("TRAFFIC_READ_TOKEN is not set (a fine-grained token with Administration: read)")
            traffic_api = GitHub(token, label="traffic API (TRAFFIC_READ_TOKEN)")
            read_api = GitHub(os.environ.get("GITHUB_READ_TOKEN", "").strip() or None, label="GitHub API")
            obs = collect(a.repo, traffic_api, read_api)
            with open(a.out, "w", encoding="utf-8", newline="\n") as f:
                json.dump(obs, f, indent=1, sort_keys=True)
            wr = obs["workflow_runs"]
            print("Observed %s at %s: %d traffic days, %d releases%s, %d of %s workflow runs%s; %d API calls"
                  % (a.repo, obs["observed_at"], len(obs["traffic"]["clones"]["days"]), len(obs["releases"]),
                     "" if obs["releases_complete"] else " (listing cut short)", len(wr["runs"]), wr["total_count"],
                     "" if wr["complete"] else " (incomplete: not recorded)", traffic_api.calls + read_api.calls))
        elif a.cmd == "update":
            with open(a.observation, encoding="utf-8") as f:
                obs = json.load(f)
            data = update(a.data_dir, obs, a.repo, read_events(a.events), a.branch, not a.no_git_check)
            print("Merged %s: %d traffic days, %d release snapshots, %d workflow-day rows"
                  % (obs["observed_at"], len(data["traffic"]), len(data["releases"]), len(data["workflows"])))
        else:
            check_tree(a.data_dir)
            with open(os.path.join(a.data_dir, "data", "metadata.json"), encoding="utf-8") as f:
                meta = json.load(f)
            print("Latest observation: %s; traffic %s to %s; days without clones: %s; days without views: %s" % (
                meta["latest_observation"], meta["traffic_first_date"], meta["traffic_last_date"],
                ", ".join(meta["missing_clone_dates"]) or "none", ", ".join(meta["missing_view_dates"]) or "none"))
    except (CollectError, ValueError, OSError, KeyError) as e:
        print("traffic_stats: %s" % e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
