"""Tests for traffic_stats.py: synthetic data only, no network, no credentials.

Run: python -m unittest discover -s tools/traffic -v
"""
import contextlib
import copy
import datetime as dt
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
import xml.dom.minidom

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import traffic_stats as ts  # noqa: E402

REPO = "Example/project"
FAKE_TOKEN = "github_pat_FAKE0123456789SECRET"


def day_list(start, counts):
    """[(count, uniques), ...] from `start` (YYYY-MM-DD) on."""
    d0 = dt.date.fromisoformat(start)
    return [{"date": (d0 + dt.timedelta(days=i)).isoformat(), "count": c, "uniques": u} for i, (c, u) in enumerate(counts)]


def make_obs(observed_at, clones=(), views=None, stars=1, forks=0, releases=None, runs=(), since=None, complete=True):
    clones = list(clones)
    views = list(views) if views is not None else copy.deepcopy(clones)
    return {
        "schema_version": 1, "repository": REPO, "observed_at": observed_at,
        "traffic": {"clones": {"count": sum(d["count"] for d in clones), "uniques": max([d["uniques"] for d in clones] or [0]), "days": clones},
                    "views": {"count": sum(d["count"] for d in views), "uniques": max([d["uniques"] for d in views] or [0]), "days": views}},
        "repository_info": {"stars": stars, "forks": forks, "subscribers": 1, "open_issues": 0,
                            "latest_release": "v1.0.0", "latest_release_published": "2026-12-01T10:00:00Z"},
        "releases": releases if releases is not None else [],
        "releases_complete": True,
        "workflow_runs": {"since": since or (ts.parse_time(observed_at).date() - dt.timedelta(days=14)).isoformat(),
                          "complete": complete, "runs": list(runs)},
    }


def release(rid, tag, assets):
    return {"id": rid, "tag": tag, "published": "2026-12-01T10:00:00Z", "prerelease": False,
            "assets": [{"id": aid, "name": name, "download_count": n} for aid, name, n in assets]}


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def traffic_rows(obs_list, existing=None):
    rows = existing or []
    for o in obs_list:
        rows = ts.merge_traffic(rows, o)
    return rows


class MergeTraffic(unittest.TestCase):
    def test_initial_backfill_keeps_every_day_and_marks_the_last_two_provisional(self):
        rows = traffic_rows([make_obs("2026-12-15T04:37:00Z", day_list("2026-12-01", [(5, 2)] * 14))])
        self.assertEqual([r["date"] for r in rows][0], "2026-12-01")
        self.assertEqual(len(rows), 14)
        self.assertEqual([r["provisional"] for r in rows[-3:]], ["0", "0", "1"])   # 12-14 is yesterday

    def test_overlapping_windows_are_reconciled_not_appended(self):
        a = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-01", [(10, 3)] * 14))
        b = make_obs("2026-12-22T04:37:00Z", day_list("2026-12-08", [(10, 3)] * 14))
        rows = traffic_rows([a, b])
        dates = [r["date"] for r in rows]
        self.assertEqual(dates[0], "2026-12-01")
        self.assertEqual(dates[-1], "2026-12-21")
        self.assertEqual(len(dates), len(set(dates)))
        self.assertEqual(sum(int(r["clones"]) for r in rows), 21 * 10)   # never summed across readings

    def test_newest_reading_wins_up_and_down_not_the_maximum(self):
        a = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(50, 9), (7, 2)]))
        b = make_obs("2026-12-16T04:37:00Z", day_list("2026-12-10", [(40, 8), (12, 3)]))
        rows = {r["date"]: r for r in traffic_rows([a, b])}
        self.assertEqual(rows["2026-12-10"]["clones"], "40")     # revised down
        self.assertEqual(rows["2026-12-11"]["clones"], "12")     # revised up

    def test_an_older_reading_processed_late_does_not_replace_a_newer_one(self):
        a = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(50, 9)]))
        b = make_obs("2026-12-16T04:37:00Z", day_list("2026-12-10", [(40, 8)]))
        self.assertEqual(traffic_rows([b, a])[0]["clones"], "40")
        self.assertEqual(traffic_rows([a, b]), traffic_rows([b, a]))

    def test_repeating_the_same_reading_changes_nothing(self):
        a = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-01", [(3, 1)] * 14))
        once = traffic_rows([a])
        self.assertEqual(traffic_rows([a], copy.deepcopy(once)), once)

    def test_out_of_order_days_in_a_response_are_stored_in_date_order(self):
        days = day_list("2026-12-01", [(1, 1), (2, 1), (3, 1)])
        rows = traffic_rows([make_obs("2026-12-15T04:37:00Z", list(reversed(days)))])
        self.assertEqual([r["date"] for r in rows], ["2026-12-01", "2026-12-02", "2026-12-03"])

    def test_days_outside_the_new_window_are_kept_and_a_gap_stays_a_gap(self):
        a = make_obs("2026-12-05T04:37:00Z", day_list("2026-12-01", [(4, 1)] * 4))
        b = make_obs("2026-12-25T04:37:00Z", day_list("2026-12-11", [(0, 0)] * 14))
        rows = traffic_rows([a, b])
        dates = {r["date"]: r for r in rows}
        self.assertIn("2026-12-01", dates)
        self.assertNotIn("2026-12-07", dates)            # never observed: missing, not zero
        self.assertEqual(dates["2026-12-11"]["clones"], "0")   # explicitly reported zero
        files = ts.render({"traffic": rows, "windows": [], "repository": [], "releases": [], "workflows": []}, [], REPO)
        meta = json.loads(files["data/metadata.json"])
        self.assertEqual(meta["missing_dates"], ["2026-12-%02d" % d for d in range(5, 11)])

    def test_duplicate_days_in_a_response(self):
        same = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)]) * 2)
        ts.validate_observation(same, REPO)              # the same values twice: accepted, stored once
        self.assertEqual(len(traffic_rows([same])), 1)
        clash = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)]) + day_list("2026-12-10", [(4, 1)]))
        with self.assertRaises(ValueError):
            ts.validate_observation(clash, REPO)


class Validation(unittest.TestCase):
    def test_rejects_malformed_readings(self):
        good = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)]))
        ts.validate_observation(good, REPO)
        bad = []
        o = copy.deepcopy(good); o["traffic"]["clones"]["days"][0]["count"] = -1; bad.append(o)
        o = copy.deepcopy(good); o["traffic"]["clones"]["days"][0]["count"] = "3"; bad.append(o)
        o = copy.deepcopy(good); o["traffic"]["clones"]["days"][0]["uniques"] = 9; bad.append(o)
        o = copy.deepcopy(good); o["traffic"]["clones"]["days"][0]["date"] = "2026-12-10T05:00:00Z"; bad.append(o)
        o = copy.deepcopy(good); o["traffic"]["clones"]["days"][0]["date"] = "2026-12-20"; bad.append(o)   # future
        o = copy.deepcopy(good); o["schema_version"] = 2; bad.append(o)
        o = copy.deepcopy(good); o["repository"] = "Other/project"; bad.append(o)
        o = copy.deepcopy(good); del o["traffic"]["views"]; bad.append(o)
        o = copy.deepcopy(good); o["releases"] = [release(1, "v1", [(0, "x.zip", 1)])]; bad.append(o)
        for o in bad:
            with self.assertRaises(ValueError):
                ts.validate_observation(o, REPO)

    def test_a_failed_reading_leaves_the_record_untouched(self):
        with tempfile.TemporaryDirectory() as d:
            ts.update(d, make_obs("2026-12-15T04:37:00Z", day_list("2026-12-01", [(5, 2)] * 14)), REPO, git_check=False)
            before = {f: read(os.path.join(d, f)) for f in ("data/traffic-daily.csv", "README.md")}
            broken = make_obs("2026-12-16T04:37:00Z", day_list("2026-12-02", [(5, 2)] * 14))
            broken["traffic"]["views"]["days"][3]["uniques"] = 99
            with self.assertRaises(ValueError):
                ts.update(d, broken, REPO, git_check=False)
            after = {f: read(os.path.join(d, f)) for f in before}
            self.assertEqual(before, after)

    def test_an_unexpected_csv_schema_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, "data"))
            with open(os.path.join(d, "data", "traffic-daily.csv"), "w", encoding="utf-8") as f:
                f.write("date,clones\n2026-12-01,3\n")
            with self.assertRaises(ValueError):
                ts.update(d, make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)])), REPO, git_check=False)


class Releases(unittest.TestCase):
    def test_assets_are_kept_by_id_and_classified(self):
        r = release(10, "v1.11.0", [(101, "wintelefluxana-1.11.0.zip", 5), (102, "wintelefluxana.zip", 9),
                                    (103, "get.ps1", 20), (104, "wintelefluxana-1.11.0.zip.sha256", 2),
                                    (105, "wintelefluxana-1.11.0.sbom.cdx.json", 1)])
        rows = ts.merge_releases([], make_obs("2026-12-15T04:37:00Z", releases=[r]))
        self.assertEqual({x["asset_id"]: x["asset_kind"] for x in rows},
                         {"101": "versioned-zip", "102": "generic-zip", "103": "bootstrap-script", "104": "checksum", "105": "sbom"})

    def test_a_replaced_asset_with_the_same_name_is_a_new_asset_and_no_download_goes_negative(self):
        a = make_obs("2026-12-10T04:37:00Z", releases=[release(10, "v1", [(101, "wintelefluxana.zip", 50)])])
        b = make_obs("2026-12-17T04:37:00Z", releases=[release(10, "v1", [(201, "wintelefluxana.zip", 3)])])
        rows = ts.merge_releases(ts.merge_releases([], a), b)
        self.assertEqual(sorted({x["asset_id"] for x in rows}), ["101", "201"])
        ch = ts.download_change(rows, "2026-12-10T04:37:00Z")
        self.assertEqual(ch["total"], 0)        # 201 has no earlier reading; 101 has no later one: nothing invented

    def test_a_counter_that_goes_down_is_left_out(self):
        a = make_obs("2026-12-10T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 50), (102, "wintelefluxana.zip", 5)])])
        b = make_obs("2026-12-17T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 40), (102, "wintelefluxana.zip", 8)])])
        ch = ts.download_change(ts.merge_releases(ts.merge_releases([], a), b), "2026-12-10T04:37:00Z")
        self.assertEqual((ch["total"], ch["skipped"], ch["kinds"]), (3, 1, {"generic-zip": 3}))

    def test_missed_days_are_reported_as_one_interval_not_spread_over_days(self):
        a = make_obs("2026-12-10T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 10)])])
        b = make_obs("2026-12-14T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 30)])])
        ch = ts.download_change(ts.merge_releases(ts.merge_releases([], a), b), "2026-12-10T04:37:00Z")
        self.assertEqual((ch["total"], ch["from"], ch["to"]), (20, "2026-12-10T04:37:00Z", "2026-12-14T04:37:00Z"))


class Workflows(unittest.TestCase):
    def run_(self, rid, day, conclusion="success", name="CI"):
        return {"id": rid, "workflow": name, "created": day + "T10:00:00Z", "status": "completed", "conclusion": conclusion}

    def test_runs_are_counted_per_day_and_the_queried_days_replaced(self):
        a = make_obs("2026-12-15T04:37:00Z", runs=[self.run_(1, "2026-12-10"), self.run_(2, "2026-12-10", "failure"),
                                                   self.run_(3, "2026-12-11", "cancelled")])
        rows = ts.merge_workflows([], a)
        d10 = [r for r in rows if r["date"] == "2026-12-10"][0]
        self.assertEqual((d10["runs"], d10["failed"], d10["succeeded"]), ("2", "1", "1"))
        b = make_obs("2026-12-16T04:37:00Z", runs=[self.run_(1, "2026-12-10")])   # run 2 and 3 deleted since
        rows = ts.merge_workflows(rows, b)
        self.assertEqual([(r["date"], r["runs"]) for r in rows], [("2026-12-10", "1")])

    def test_a_covered_day_without_runs_counts_as_zero_and_an_uncovered_day_stays_missing(self):
        o = make_obs("2026-12-15T04:37:00Z", runs=[self.run_(1, "2026-12-10")], since="2026-12-08")
        cov = ts.merge_coverage([], o)
        self.assertEqual((cov[0]["date"], cov[-1]["date"]), ("2026-12-08", "2026-12-14"))
        per_day = ts.runs_per_day(ts.merge_workflows([], o), cov)
        self.assertEqual((per_day[dt.date(2026, 12, 9)], per_day[dt.date(2026, 12, 10)]), (0, 1))
        self.assertNotIn(dt.date(2026, 12, 7), per_day)
        self.assertEqual(ts.merge_coverage([], make_obs("2026-12-15T04:37:00Z", complete=False)), [])

    def test_a_partial_listing_changes_nothing(self):
        rows = ts.merge_workflows([], make_obs("2026-12-15T04:37:00Z", runs=[self.run_(1, "2026-12-10")]))
        b = make_obs("2026-12-16T04:37:00Z", runs=[], complete=False)
        self.assertEqual(ts.merge_workflows(rows, b), rows)


class FakeTransport:
    """Serves canned responses by URL path; records every request's headers."""

    def __init__(self, routes):
        self.routes, self.requests = routes, []

    def __call__(self, url, headers, timeout):
        self.requests.append((url, dict(headers)))
        path = url.split("?")[0][len(ts.API_ROOT):]
        r = self.routes.get(url) or self.routes.get(path)
        if r is None:
            return 404, {}, b'{"message": "Not Found"}'
        if callable(r):
            r = r()
        status, body, hdrs = r if len(r) == 3 else (r[0], r[1], {})
        return status, hdrs, json.dumps(body).encode() if not isinstance(body, bytes) else body


def api_routes(clones_status=200):
    base = "/repos/" + REPO
    day = {"timestamp": "2026-12-14T00:00:00Z", "count": 3, "uniques": 1}
    return {
        base: (200, {"full_name": REPO, "stargazers_count": 4, "forks_count": 1, "subscribers_count": 2}),
        base + "/traffic/clones": (clones_status, {"count": 3, "uniques": 1, "clones": [day]}),
        base + "/traffic/views": (200, {"count": 3, "uniques": 1, "views": [day]}),
        "/search/issues": (200, {"total_count": 2, "items": []}),
        base + "/releases/latest": (200, {"tag_name": "v1.0.0", "published_at": "2026-12-01T10:00:00Z"}),
        base + "/releases": (200, [{"id": 10, "tag_name": "v1.0.0", "published_at": "2026-12-01T10:00:00Z", "draft": False,
                                    "prerelease": False, "assets": [{"id": 101, "name": "get.ps1", "download_count": 7}]},
                                   {"id": 11, "tag_name": "v1.1.0", "draft": True, "assets": []}], {}),
        base + "/actions/runs": (200, {"total_count": 0, "workflow_runs": []}),
    }


class Api(unittest.TestCase):
    NOW = dt.datetime(2026, 12, 15, 4, 37, tzinfo=dt.timezone.utc)

    def apis(self, routes):
        t = FakeTransport(routes)
        return t, ts.GitHub(FAKE_TOKEN, t, sleep=lambda s: None), ts.GitHub(None, t, sleep=lambda s: None)

    def test_pagination_follows_next_links_and_stops_at_the_page_limit(self):
        base = ts.API_ROOT + "/repos/%s/actions/runs" % REPO
        pages = {}
        for i in range(1, 4):
            link = {"Link": '<%s?page=%d>; rel="next"' % (base, i + 1)} if i < 3 else {}
            pages[base + ("?page=%d" % i if i > 1 else "")] = (200, {"workflow_runs": [{"n": i}]}, link)
        t = FakeTransport({})
        t.routes = {k if "?page" in k else "/repos/%s/actions/runs" % REPO: v for k, v in pages.items()}
        gh = ts.GitHub(None, t, sleep=lambda s: None)
        items, complete = gh.get_paged("/repos/%s/actions/runs" % REPO, {"per_page": 1}, key="workflow_runs")
        self.assertEqual(([x["n"] for x in items], complete), ([1, 2, 3], True))
        items, complete = gh.get_paged("/repos/%s/actions/runs" % REPO, {"per_page": 1}, key="workflow_runs", max_pages=2)
        self.assertEqual((len(items), complete), (2, False))

    def test_a_next_link_outside_the_api_is_refused(self):
        t = FakeTransport({"/x": (200, [], {"Link": '<https://evil.example/x?page=2>; rel="next"'})})
        with self.assertRaises(ts.CollectError):
            ts.GitHub(None, t, sleep=lambda s: None).get_paged("/x", {})

    def test_collect_sends_the_traffic_token_to_traffic_endpoints_only(self):
        t, tr, rd = self.apis(api_routes())
        obs = ts.collect(REPO, tr, rd, self.NOW)
        self.assertEqual(obs["traffic"]["clones"]["days"], [{"date": "2026-12-14", "count": 3, "uniques": 1}])
        self.assertEqual([r["tag"] for r in obs["releases"]], ["v1.0.0"])          # drafts are not public: left out
        for url, headers in t.requests:
            self.assertEqual("Authorization" in headers, "/traffic/" in url, url)

    def test_no_credential_reaches_the_observation_the_record_or_the_messages(self):
        t, tr, rd = self.apis(api_routes())
        obs = ts.collect(REPO, tr, rd, self.NOW)
        self.assertNotIn(FAKE_TOKEN, json.dumps(obs))
        with tempfile.TemporaryDirectory() as d:
            ts.update(d, obs, REPO, git_check=False)
            for root, _, names in os.walk(d):
                for n in names:
                    self.assertNotIn(FAKE_TOKEN, read(os.path.join(root, n)))
        for status in (401, 403, 404, 500):
            t, tr, rd = self.apis(api_routes(clones_status=status))
            with self.assertRaises(ts.CollectError) as e:
                ts.collect(REPO, tr, rd, self.NOW)
            self.assertNotIn(FAKE_TOKEN, str(e.exception))
            self.assertNotIn("Bearer", str(e.exception))

    def test_the_command_line_prints_no_credential(self):
        os.environ["TRAFFIC_READ_TOKEN"] = FAKE_TOKEN
        try:
            err = io.StringIO()
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                code = ts.main(["collect", "--repo", "not a repo", "--out", os.devnull])
            self.assertEqual(code, 1)
            self.assertNotIn(FAKE_TOKEN, err.getvalue())
        finally:
            del os.environ["TRAFFIC_READ_TOKEN"]

    def test_retries_a_transient_failure_then_succeeds(self):
        calls = []

        def flaky():
            calls.append(1)
            return (502, {}) if len(calls) < 3 else (200, {"ok": True})
        t = FakeTransport({"/x": flaky})
        data, _ = ts.GitHub(None, t, sleep=lambda s: None).get("/x")
        self.assertEqual((data, len(calls)), ({"ok": True}, 3))

    def test_gives_up_after_bounded_retries_and_on_a_long_rate_limit(self):
        t = FakeTransport({"/x": (503, {})})
        gh = ts.GitHub(None, t, sleep=lambda s: None, attempts=3)
        with self.assertRaises(ts.CollectError):
            gh.get("/x")
        self.assertEqual(gh.calls, 3)
        t = FakeTransport({"/x": (429, {}, {"Retry-After": "3600"})})
        with self.assertRaises(ts.CollectError) as e:
            ts.GitHub(None, t, sleep=lambda s: None).get("/x")
        self.assertIn("rate limited", str(e.exception))

    def test_a_renamed_repository_is_reported(self):
        routes = api_routes()
        routes["/repos/" + REPO] = (200, {"full_name": "Example/renamed"})
        t, tr, rd = self.apis(routes)
        with self.assertRaises(ts.CollectError) as e:
            ts.collect(REPO, tr, rd, self.NOW)
        self.assertIn("renamed", str(e.exception))

    def test_malformed_json_is_an_error(self):
        t = FakeTransport({"/x": (200, b"<html>")})
        with self.assertRaises(ts.CollectError):
            ts.GitHub(None, t, sleep=lambda s: None).get("/x")


class Reports(unittest.TestCase):
    def data_for(self, obs_list):
        data = {"traffic": [], "windows": [], "repository": [], "releases": [], "workflows": [], "coverage": []}
        for o in obs_list:
            data = ts.merge(data, o)
        return data

    def test_weekly_reports_cover_completed_weeks_and_say_when_a_week_is_incomplete(self):
        # 2026-12-07 is a Monday. Days from Wednesday 12-09 on; observed 12-23.
        o = make_obs("2026-12-23T04:37:00Z", day_list("2026-12-09", [(10, 2)] * 14))
        files = ts.render(self.data_for([o]), [], REPO)
        weeks = sorted(p for p in files if p.startswith("reports/weekly/"))
        self.assertEqual(weeks, ["reports/weekly/2026-W50.md", "reports/weekly/2026-W51.md"])
        w50, w51 = files[weeks[0]], files[weeks[1]]
        self.assertIn("Days recorded: 5 of 7 (previous week: 0 of 7)", w50)
        self.assertIn("n/a (incomplete week)", w51)            # the previous week (W50) is incomplete
        self.assertIn("| Clones | 70 | 50 |", w51)

    def test_week_over_week_change_and_zero_denominators(self):
        counts = [(0, 0)] * 7 + [(5, 1)] * 7 + [(10, 2)] * 7
        o = make_obs("2026-12-30T04:37:00Z", day_list("2026-12-07", counts))
        files = ts.render(self.data_for([o]), [], REPO)
        self.assertIn("| Clones | 35 | 0 | n/a |", files["reports/weekly/2026-W51.md"])
        self.assertIn("| Clones | 70 | 35 | +100% |", files["reports/weekly/2026-W52.md"])

    def test_unique_counts_are_never_presented_as_people(self):
        o = make_obs("2026-12-23T04:37:00Z", day_list("2026-12-09", [(10, 2)] * 14))
        files = ts.render(self.data_for([o]), [], REPO)
        readme = files["README.md"]
        self.assertIn("Sum of daily unique cloners (not unique people)", readme)
        self.assertNotRegex(readme.lower(), r"\d+ (active users|users|installations|installs|people)\b")
        self.assertIn("none is estimated", readme)

    def test_external_text_is_escaped_in_markdown_csv_and_svg(self):
        evil = "=HYPERLINK(\"x\")|<script>[a](b)"
        r = release(10, evil, [(101, "<img src=x onerror=1>.zip", 1)])
        o = make_obs("2026-12-23T04:37:00Z", day_list("2026-12-09", [(1, 1)] * 14), releases=[r],
                     runs=[{"id": 1, "workflow": "<b>CI</b>|x", "created": "2026-12-20T10:00:00Z", "status": "completed", "conclusion": "success"}])
        o["repository_info"]["latest_release"] = evil
        data = self.data_for([o])
        csv_text = ts.rows_text(ts.RELEASE_FIELDS, data["releases"])
        self.assertIn("'=HYPERLINK", csv_text)
        files = ts.render(data, [(dt.date(2026, 12, 15), "<launch> & \"news\"")], REPO)
        readme = files["README.md"]
        self.assertNotIn("<script>", readme)
        self.assertNotIn("<b>", readme)
        self.assertIn("\\<script\\>", readme)
        for p, text in files.items():
            if p.endswith(".svg"):
                xml.dom.minidom.parseString(text)      # well-formed, so nothing broke out of an attribute or element
                self.assertNotIn("<launch>", text)

    def test_charts_show_missing_days_as_gaps(self):
        a = make_obs("2026-12-05T04:37:00Z", day_list("2026-12-01", [(4, 1)] * 3))
        b = make_obs("2026-12-25T04:37:00Z", day_list("2026-12-11", [(2, 1)] * 14))
        svg = ts.render(self.data_for([a, b]), [], REPO)["charts/clones.svg"]
        first_panel = svg.split("Unique cloners")[0]
        self.assertEqual(first_panel.count('<polyline fill="none" stroke="#2563eb"'), 2)   # two runs of days, not one line through zero

    def test_rendering_is_deterministic(self):
        o = make_obs("2026-12-23T04:37:00Z", day_list("2026-12-09", [(10, 2)] * 14))
        d = self.data_for([o])
        self.assertEqual(ts.render(d, [], REPO), ts.render(copy.deepcopy(d), [], REPO))


class Target(unittest.TestCase):
    def git(self, d, *a):
        subprocess.run(["git", "-C", d] + list(a), check=True, capture_output=True)

    def repo_dir(self, branch, origin):
        d = tempfile.mkdtemp()
        self.git(d, "init", "-q")
        self.git(d, "checkout", "-q", "--orphan", branch)
        self.git(d, "remote", "add", "origin", origin)
        return d

    def test_writes_only_to_the_statistics_branch_of_the_expected_repository(self):
        obs = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)]))
        ok = self.repo_dir("traffic-stats", "https://github.com/%s" % REPO)
        ts.update(ok, obs, REPO)
        self.assertTrue(os.path.exists(os.path.join(ok, "data", "traffic-daily.csv")))
        for branch, origin in (("master", "https://github.com/%s" % REPO),
                               ("traffic-stats", "https://github.com/Other/project"),
                               ("traffic-stats", "https://example.com/%s" % REPO)):
            d = self.repo_dir(branch, origin)
            with self.assertRaises(ValueError):
                ts.update(d, obs, REPO)
            self.assertFalse(os.path.exists(os.path.join(d, "data")))
        with self.assertRaises(ValueError):
            ts.update(ok, obs, REPO, branch="master")


class EndToEnd(unittest.TestCase):
    def test_daily_readings_over_three_weeks(self):
        with tempfile.TemporaryDirectory() as d:
            for i in range(21):
                now = dt.datetime(2026, 12, 1, 4, 37, tzinfo=dt.timezone.utc) + dt.timedelta(days=i)
                start = now.date() - dt.timedelta(days=14)
                o = make_obs(ts.iso(now), day_list(start.isoformat(), [(10 + (start.toordinal() + k) % 5, 2) for k in range(14)]),
                             releases=[release(10, "v1.0.0", [(101, "get.ps1", 10 * i)])])
                ts.update(d, o, REPO, git_check=False)
                if i == 20:
                    snapshot = {p: read(os.path.join(d, p)) for p in ("README.md", "data/traffic-daily.csv")}
                    ts.update(d, o, REPO, git_check=False)          # the same reading again: no change
                    self.assertEqual(snapshot, {p: read(os.path.join(d, p)) for p in snapshot})
            rows = ts.read_rows(os.path.join(d, "data", "traffic-daily.csv"), ts.TRAFFIC_FIELDS)
            self.assertEqual(rows[0]["date"], "2026-11-17")
            self.assertEqual(rows[-1]["date"], "2026-12-20")
            self.assertEqual(len(rows), 34)
            readme = read(os.path.join(d, "README.md"))
            self.assertIn("Change over the last week of observations", readme)
            self.assertIn("70 downloads", readme)


if __name__ == "__main__":
    unittest.main()
