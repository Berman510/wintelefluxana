"""Unit tests for check_dependencies.py: no network (a fake replaces the HTTP layer)."""
from __future__ import annotations

import datetime as dt
import json
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_dependencies as c  # noqa: E402


def ghsa(ident, rows, severity="high", cve=None):
    return {"ghsa_id": ident, "cve_id": cve, "severity": severity, "identifiers": [{"type": "GHSA", "value": ident}] + ([{"type": "CVE", "value": cve}] if cve else []),
            "vulnerabilities": [{"package": {"ecosystem": "go", "name": p}, "vulnerable_version_range": r, "first_patched_version": f, "patched_versions": pv}
                                for p, r, f, pv in rows], "html_url": f"https://github.com/advisories/{ident}", "summary": "s"}


def osv(ident, name, events, aliases=(), ecosystem="Go"):
    return {"id": ident, "aliases": list(aliases), "affected": [{"package": {"ecosystem": ecosystem, "name": name}, "ranges": [{"type": "SEMVER", "events": events}]}]}


def nvd(ident, matches):
    return {"id": ident, "descriptions": [{"lang": "en", "value": "d"}],
            "metrics": {"cvssMetricV31": [{"cvssData": {"baseSeverity": "HIGH"}}]},
            "configurations": [{"nodes": [{"cpeMatch": matches}]}]}


class FakeNet:
    def __init__(self, github=None, osv=None, nvd=None, nvd_by_id=None, files=None):
        self.github_data, self.osv_data, self.nvd_data, self.nvd_by_id, self.files = github or {}, osv or {}, nvd or {}, nvd_by_id or {}, files or {}
        self.calls = []

    def github(self, path):
        self.calls.append(path)
        for prefix, data in self.github_data.items():
            if path.startswith(prefix):
                return data
        return []

    def osv(self, package, ecosystem="Go"):
        return self.osv_data.get((ecosystem, package), [])

    def nvd(self, params):
        self.calls.append(params)
        if "cveId" in params:
            return self.nvd_by_id.get(params["cveId"], [])
        return self.nvd_data.get(params["virtualMatchString"], [])

    def download(self, url, dest):
        data = self.files[url]
        Path(dest).write_bytes(data)
        import hashlib
        return hashlib.sha256(data).hexdigest().upper()


class Versions(unittest.TestCase):
    def test_order(self):
        for lo, hi in [("1.2.3", "1.10.0"), ("13.0.0-beta1", "13.0.0"), ("13.0.0-beta1", "13.0.0-beta2"), ("2.0.0-beta1", "2.0.1"), ("v1.2", "1.2.1")]:
            self.assertEqual(c.compare(lo, hi), -1, (lo, hi))
        self.assertEqual(c.compare("5.0.0-beta1+incompatible", "5.0.0-beta1"), 0)

    def test_pseudo_versions_are_not_releases(self):
        self.assertTrue(c.is_pseudo("1.9.2-0.20260616075434-82ef13993059"))
        self.assertTrue(c.is_pseudo("v0.0.0-20250114093457-36d6fad421fb"))
        self.assertFalse(c.is_pseudo("13.0.2"))
        self.assertIsNone(c.in_range("13.3.2", "< 1.9.2-0.20260616075434-82ef13993059"))

    def test_ranges(self):
        self.assertTrue(c.in_range("13.0.1", ">= 13.0.0, < 13.0.2"))
        self.assertFalse(c.in_range("13.3.2", ">= 13.0.0, < 13.0.2"))
        self.assertTrue(c.in_range("9.0.0", "6.3.0-beta1 - 9.3.1"))         # repository advisories write A - B
        self.assertFalse(c.in_range("13.3.2", "6.3.0-beta1 - 9.3.1"))
        self.assertTrue(c.in_range("1.2.0", "1.2.0"))
        with self.assertRaises(c.Unknown):
            c.in_range("1.0.0", "~> 1.0")

    def test_patched_versions_close_open_repository_ranges(self):
        self.assertTrue(c.patched_by("13.3.2", "9.3.4, 9.2.10"))      # newer than every patched release
        self.assertTrue(c.patched_by("9.2.11", "9.3.4, 9.2.10"))      # at or after its own line's fix
        self.assertFalse(c.patched_by("9.2.9", "9.3.4, 9.2.10"))
        self.assertFalse(c.patched_by("9.1.0", "9.3.4, 9.2.10"))      # a line with no fix listed, older than the fixes
        self.assertFalse(c.patched_by("13.3.2", None))
        self.assertFalse(c.patched_by("13.3.2", "n/a"))


class OneSource(unittest.TestCase):
    def test_github_release_ranges_decide_and_pseudo_rows_do_not(self):
        adv = ghsa("GHSA-a", [("github.com/grafana/grafana", ">= 13.0.0, < 13.0.2", None, None),
                              ("github.com/grafana/grafana", "< 1.9.2-0.20260616075434-82ef13993059", "1.9.2-0.20260616075434-82ef13993059", None)])
        self.assertEqual(c.eval_github(adv, "github.com/grafana/grafana", "13.3.2")["status"], "not-affected")
        r = c.eval_github(adv, "github.com/grafana/grafana", "13.0.1")
        self.assertEqual((r["status"], r["fix"]), ("affected", "13.0.2"))
        only_pseudo = ghsa("GHSA-b", [("github.com/grafana/grafana", "< 1.9.2-0.20260616075434-82ef13993059", None, None)])
        self.assertEqual(c.eval_github(only_pseudo, "github.com/grafana/grafana", "13.3.2")["status"], "unknown")

    def test_github_rows_for_other_packages_are_ignored(self):
        adv = ghsa("GHSA-c", [("github.com/influxdata/influxdb/v2", "< 2.7.2", "2.7.2", None)])
        self.assertEqual(c.eval_github(adv, "github.com/influxdata/influxdb", "1.13.2")["status"], "unknown")
        # Repository advisories name products freely ('SAML'), but a row for another Go module still does not count.
        self.assertEqual(c.eval_github(adv, "github.com/influxdata/influxdb", "1.13.2", repository=True)["status"], "unknown")
        free = ghsa("GHSA-d", [("SAML", "6.3.0-beta1 - 9.3.1", None, "9.3.2")])
        self.assertEqual(c.eval_github(free, "github.com/grafana/grafana", "13.3.2", repository=True)["status"], "not-affected")
        self.assertEqual(c.eval_github(free, "github.com/grafana/grafana", "9.0.0", repository=True)["status"], "affected")

    def test_open_repository_range_closed_by_its_patched_versions(self):
        adv = ghsa("GHSA-e", [("", ">=8.3.0-beta1", None, "9.3.4, 9.2.10")])
        self.assertEqual(c.eval_github(adv, "github.com/grafana/grafana", "13.3.2", repository=True)["status"], "not-affected")
        self.assertEqual(c.eval_github(adv, "github.com/grafana/grafana", "9.2.5", repository=True)["status"], "affected")
        no_fix = ghsa("GHSA-f", [("", ">=8.3.0-beta1", None, None)])
        self.assertEqual(c.eval_github(no_fix, "github.com/grafana/grafana", "13.3.2", repository=True)["status"], "affected")

    def test_unreadable_range_leaves_it_unknown(self):
        adv = ghsa("GHSA-g", [("", "~> 1.0", None, None)])
        r = c.eval_github(adv, None, "1.0.0", repository=True)
        self.assertEqual(r["status"], "unknown")
        self.assertIn("cannot be read", r["why"])

    def test_go_database_open_ranges_decide_nothing(self):
        self.assertEqual(c.eval_osv(osv("GO-1", "m", [{"introduced": "0"}]), "m", "13.3.2")["status"], "unknown")
        self.assertEqual(c.eval_osv(osv("GO-2", "m", [{"introduced": "2.0.0-beta1+incompatible"}]), "m", "13.3.2")["status"], "unknown")
        self.assertEqual(c.eval_osv(osv("GO-3", "m", [{"introduced": "0"}, {"fixed": "1.7.6"}]), "m", "1.13.2")["status"], "not-affected")
        r = c.eval_osv(osv("GO-4", "m", [{"introduced": "1.0.0"}, {"fixed": "1.14.0"}]), "m", "1.13.2")
        self.assertEqual((r["status"], r["fix"]), ("affected", "1.14.0"))
        self.assertEqual(c.eval_osv(osv("GO-5", "m", [{"introduced": "1.0.0"}, {"last_affected": "1.13.2"}]), "m", "1.13.2")["status"], "affected")
        with self.assertRaises(c.Unknown):
            c.eval_osv(osv("GO-6", "m", [{"weird": "1"}]), "m", "1.0.0")

    def test_bitnami_ranges_by_release(self):
        e = osv("BIT-g-1", "grafana", [{"introduced": "11.6.0"}, {"fixed": "11.6.1"}, {"introduced": "13.3.0"}], ecosystem="Bitnami")
        self.assertEqual(c.eval_osv(e, "grafana", "13.3.2", "Bitnami", "Bitnami", open_decides=True)["status"], "affected")
        self.assertEqual(c.eval_osv(e, "grafana", "12.0.0", "Bitnami", "Bitnami", open_decides=True)["status"], "not-affected")
        self.assertEqual(c.eval_osv(e, "grafana", "13.3.2")["status"], "unknown")   # another ecosystem's entry: not read as Go

    def test_nvd_ranges_evaluated_here(self):
        m = [{"vulnerable": True, "criteria": "cpe:2.3:a:grafana:grafana:*:*:*:*:*:*:*:*", "versionStartIncluding": "8.0.0", "versionEndExcluding": "8.3.5"},
             {"vulnerable": True, "criteria": "cpe:2.3:a:grafana:grafana:5.3.1:*:*:*:*:*:*:*"},
             {"vulnerable": False, "criteria": "cpe:2.3:o:microsoft:windows:-:*:*:*:*:*:*:*"}]
        self.assertEqual(c.eval_nvd(nvd("CVE-1", m), "grafana:grafana", "13.3.2")["status"], "not-affected")
        r = c.eval_nvd(nvd("CVE-1", m), "grafana:grafana", "8.3.4")
        self.assertEqual((r["status"], r["fix"], r["severity"]), ("affected", "8.3.5", "high"))
        self.assertEqual(c.eval_nvd(nvd("CVE-1", m), "grafana:grafana", "5.3.1")["status"], "affected")
        everything = [{"vulnerable": True, "criteria": "cpe:2.3:a:grafana:grafana:*:*:*:*:*:*:*:*"}]
        self.assertEqual(c.eval_nvd(nvd("CVE-2", everything), "grafana:grafana", "13.3.2")["status"], "unknown")
        other = [{"vulnerable": True, "criteria": "cpe:2.3:a:saml_project:saml:*:*:*:*:*:go:*:*", "versionEndExcluding": "0.4.9"}]
        self.assertEqual(c.eval_nvd(nvd("CVE-3", other), "grafana:grafana", "13.3.2")["status"], "unknown")


class Issues(unittest.TestCase):
    COMP = {"github_advisories": {"ecosystem": "go", "package": "github.com/grafana/grafana"}, "go_vulndb": "github.com/grafana/grafana",
            "nvd_cpe": "grafana:grafana", "bitnami": "grafana", "repository_advisories": "grafana/grafana", "upstream": None}

    def test_aliases_join_sources_and_any_affected_wins(self):
        net = FakeNet(github={"advisories?": [ghsa("GHSA-a", [("github.com/grafana/grafana", ">= 13.0.0, < 13.0.2", None, None)], cve="CVE-2026-1")]},
                      osv={("Go", "github.com/grafana/grafana"): [osv("GO-2026-1", "github.com/grafana/grafana", [{"introduced": "0"}], aliases=["CVE-2026-1", "GHSA-a"])],
                           ("Bitnami", "grafana"): [osv("BIT-1", "grafana", [{"introduced": "13.3.0"}, {"fixed": "13.3.3"}], aliases=["CVE-2026-1"], ecosystem="Bitnami")]})
        issues, _ = c.check_component("grafana", self.COMP, "13.3.2", net)
        self.assertEqual(len(issues), 1)
        i = issues[0]
        self.assertEqual((i["id"], i["status"], i["fix"]), ("CVE-2026-1", "affected", "13.3.3"))
        self.assertEqual(set(i["aliases"]), {"GHSA-a", "GO-2026-1", "BIT-1"})

    def test_go_entry_decided_by_its_alias(self):
        net = FakeNet(github={"advisories?": [ghsa("GHSA-a", [("github.com/grafana/grafana", ">= 13.0.0, < 13.0.2", None, None)], cve="CVE-2026-1")]},
                      osv={("Go", "github.com/grafana/grafana"): [osv("GO-2026-1", "github.com/grafana/grafana", [{"introduced": "0"}], aliases=["CVE-2026-1"])]})
        issues, _ = c.check_component("grafana", self.COMP, "13.3.2", net)
        self.assertEqual([(i["id"], i["status"]) for i in issues], [("CVE-2026-1", "not-affected")])

    def test_undecided_issue_looks_its_cve_up_in_nvd(self):
        m = [{"vulnerable": True, "criteria": "cpe:2.3:a:grafana:grafana:*:*:*:*:*:*:*:*", "versionStartIncluding": "11.6.0", "versionEndExcluding": "11.6.14"}]
        net = FakeNet(osv={("Go", "github.com/grafana/grafana"): [osv("GO-2026-2", "github.com/grafana/grafana", [{"introduced": "0"}], aliases=["CVE-2026-2"])]},
                      nvd_by_id={"CVE-2026-2": [nvd("CVE-2026-2", m)]})
        issues, _ = c.check_component("grafana", self.COMP, "13.3.2", net)
        self.assertEqual([(i["id"], i["status"]) for i in issues], [("CVE-2026-2", "not-affected")])
        self.assertIn({"cveId": "CVE-2026-2"}, net.calls)

    def test_still_undecided_stays_unknown(self):
        net = FakeNet(osv={("Go", "github.com/grafana/grafana"): [osv("GO-2026-3", "github.com/grafana/grafana", [{"introduced": "0"}], aliases=["CVE-2026-3"])]})
        issues, _ = c.check_component("grafana", self.COMP, "13.3.2", net)
        self.assertEqual([(i["id"], i["status"]) for i in issues], [("CVE-2026-3", "unknown")])

    def test_newer_upstream_release_of_the_same_major_is_a_warning(self):
        comp = dict(self.COMP, upstream={"repository": "grafana/grafana", "same_major": True})
        rel = [{"tag_name": "v14.0.0"}, {"tag_name": "v13.4.0"}, {"tag_name": "v13.5.0-beta1", "prerelease": True}, {"tag_name": "v13.3.2"}]
        net = FakeNet(github={"repos/grafana/grafana/releases": rel})
        _, warn = c.check_component("grafana", comp, "13.3.2", net)
        self.assertEqual(len(warn), 1)
        self.assertIn("13.4.0 is out upstream", warn[0])


class InventoryAndExceptions(unittest.TestCase):
    def test_repository_inventory_is_complete(self):
        sources = json.loads(c.SOURCES.read_text(encoding="utf-8"))
        exceptions = json.loads(c.EXCEPTIONS.read_text(encoding="utf-8"))
        self.assertEqual(c.inventory_problems(sources, c.load_pins(), exceptions), [])

    def test_unlisted_and_malformed_pins_are_reported(self):
        sources = json.loads(c.SOURCES.read_text(encoding="utf-8"))
        pins = c.load_pins()
        pins["newtool"] = {"version": "1.0.0", "url": "https://x/newtool-2.0.0.zip", "sha256": "abc"}
        del sources["components"]["grafana"]
        p = c.inventory_problems(sources, pins, {"exceptions": []})
        self.assertTrue(any("grafana: pinned in src/dependencies.json but not in" in x for x in p), p)
        self.assertTrue(any("newtool: pinned" in x for x in p), p)

    def test_a_component_without_package_advisories_must_say_what_is_not_covered(self):
        sources = json.loads(c.SOURCES.read_text(encoding="utf-8"))
        sources["components"]["presentmon"].pop("coverage_note")
        p = c.inventory_problems(sources, c.load_pins(), {"exceptions": []})
        self.assertTrue(any("presentmon: no package advisory source" in x for x in p), p)

    def test_exceptions_need_a_reason_and_an_expiry(self):
        today = dt.date(2026, 12, 12)
        good = {"component": "grafana", "id": "CVE-1", "decision": "not-affected", "reason": "Enterprise SAML only; wintelefluxana installs Grafana OSS without SAML.",
                "reviewed_on": "2026-12-12", "expires": "2027-02-01"}
        self.assertEqual(c.exception_problems({"exceptions": [good]}, {"grafana"}, today), [])
        cases = [dict(good, reason="fine"), dict(good, expires="2027-12-01"), dict(good, decision="ignore"), dict(good, component="nope"),
                 {k: v for k, v in good.items() if k != "expires"}]
        for e in cases:
            self.assertTrue(c.exception_problems({"exceptions": [e]}, {"grafana"}, today), e)
        self.assertTrue(c.exception_problems({"exceptions": [good]}, {"grafana"}, dt.date(2027, 3, 1)))   # expired

    def test_an_exception_matches_an_alias_of_its_component_only(self):
        issue = {"id": "CVE-1", "aliases": ["GHSA-a"]}
        ex = {"exceptions": [{"component": "grafana", "id": "GHSA-a"}]}
        self.assertTrue(c.excepted(issue, "grafana", ex))
        self.assertFalse(c.excepted(issue, "telegraf", ex))


class Downloads(unittest.TestCase):
    def test_hash_mismatch_fails_and_only_the_named_member_is_extracted(self):
        with tempfile.TemporaryDirectory() as d:
            buf = Path(d) / "a.zip"
            with zipfile.ZipFile(buf, "w") as z:
                z.writestr("grafana-13.3.2/bin/grafana.exe", b"MZ fake")
                z.writestr("../../evil.txt", b"x")
            data = buf.read_bytes()
            net = FakeNet(files={"https://dl/grafana.zip": data})
            import hashlib
            pin = {"url": "https://dl/grafana.zip", "sha256": hashlib.sha256(data).hexdigest(), "archive": "zip"}
            exe, problem = c.fetch_pinned("grafana", pin, {"go_binary": "bin/grafana.exe"}, net, Path(d) / "w")
            self.assertIsNone(problem)
            self.assertEqual(exe.read_bytes(), b"MZ fake")
            self.assertFalse((Path(d).parent / "evil.txt").exists())
            exe, problem = c.fetch_pinned("grafana", dict(pin, sha256="00" * 32), {"go_binary": "bin/grafana.exe"}, net, Path(d) / "w2")
            self.assertIsNone(exe)
            self.assertIn("not the pinned", problem)


class Govulncheck(unittest.TestCase):
    def test_most_precise_finding_per_advisory(self):
        stream = "\n".join(json.dumps(o, indent=1) for o in [
            {"config": {"scanner_name": "govulncheck"}},
            {"osv": {"id": "GO-1", "aliases": ["CVE-1", "CVE-1"], "summary": "s1"}},
            {"osv": {"id": "GO-2", "aliases": [], "summary": "s2"}},
            {"finding": {"osv": "GO-1", "fixed_version": "v1.25.8", "trace": [{"module": "stdlib", "version": "v1.19.0"}]}},
            {"finding": {"osv": "GO-1", "fixed_version": "v1.25.8", "trace": [{"module": "stdlib", "version": "v1.19.0", "package": "net/url", "function": "Parse"}]}},
            {"finding": {"osv": "GO-2", "trace": [{"module": "golang.org/x/text", "version": "v0.3.0", "package": "golang.org/x/text/language"}]}},
        ])
        found = c.parse_govulncheck(stream)
        self.assertEqual([(f["id"], f["precision"]) for f in found], [("GO-1", "symbol"), ("GO-2", "package")])
        self.assertEqual(found[0]["aliases"], ["CVE-1"])
        self.assertEqual(found[0]["fixed"], "v1.25.8")
        self.assertIsNone(found[1]["fixed"])


if __name__ == "__main__":
    unittest.main()
