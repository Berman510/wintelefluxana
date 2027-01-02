"""Tests of ltfa/grafana.py against a stand-in server on this PC."""
import base64
import copy
import json
import time
import unittest
from urllib.parse import unquote
from unittest import mock

from ltfa import grafana
from ltfa.grafana import Grafana, GrafanaError, dashboard_host, pc_folder_uid
from tests.test_influx import Case, Server

TOKEN = "glsa_Secret_Token_1234"
PASSWORD = "Admin-Passw0rd"


class Fake:
    """Enough of Grafana: health, the signed-in user, datasources, folders and dashboards."""

    def __init__(self, version="13.4.1"):
        self.version = version
        self.datasources: dict[str, dict] = {}
        self.folders: dict[str, dict] = {}
        self.dashboards: dict[str, dict] = {}          # uid -> {"dashboard", "folder", "versions": [(message, dashboard)]}
        self.permissions: dict | None = {"dashboards:create": [], "dashboards:write": []}
        self.role = "Editor"
        self.admin = True                              # may manage datasources
        self.posted: list[dict] = []

    def __call__(self, r):
        path = unquote(r.path)
        if path == "/api/health":
            return (200, {"database": "ok", "version": self.version})
        if "authorization" not in r.headers:
            return (401, {"message": "Unauthorized"})
        if path == "/api/user":
            return (200, {"login": "sa-wintelefluxana"})
        if path == "/api/org":
            return (200, {"id": 2, "name": "wintelefluxana"})
        if path == "/api/access-control/user/permissions":
            return (200, self.permissions) if self.permissions is not None else (404, {"message": "Not found"})
        if path == "/api/user/orgs":
            return (200, [{"role": self.role}])
        if path.startswith("/api/datasources/name/"):
            if not self.admin:
                return (403, {"message": "Permissions needed"})
            ds = self.datasources.get(path.removeprefix("/api/datasources/name/"))
            return (200, ds) if ds else (404, {"message": "Data source not found"})
        if path == "/api/datasources" and r.method == "POST":
            if not self.admin:
                return (403, {"message": "Permissions needed"})
            ds = r.json()
            self.posted.append(ds)
            if ds["name"] in self.datasources:
                return (409, {"message": "data source with the same name already exists"})
            ds = dict(ds, uid=f"ds{len(self.datasources) + 1}")
            ds.pop("secureJsonData", None)
            self.datasources[ds["name"]] = ds
            return (200, {"datasource": ds, "message": "Datasource added"})
        if path == "/api/frontend/settings":
            return (200, {"datasources": {n: {"type": d["type"], "uid": d["uid"], "jsonData": d.get("jsonData", {})}
                                          for n, d in self.datasources.items()}})
        if path.startswith("/api/folders"):
            uid = path.removeprefix("/api/folders").strip("/")
            if r.method == "GET":
                return (200, self.folders[uid]) if uid in self.folders else (404, {"message": "folder not found"})
            body = r.json()
            if r.method == "PUT":
                self.folders[uid]["title"] = body["title"]
                return (200, self.folders[uid])
            if body["uid"] in self.folders:
                return (409, {"message": "a folder with the same uid already exists"})
            self.folders[body["uid"]] = body
            return (200, body)
        if path == "/api/dashboards/db":
            body = r.json()
            self.posted.append(body)
            d = copy.deepcopy(body["dashboard"])
            entry = self.dashboards.setdefault(d.get("uid", "x"), {"versions": []})
            d.update(id=7, version=len(entry["versions"]) + 1)
            entry.update(dashboard=d, folder=body.get("folderUid", ""))
            entry["versions"].append((body.get("message", ""), copy.deepcopy(d)))
            return (200, {"uid": d.get("uid"), "url": f"/d/{d.get('uid')}", "version": d["version"], "status": "success"})
        if path.startswith("/api/dashboards/uid/"):
            uid, _, rest = path.removeprefix("/api/dashboards/uid/").partition("/")
            entry = self.dashboards.get(uid)
            if not entry:
                return (404, {"message": "Dashboard not found"})
            if not rest:
                return (200, {"dashboard": entry["dashboard"], "meta": {"folderUid": entry["folder"]}})
            if rest == "versions":
                return (200, {"versions": [{"version": i + 1, "message": m} for i, (m, _) in enumerate(entry["versions"])]})
            number = int(rest.removeprefix("versions/"))
            return (200, {"version": number, "data": entry["versions"][number - 1][1]})
        return (404, {"message": "Not found"})


DASHBOARD = {"id": None, "uid": "wintelefluxana-deck", "version": 3, "title": "PC Health: DECK", "tags": ["wintelefluxana"],
             "refresh": "10s", "time": {"from": "now-1h"}, "panels": [{"id": 1, "title": "CPU", "w": 12}],
             "templating": {"list": [{"name": "host", "type": "constant", "query": "DECK", "current": {}}]}}


class GrafanaCase(Case):
    def fake(self, **more) -> tuple[Fake, Server]:
        fake = Fake(**more)
        return fake, self.serve(fake)


class SigningIn(GrafanaCase):
    def test_token_and_no_sign_in_for_health(self):
        _, server = self.fake()
        health = Grafana(server.url, TOKEN).health()
        self.assertEqual(health, {"version": "13.4.1", "user": "sa-wintelefluxana", "org": "wintelefluxana", "org_id": 2,
                                  "can_write": True, "unencrypted": False, "root": server.url})
        first, rest = server.requests[0], server.requests[1:]
        self.assertEqual((first.path, first.headers.get("authorization")), ("/api/health", None))
        self.assertEqual({r.headers["authorization"] for r in rest}, {f"Bearer {TOKEN}"})

    def test_user_and_password_to_this_pc(self):
        _, server = self.fake()
        Grafana(server.url, user="admin", password=PASSWORD).health()
        self.assertEqual(server.requests[-1].headers["authorization"], "Basic " + base64.b64encode(f"admin:{PASSWORD}".encode()).decode())

    def test_a_password_never_crosses_the_network_unencrypted(self):
        _, server = self.fake()
        with mock.patch.object(grafana, "unencrypted", lambda url: True):
            with self.assertRaisesRegex(GrafanaError, "https") as error:
                Grafana(server.url, user="admin", password=PASSWORD).health()
        self.assertNotIn(PASSWORD, str(error.exception))
        self.assertEqual([r.headers.get("authorization") for r in server.requests], [None])

    def test_a_token_may_over_plain_http_and_the_result_says_so(self):
        _, server = self.fake()
        with mock.patch.object(grafana, "unencrypted", lambda url: True):
            self.assertTrue(Grafana(server.url, TOKEN).health()["unencrypted"])

    def test_one_way_of_signing_in_is_needed(self):
        for more in ({}, {"user": "admin"}, {"token": TOKEN, "user": "admin", "password": PASSWORD}):
            with self.assertRaises(GrafanaError):
                Grafana("http://127.0.0.1:1", **more)

    def test_refused(self):
        server = self.serve(lambda r: (200, {"database": "ok"}) if r.path == "/api/health" else (401, {"message": "invalid API key"}))
        with self.assertRaisesRegex(GrafanaError, "token") as error:
            Grafana(server.url, TOKEN).health()
        self.assertEqual(error.exception.status, 401)
        self.assertNotIn(TOKEN, str(error.exception))

    def test_a_server_that_echoes_the_token_is_not_quoted(self):
        server = self.serve(lambda r: (200, {"database": "ok"}) if r.path == "/api/health" else (500, {"message": f"bad {TOKEN}"}))
        with self.assertRaises(GrafanaError) as error:
            Grafana(server.url, TOKEN).health()
        self.assertNotIn(TOKEN, str(error.exception))

    def test_a_fresh_editor_may_write(self):
        # What Grafana 13.4.1 gives an Editor while no folder is there: dashboards:write comes only with a folder.
        fake, server = self.fake()
        fake.permissions = {"dashboards:create": ["folders:uid:general"], "folders:create": ["folders:uid:general"],
                            "folders:read": ["folders:uid:general"]}
        self.assertTrue(Grafana(server.url, TOKEN).health()["can_write"])

    def test_half_of_what_it_takes_is_not_enough(self):
        fake, server = self.fake()
        for permissions in ({"dashboards:create": []}, {"folders:create": []}, {"dashboards:write": []},
                            {"dashboards:write": [], "folders:create": []}):
            with self.subTest(permissions=permissions):
                fake.permissions = permissions
                self.assertFalse(Grafana(server.url, TOKEN).health()["can_write"])

    def test_may_not_create_dashboards(self):
        fake, server = self.fake()
        fake.permissions = {"dashboards:read": []}
        self.assertFalse(Grafana(server.url, TOKEN).health()["can_write"])
        fake.permissions, fake.role = None, "Viewer"
        self.assertFalse(Grafana(server.url, TOKEN).health()["can_write"])
        fake.role = "Admin"
        self.assertTrue(Grafana(server.url, TOKEN).health()["can_write"])


class Addresses(GrafanaCase):
    def test_a_proxy_that_moves_grafana_to_a_sub_path(self):
        fake = Fake()

        def handler(r):
            if not r.path.startswith("/ingress/abc/"):
                return (302, "", {"Location": "/ingress/abc" + r.path})
            r.path = r.path.removeprefix("/ingress/abc")
            return fake(r)

        server = self.serve(handler)
        health = Grafana(server.url + "/d/old/link?orgId=1", TOKEN).health()
        self.assertEqual(health["root"], server.url + "/ingress/abc")

    def test_a_host_named_like_a_grafana_page_stays(self):
        for given, used in (("http://dashboards/", "http://dashboards"), ("https://login", "https://login"),
                            ("https://d/grafana", "https://d/grafana"), ("http://d-solo:3000", "http://d-solo:3000"),
                            ("http://dashboards/d/abc/name?orgId=1", "http://dashboards"),
                            ("https://login/grafana/login", "https://login/grafana"),
                            ("http://d/tools/dashboards", "http://d/tools"), ("http://d/tools//d/abc", "http://d/tools")):
            with self.subTest(given=given):
                self.assertEqual(Grafana(given, TOKEN).url, used)

    def test_a_redirect_to_another_host_gets_no_secret(self):
        _, other = self.fake()
        server = self.serve(lambda r: (302, "", {"Location": other.url + r.path}))
        with self.assertRaisesRegex(GrafanaError, f"leads to another one.*127.0.0.1:{other.port}"):
            Grafana(server.url, TOKEN).health()
        self.assertEqual(other.requests, [])

    def test_a_redirect_after_signing_in_is_not_followed(self):
        _, other = self.fake()
        server = self.serve(lambda r: (200, {"database": "ok"}) if r.path == "/api/health"
                            else (307, "", {"Location": other.url + r.path}))
        client = Grafana(server.url, TOKEN)
        for call in (client.health, lambda: client.ensure_folder("u", "t"), lambda: client.publish(DASHBOARD, None),
                     lambda: client.ensure_datasource("http://127.0.0.1:8086", "pcmetrics", 1)):
            with self.assertRaisesRegex(GrafanaError, "leads to another one"):
                call()
        self.assertEqual(other.requests, [])

    def test_no_grafana_there(self):
        server = self.serve(lambda r: (200, "<html>something else</html>"))
        with self.assertRaisesRegex(GrafanaError, "No Grafana"):
            Grafana(server.url, TOKEN).health()
        self.assertTrue(all("authorization" not in r.headers for r in server.requests))

    def test_timeout(self):
        server = self.serve(lambda r: (time.sleep(0.6), (200, {"database": "ok"}))[1])
        with self.assertRaisesRegex(GrafanaError, "did not answer"):
            Grafana(server.url, TOKEN, timeout=0.1).health()

    def test_nothing_there(self):
        server = Server()
        server.close()
        with self.assertRaisesRegex(GrafanaError, "Cannot reach Grafana"):
            Grafana(server.url, TOKEN, timeout=15).health()

    def test_an_address_with_a_sign_in_is_refused(self):
        with self.assertRaises(GrafanaError) as error:
            Grafana(f"http://admin:{PASSWORD}@127.0.0.1:3000", TOKEN)
        self.assertNotIn(PASSWORD, str(error.exception))


INFLUX = "http://influx.example:8086"


class Datasources(GrafanaCase):
    def ensure(self, server, url=INFLUX, db="pcmetrics", major=1, **more):
        more = more or ({"user": "grafana", "password": "read-pw"} if major == 1 else {"token": "read-token"})
        client = Grafana(server.url, TOKEN)
        return client, client.ensure_datasource(url, db, major, **more)

    def test_new_for_1x(self):
        fake, server = self.fake()
        client, uid = self.ensure(server)
        self.assertEqual((uid, client.datasource_name), ("ds1", "PC Metrics"))
        self.assertEqual(fake.posted, [{"name": "PC Metrics", "type": "influxdb", "access": "proxy", "url": INFLUX, "user": "grafana",
                                        "jsonData": {"dbName": "pcmetrics", "httpMode": "GET", "version": "InfluxQL"},
                                        "secureJsonData": {"password": "read-pw"}}])

    def test_new_for_2x_and_3x(self):
        for major in (2, 3):
            fake, server = self.fake()
            self.ensure(server, major=major)
            self.assertEqual(fake.posted, [{"name": "PC Metrics", "type": "influxdb", "access": "proxy", "url": INFLUX,
                                            "jsonData": {"dbName": "pcmetrics", "httpMode": "GET", "version": "InfluxQL",
                                                         "httpHeaderName1": "Authorization"},
                                            "secureJsonData": {"httpHeaderValue1": "Token read-token"}}])

    def there(self, fake, name="PC Metrics", url=INFLUX, db="pcmetrics", type_="influxdb", **json_data):
        fake.datasources[name] = {"name": name, "uid": "old-" + name, "type": type_, "url": url,
                                  "jsonData": {"dbName": db, "version": "InfluxQL", **json_data}}

    def test_the_one_that_is_there_is_used_as_it_is(self):
        fake, server = self.fake()
        self.there(fake, url="HTTP://Influx.Example:8086/")
        _, uid = self.ensure(server)
        self.assertEqual((uid, fake.posted), ("old-PC Metrics", []))
        self.assertEqual({r.method for r in server.requests}, {"GET"})

    def test_an_older_one_that_names_its_database_at_the_top(self):
        fake, server = self.fake()
        fake.datasources["PC Metrics"] = {"name": "PC Metrics", "uid": "older", "type": "influxdb", "url": INFLUX, "database": "pcmetrics",
                                          "jsonData": {}}
        self.assertEqual(self.ensure(server)[1], "older")

    def test_one_that_points_elsewhere_is_never_changed(self):
        cases = [{"url": "http://other.example:8086"}, {"url": "https://influx.example:8086"}, {"db": "another"},
                 {"type_": "prometheus"}, {"version": "Flux"}]
        for case in cases:
            with self.subTest(case=case):
                fake, server = self.fake()
                self.there(fake, **case)
                before = copy.deepcopy(fake.datasources["PC Metrics"])
                client, uid = self.ensure(server)
                self.assertEqual((client.datasource_name, uid), ("PC Metrics 2", "ds2"))
                self.assertEqual(fake.datasources["PC Metrics"], before)
                self.assertEqual({r.method for r in server.requests if "datasources" in r.path}, {"GET", "POST"})
                # Setup run again finds the second one and makes no third.
                client, again = self.ensure(server)
                self.assertEqual((client.datasource_name, again, len(fake.datasources)), ("PC Metrics 2", "ds2", 2))

    def test_an_account_that_may_not_manage_datasources_uses_the_one_that_is_there(self):
        fake, server = self.fake()
        self.there(fake, url="unknown")
        fake.admin = False
        client, uid = self.ensure(server)
        self.assertEqual((uid, client.datasource_name, fake.posted), ("old-PC Metrics", "PC Metrics", []))

    def test_an_account_that_may_not_manage_datasources_and_finds_none(self):
        for setup in (lambda f: None, lambda f: self.there(f, db="another")):
            fake, server = self.fake()
            fake.admin = False
            setup(fake)
            with self.assertRaisesRegex(GrafanaError, "Admin") as error:
                self.ensure(server)
            self.assertNotIn("read-pw", str(error.exception))

    def test_seen_pointing_elsewhere_is_not_used_when_another_cannot_be_added(self):
        fake = Fake()
        self.there(fake, url="http://other.example:8086")
        server = self.serve(lambda r: (403, {"message": "Permissions needed"}) if r.method == "POST" else fake(r))
        with self.assertRaisesRegex(GrafanaError, "Admin"):
            self.ensure(server)

    def test_refused_by_grafana(self):
        def handler(r):
            if r.path == "/api/health":
                return (200, {"database": "ok"})
            if r.method == "POST":
                return (400, {"message": "invalid: read-pw"})
            return (404, {})

        with self.assertRaises(GrafanaError) as error:
            self.ensure(self.serve(handler))
        self.assertNotIn("read-pw", str(error.exception))

    def test_what_is_needed(self):
        _, server = self.fake()
        client = Grafana(server.url, TOKEN)
        with self.assertRaisesRegex(GrafanaError, "token"):
            client.ensure_datasource(INFLUX, "pcmetrics", 2)
        with self.assertRaises(ValueError):
            client.ensure_datasource(INFLUX, "pcmetrics", 4, token="t")


class Folders(GrafanaCase):
    def test_uids_are_the_ones_windows_makes(self):
        # Get-PcFolderUid in src/scripts/Grafana.psm1 gave these.
        for host, uid in (("steamdeck", "wintelefluxana-folder-steamdeck"), ("SteamDeck", "wintelefluxana-folder-steamdeck"),
                          ("My PC", "wintelefluxana-folder-my-pc-3e0173"),
                          ("a-very-long-host-name-for-a-gaming-pc", "wintelefluxana-folder-a-very-long-0c48b5"),
                          ("Küche-PC", "wintelefluxana-folder-k-che-pc-1b82a6")):
            self.assertEqual(pc_folder_uid(host), uid)
            self.assertLessEqual(len(uid), 40)

    def test_made_once(self):
        fake, server = self.fake()
        client = Grafana(server.url, TOKEN)
        self.assertEqual(client.ensure_folder("wintelefluxana", "WTFA"), "wintelefluxana")
        self.assertEqual(client.ensure_folder("wintelefluxana", "WTFA"), "wintelefluxana")
        self.assertEqual(fake.folders, {"wintelefluxana": {"uid": "wintelefluxana", "title": "WTFA"}})
        self.assertEqual(server.calls().count("POST /api/folders"), 1)

    def test_the_old_title_changes_and_one_of_the_users_own_stays(self):
        for title, after in (("wintelefluxana", "WTFA"), ("My PCs", "My PCs")):
            fake, server = self.fake()
            fake.folders["wintelefluxana"] = {"uid": "wintelefluxana", "title": title}
            Grafana(server.url, TOKEN).ensure_folder("wintelefluxana", "WTFA")
            self.assertEqual(fake.folders["wintelefluxana"]["title"], after)

    def test_not_allowed(self):
        server = self.serve(lambda r: (200, {"database": "ok"}) if r.path == "/api/health"
                            else (404, {}) if r.method == "GET" else (403, {"message": "access denied"}))
        with self.assertRaisesRegex(GrafanaError, "access denied"):
            Grafana(server.url, TOKEN).ensure_folder("wintelefluxana", "WTFA")

    def test_a_title_taken_by_another_folder(self):
        server = self.serve(lambda r: (200, {"database": "ok"}) if r.path == "/api/health"
                            else (404, {}) if r.method == "GET" else (409, {"message": "already exists"}))
        with self.assertRaises(GrafanaError):
            Grafana(server.url, TOKEN).ensure_folder("wintelefluxana", "WTFA")

    def test_a_pcs_folder_inside_wtfa(self):
        fake, server = self.fake()
        self.assertEqual(Grafana(server.url, TOKEN).ensure_pc_folder("Deck"), "wintelefluxana-folder-deck")
        self.assertEqual(fake.folders["wintelefluxana-folder-deck"],
                         {"uid": "wintelefluxana-folder-deck", "title": "Deck", "parentUid": "wintelefluxana"})

    def unreadable(self, uid: str) -> Server:
        """A Grafana that will not show this folder and says its name is taken when it is to be made."""
        fake = Fake()

        def handler(r):
            if r.method == "GET" and r.path == f"/api/folders/{uid}":
                return (403, {"message": "Permissions needed"})
            if r.method == "POST" and r.path == "/api/folders" and r.json()["uid"] == uid:
                return (409, {"message": "a folder with the same name already exists"})
            return fake(r)

        return self.serve(handler)

    def test_a_pcs_folder_that_cannot_be_read_is_not_used(self):
        server = self.unreadable("wintelefluxana-folder-deck")
        self.assertEqual(Grafana(server.url, TOKEN).ensure_pc_folder("Deck"), "wintelefluxana")

    def test_the_wtfa_folder_that_cannot_be_read_counts_as_there(self):
        server = self.unreadable("wintelefluxana")
        self.assertEqual(Grafana(server.url, TOKEN).ensure_folder("wintelefluxana", "WTFA"), "wintelefluxana")

    def test_before_grafana_11_there_are_no_folders_in_folders(self):
        fake, server = self.fake(version="10.4.2")
        self.assertEqual(Grafana(server.url, TOKEN).ensure_pc_folder("Deck"), "wintelefluxana")
        self.assertEqual(list(fake.folders), ["wintelefluxana"])


class Publishing(GrafanaCase):
    def test_new(self):
        fake, server = self.fake()
        dashboard = copy.deepcopy(DASHBOARD)
        result = Grafana(server.url, TOKEN).publish(dashboard, "folder1", version="2.3.0")
        self.assertEqual((result["uid"], result["action"]), ("wintelefluxana-deck", "created"))
        sent = fake.posted[0]
        self.assertEqual((sent["message"], sent["folderUid"], sent["overwrite"]), ("wintelefluxana 2.3.0", "folder1", True))
        self.assertNotIn("id", sent["dashboard"])
        self.assertNotIn("version", sent["dashboard"])
        self.assertEqual(dashboard, DASHBOARD)

    def twice(self, edit=None, **more):
        fake, server = self.fake()
        client = Grafana(server.url, TOKEN)
        client.publish(DASHBOARD, "folder1", version="2.3.0")
        if edit:
            edit(fake)
        posted = len(fake.posted)
        return fake, client.publish(DASHBOARD, "folder2", version="2.4.0", **more), fake.posted[posted:]

    def save_by_user(self, fake, change=lambda d: d.update(title="Mine"), message="my change"):
        entry = fake.dashboards["wintelefluxana-deck"]
        d = copy.deepcopy(entry["dashboard"])
        change(d)
        d["version"] += 1
        entry["dashboard"] = d
        entry["versions"].append((message, copy.deepcopy(d)))

    def test_again_it_stays_in_its_folder(self):
        _, result, sent = self.twice()
        self.assertEqual((result["action"], sent[0]["folderUid"]), ("replaced", "folder1"))

    def test_one_of_ours_at_the_top_level_moves_into_the_folder(self):
        _, _, sent = self.twice(lambda f: f.dashboards["wintelefluxana-deck"].update(folder=""))
        self.assertEqual(sent[0]["folderUid"], "folder2")

    def test_an_edited_one_is_kept_and_the_new_one_goes_next_to_it(self):
        fake, result, sent = self.twice(self.save_by_user)
        self.assertEqual((result["action"], result["uid"]), ("copied", "wintelefluxana-deck-new"))
        self.assertEqual(sent[0]["dashboard"]["title"], "PC Health: DECK (wintelefluxana 2.4.0)")
        self.assertEqual(fake.dashboards["wintelefluxana-deck"]["dashboard"]["title"], "Mine")

    def test_saved_again_without_a_change_is_not_edited(self):
        def view(d):
            d.update(refresh="5s", time={"from": "now-6h"})
            d["templating"]["list"][0]["current"] = {"value": "DECK"}

        _, result, _ = self.twice(lambda f: self.save_by_user(f, view, "saved"))
        self.assertEqual(result["action"], "replaced")

    def test_keep_or_replace_when_asked(self):
        _, result, sent = self.twice(self.save_by_user, edited="keep")
        self.assertEqual((result["action"], sent), ("kept", []))
        _, result, sent = self.twice(self.save_by_user, edited="replace")
        self.assertEqual((result["action"], sent[0]["dashboard"]["uid"]), ("replaced", "wintelefluxana-deck"))
        with self.assertRaises(ValueError):
            self.twice(edited="ask")

    def again_with(self, path_end: str, answer: tuple, edit: bool = True, message: str = "my change"):
        """Publishes, lets the user save, then publishes again while requests ending in path_end get answer."""
        fake, broken = Fake(), []
        server = self.serve(lambda r: answer if broken and r.path.endswith(path_end) else fake(r))
        client = Grafana(server.url, TOKEN)
        client.publish(DASHBOARD, "folder1", version="2.3.0")
        if edit:
            self.save_by_user(fake, message=message)
        broken.append(True)
        return fake, client

    def test_a_history_that_cannot_be_read_stops_it(self):
        for status in (403, 500, 502):
            with self.subTest(status=status):
                fake, client = self.again_with("/versions", (status, {"message": "boom"}))
                with self.assertRaisesRegex(GrafanaError, "history.*boom") as error:
                    client.publish(DASHBOARD, "folder1", version="2.4.0")
                self.assertEqual(error.exception.status, status)
                self.assertEqual((len(fake.posted), fake.dashboards["wintelefluxana-deck"]["dashboard"]["title"]), (1, "Mine"))

    def test_a_saved_version_that_cannot_be_read_stops_it(self):
        fake, client = self.again_with("/versions/1", (500, {"message": "boom"}))
        with self.assertRaisesRegex(GrafanaError, "history.*boom"):
            client.publish(DASHBOARD, "folder1", version="2.4.0")
        self.assertEqual(len(fake.posted), 1)

    def test_without_a_history_one_that_differs_is_kept(self):
        for answer in ((404, {"message": "Not found"}), (200, {"versions": []}), (200, "<html></html>"), (200, {})):
            with self.subTest(answer=answer):
                fake, client = self.again_with("/versions", answer)
                result = client.publish(DASHBOARD, "folder1", version="2.4.0")
                self.assertEqual((result["action"], result["uid"]), ("copied", "wintelefluxana-deck-new"))
                self.assertEqual(fake.dashboards["wintelefluxana-deck"]["dashboard"]["title"], "Mine")

    def test_without_a_history_one_that_is_the_same_is_replaced(self):
        _, client = self.again_with("/versions", (404, {"message": "Not found"}), edit=False)
        self.assertEqual(client.publish(DASHBOARD, "folder1", version="2.4.0")["action"], "replaced")

    def test_the_copys_uid_fits_grafanas_40_characters(self):
        fake, server = self.fake()
        client = Grafana(server.url, TOKEN)
        dashboard = dict(DASHBOARD, uid="w" * 40)
        client.publish(dashboard, None)
        entry = fake.dashboards["w" * 40]
        entry["dashboard"] = dict(entry["dashboard"], title="Mine")
        entry["versions"].append(("mine", entry["dashboard"]))
        self.assertEqual(len(client.publish(dashboard, None)["uid"]), 40)

    def test_refused(self):
        server = self.serve(lambda r: (200, {"database": "ok"}) if r.path == "/api/health"
                            else (404, {}) if r.method == "GET" else (412, {"message": "a dashboard with that name exists"}))
        with self.assertRaisesRegex(GrafanaError, "a dashboard with that name exists"):
            Grafana(server.url, TOKEN).publish(DASHBOARD, None)

    def test_reading_the_one_there_fails(self):
        server = self.serve(lambda r: (200, {"database": "ok"}) if r.path == "/api/health" else (500, {"message": "boom"}))
        with self.assertRaisesRegex(GrafanaError, "boom"):
            Grafana(server.url, TOKEN).publish(DASHBOARD, None)
        self.assertNotIn("POST /api/dashboards/db", server.calls())

    def test_whose_dashboard(self):
        self.assertEqual(dashboard_host(DASHBOARD), "DECK")
        self.assertEqual(dashboard_host({"templating": {"list": [{"name": "host", "type": "query", "query": "SHOW"}]}}), "")
        self.assertEqual(dashboard_host({}), "")


if __name__ == "__main__":
    unittest.main()
