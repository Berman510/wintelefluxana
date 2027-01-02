"""Tests of ltfa/updates.py against a GitHub of our own: what is made of its answers, and what is remembered."""
import json
import os
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from unittest import mock

from ltfa import paths, updates


class GitHub(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.asked.append((self.path, dict(self.headers)))
        status, body = self.server.answer
        self.send_response(status)
        if status in (301, 302):
            self.send_header("Location", "/elsewhere")
        self.end_headers()
        self.wfile.write(body if isinstance(body, bytes) else json.dumps(body).encode())

    def log_message(self, *_):
        pass


def release(tag: object, *assets: object, **more: object) -> dict:
    return {"tag_name": tag, "assets": [{"name": a} for a in assets or (updates.PACKAGE, "wintelefluxana.msi")], **more}


class Updates(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        env = mock.patch.dict(os.environ, {"HOME": temporary.name, "XDG_STATE_HOME": ""})
        env.start()
        self.addCleanup(env.stop)
        self.github = HTTPServer(("127.0.0.1", 0), GitHub)
        self.github.asked, self.github.answer = [], (200, release("v2.3.0"))
        threading.Thread(target=self.github.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        self.addCleanup(self.github.server_close)
        self.addCleanup(self.github.shutdown)
        address = mock.patch.object(updates, "LATEST", f"http://127.0.0.1:{self.github.server_port}/latest")
        address.start()
        self.addCleanup(address.stop)

    def check(self, installed="2.2.0", status=200, answer=None):
        self.github.answer = (status, release("v2.3.0") if answer is None else answer)
        return updates.check(installed)

    def test_a_newer_release(self):
        self.assertEqual(self.check(), updates.Answer("available", "2.2.0", "2.3.0"))
        self.assertEqual(updates.newer("2.2.0"), "2.3.0")
        self.assertEqual(updates.newer("2.3.0"), "", "after the update")
        self.assertEqual(updates.newer("nonsense"), "")

    def test_the_same_and_an_older_release(self):
        for installed in ("2.3.0", "2.10.0"):
            self.assertEqual(self.check(installed).state, "current")
            self.assertEqual(updates.newer(installed), "")

    def test_a_release_without_a_package_for_linux_is_no_update(self):
        got = self.check(answer=release("v2.3.0", "wintelefluxana.msi"))
        self.assertEqual((got.state, got.latest, got.for_linux), ("current", "2.3.0", False))
        self.assertEqual(updates.newer("2.2.0"), "")
        for assets in (None, "x", ["x"], [{"name": 3}]):
            self.assertEqual(self.check(answer={"tag_name": "v2.3.0", "assets": assets}).state, "current")

    def test_versions_that_cannot_be_compared(self):
        self.assertEqual(self.check("main").state, "unknown")

    def test_answers_that_are_none(self):
        for answer in (b"<html>", b"", [], "x", {}, release("v2.3"), release("2.3.0-beta1"), release("../../2.3.0"), release("v2.3.0\n"), release(None),
                       release("v٢.٣.٠")):
            got = self.check(answer=answer)
            self.assertEqual((got.state, got.problem), ("failed", "GitHub gave an unexpected answer."), answer)
        self.assertEqual(updates.newer("2.2.0"), "")
        self.assertTrue(updates.due(), "an answer that is none does not count")

    def test_refused_and_sent_elsewhere(self):
        self.assertIn("try again later", self.check(status=403).problem)
        self.assertEqual(self.check(status=500).problem, "GitHub could not say (500).")
        self.assertEqual(self.check(status=302).state, "failed")
        self.assertEqual(len(self.github.asked), 3, "a redirect is not followed")

    def test_no_connection(self):
        with mock.patch.object(updates, "LATEST", "http://127.0.0.1:9/latest"):
            got = updates.check("2.2.0")
        self.assertEqual(got.state, "failed")
        self.assertIn("Cannot reach GitHub", got.problem)

    def test_what_github_gets_to_know(self):
        self.check("2.2.0")
        path, headers = self.github.asked[0]
        self.assertEqual(path, "/latest")
        self.assertEqual(headers["User-Agent"], "wintelefluxana")
        self.assertLessEqual(set(headers), {"Accept", "User-Agent", "Host", "Connection", "Accept-Encoding"})
        self.assertNotIn("2.2.0", str(self.github.asked))

    def test_only_github_is_asked(self):
        mock.patch.stopall()
        self.assertTrue(updates.release_page("2.3.0").startswith("https://github.com/"))
        with open(updates.__file__, encoding="utf-8") as source:
            self.assertIn('LATEST = f"https://api.github.com/', source.read())

    def test_once_a_day(self):
        self.assertTrue(updates.due(), "never asked")
        self.check()
        self.assertFalse(updates.due())
        now = time.time()
        for later, due in ((updates.DAY - 60, False), (updates.DAY + 60, True), (-3600, True)):
            with mock.patch.object(updates.time, "time", lambda later=later: now + later):
                self.assertEqual(updates.due(), due, later)

    def test_a_damaged_memory_counts_as_none(self):
        self.check()
        file = updates._file()
        for text in ("", "[]", "{}", '{"checked": "x", "latest": "9.9.9"}', '{"checked": null, "latest": null}', "\0"):
            file.write_text(text, encoding="utf-8")
            self.assertTrue(updates.due(), text)
            self.assertEqual(updates.newer("2.2.0"), "", text)

    def test_a_folder_that_cannot_be_written_stops_nothing(self):
        Path(paths.state_dir()).parent.mkdir(parents=True, exist_ok=True)
        Path(paths.state_dir()).write_text("a file is in the way", encoding="utf-8")
        self.assertEqual(self.check().state, "available")
        updates.forget()

    def test_forget_leaves_nothing(self):
        self.check()
        updates.forget()
        self.assertFalse(paths.state_dir().exists())
        updates.forget()

    def test_the_page_is_made_from_numbers_only(self):
        self.assertEqual(updates.release_page("v2.3.0"), "https://github.com/Berman510/wintelefluxana/releases/tag/v2.3.0")
        for bad in ("", "2.3", "2.3.0/../../evil", "2.3.0?x", "https://example.org"):
            with self.assertRaises(ValueError):
                updates.release_page(bad)


if __name__ == "__main__":
    unittest.main()
