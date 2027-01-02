"""Grafana's HTTP API, as src/scripts/Grafana.psm1 uses it: the datasource, the folders and the dashboards.

Sign in with a service-account token, or with a user name and password (only over https or to this PC).
"""
import base64
import copy
import hashlib
import json
import re
from urllib.parse import quote, urljoin, urlsplit, urlunsplit

from . import http as web
from .http import unencrypted

__all__ = ["Grafana", "GrafanaError", "dashboard_host", "pc_folder_uid", "MAIN_FOLDER", "MAIN_FOLDER_TITLE", "DATASOURCE"]

DATASOURCE = "PC Metrics"
MAIN_FOLDER, MAIN_FOLDER_TITLE = "wintelefluxana", "WTFA"
_PC_FOLDER = "wintelefluxana-folder-"
# The message every wintelefluxana save carries: an edit is a later version without it.
_SAVED_BY_US = re.compile(r"^(Imported by )?wintelefluxana\b", re.IGNORECASE)


class GrafanaError(web.ClientError):
    pass


def pc_folder_uid(host: str) -> str:
    """The uid of a PC's folder, the same as Get-PcFolderUid makes on Windows. Grafana takes 40 characters."""
    name = host.lower()
    short = re.sub(r"[^a-z0-9-]", "-", name)
    room = 40 - len(_PC_FOLDER)
    # A name that was cut or changed could be another PC's too: part of its hash tells them apart.
    if short != name or len(short) > room:
        short = short[:room - 7] + "-" + hashlib.sha256(name.encode()).hexdigest()[:6]
    return _PC_FOLDER + short


def dashboard_host(dashboard: dict) -> str:
    """The PC a dashboard belongs to (the fixed value of its variable "host"); '' for one that shows every PC."""
    for variable in (dashboard.get("templating") or {}).get("list") or []:
        if variable.get("name") == "host" and variable.get("type") == "constant":
            return str(variable.get("query") or "")
    return ""


def _comparable(dashboard: dict) -> dict:
    """Without what changes by merely viewing or saving again: id, version, time range, refresh, selections."""
    d = copy.deepcopy(dashboard)
    for key in ("id", "version", "time", "refresh", "iteration"):
        d.pop(key, None)
    for variable in (d.get("templating") or {}).get("list") or []:
        variable.pop("current", None)
        variable.pop("options", None)
    return d


def _points_there(datasource: dict, url: str | None, database: str) -> bool:
    """Whether an existing datasource reads this database with InfluxQL; url None: its address cannot be seen."""
    json_data = datasource.get("jsonData") or {}
    if datasource.get("type") != "influxdb" or json_data.get("version", "InfluxQL") not in ("", "InfluxQL"):
        return False
    named = json_data.get("dbName") or datasource.get("database")
    if url is None:
        return not named or named == database
    theirs = str(datasource.get("url") or "")
    if "://" not in theirs:
        theirs = "http://" + theirs       # Grafana takes server:8086 as http
    return named == database and web.address(theirs) == web.address(url)


class Grafana:
    def __init__(self, url: str, token: str = "", user: str = "", password: str = "", *, timeout: float = 20.0):
        if (user or password) if token else not (user and password):
            raise GrafanaError("Give a Grafana service-account token, or a user name and password.")
        try:
            parts = urlsplit(web.base_url(url))
        except web.ClientError as error:
            raise GrafanaError(str(error)) from None
        # A pasted dashboard or page link is fine too. In the path only: a host may be called "dashboards" or "login".
        self.url = urlunsplit(parts._replace(path=re.sub(r"/(d|d-solo|dashboards|login)(/.*)?$", "", parts.path).rstrip("/")))
        self._password, self.timeout = password, timeout
        self._token = token
        self._basic = base64.b64encode(f"{user}:{password}".encode()).decode() if password else ""
        self._authorization = f"Bearer {token}" if token else f"Basic {self._basic}"
        self._found_root = ""
        self.datasource_name = ""           # set by ensure_datasource
        self.datasource_checked = False     # False: the account may not see the datasource's address

    # ------------------------------------------------------------------ requests

    def _send(self, method: str, url: str, headers: dict[str, str], body: bytes | None = None) -> web.Response:
        try:
            return web.send(method, url, "Grafana", headers=headers, body=body, timeout=self.timeout)
        except web.ClientError as error:
            raise GrafanaError(str(error)) from None

    @property
    def root(self) -> str:
        """
        The address Grafana's API starts from, found without signing in: a proxy may move it to a sub-path. Redirects are
        followed only on the same host and port, or from http to https there.
        """
        if not self._found_root:
            self._found_root = self._find_root()
        if self._password and unencrypted(self._found_root):
            raise GrafanaError("A Grafana password is sent only over https, or to this PC. Use an https address or a "
                               "service-account token.")
        return self._found_root

    def _find_root(self) -> str:
        root = self.url
        for _ in range(6):
            health = root + "/api/health"
            response = self._send("GET", health, {"Accept": "application/json"})
            if response.status == 200:
                data = response.json()
                if isinstance(data, dict) and "database" in data:
                    return root
                break
            location = response.headers.get("Location")
            if not 300 <= response.status < 400 or not location:
                break
            was, now = urlsplit(health), urlsplit(urljoin(health, location))
            if now.scheme not in ("http", "https") or not now.hostname:
                break
            path = re.sub(r"/(api/health|login)/?$", "/", now.path)
            netloc = now.netloc.rpartition("@")[2]
            moved = f"{now.scheme}://{netloc}{path}".rstrip("/")
            default = {"http": 80, "https": 443}
            ports = was.port or default[was.scheme], now.port or default[now.scheme]
            same = now.hostname == was.hostname and (
                ports[0] == ports[1] if now.scheme == was.scheme else
                now.scheme == "https" and (ports[0] == ports[1] or ports == (80, 443)))
            if not same:
                raise GrafanaError(f"Grafana's address {web.address(self.url)} leads to another one: {web.address(moved)}. "
                                   "No token or password was sent. If that is your Grafana, give it as the address.",
                                   response.status)
            root = moved
        raise GrafanaError(f"No Grafana answered at {web.address(self.url)}. Check the address.")

    def _api(self, method: str, path: str, body=None) -> web.Response:
        """A signed-in call. Any status comes back, but never a redirect."""
        url = self.root + "/" + path
        headers = {"Accept": "application/json", "Authorization": self._authorization}
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode()
        response = self._send(method, url, headers, data)
        if 300 <= response.status < 400:
            raise GrafanaError(str(web.redirect_error(url, response, "Grafana")), response.status)
        return response

    def _error(self, what: str, response: web.Response, secrets: tuple[str, ...] = ()) -> GrafanaError:
        status = response.status
        said = web.server_message(response, (self._token, self._password, self._basic) + secrets)
        hint = ""
        if status == 401:
            hint = " Check the token." if self._token else " Check the user name and password."
        elif status == 403:
            hint = " The account may not do this: use one with the Editor role, or Admin to add a datasource."
        return GrafanaError(f"{what} ({status}).{hint}{f' Grafana says: {said}' if said else ''}", status)

    def _data(self, response: web.Response, what: str) -> dict:
        data = response.json()
        if response.status != 200 or not isinstance(data, dict):
            raise self._error(what, response)
        return data

    # ------------------------------------------------------------------ health

    def health(self) -> dict:
        """
        Checks the sign-in before anything is changed. Keys: version, user, org, org_id, can_write (may create and change
        dashboards), unencrypted (plain http to another PC) and root.
        """
        version = self._version()
        user = self._data(self._api("GET", "api/user"), "Grafana did not accept the sign-in")
        org = self._api("GET", "api/org")
        org_data = org.json() if org.status == 200 else None
        org_data = org_data if isinstance(org_data, dict) else {}
        return {"version": version, "user": str(user.get("login", "")), "org": str(org_data.get("name", "")),
                "org_id": org_data.get("id"), "can_write": self._can_write(), "unencrypted": unencrypted(self.root),
                "root": self.root}

    def _version(self) -> str:
        response = self._api("GET", "api/health")
        data = response.json() if response.status == 200 else None
        return str(data.get("version", "")) if isinstance(data, dict) else ""      # Grafana can hide it

    def _can_write(self) -> bool:
        # Grafana's own permission list (9+); the organization role where that is missing.
        response = self._api("GET", "api/access-control/user/permissions")
        permissions = response.json() if response.status == 200 else None
        if isinstance(permissions, dict) and permissions:
            # An Editor of a Grafana without folders yet has no dashboards:write: it comes with each folder, and
            # whoever makes a folder may write in it.
            return "dashboards:create" in permissions and ("dashboards:write" in permissions or "folders:create" in permissions)
        response = self._api("GET", "api/user/orgs")
        orgs = response.json() if response.status == 200 else None
        return bool(isinstance(orgs, list) and orgs and orgs[0].get("role") in ("Editor", "Admin"))

    # ------------------------------------------------------------------ datasource

    def ensure_datasource(self, influx_url: str, database: str, major: int, *, user: str = "", password: str = "",
                          token: str = "", name: str = DATASOURCE) -> str:
        """
        The uid of an InfluxQL datasource for this database, made if there is none. influx_url is InfluxDB's address as
        Grafana reaches it; 1.x signs in with user and password, 2.x and 3.x with token (both should only read).

        An existing datasource is never changed, its password or token included. One of this name that reads something else
        leaves the name to it: "PC Metrics 2" and so on. datasource_name says which name the uid has.
        """
        if major not in (1, 2, 3):
            raise ValueError("major is 1, 2 or 3")
        if major >= 2 and not token:
            raise GrafanaError(f"InfluxDB {major}.x needs a read token for the datasource.")
        try:
            url = web.base_url(influx_url)
        except web.ClientError as error:
            raise GrafanaError(str(error)) from None
        json_data = {"dbName": database, "httpMode": "GET", "version": "InfluxQL"}
        new: dict = {"type": "influxdb", "access": "proxy", "url": url, "jsonData": json_data}
        if major == 1:
            if user:
                new["user"] = user
                new["secureJsonData"] = {"password": password}
        else:
            json_data["httpHeaderName1"] = "Authorization"
            new["secureJsonData"] = {"httpHeaderValue1": f"Token {token}"}

        for candidate in [name] + [f"{name} {n}" for n in range(2, 21)]:
            response = self._api("GET", "api/datasources/name/" + quote(candidate, safe=""))
            if response.status == 403:
                return self._visible_datasource(name, database)
            if response.status == 404:
                response = self._api("POST", "api/datasources", {"name": candidate, **new})
                if response.status == 409:
                    continue
                if response.status == 403:      # it may look but not add; a name alone would not do here
                    raise self._may_not_add(name, database)
                data = response.json()
                if response.status != 200 or not isinstance(data, dict):
                    raise self._error("Grafana did not add the datasource", response, (password, token))
                self.datasource_name, self.datasource_checked = candidate, True
                return str(data["datasource"]["uid"])
            found = self._data(response, "Grafana did not show the datasource")
            if _points_there(found, url, database):
                self.datasource_name, self.datasource_checked = candidate, True
                return str(found["uid"])
        raise GrafanaError(f"Grafana has too many datasources named '{name}' that point elsewhere. Give another name.")

    def _visible_datasource(self, name: str, database: str) -> str:
        """For an account that may only use datasources: one that is there, by name, database and query language."""
        data = self._data(self._api("GET", "api/frontend/settings"), "Grafana did not list the datasources")
        listed = data.get("datasources") or {}
        for candidate in [name] + [f"{name} {n}" for n in range(2, 21)]:
            found = listed.get(candidate)
            if found and found.get("uid") and _points_there(found, None, database):
                self.datasource_name, self.datasource_checked = candidate, False
                return str(found["uid"])
        raise self._may_not_add(name, database)

    @staticmethod
    def _may_not_add(name: str, database: str) -> GrafanaError:
        return GrafanaError(f"This account may not add datasources, and there is no InfluxQL datasource '{name}' for the database "
                            f"'{database}' that it can use. Add one in Grafana, or sign in with the Admin role.", 403)

    # ------------------------------------------------------------------ folders

    def ensure_folder(self, uid: str, title: str, parent: str = "") -> str:
        """
        The folder with this uid, made if missing; returns the uid. One that is there keeps its place and title. Only the
        WTFA folder is taken to be there when Grafana says so but will not show it.
        """
        response = self._api("GET", f"api/folders/{quote(uid, safe='')}")
        if response.status == 200:
            data = response.json()
            # Until WTFA 2.0.1 the title was the uid; that one changes, one of the user's own stays.
            if uid == MAIN_FOLDER and isinstance(data, dict) and data.get("title") == MAIN_FOLDER and title != MAIN_FOLDER:
                self._api("PUT", f"api/folders/{uid}", {"title": title, "overwrite": True})
            return uid
        made = self._api("POST", "api/folders", {"uid": uid, "title": title, **({"parentUid": parent} if parent else {})})
        if made.status == 200:
            return uid
        # "Already exists" can also mean another folder of this title, so this one has to be readable. An Editor may not
        # be allowed to look at the WTFA folder (403); a PC's folder has the WTFA folder to fall back on.
        there = (200, 403) if uid == MAIN_FOLDER else (200,)
        if (made.status in (409, 412) or "already exists" in made.text) and \
                self._api("GET", f"api/folders/{quote(uid, safe='')}").status in there:
            return uid
        raise self._error(f"Grafana did not create the folder '{title}'", made)

    def ensure_pc_folder(self, host: str) -> str:
        """
        The folder of one PC's dashboards, inside WTFA and named after the PC. Before Grafana 11 (no folders in folders), or
        when it cannot be made, the WTFA folder's uid.
        """
        main = self.ensure_folder(MAIN_FOLDER, MAIN_FOLDER_TITLE)
        uid = pc_folder_uid(host)
        if self._api("GET", f"api/folders/{uid}").status == 200:      # wherever it is now, under whatever name
            return uid
        old = re.match(r"(\d+)\.", self._version())
        if old and int(old[1]) < 11:
            return main
        try:
            return self.ensure_folder(uid, host, main)
        except GrafanaError:
            return main

    # ------------------------------------------------------------------ dashboards

    def publish(self, dashboard: dict, folder: str | None, *, version: str = "", edited: str = "copy") -> dict:
        """
        Saves a dashboard. A new one goes to folder; one that is there stays in its folder, except one of ours at the top
        level. One that was edited in Grafana since wintelefluxana saved it is, by edited: 'copy' (left alone, the new one
        saved next to it as <uid>-new), 'keep' (nothing saved) or 'replace' (yours stays in Grafana's history). Where Grafana
        has no history to tell by, one that differs from the new one counts as edited.

        Returns uid, url (Grafana's path) and action: 'created', 'replaced', 'copied' or 'kept'.
        """
        if edited not in ("copy", "keep", "replace"):
            raise ValueError("edited is 'copy', 'keep' or 'replace'")
        d = copy.deepcopy(dashboard)
        d.pop("id", None)
        d.pop("version", None)
        uid = str(d.get("uid") or "")
        response = None
        if uid:
            response = self._api("GET", f"api/dashboards/uid/{quote(uid, safe='')}")
            if response.status not in (200, 404):
                raise self._error(f"Reading the dashboard '{uid}' failed", response)
        action = "created"
        if response is not None and response.status == 200:
            action = "replaced"
            live = self._data(response, f"Reading the dashboard '{uid}' failed")
            # It stays where it was put, except one of ours that is still at the top level.
            there = (live.get("meta") or {}).get("folderUid") or ""
            if there or "wintelefluxana" not in (d.get("tags") or []) or not folder:
                folder = there
            if edited != "replace" and self._was_edited(uid, live["dashboard"], d):
                if edited == "keep":
                    return {"uid": uid, "url": f"/d/{uid}", "action": "kept"}
                action = "copied"
                d["uid"] = uid[:36] + "-new"
                d["title"] = f"{d.get('title', '')} ({f'wintelefluxana {version}'.strip()})"
        body = {"dashboard": d, "overwrite": True, "message": f"wintelefluxana {version}".strip()}
        if folder:
            body["folderUid"] = folder
        saved = self._api("POST", "api/dashboards/db", body)
        data = saved.json()
        if saved.status != 200 or not isinstance(data, dict):
            raise self._error(f"Grafana refused the dashboard '{d.get('title', '')}'", saved)
        return {"uid": data.get("uid") or d.get("uid"), "url": data.get("url", ""), "action": action}

    def _history(self, path: str) -> object:
        """
        A part of a dashboard's version history; None where Grafana has none (404). Any other failure stops the publishing:
        taken for "no history", it could overwrite what the user changed.
        """
        response = self._api("GET", path)
        if response.status not in (200, 404):
            raise self._error("Reading the dashboard's history failed", response)
        return response.json() if response.status == 200 else None

    def _was_edited(self, uid: str, live: dict, new: dict) -> bool:
        """
        Whether the live dashboard differs from the newest version wintelefluxana saved (its message, or version 1). A save
        of someone else's that changed nothing but the view is not an edit. Without a history it cannot be told who changed
        it: then whether it differs from the new one.
        """
        path = f"api/dashboards/uid/{quote(uid, safe='')}/versions"
        data = self._history(path + "?limit=100")
        versions = data.get("versions") if isinstance(data, dict) else data
        versions = [v for v in versions if isinstance(v, dict) and "version" in v] if isinstance(versions, list) else []
        versions.sort(key=lambda v: v["version"], reverse=True)

        def ours(v: dict) -> bool:
            return v["version"] == 1 or bool(_SAVED_BY_US.match(str(v.get("message") or "")))

        if not versions:
            return _comparable(new) != _comparable(live)
        if ours(versions[0]):
            return False
        mine = next((v for v in versions if ours(v)), None)
        if mine is None:
            return True
        sent = mine.get("data")
        if not (isinstance(sent, dict) and "panels" in sent):
            got = self._history(f"{path}/{mine['version']}")
            sent = got.get("data") if isinstance(got, dict) and got.get("version") == mine["version"] else None
        return sent is None or _comparable(sent) != _comparable(live)
