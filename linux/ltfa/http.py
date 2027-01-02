"""What the InfluxDB and Grafana clients share: addresses, one request, and errors that never hold a secret.

A redirect is never followed here, so a password or token goes only to the address it was given for. https certificates
are checked. Proxies named in the environment are not used: they would see a secret sent over http.
"""
import http.client
import ipaddress
import json
import socket
import ssl
import urllib.error
import urllib.request
from dataclasses import dataclass
from email.message import Message
from urllib.parse import urljoin, urlsplit, urlunsplit

_MOST = 32 * 1024 * 1024       # bytes of an answer that are read


class ClientError(Exception):
    """A request that did not work: a sentence for a person. status is the HTTP status, 0 when there was none."""

    def __init__(self, message: str, status: int = 0):
        super().__init__(message)
        self.status = status


@dataclass
class Response:
    status: int
    headers: Message
    body: bytes

    @property
    def text(self) -> str:
        return self.body.decode("utf-8", "replace")

    def json(self) -> object:
        """The body as JSON, or None when it is not."""
        try:
            return json.loads(self.body)
        except ValueError:
            return None


def base_url(url: str) -> str:
    """An http(s) address without a query, a fragment or a trailing slash. One with a sign-in in it is refused, unrepeated."""
    url = url.strip()
    shown_url = "" if "@" in url else f": {url!r}"       # an @ may mean that it holds a password
    try:
        parts = urlsplit(url)
        host, _ = parts.hostname, parts.port
    except ValueError:
        parts, host = None, None
    if parts is None or parts.scheme not in ("http", "https") or not host or any(c <= " " for c in url):
        raise ClientError(f"Not an http or https address{shown_url}. Give one such as http://server:8086.")
    if "@" in parts.netloc:
        raise ClientError("Do not put a user name or password in the address; give them on their own.")
    return urlunsplit((parts.scheme, parts.netloc, parts.path.rstrip("/"), "", ""))


def address(url: str) -> str:
    """One spelling of an address, to compare two and to show one: scheme://host:port/path. '' when it is not one."""
    try:
        parts = urlsplit(url.strip())
        host, port = parts.hostname, parts.port
    except ValueError:
        return ""
    if parts.scheme not in ("http", "https") or not host:
        return ""
    if ":" in host:
        host = f"[{host}]"
    return f"{parts.scheme}://{host}:{port or (443 if parts.scheme == 'https' else 80)}{parts.path.rstrip('/')}"


def unencrypted(url: str) -> bool:
    """Whether what is sent there crosses a network unencrypted: http to another than this PC. False for what is no address."""
    try:
        parts = urlsplit(url)
    except ValueError:
        return False
    host = parts.hostname or ""
    if parts.scheme != "http" or host == "localhost":
        return False
    try:
        return not ipaddress.ip_address(host).is_loopback
    except ValueError:
        return True


def tls_context() -> ssl.SSLContext:
    return ssl.create_default_context()       # checks the certificate and the name it is for


class _Stay(urllib.request.HTTPRedirectHandler):
    def http_error_302(self, req, fp, code, msg, headers):
        return None                           # urllib then raises it as an HTTPError, read below

    http_error_301 = http_error_303 = http_error_307 = http_error_308 = http_error_302


def send(method: str, url: str, what: str, *, headers: dict[str, str] | None = None, body: bytes | None = None,
         timeout: float = 30.0) -> Response:
    """One request; any status comes back, also a redirect. what names the server in errors."""
    headers = headers or {}
    for value in headers.values():
        # http.client's own error for such a value repeats it.
        if not all(" " <= c <= "~" for c in value):
            raise ClientError(f"The sign-in for {what} holds a character that cannot be sent (a line break or a letter "
                              "outside plain ASCII). Copy the token again.")
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _Stay,
                                         urllib.request.HTTPSHandler(context=tls_context()))
    where = address(url)
    try:
        request = urllib.request.Request(url, data=body, headers=headers, method=method)
        try:
            answer = opener.open(request, timeout=timeout)
        except urllib.error.HTTPError as error:
            answer = error
        with answer:
            return Response(answer.code, answer.headers, answer.read(_MOST))
    except (OSError, http.client.HTTPException, ValueError) as error:
        reason = getattr(error, "reason", error)
        if isinstance(reason, ssl.SSLCertVerificationError):
            text = (f"The certificate of {what} at {where} is not accepted: {reason.verify_message}. Fix the certificate, or "
                    "give the name it is for.")
        elif isinstance(reason, (TimeoutError, socket.timeout)):
            text = f"{what} at {where} did not answer within {timeout:g} seconds. Check that it is running and reachable."
        else:
            detail = getattr(reason, "strerror", None) or type(reason).__name__
            text = f"Cannot reach {what} at {where} ({detail}). Check the address and that it is running."
        raise ClientError(text) from None


def redirect_error(url: str, response: Response, what: str) -> ClientError:
    """The error for an answer that sends the request somewhere else. Names where, without a query or sign-in."""
    target = ""
    location = response.headers.get("Location", "")
    if location:
        try:
            target = address(urljoin(url, location))
        except ValueError:
            pass
    return ClientError(f"{what}'s address {address(url)} leads to another one{f': {target}' if target else ''}. That is not "
                       f"followed, and nothing was sent there. Give the address {what} itself answers at.", response.status)


def server_message(response: Response, secrets: tuple[str, ...] = ()) -> str:
    """What the server said went wrong, shortened. Left out entirely when it repeats a secret."""
    data = response.json()
    text = ""
    if isinstance(data, dict):
        text = str(data.get("message") or data.get("error") or "")
    if not text:
        text = response.text
    if any(secret and secret in text for secret in secrets):       # before shortening, which could cut a secret in two
        return ""
    return " ".join(text.split())[:200]
