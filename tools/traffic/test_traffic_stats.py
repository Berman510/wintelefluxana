"""Tests for traffic_stats.py: synthetic data only, no network beyond a local loopback server, no credentials.

Run: python -m unittest discover -s tools/traffic -v
"""
import contextlib
import copy
import datetime as dt
import http.server
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
import xml.dom.minidom

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import traffic_stats as ts  # noqa: E402

REPO = "Example/project"
FAKE_TOKEN = "github_pat_FAKE0123456789SECRET"
EMPTY = {k: [] for k in ts.DATA_FILES}


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def day_list(start, counts):
    """[(count, uniques), ...] from `start` (YYYY-MM-DD) on."""
    d0 = dt.date.fromisoformat(start)
    return [{"date": (d0 + dt.timedelta(days=i)).isoformat(), "count": c, "uniques": u} for i, (c, u) in enumerate(counts)]


def make_obs(observed_at, clones=(), views=None, stars=1, forks=0, releases=None, runs=(), since=None, complete=True,
             releases_complete=True, total=None):
    clones = list(clones)
    views = list(views) if views is not None else copy.deepcopy(clones)
    runs = list(runs)
    return {
        "schema_version": 1, "repository": REPO, "observed_at": observed_at,
        "traffic": {"clones": {"count": sum(d["count"] for d in clones), "uniques": max([d["uniques"] for d in clones] or [0]), "days": clones},
                    "views": {"count": sum(d["count"] for d in views), "uniques": max([d["uniques"] for d in views] or [0]), "days": views}},
        "repository_info": {"stars": stars, "forks": forks, "subscribers": 1, "open_issues": 0,
                            "latest_release": "v1.0.0", "latest_release_published": "2026-12-01T10:00:00Z"},
        "releases": releases if releases is not None else [],
        "releases_complete": releases_complete,
        "workflow_runs": {"since": since or (ts.parse_time(observed_at).date() - dt.timedelta(days=14)).isoformat(),
                          "complete": complete, "total_count": len(runs) if total is None else total, "runs": runs},
    }


def release(rid, tag, assets):
    """assets: (id, name, downloads[, created])"""
    return {"id": rid, "tag": tag, "published": "2026-12-01T10:00:00Z", "prerelease": False,
            "assets": [{"id": a[0], "name": a[1], "download_count": a[2], "created": a[3] if len(a) > 3 else "2026-11-01T10:00:00Z"}
                       for a in assets]}


def run_(rid, day, conclusion="success", name="CI"):
    return {"id": rid, "workflow": name, "created": day + "T10:00:00Z", "status": "completed", "conclusion": conclusion}


def traffic_rows(obs_list, existing=None):
    rows = existing or []
    for o in obs_list:
        rows = ts.merge_traffic(rows, o)
    return rows


def merged(obs_list):
    data = copy.deepcopy(EMPTY)
    for o in obs_list:
        data = ts.merge(data, o)
    return data


class MergeTraffic(unittest.TestCase):
    def test_initial_backfill_keeps_every_day_and_marks_the_last_two_provisional(self):
        rows = traffic_rows([make_obs("2026-12-15T04:37:00Z", day_list("2026-12-01", [(5, 2)] * 14))])
        self.assertEqual((rows[0]["date"], len(rows)), ("2026-12-01", 14))
        self.assertEqual([r["clones_provisional"] for r in rows[-3:]], ["0", "0", "1"])   # 12-14 is yesterday

    def test_overlapping_windows_are_reconciled_not_appended(self):
        a = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-01", [(10, 3)] * 14))
        b = make_obs("2026-12-22T04:37:00Z", day_list("2026-12-08", [(10, 3)] * 14))
        rows = traffic_rows([a, b])
        dates = [r["date"] for r in rows]
        self.assertEqual((dates[0], dates[-1], len(dates), len(set(dates))), ("2026-12-01", "2026-12-21", 21, 21))
        self.assertEqual(sum(int(r["clones"]) for r in rows), 21 * 10)   # never summed across readings

    def test_newest_reading_wins_up_and_down_not_the_maximum(self):
        a = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(50, 9), (7, 2)]))
        b = make_obs("2026-12-16T04:37:00Z", day_list("2026-12-10", [(40, 8), (12, 3)]))
        rows = {r["date"]: r for r in traffic_rows([a, b])}
        self.assertEqual((rows["2026-12-10"]["clones"], rows["2026-12-11"]["clones"]), ("40", "12"))

    def test_an_older_reading_processed_late_does_not_replace_a_newer_one(self):
        a = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(50, 9)]))
        b = make_obs("2026-12-16T04:37:00Z", day_list("2026-12-10", [(40, 8)]))
        self.assertEqual(traffic_rows([b, a])[0]["clones"], "40")
        self.assertEqual(traffic_rows([a, b]), traffic_rows([b, a]))

    def test_each_metric_keeps_its_own_freshness(self):
        newer = make_obs("2026-12-16T04:37:00Z", day_list("2026-12-10", [(40, 8)]), views=[])
        older = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(50, 9)]), views=day_list("2026-12-10", [(7, 3)]))
        row = traffic_rows([newer, older])[0]
        self.assertEqual((row["clones"], row["clones_observed_at"]), ("40", "2026-12-16T04:37:00Z"))   # not overwritten
        self.assertEqual((row["views"], row["views_observed_at"]), ("7", "2026-12-15T04:37:00Z"))     # filled, own time
        self.assertEqual(traffic_rows([newer, older]), traffic_rows([older, newer]))

    def test_repeating_the_same_reading_changes_nothing(self):
        a = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-01", [(3, 1)] * 14))
        once = traffic_rows([a])
        self.assertEqual(traffic_rows([a], copy.deepcopy(once)), once)

    def test_out_of_order_days_in_a_response_are_stored_in_date_order(self):
        rows = traffic_rows([make_obs("2026-12-15T04:37:00Z", list(reversed(day_list("2026-12-01", [(1, 1), (2, 1), (3, 1)]))))])
        self.assertEqual([r["date"] for r in rows], ["2026-12-01", "2026-12-02", "2026-12-03"])

    def test_days_outside_the_new_window_are_kept_and_a_gap_stays_a_gap(self):
        a = make_obs("2026-12-05T04:37:00Z", day_list("2026-12-01", [(4, 1)] * 4))
        b = make_obs("2026-12-25T04:37:00Z", day_list("2026-12-11", [(0, 0)] * 14))
        rows = {r["date"]: r for r in traffic_rows([a, b])}
        self.assertIn("2026-12-01", rows)
        self.assertNotIn("2026-12-07", rows)                  # never observed: missing, not zero
        self.assertEqual(rows["2026-12-11"]["clones"], "0")   # explicitly reported zero

    def test_missing_clone_and_view_days_are_listed_separately(self):
        a = make_obs("2026-12-05T04:37:00Z", day_list("2026-12-01", [(4, 1)] * 4), views=day_list("2026-12-01", [(1, 1)]))
        b = make_obs("2026-12-25T04:37:00Z", day_list("2026-12-11", [(0, 0)] * 14))
        meta = json.loads(ts.render(merged([a, b]), [], REPO)["data/metadata.json"])
        self.assertEqual(meta["missing_clone_dates"], ["2026-12-%02d" % d for d in range(5, 11)])
        self.assertEqual(meta["missing_view_dates"], ["2026-12-%02d" % d for d in range(2, 11)])

    def test_duplicate_days_in_a_response(self):
        same = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)]) * 2)
        ts.validate_observation(same, REPO)
        self.assertEqual(len(traffic_rows([same])), 1)
        clash = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)]) + day_list("2026-12-10", [(4, 1)]))
        with self.assertRaises(ValueError):
            ts.validate_observation(clash, REPO)


class Validation(unittest.TestCase):
    def test_rejects_malformed_readings(self):
        good = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)]), runs=[run_(1, "2026-12-10")])
        ts.validate_observation(good, REPO)
        changes = [lambda o: o["traffic"]["clones"]["days"][0].update(count=-1),
                   lambda o: o["traffic"]["clones"]["days"][0].update(count="3"),
                   lambda o: o["traffic"]["clones"]["days"][0].update(uniques=9),
                   lambda o: o["traffic"]["clones"]["days"][0].update(date="2026-12-10T05:00:00Z"),
                   lambda o: o["traffic"]["clones"]["days"][0].update(date="2026-12-20"),
                   lambda o: o.update(schema_version=2),
                   lambda o: o.update(repository="Other/project"),
                   lambda o: o["traffic"].pop("views"),
                   lambda o: o.update(releases=[release(1, "v1", [(0, "x.zip", 1)])]),
                   lambda o: o.update(releases=[release(1, "v1", [(5, "x.zip", 1), (5, "y.zip", 1)])]),
                   lambda o: o.update(releases=[release(1, "v1", [(5, "x.zip", 1, "2026-12-20T00:00:00Z")])]),
                   lambda o: o["workflow_runs"]["runs"].append(run_(1, "2026-12-11")),
                   lambda o: o.pop("releases_complete")]
        for change in changes:
            o = copy.deepcopy(good)
            change(o)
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
            self.assertEqual(before, {f: read(os.path.join(d, f)) for f in before})

    def test_an_unexpected_csv_schema_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, "data"))
            with open(os.path.join(d, "data", "traffic-daily.csv"), "w", encoding="utf-8") as f:
                f.write("date,clones\n2026-12-01,3\n")
            with self.assertRaises(ValueError):
                ts.update(d, make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)])), REPO, git_check=False)


class Releases(unittest.TestCase):
    def change(self, obs_list, since, until=None):
        data = merged(obs_list)
        return ts.download_change(data["releases"], since, until, data["observations"])

    def test_assets_are_kept_by_id_and_classified(self):
        r = release(10, "v1.11.0", [(101, "wintelefluxana-1.11.0.zip", 5), (102, "wintelefluxana.zip", 9),
                                    (103, "get.ps1", 20), (104, "wintelefluxana-1.11.0.zip.sha256", 2),
                                    (105, "wintelefluxana-1.11.0.sbom.cdx.json", 1)])
        rows = ts.merge_releases([], make_obs("2026-12-15T04:37:00Z", releases=[r]))
        self.assertEqual({x["asset_id"]: x["asset_kind"] for x in rows},
                         {"101": "versioned-zip", "102": "generic-zip", "103": "bootstrap-script", "104": "checksum", "105": "sbom"})

    def test_an_asset_published_in_the_period_counts_from_zero(self):
        a = make_obs("2026-12-10T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 10)])])
        b = make_obs("2026-12-17T04:37:00Z", releases=[release(11, "v2", [(201, "get.ps1", 7, "2026-12-12T09:00:00Z")]),
                                                       release(10, "v1", [(101, "get.ps1", 12)])])
        ch = self.change([a, b], "2026-12-10T04:37:00Z")
        self.assertEqual((ch["total"], ch["new_assets"], ch["unknown"]), (9, 1, 0))

    def test_an_older_asset_without_a_baseline_is_unknown_not_zero(self):
        a = make_obs("2026-12-10T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 10)])])
        b = make_obs("2026-12-17T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 12), (102, "x.zip", 50, "2026-11-01T00:00:00Z")])])
        ch = self.change([a, b], "2026-12-10T04:37:00Z")
        self.assertEqual((ch["total"], ch["unknown"]), (2, 1))

    def test_a_replaced_asset_is_a_new_asset_and_the_old_one_is_reported_removed(self):
        a = make_obs("2026-12-10T04:37:00Z", releases=[release(10, "v1", [(101, "wintelefluxana.zip", 50)])])
        b = make_obs("2026-12-17T04:37:00Z", releases=[release(10, "v1", [(201, "wintelefluxana.zip", 3, "2026-12-11T00:00:00Z")])])
        ch = self.change([a, b], "2026-12-10T04:37:00Z")
        self.assertEqual((ch["total"], ch["removed"], ch["new_assets"]), (3, 1, 1))
        self.assertIn("1 asset(s) removed or replaced left out", ts.describe_change(ch))

    def test_a_counter_that_goes_down_is_a_reset_and_left_out(self):
        a = make_obs("2026-12-10T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 50), (102, "wintelefluxana.zip", 5)])])
        b = make_obs("2026-12-17T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 40), (102, "wintelefluxana.zip", 8)])])
        ch = self.change([a, b], "2026-12-10T04:37:00Z")
        self.assertEqual((ch["total"], ch["resets"], ch["kinds"]), (3, 1, {"generic-zip": 3}))

    def test_missed_days_are_one_interval_and_the_actual_observations_are_reported(self):
        a = make_obs("2026-12-10T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 10)])])
        b = make_obs("2026-12-14T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 30)])])
        ch = self.change([a, b], "2026-12-12T00:00:00Z")
        self.assertEqual((ch["total"], ch["from"], ch["to"]), (20, "2026-12-10T04:37:00Z", "2026-12-14T04:37:00Z"))

    def test_no_baseline_is_not_measured(self):
        b = make_obs("2026-12-14T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 30)])])
        ch = self.change([b], "2026-12-10T00:00:00Z")
        self.assertFalse(ch["measured"])
        self.assertIn("not measured", ts.describe_change(ch))

    def test_an_incomplete_release_listing_is_flagged_as_partial(self):
        a = make_obs("2026-12-10T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 10)])])
        b = make_obs("2026-12-17T04:37:00Z", releases=[release(10, "v1", [(101, "get.ps1", 30)])], releases_complete=False)
        ch = self.change([a, b], "2026-12-10T04:37:00Z")
        self.assertFalse(ch["complete"])
        self.assertIn("partial", ts.describe_change(ch))
        self.assertIn("**Partial:**", ts.render(merged([a, b]), [], REPO)["README.md"])


class Workflows(unittest.TestCase):
    def test_runs_are_counted_per_day_and_the_queried_days_replaced(self):
        a = make_obs("2026-12-15T04:37:00Z", runs=[run_(1, "2026-12-10"), run_(2, "2026-12-10", "failure"),
                                                   run_(3, "2026-12-11", "cancelled")])
        rows, cov = ts.merge_workflows([], [], a)
        d10 = [r for r in rows if r["date"] == "2026-12-10"][0]
        self.assertEqual((d10["runs"], d10["failed"], d10["succeeded"]), ("2", "1", "1"))
        rows, cov = ts.merge_workflows(rows, cov, make_obs("2026-12-16T04:37:00Z", runs=[run_(1, "2026-12-10")]))
        self.assertEqual([(r["date"], r["runs"]) for r in rows], [("2026-12-10", "1")])   # runs 2 and 3 deleted since

    def test_a_late_older_listing_does_not_bring_back_runs_a_newer_one_found_absent(self):
        newer = make_obs("2026-12-16T04:37:00Z", runs=[])
        older = make_obs("2026-12-15T04:37:00Z", runs=[run_(1, "2026-12-10")])
        rows, cov = ts.merge_workflows(*ts.merge_workflows([], [], newer), older)
        self.assertEqual(rows, [])
        self.assertEqual(ts.runs_per_day(rows, cov)[dt.date(2026, 12, 10)], 0)

    def test_a_covered_day_without_runs_is_zero_and_provisional_or_uncovered_days_are_missing(self):
        o = make_obs("2026-12-15T04:37:00Z", runs=[run_(1, "2026-12-10"), run_(2, "2026-12-15")], since="2026-12-08")
        rows, cov = ts.merge_workflows([], [], o)
        per_day = ts.runs_per_day(rows, cov)
        self.assertEqual((per_day[dt.date(2026, 12, 9)], per_day[dt.date(2026, 12, 10)]), (0, 1))
        self.assertNotIn(dt.date(2026, 12, 7), per_day)       # not covered
        self.assertNotIn(dt.date(2026, 12, 14), per_day)      # provisional (yesterday)
        self.assertNotIn(dt.date(2026, 12, 15), per_day)      # provisional (today)

    def test_an_incomplete_listing_changes_nothing(self):
        rows, cov = ts.merge_workflows([], [], make_obs("2026-12-15T04:37:00Z", runs=[run_(1, "2026-12-10")]))
        self.assertEqual(ts.merge_workflows(rows, cov, make_obs("2026-12-16T04:37:00Z", complete=False)), (rows, cov))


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


def api_routes(clones_status=200, runs=None):
    base = "/repos/" + REPO
    day = {"timestamp": "2026-12-14T00:00:00Z", "count": 3, "uniques": 1}
    return {
        base: (200, {"full_name": REPO, "stargazers_count": 4, "forks_count": 1, "subscribers_count": 2}),
        base + "/traffic/clones": (clones_status, {"count": 3, "uniques": 1, "clones": [day]}),
        base + "/traffic/views": (200, {"count": 3, "uniques": 1, "views": [day]}),
        "/search/issues": (200, {"total_count": 2, "items": []}),
        base + "/releases/latest": (200, {"tag_name": "v1.0.0", "published_at": "2026-12-01T10:00:00Z"}),
        base + "/releases": (200, [{"id": 10, "tag_name": "v1.0.0", "published_at": "2026-12-01T10:00:00Z", "draft": False,
                                    "prerelease": False, "assets": [{"id": 101, "name": "get.ps1", "download_count": 7,
                                                                     "created_at": "2026-12-01T10:00:00Z"}]},
                                   {"id": 11, "tag_name": "v1.1.0", "draft": True, "assets": []}], {}),
        base + "/actions/runs": runs or (200, {"total_count": 0, "workflow_runs": []}),
    }


def gh_run(i):
    return {"id": i, "name": "CI", "created_at": "2026-12-10T10:00:00Z", "status": "completed", "conclusion": "success"}


class Api(unittest.TestCase):
    NOW = dt.datetime(2026, 12, 15, 4, 37, tzinfo=dt.timezone.utc)

    def apis(self, routes):
        t = FakeTransport(routes)
        return t, ts.GitHub(FAKE_TOKEN, t, sleep=lambda s: None), ts.GitHub(None, t, sleep=lambda s: None)

    def test_pagination_follows_next_links_and_stops_at_the_page_limit(self):
        base = ts.API_ROOT + "/repos/%s/actions/runs" % REPO
        routes = {}
        for i in range(1, 4):
            link = {"Link": '<%s?page=%d>; rel="next"' % (base, i + 1)} if i < 3 else {}
            routes[base + "?page=%d" % i if i > 1 else "/repos/%s/actions/runs" % REPO] = (200, {"total_count": 3, "workflow_runs": [{"n": i}]}, link)
        gh = ts.GitHub(None, FakeTransport(routes), sleep=lambda s: None)
        items, complete, total = gh.get_paged("/repos/%s/actions/runs" % REPO, {"per_page": 1}, key="workflow_runs")
        self.assertEqual(([x["n"] for x in items], complete, total), ([1, 2, 3], True, 3))
        items, complete, _ = gh.get_paged("/repos/%s/actions/runs" % REPO, {"per_page": 1}, key="workflow_runs", max_pages=2)
        self.assertEqual((len(items), complete), (2, False))

    def test_a_capped_listing_without_a_next_link_is_incomplete_and_runs_are_deduplicated(self):
        capped = (200, {"total_count": 1500, "workflow_runs": [gh_run(i) for i in range(1, 101)]})
        t, tr, rd = self.apis(api_routes(runs=capped))
        self.assertFalse(ts.collect(REPO, tr, rd, self.NOW)["workflow_runs"]["complete"])
        dup = (200, {"total_count": 2, "workflow_runs": [gh_run(1), gh_run(1), gh_run(2)]})
        t, tr, rd = self.apis(api_routes(runs=dup))
        wr = ts.collect(REPO, tr, rd, self.NOW)["workflow_runs"]
        self.assertEqual(([r["id"] for r in wr["runs"]], wr["complete"]), ([1, 2], True))

    def test_links_and_urls_outside_the_api_origin_are_refused(self):
        for link in ("https://evil.example/x?page=2", "http://api.github.com/x?page=2", "https://api.github.com.evil.example/x",
                     "https://user:pw@api.github.com/x"):
            t = FakeTransport({"/x": (200, [], {"Link": '<%s>; rel="next"' % link})})
            with self.assertRaises(ts.CollectError):
                ts.GitHub(FAKE_TOKEN, t, sleep=lambda s: None).get_paged("/x", {})
            self.assertEqual(len(t.requests), 1, link)
        for url in ("http://api.github.com/x", "https://example.com/x"):
            with self.assertRaises(ts.CollectError):
                ts._default_transport(url, {"Authorization": "Bearer " + FAKE_TOKEN}, 5)

    def test_a_redirect_answer_is_an_error_without_a_retry(self):
        t = FakeTransport({"/x": (301, b"", {"Location": "https://evil.example/x"})})
        gh = ts.GitHub(FAKE_TOKEN, t, sleep=lambda s: None)
        with self.assertRaises(ts.CollectError) as e:
            gh.get("/x")
        self.assertEqual(gh.calls, 1)
        self.assertNotIn(FAKE_TOKEN, str(e.exception))
        self.assertNotIn("evil", str(e.exception))

    def test_the_real_opener_never_follows_a_redirect_or_forwards_the_token(self):
        seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append((self.path, self.headers.get("Authorization")))
                self.send_response(302 if self.path == "/start" else 200)
                self.send_header("Location", "http://127.0.0.1:%d/elsewhere" % self.server.server_port)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *a):
                pass
        srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()
        try:
            req = urllib.request.Request("http://127.0.0.1:%d/start" % srv.server_port, headers={"Authorization": "Bearer " + FAKE_TOKEN})
            with self.assertRaises(urllib.error.HTTPError) as e:
                ts._OPENER.open(req, timeout=5)
            e.exception.close()
            self.assertEqual(e.exception.code, 302)
            self.assertEqual([p for p, _ in seen], ["/start"])   # the redirect target was never requested
        finally:
            srv.shutdown()
            srv.server_close()
        self.assertIsNone(ts._NoRedirect().redirect_request(None, None, 301, "", {}, "http://api.github.com/x"))

    def test_collect_sends_the_traffic_token_to_traffic_endpoints_only(self):
        t, tr, rd = self.apis(api_routes())
        obs = ts.collect(REPO, tr, rd, self.NOW)
        self.assertEqual(obs["traffic"]["clones"]["days"], [{"date": "2026-12-14", "count": 3, "uniques": 1}])
        self.assertEqual([(r["tag"], r["assets"][0]["created"]) for r in obs["releases"]], [("v1.0.0", "2026-12-01T10:00:00Z")])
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
        for status in (301, 401, 403, 404, 500):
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
        data, _ = ts.GitHub(None, FakeTransport({"/x": flaky}), sleep=lambda s: None).get("/x")
        self.assertEqual((data, len(calls)), ({"ok": True}, 3))

    def test_gives_up_after_bounded_retries_and_on_a_long_rate_limit(self):
        gh = ts.GitHub(None, FakeTransport({"/x": (503, {})}), sleep=lambda s: None, attempts=3)
        with self.assertRaises(ts.CollectError):
            gh.get("/x")
        self.assertEqual(gh.calls, 3)
        with self.assertRaises(ts.CollectError) as e:
            ts.GitHub(None, FakeTransport({"/x": (429, {}, {"Retry-After": "3600"})}), sleep=lambda s: None).get("/x")
        self.assertIn("rate limited", str(e.exception))

    def test_a_renamed_repository_is_reported(self):
        routes = api_routes()
        routes["/repos/" + REPO] = (200, {"full_name": "Example/renamed"})
        t, tr, rd = self.apis(routes)
        with self.assertRaises(ts.CollectError) as e:
            ts.collect(REPO, tr, rd, self.NOW)
        self.assertIn("renamed", str(e.exception))

    def test_malformed_json_is_an_error(self):
        with self.assertRaises(ts.CollectError):
            ts.GitHub(None, FakeTransport({"/x": (200, b"<html>")}), sleep=lambda s: None).get("/x")


class Reports(unittest.TestCase):
    def test_weekly_reports_cover_completed_weeks_and_count_days_per_metric(self):
        # 2026-12-07 is a Monday. Days from Wednesday 12-09 on; observed 12-23.
        o = make_obs("2026-12-23T04:37:00Z", day_list("2026-12-09", [(10, 2)] * 14))
        files = ts.render(merged([o]), [], REPO)
        weeks = sorted(p for p in files if p.startswith("reports/weekly/"))
        self.assertEqual(weeks, ["reports/weekly/2026-W50.md", "reports/weekly/2026-W51.md"])
        self.assertIn("| Clones | 50 | 5/7 | - | 0/7 | n/a (incomplete week) |", files[weeks[0]])
        self.assertIn("| Clones | 70 | 7/7 | 50 | 5/7 | n/a (incomplete week) |", files[weeks[1]])

    def test_a_complete_clone_week_does_not_make_a_complete_view_week(self):
        clones = day_list("2026-12-07", [(5, 1)] * 7 + [(10, 2)] * 7)
        views = day_list("2026-12-07", [(5, 1)] * 7) + day_list("2026-12-14", [(1, 1)] * 5)
        report = ts.render(merged([make_obs("2026-12-23T04:37:00Z", clones, views=views)]), [], REPO)["reports/weekly/2026-W51.md"]
        self.assertIn("| Clones | 70 | 7/7 | 35 | 7/7 | +100% |", report)
        self.assertIn("| Views | 5 | 5/7 | 35 | 7/7 | n/a (incomplete week) |", report)

    def test_zero_denominators(self):
        counts = [(0, 0)] * 7 + [(5, 1)] * 7
        report = ts.render(merged([make_obs("2026-12-23T04:37:00Z", day_list("2026-12-07", counts))]), [], REPO)["reports/weekly/2026-W51.md"]
        self.assertIn("| Clones | 35 | 7/7 | 0 | 7/7 | n/a |", report)

    def test_workflow_runs_in_weekly_reports_use_covered_completed_days_only(self):
        o = make_obs("2026-12-23T04:37:00Z", day_list("2026-12-07", [(1, 1)] * 16), runs=[run_(1, "2026-12-15")], since="2026-12-14")
        report = ts.render(merged([o]), [], REPO)["reports/weekly/2026-W51.md"]
        self.assertIn("| Workflow runs (our own automation) | 1 | 7/7 | - | 0/7 | n/a (incomplete week) |", report)

    def test_a_new_release_in_the_week_is_counted_and_the_period_is_described(self):
        a = make_obs("2026-12-14T04:37:00Z", day_list("2026-12-07", [(1, 1)] * 7), releases=[release(10, "v1", [(101, "get.ps1", 5)])])
        rel = [release(10, "v1", [(101, "get.ps1", 8)]), release(11, "v2", [(201, "get.ps1", 4, "2026-12-16T00:00:00Z")])]
        b = make_obs("2026-12-21T04:37:00Z", day_list("2026-12-14", [(1, 1)] * 7), releases=rel)
        c = make_obs("2026-12-23T04:37:00Z", day_list("2026-12-14", [(1, 1)] * 9), releases=copy.deepcopy(rel))
        report = ts.render(merged([a, b, c]), [], REPO)["reports/weekly/2026-W51.md"]
        self.assertIn("Release asset downloads: 7 (bootstrap-script 7) between the observations at 2026-12-14T04:37:00Z "
                      "and 2026-12-21T04:37:00Z; 1 asset(s) published in the period counted from zero.", report)
        self.assertIn("not an exact Monday-to-Monday total", report)

    def test_unique_counts_are_never_presented_as_people(self):
        readme = ts.render(merged([make_obs("2026-12-23T04:37:00Z", day_list("2026-12-09", [(10, 2)] * 14))]), [], REPO)["README.md"]
        self.assertIn("Sum of daily unique cloners (not unique people)", readme)
        self.assertNotRegex(readme.lower(), r"\d+ (active users|users|installations|installs|people)\b")
        self.assertIn("none is estimated", readme)

    def test_external_text_is_escaped_in_markdown_csv_and_svg(self):
        evil = "=HYPERLINK(\"x\")|<script>[a](b)"
        r = release(10, evil, [(101, "<img src=x onerror=1>.zip", 1)])
        o = make_obs("2026-12-23T04:37:00Z", day_list("2026-12-09", [(1, 1)] * 14), releases=[r],
                     runs=[{"id": 1, "workflow": "<b>CI</b>|x", "created": "2026-12-20T10:00:00Z", "status": "completed", "conclusion": "success"}])
        o["repository_info"]["latest_release"] = evil
        data = merged([o])
        self.assertIn("'=HYPERLINK", ts.rows_text(ts.RELEASE_FIELDS, data["releases"]))
        files = ts.render(data, [(dt.date(2026, 12, 15), "<launch> & \"news\"")], REPO)
        readme = files["README.md"]
        self.assertNotIn("<script>", readme)
        self.assertNotIn("<b>", readme)
        self.assertIn("\\<script\\>", readme)
        for p, text in files.items():
            if p.endswith(".svg"):
                xml.dom.minidom.parseString(text)      # well-formed: nothing broke out of an attribute or element
                self.assertNotIn("<launch>", text)

    def test_charts_show_missing_days_as_gaps(self):
        a = make_obs("2026-12-05T04:37:00Z", day_list("2026-12-01", [(4, 1)] * 3))
        b = make_obs("2026-12-25T04:37:00Z", day_list("2026-12-11", [(2, 1)] * 14))
        first_panel = ts.render(merged([a, b]), [], REPO)["charts/clones.svg"].split("Unique cloners")[0]
        self.assertEqual(first_panel.count('<polyline fill="none" stroke="#2563eb"'), 2)

    def test_rendering_is_deterministic(self):
        d = merged([make_obs("2026-12-23T04:37:00Z", day_list("2026-12-09", [(10, 2)] * 14))])
        self.assertEqual(ts.render(d, [], REPO), ts.render(copy.deepcopy(d), [], REPO))


class Tree(unittest.TestCase):
    """The traffic-stats checkout is untrusted data."""
    OBS = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)]))

    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.d, True)
        ts.update(self.d, self.OBS, REPO, git_check=False)

    def symlink(self, target, link, is_dir=False):
        try:
            os.symlink(target, link, target_is_directory=is_dir)
        except (OSError, NotImplementedError):
            self.skipTest("cannot create symbolic links here")

    def refused(self):
        with self.assertRaises(ValueError):
            ts.update(self.d, self.OBS, REPO, git_check=False)

    def test_the_layout_written_is_accepted(self):
        ts.check_tree(self.d)

    def test_a_symlinked_data_file_is_refused_and_its_target_untouched(self):
        outside = os.path.join(tempfile.mkdtemp(), "victim.csv")
        self.addCleanup(shutil.rmtree, os.path.dirname(outside), True)
        with open(outside, "w") as f:
            f.write("keep")
        os.remove(os.path.join(self.d, "data", "traffic-daily.csv"))
        self.symlink(outside, os.path.join(self.d, "data", "traffic-daily.csv"))
        self.refused()
        self.assertEqual(read(outside), "keep")

    def test_a_symlinked_directory_is_refused(self):
        outside = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, outside, True)
        shutil.rmtree(os.path.join(self.d, "charts"))
        self.symlink(outside, os.path.join(self.d, "charts"), is_dir=True)
        self.refused()
        self.assertEqual(os.listdir(outside), [])

    def test_unexpected_content_is_refused(self):
        for rel in (".github/workflows/x.yml", "run.sh", "data/extra.csv", "reports/notes.md", "charts/clones.svg.bak"):
            path = os.path.join(self.d, *rel.split("/"))
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write("x")
            self.refused()
            os.remove(path)
        shutil.rmtree(os.path.join(self.d, ".github"))
        ts.check_tree(self.d)

    @unittest.skipIf(os.name == "nt", "no executable bit on Windows")
    def test_an_executable_file_is_refused(self):
        os.chmod(os.path.join(self.d, "README.md"), 0o755)
        self.refused()

    def test_writes_outside_the_statistics_files_are_refused(self):
        for rel in ("../escape.csv", ".git/config", "data/../../escape.md", "tools/x.py"):
            with self.assertRaises(ValueError):
                ts.write_files(self.d, {rel: "x"})
        self.assertFalse(os.path.exists(os.path.join(os.path.dirname(self.d), "escape.csv")))


class Target(unittest.TestCase):
    def git(self, d, *a):
        subprocess.run(["git", "-C", d] + list(a), check=True, capture_output=True)

    def repo_dir(self, branch, origin):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, True)
        self.git(d, "init", "-q")
        self.git(d, "checkout", "-q", "--orphan", branch)
        self.git(d, "remote", "add", "origin", origin)
        return d

    def test_writes_only_to_the_statistics_branch_of_the_expected_repository(self):
        obs = make_obs("2026-12-15T04:37:00Z", day_list("2026-12-10", [(3, 1)]))
        ok = self.repo_dir("traffic-stats", "https://github.com/%s.git" % REPO)
        ts.update(ok, obs, REPO)
        self.assertTrue(os.path.exists(os.path.join(ok, "data", "traffic-daily.csv")))
        for branch, origin in (("master", "https://github.com/%s" % REPO),
                               ("traffic-stats", "https://github.com/Other/project"),
                               ("traffic-stats", "https://example.com/%s" % REPO)):
            d = self.repo_dir(branch, origin)
            with self.assertRaises(ValueError):
                ts.update(d, obs, REPO)
            self.assertFalse(os.path.exists(os.path.join(d, "data")))
        with self.assertRaises(ValueError):                # a folder inside the checkout is not the checkout
            ts.update(os.path.join(ok, "data"), obs, REPO)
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
            self.assertEqual((rows[0]["date"], rows[-1]["date"], len(rows)), ("2026-11-17", "2026-12-20", 34))
            self.assertIn("Change over about the last week: 70 (bootstrap-script 70)", read(os.path.join(d, "README.md")))


if __name__ == "__main__":
    unittest.main()
