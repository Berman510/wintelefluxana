"""ltfa/export.py. export-windows.json has what the Windows edition makes of the same answers of InfluxDB. Every name here is made up."""
import csv
import io
import ipaddress
import json
import os
import random
import re
import tempfile
import threading
import time
import tracemalloc
import unicodedata
import unittest
import zipfile
from contextlib import closing
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace
from unittest import mock
from urllib.parse import quote

from ltfa import export, settings
from ltfa import http as web
from ltfa.export import Error
from tests import fake_system

WINDOWS = json.loads((Path(__file__).resolve().parent / "fixtures/export-windows.json").read_text(encoding="utf-8"))
T0 = datetime(2026, 12, 8, 20, tzinfo=UTC).timestamp()
PC = "Jörg's Desk-Top"
PASSWORD = 'made "up" pass/word'
ADDRESS, ADDRESS6, MAC, SERIAL = "192.0.2.45", "2001:db8::a1b2:3c4d", "02:00:5e:10:20:3f", "MADEUP0SN1234X"
FIB = """Main:
  +-- 0.0.0.0/0 3 0 5
     |-- 127.0.0.1
        /32 host LOCAL
     |-- 192.0.2.0
        /24 link UNICAST
     |-- 192.0.2.45
        /32 host LOCAL
     |-- 192.0.2.255
        /32 link BROADCAST
"""


class Source:
    """Stands in for export.Source. answers: what comes for a query, by a part of it."""

    def __init__(self, answers: dict[str, str | Exception], fields: dict[str, dict[str, str]] | None = None, tags: dict[str, list[str]] | None = None, major: int = 1):
        self.answers, self.fields, self.tags, self.major, self.asked = answers, fields or {}, tags or {}, major, []

    def ask(self, query: str) -> list[dict]:
        name = re.search(r'FROM "(\w+)"', query)[1]
        if query.startswith("SHOW FIELD"):
            return [{"fieldKey": k, "fieldType": v} for k, v in self.fields.get(name, {}).items()]
        return [{"tagKey": k} for k in self.tags.get(name, [])]

    def stream(self, query: str):
        self.asked.append(query)
        answer = next(v for k, v in self.answers.items() if k in query)
        if isinstance(answer, Exception):
            raise answer
        return closing(io.BytesIO(answer.encode()) if isinstance(answer, str) else answer)


class SameAsWindows(unittest.TestCase):
    maxDiff = None

    def test_files(self):
        """The same query where the order of its columns allows it, and the same file from the same answer."""
        def rows(query: str, key: str) -> list[str]:
            return [r[0] for s in WINDOWS["keys"][query].get("series", []) for r in s["values"]] if key == "tag" else \
                [tuple(r) for s in WINDOWS["keys"][query].get("series", []) for r in s["values"]]
        names = ("wtf_sensor", "wtf_collector_health", "wtf_annotation", "wtf_benchmark", "wtf_benchmark_span")
        source = Source(WINDOWS["csv"], {n: dict(rows(f'SHOW FIELD KEYS FROM "{n}"', "field")) for n in names},
                        {n: rows(f'SHOW TAG KEYS FROM "{n}"', "tag") for n in names})
        for case in WINDOWS["exports"]:
            start, full = datetime.fromtimestamp(T0, UTC), case["mode"] == "Full"
            plan = export.Plan(start, datetime.fromtimestamp(T0 + 60 * case["minutes"], UTC), case["seconds"])
            clean = None if full else export.Check(export.Identity(names=[("the PC's name", "MADE-UP-PC")]), False).clean
            for name, want in case["files"].items():
                with self.subTest(name, minutes=case["minutes"], mode=case["mode"]), tempfile.TemporaryDirectory() as folder:
                    file = Path(folder) / "x.csv"
                    got, _ = export.measurement(source, name, "MADE-UP-PC", plan, file, clean, export.BYTES, threading.Event())
                    self.assertEqual([got.status, got.resolution, got.rows, got.series, got.firstTime, got.lastTime],
                                     [want[k] for k in ("status", "resolution", "rows", "series", "firstTime", "lastTime")])
                    # One difference: a benchmark's id without the part that is made of its name.
                    self.assertEqual(file.read_text(encoding="utf-8"), want["csv"] if full else re.sub(r"(,\d{8}-\d{6})-[a-z0-9-]+", r"\1", want["csv"]))

    def test_resolution(self):
        for minutes, seconds in ((15, 0), (16, 10), (60, 10), (61, 60), (360, 60), (361, 300), (1440, 300)):
            self.assertEqual(export.Plan.of(T0 - 86400 * 30, T0 - 86400 * 30 + minutes * 60).seconds, seconds)

    def test_cells(self):
        for case in WINDOWS["cells"]:
            self.assertEqual(export._quoted(export.no_formula(case["text"])), case["csv"])


class Window(unittest.TestCase):
    def test_refused(self):
        now = time.time()
        for start, end, why in ((now, now, "after its start"), (now - 60, now + 3600, "future"), (now - 86400 - 60, now, "24.0 hours")):
            with self.assertRaisesRegex(Error, why):
                export.Plan.of(start, end)

    def test_times_that_people_type(self):
        now = datetime(2026, 12, 10, 9, 15)             # the cases of tests/Tray.Tests.ps1
        for text, want in (("now", "2026-12-10 09:15:00"), ("30 minutes ago", "2026-12-10 08:45:00"), ("10 min ago", "2026-12-10 09:05:00"),
                           ("90s ago", "2026-12-10 09:13:30"), ("2 hours ago", "2026-12-10 07:15:00"), ("an hour ago", "2026-12-10 08:15:00"),
                           ("half an hour ago", "2026-12-10 08:45:00"), ("3 days ago", "2026-12-07 09:15:00"), ("a week ago", "2026-12-03 09:15:00"),
                           ("today", "2026-12-10 00:00:00"), ("yesterday", "2026-12-09 00:00:00"), ("monday", "2026-12-07 00:00:00"),
                           ("thursday", "2026-12-10 00:00:00"), ("last thursday", "2026-12-03 00:00:00"), ("last monday at 10pm", "2026-12-07 22:00:00"),
                           ("Last Monday 22:30", "2026-12-07 22:30:00"), ("yesterday at 10pm", "2026-12-09 22:00:00"),
                           ("10pm yesterday", "2026-12-09 22:00:00"), ("Yesterday 11:45 PM", "2026-12-09 23:45:00"), ("tuesday 14:30", "2026-12-08 14:30:00"),
                           ("10pm", "2026-12-09 22:00:00"), ("8am", "2026-12-10 08:00:00"), ("9:30", "2026-12-09 09:30:00"),
                           ("at 7:05:30 p.m.", "2026-12-09 19:05:30"), ("12 am", "2026-12-10 00:00:00"), ("noon", "2026-12-09 12:00:00"),
                           ("midnight", "2026-12-10 00:00:00"), ("today at noon", "2026-12-10 12:00:00"), ("2026-12-08 21:14", "2026-12-08 21:14:00"),
                           ("2026-12-08T21:14:05", "2026-12-08 21:14:05"), ("2026-12-08", "2026-12-08 00:00:00")):
            with self.subTest(text):
                self.assertEqual(str(datetime.fromtimestamp(export.parse_time(text, now))), want)
        for text in ("", "blah", "25:00", "13pm", "10", "monday 10:61", "last", "5 parsecs ago", "x" * 61, "2026", "2026-13-01"):
            with self.subTest(text), self.assertRaises(ValueError):
                export.parse_time(text, now)


class Transform(unittest.TestCase):
    def rows(self, text: str, columns: dict[str, str], **more) -> tuple[list[str], dict]:
        out = io.StringIO()
        found = export.transform(io.StringIO(text, newline=""), out, columns, more.pop("clean", None), more.pop("most", 100), **more)
        return out.getvalue().splitlines(), found

    def test_tags_beside_the_columns(self):
        text = 'name,tags,time,mean_value\nwtf_sensor,"a=x\\,y\\=z,name=q",1796760000000,1.5\nname,tags,time,mean_value\n\nwtf_sensor,a=b,1796760001000,2\n'
        lines, found = self.rows(text, {"time": "time", "a": "tag", "name": "tag", "mean_value": "number"})
        self.assertEqual(lines, ["time,a,name,mean_value", '2026-12-08T20:00:00.000Z,"x,y=z",q,1.5', "2026-12-08T20:00:01.000Z,b,,2"])
        self.assertEqual((found["rows"], found["series"], found["last"]), (2, 2, "2026-12-08T20:00:01.000Z"))

    def test_influxdb_3(self):
        lines, _ = self.rows("iox::measurement,time,value\nm,2026-12-08T20:00:00.123456789,1\n", {"time": "time", "value": "number"})
        self.assertEqual(lines[1], "2026-12-08T20:00:00.123Z,1")

    def test_limits(self):
        text = "time,v\n" + "".join(f"{n},{n}\n" for n in range(10))
        lines, found = self.rows(text, {"time": "time", "v": "number"}, most=4)
        self.assertEqual((len(lines), found["rows"], found["full"]), (5, 4, True))
        lines, found = self.rows(text[:-1], {"time": "time", "v": "number"}, cut=lambda: True)
        self.assertEqual(found["rows"], 9)                  # the last one may be half a row

    def test_what_is_no_answer(self):
        for text in ("a,b\n1,2\n", "error\nsomething\n", "time,v\n1\n", "time,v\nx,1\n"):
            with self.subTest(text), self.assertRaises(export._Failed):
                self.rows(text, {"time": "time", "v": "number"})

    def test_network_adapters_are_numbered(self):
        text = "time,sensor\n1,nic[home wifi]\n2,nic[lan0]\n3,nic[home wifi]\n4,cpu\n"
        self.assertEqual([x.split(",")[1] for x in self.rows(text, {"time": "time", "sensor": "adapter"}, clean=str)[0][1:]],
                         ["nic[adapter 1]", "nic[adapter 2]", "nic[adapter 1]", "cpu"])
        self.assertEqual(self.rows(text, {"time": "time", "sensor": "adapter"})[0][1], "1970-01-01T00:00:00.001Z,nic[home wifi]")


def checks(*names: str) -> export.Check:
    return export.Check(export.Identity(names=[("the PC's name", n) for n in names]), False)


class Names(unittest.TestCase):
    """How a name is recognised: Check.clean() takes out what Check.find() finds, and that is every spelling of it."""

    def test_spellings(self):
        for name, texts in {
                "living-room-pc": ("Living Room PC Tool.exe", "living.room.pc.exe", "livingroompc", "LIVING__ROOM+PC", "living%20room%20pc"),
                "anna-desktop": ("Anna Desktop.exe", "Anna.Desktop.exe", "annaDesktop"), "tim-pc": ("TimPC.exe", "Tim PC.exe", "tim_pc"),
                "anna.example": ("Anna Example.exe", "anna_example"), "Anna Example": ("Anna.Example.exe", "Anna  Example.exe", "anna-example"),
                "annasdeck": ("Annas Deck Game.exe", "annas_deck"), "Anna Groß": ("Anna Groß.exe", "ANNA GROSS", "anna_gro", "Anna Gro\\u00df", "Anna Gro%C3%9F"),
                "Anna Gross": ("anna groß",), "Søren": ("soren", "Soeren", "SØREN", "s_ren", "S%C3%B8ren", "S\\u00F8ren"), "Jörg": ("joerg", "JORG", "j_rg", "Jo\u0308rg"),
                "José Pérez": ("jose perez", "jos_p_rez", "JosePerez"), "Łukasz": ("lukasz", "ŁUKASZ"), "李小龙王": ("李小龙王.exe",), "tim": ("tim", "Tim.exe", "my tim_x"),
                "declan": ("100%declan", "100%DEclan%20x"), "facet": ("C:\\users\\uFACEt", "x\\uface\\uFACEt"), "İpek1": ("ipek1", "İPEK1")}.items():
            check = checks(name)
            for text in texts:
                with self.subTest(name, text=text):
                    self.assertIsNotNone(check.find(text))
                    got = check.clean(text)
                    self.assertIn(export.REMOVED, got)
                    self.assertIsNone(check.find(got))
                    self.assertFalse(export._patterns(name) & {""})
        for name, texts in {
                "joerg": ("JÖRG.exe", "Jörgs Spiel", "J\\u00f6rg", "JO\u0308RG", "j_rg", "Jorg", "JÃ¶rgs Game.exe", "J%F6rgs Game.exe", "JÃ–RG"), "jorg": ("Joerg.exe", "j_rg"), "joergs-pc": (
                    "Jörgs PC Tool.exe", "J%C3%B6rgs PC", "other[presentmon_j_rgs_pc_tool_exe]", "JorgsPC", "J%F6rgs PC", "J%f6rgsPC", "JÃ¶rgs PC.exe"),
                "mueller": ("Müller Save.exe", "m_ller_save", "MÜLLERS", "Muller"), "k.weiss": ("K. Weiß.exe", "k_wei_tool", "kweiß"),
                "haakon": ("Håkon.exe", "h_kon", "Hakon"), "soeren": ("Søren.exe", "Sören.exe", "s_ren"), "juergen": ("Jürgen Launcher.exe", "j_rgen_launcher"),
                "djokovic": ("Đoković", "okovic_game"), "aegir": ("Ægir.exe",), "bjorn": ("bj_rn_exe",), "andre": ("andr_exe", "ANDRÉ"), "jose-perez": ("jos_p_rez",),
                "oezil": ("zil_exe", "ÖZIL"), "j-rgs-pc": ("Jörgs PC.exe", "jörgspc"), "jrgs-pc": ("Jörgs PC.exe",),
                # A short name ends at an s, or where a capital letter begins the next word.
                "tim": ("Tims Game.exe", "TIMS", "tim's", "TimLauncher.exe", "TimsLauncher.exe", "MyTim.exe", "TIMLauncher", "myTIM", "getTim%C3%84nderung", "Tim\\u00c4rger"),
                "jo": ("Jos Game.exe", "JoLauncher"), "zoë": ("Zoës Game.exe", "Zoes Game.exe", "ZoeLauncher", "ZoëLauncher", "Zo%C3%ABLauncher"),
                # Escaped as Latin-1, or UTF-8 that was read as Latin-1 or as Windows-1252.
                "goekce": ("GÃ¶kÃ§e", "G%F6k%E7e"), "sperling": ("%8Aperling",), "uenal": ("Ãœnal Tool",),
                # Writing without spaces between words: the name ends where nothing shows it.
                "太郎": ("太郎のゲーム.exe", "新太郎"), "李明": ("李明的游戏.exe",), "王小明": ("王小明的存档.exe",), "민수": ("민수의 게임.exe",), "さくら": ("さくらのPC",)}.items():
            check = checks(name)
            for text in texts:
                with self.subTest(name, text=text):
                    self.assertIsNotNone(check.find(text))
                    self.assertIsNone(check.find(check.clean(text)))
        self.assertEqual(checks("joergs-pc").clean("Jörgs PC Tool.exe"), "<removed> Tool.exe")
        self.assertEqual(checks("living-room-pc", "room-pc").clean("My Living Room PC Tool.exe"), "My <removed> Tool.exe")
        self.assertEqual(checks("Jörg").clean("a Jo\u0308rg, J%C3%B6rg"), "a <removed>, <removed>")
        self.assertEqual([checks("tim").clean(t) for t in ("TimLauncher.exe", "Tims Game.exe")], ["<removed>Launcher.exe", "<removed> Game.exe"])

    def test_what_is_another_word_stays(self):
        for name, texts in {"tim": ("time", "Optimum", "tim2", "Time.exe", "TIMER", "TimesNow", "RealTime", "OPTIMUM", "timss", "AnTimal"),
                            "ed": ("Edge", "Used", "editor"), "a": ("Half-Life", "cat", "ATool", "as"), "": ("x",), "-": ("a-b",), "ö": ("_", "Cor"), "7": ("7", "gpu[7]"), "127": ("127",),
                            "1401": ("11401", "1.40.1", "x1401"), "ab-c": ("abcd", "xab c"), "anna": ("an na", "Hanan", "Plan Ahead"),
                            # What is only a guess counts on its own, and with most of the name there.
                            "brauer": ("Library.exe",), "queen": ("frequency",), "claas": ("Class",), "samuel": ("Sam Launcher",), "manuel": ("Human Life",),
                            "watts": ("watt", "GPU Power"), "daniel": ("d_l", "Dan"), "ross": ("Microsoft", "ro_x"), "mon": ("Pokémon", "PokémonGo"), "caroline": ("C.O.N",), "maxi": ("max_temp",),
                            "김": ("김치",), "李": ("李小龙",)}.items():
            for text in texts:
                with self.subTest(name, text=text):
                    self.assertEqual(checks(name).clean(text), text)

    def test_any_name_in_any_spelling(self):
        """Made up at random, the same ones each time. Nothing of 4 letters and more stays, and nothing that is left is found again."""
        dice = random.Random(7)
        own = sorted(w for w in export._own_words() if w.isalpha())
        pieces = [export.REMOVED[a:b] for a in range(9) for b in range(a + 1, 10)]

        def part() -> str:
            kind = dice.randrange(6)
            if kind == 0:
                return dice.choice(own)
            if kind == 1:
                return dice.choice(pieces).strip("<>") or "x"
            letters = ("abcdefghijklmnopqrstuvwxyz", "aeinorst" + "äöüßéèçñøåłæœþđı", "ABCdef0123456789", "абвгдежз" + "αβγδς")[kind - 2]
            return "".join(dice.choice(letters) for _ in range(dice.randint(1, dice.choice((3, 8, 30)))))

        def case(text: str) -> str:
            return dice.choice((str, str.upper, str.lower, str.title, str.swapcase, str.casefold))(text)
        escapes = (str, quote, lambda x: quote(x, safe=""), lambda x: quote(unicodedata.normalize("NFD", x)).lower(), lambda x: json.dumps(x)[1:-1],
                   lambda x: json.dumps(x)[1:-1].replace("\\u00", "\\u00").upper().replace("\\U", "\\u"), lambda x: unicodedata.normalize("NFD", x),
                   lambda x: "".join(f"%{b:02X}" for b in x.encode()), lambda x: "".join(f"\\u{ord(c):04x}" for c in x))
        for number in range(2000):
            parts = [part() for _ in range(dice.choice((1, 1, 2, 2, 3, 5)))]
            name = dice.choice("- _.'").join(parts)
            if sum(map(len, parts)) < 4 or "".join(parts).isdecimal():
                continue
            check = checks(name)
            for _ in range(6):
                between = ["", *(dice.choice(("", " ", "-", "_", ".", "  ", "+", " - ", "'", '"', "/", "__")) for _ in parts[1:])]
                plain = "".join(x for pair in zip(between, map(case, parts)) for x in pair)
                written = dice.choice(escapes)(plain)
                with self.subTest(number=number, name=name, written=written):
                    self.assertEqual(check.clean(f"({written})"), "(<removed>)")
                    inside = check.clean(f"x{written}x.exe")
                    self.assertNotIn(written.lower(), inside.lower().replace(export.REMOVED, "\0"))
                    self.assertIsNone(check.find(inside))

    def test_both_directions_of_every_way_to_write_a_letter(self):
        """A letter that is not ASCII is also written without its accent, as two letters, or left out as in the ids of sensors. Names and texts
        made up at random: whichever way each of the two is written, the name is found, also when neither shows the letter."""
        two = {"ä": "ae", "ö": "oe", "ü": "ue", "ø": "oe", "å": "aa", "đ": "dj", "ß": "ss", "æ": "ae", "œ": "oe", "þ": "th"}
        one = {"ä": "a", "ö": "o", "ü": "u", "ø": "o", "å": "a", "đ": "d", "ß": "ss", "æ": "ae", "œ": "oe", "þ": "th", "é": "e", "ç": "c", "ñ": "n", "ł": "l", "ı": "i",
               "š": "s", "ó": "o"}
        ways = {"itself": str, "dropped": lambda text: "".join(one.get(c, c) for c in text),
                "two": lambda text: "".join(two.get(c) or one.get(c, c) for c in text), "left out": lambda text: re.sub(r"[^a-z]+", " ", text).strip()}
        dice, met = random.Random(11), {}
        for number in range(4000):
            words = ["".join(dice.choice("abcdefghiklmnoprstuwz" if dice.random() < 0.8 else "".join(one)) for _ in range(dice.randint(3, 9)))
                     for _ in range(dice.choice((1, 1, 2)))]
            original = " ".join(words)
            left = ways["left out"](original)
            if original.isascii() or len(original) < 4:
                continue
            # In capitals these two no longer show what they are, or need a capital of their own.
            capitals = (lambda text: text) if "ı" in original else lambda text: text.replace("ß", "ẞ").upper()
            for named, name_of in ways.items():
                name = name_of(original).replace(" ", "-")
                check = None
                for written, text_of in ways.items():
                    shown = "itself" in (named, written)        # one of the two has the letter as it is
                    if named == "left out" and (written != "itself" or len(left.replace(" ", "")) < 4 or not (original[0] + original[-1]).isascii()):
                        continue                                # such a name does not say what it has lost, nor that it has lost its ends
                    if written == "left out":
                        if len(left.replace(" ", "")) < 3:
                            continue
                        # Where neither shows it: with at least half of the name, no more than two letters in one place, and at its end
                        # only what is written with two letters or is an e. So 'max' is no 'maxi'. Nor where other letters look like two for one.
                        at_the_edges = (original[0].isascii() or len(name_of(original[0])) == 2) and (
                            original[-1].isascii() or len(name_of(original[-1])) == 2 or original[-1] == "é")
                        doubts = any(len(re.findall("(?=a[ae]|oe|ue|dj|ss|th)|(?<=[aou]e)(?=e)|(?<=dj)(?=j)", way(original)))
                                     != sum(len(way(c)) == 2 for c in original)
                                     for way in (ways["dropped"], ways["two"]))
                        if not shown and (not at_the_edges or doubts or re.search("[^a-z]{2}", original) or 2 * len(left.replace(" ", "")) < len(name_of(original))):
                            continue
                    check = check or checks(name)
                    text = text_of(original)
                    text = dice.choice((capitals, str))(text.replace(" ", dice.choice((" ", "_", ".", "-"))))
                    with self.subTest(number=number, name=name, text=text):
                        self.assertEqual(check.clean(f"my_({text})_tool.exe"), "my_(<removed>)_tool.exe")
                        # Inside of a longer word it has to be seen, or to be long.
                        if shown and "left out" not in (named, written) and len(text) > 3:
                            self.assertIsNotNone(check.find(f"x{text}x"))
                    met[named, written] = met.get((named, written), 0) + 1
        self.assertEqual(len(met), 13)
        self.assertGreater(min(met.values()), 300, met)

    def test_a_long_text(self):
        """A cell can have megabytes. Twice as much takes about twice as long: with four times as long this would take minutes."""
        check, begun = checks("joergs-pc", "mueller", "anna-maria", "tim"), time.process_time()
        for text in ("a_b c mue_lle ", "a ", "plain words here ", "é ae ", "TimeLine aB", "Ã© éè%e9"):
            self.assertIsNone(check.find(text * (400_000 // len(text))))
        self.assertLess(time.process_time() - begun, 30)

    def test_what_is_joined_by_taking_something_out(self):
        for name, text in (("anna smith", "anna bob@example.org smith"), ("tim", "timbob@example.org tim"), ("bob", "bob192.0.2.45"), ("remo", "x@example.org"),
                           ("move", "Move.exe"), ("removed", "removed removed"), ("red", "xRed red")):
            check = export.Check(export.Identity([("a name", name)], addresses={ipaddress.ip_address(ADDRESS)}), False)
            with self.subTest(name):
                got = check.clean(text)
                self.assertIn(export.REMOVED, got)
                self.assertIsNone(check.find(got))
                self.assertIsNone(check.find(export.REMOVED))
        check = export.Check(export.Identity([("a name", "remo")], secrets=[("a password", "move"), ("a password", "made up")]), False)
        self.assertEqual(check.clean("made up x, REMO"), "<removed> x, <removed>")
        self.assertIsNone(check.find(export.REMOVED))


class Install(unittest.TestCase):
    """A made-up PC, install and database."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base, self.root = Path(folder.name), Path(folder.name) / "root"
        write = fake_system.write
        write(self.root / "proc/net/fib_trie", FIB)
        write(self.root / "proc/net/if_inet6", f"{ipaddress.ip_address(ADDRESS6).packed.hex()} 02 40 00 80 lan0\n" + "0" * 31 + "1 01 80 10 80 lo\n")
        write(self.root / "sys/class/net/lan0/address", MAC)
        write(self.root / "sys/class/net/lo/address", "00:00:00:00:00:00")
        write(self.root / "sys/class/nvme/nvme0/serial", SERIAL + "   ")
        write(self.root / "sys/class/dmi/id/product_serial", "To Be Filled By O.E.M.")
        write(self.root / "etc/machine-id", "0123456789abcdef0123456789abcdef")
        write(self.root / "run/udev/data/b8-0", "N:sda\nE:ID_SERIAL_SHORT=XY-77 99Q\nE:ID_MODEL=Example\n")
        for patch in (mock.patch.dict(os.environ, {"HOME": "/home/jörg.m", "XDG_DATA_HOME": str(self.base / "data"),
                                                   "XDG_CONFIG_HOME": str(self.base / "config"), "LTFA_TEST_ROOT": str(self.root)}),
                      mock.patch("socket.gethostname", lambda: "workbench.example.net"), mock.patch("getpass.getuser", lambda: "jörg.m"),
                      mock.patch("ltfa.export.pwd", None), mock.patch("ltfa.export.connect", lambda *_: self.source)):
            patch.start()
            self.addCleanup(patch.stop)
        settings.save_settings(settings.Settings(influx_url="http://database-7.example.net:8086", grafana_url="http://192.0.2.99:3000"))
        settings.save_secrets(settings.Secrets(influx_write=settings.Login("writer7", PASSWORD), grafana=settings.Login(token="made-up-token-77")))
        settings.save_pc(settings.Pc("0f0f0f0f-1111-4222-8333-444444444444", PC, mark="ab" * 32, key="cd" * 32))
        self.source = Source({}, {"wtf_sensor": {"value": "float"}}, {"wtf_sensor": ["host", "sensor", "process"]})

    def give(self, *texts: str) -> None:
        quoted = ('"' + t.replace('"', '""') + '"' for t in texts)
        self.source.answers = {"wtf_sensor": "time,value,host,sensor,process\n" + "".join(f"{i},1.5,,cpu,{t}\n" for i, t in enumerate(quoted))}

    def make(self, full: bool = False, **more) -> dict[str, str]:
        end = time.time()
        made = export.run(end - 600, end, full, **more)
        with zipfile.ZipFile(made.path) as archive:
            return {name: archive.read(name).decode() for name in archive.namelist()}

    def processes(self, files: dict[str, str]) -> list[str]:
        return [row["process"] for row in csv.DictReader(io.StringIO(files["metrics/wtf_sensor.csv"], newline=""))]

    def nothing_left(self) -> None:
        self.assertEqual([p.name for p in export.folder().iterdir() if p.name != ".lock"], [])


class Shareable(Install):
    def test_what_is_in_it(self):
        self.give("Game.exe")
        said = []
        files = self.make(report=said.append)
        self.assertEqual(list(files), ["metrics/wtf_sensor.csv", "README.txt", "manifest.json"])
        self.assertEqual(files["metrics/wtf_sensor.csv"], "time,sensor,process,value\n1970-01-01T00:00:00.000Z,cpu,Game.exe,1.5\n")
        self.assertNotIn('"host"', self.source.asked[0].split("FROM")[0])
        self.assertIn("System events were not recorded", files["README.txt"])
        self.assertIn("SHAREABLE", files["README.txt"])
        manifest = json.loads(files["manifest.json"])
        self.assertEqual((manifest["privacy"], manifest["systemEvents"], manifest["reportFailed"]), ("shareable", "not recorded", None))
        self.assertEqual([m["status"] for m in manifest["measurements"]], ["ok"] + ["absent"] * (len(export.SCHEMA) - 1))
        self.assertEqual(said[1:3] + said[-1:], ["reading wtf_sensor", "reading wtf_collector_health", "checking the file for what identifies this PC"])
        name = next(export.folder().glob("*.zip")).name
        self.assertRegex(name, r"^ltfa-diagnostics-shareable-\d{8}-\d{4}-custom\.zip$")

    def test_what_belongs_to_this_pc_is_taken_out(self):
        cases = [PC, "jörg's desk-top", "JÖRG'S DESK-TOP", "save of Jörg's Desk-Top.exe", "j_rg_s_desk_top", "j-rg-s-desk-top", "jorg_s_desk_top",
                 "jörg_s_desk_top", "Jo\u0308rg's Desk-Top", "J%C3%B6rg%27s%20Desk-Top", "J\\u00f6rg's Desk-Top", "jorgsdesktop.exe",
                 "workbench.example.net", "Workbench", "myworkbenchtool", "jörg.m", "jorg_m", "/home/jörg.m/Games", "home_jorg_m", "/home/somebody/x",
                 ADDRESS, "192.000.002.045", "192-0-2-45", "192_0_2_45", "0xc000022d", "3221226029", "45.2.0.192.in-addr.arpa", "::ffff:192.0.2.45",
                 ADDRESS6, ADDRESS6.upper(), "2001:0db8:0:0:0:0:a1b2:3c4d", "2001:0db8:0000:0000:0000:0000:a1b2:3c4d", "2001_db8__a1b2_3c4d",
                 "20010db80000000000000000a1b23c4d", "fe80" + "::1%lan0", "2001:db8::99", *(".".join(map(str, n)) for n in ((192, 168, 7, 8), (10, 1, 2, 3), (172, 20, 1, 2))),
                 MAC, MAC.upper(), MAC.replace(":", "-"), MAC.replace(":", ""), MAC.replace(":", "_"), "0200.5e10.203f", "enx" + MAC.replace(":", ""), "aa:bb:cc:dd:ee:ff",
                 SERIAL, SERIAL.lower(), f"drive {SERIAL}.exe", "XY-77 99Q", "xy_77_99q", "0123456789abcdef0123456789abcdef",
                 "database-7.example.net", "192.0.2.99", "writer7", "somebody@example.org",
                 PASSWORD, "made%20%22up%22%20pass%2Fword", json.dumps(PASSWORD)[1:-1], "made-up-token-77", "cd" * 32, "0f0f0f0f-1111-4222-8333-444444444444"]
        self.give(*cases)
        found = self.processes(self.make())
        for case, got in zip(cases, found, strict=True):
            with self.subTest(case):
                self.assertIn("<removed>", got)
        self.assertEqual(found[0], "<removed>")
        self.assertEqual(found[3], "save of <removed>.exe")
        text = "\n".join(found).lower()
        for part in ("rg's", "desk", "workbench", "jorg", "jörg", "a1b2", "2_45", "203f", "madeup", "99q", "writer", "database", "pass"):
            self.assertNotIn(part, text)

    def test_what_belongs_to_nobody_stays(self):
        cases = ["Game.exe", "desk.exe", "192.0.2.4", "192.0.2.451", "1.40.1", "10.0.19041.1", "Example SSD 990 2TB", "20:15:30", "std::x", "gpu[0]", "-5", "µs °C", "游戏.exe"]
        self.give(*cases)
        self.assertEqual(self.processes(self.make()), cases)

    def test_short_and_common_names(self):
        """A PC called like a word that LTFA writes, or with a name that is part of many words, can be exported, and its name is not in the data."""
        for name in ("metrics", "pc", "memory", "value", "mark", "bench", "pause", "zip", "txt", "nic", "adapter", "remo", "moved"):
            settings.save_pc(settings.Pc("0f0f0f0f-1111-4222-8333-444444444444", name))
            self.give(name, f"{name} x", "epcot")
            got = self.processes(self.make())
            self.assertEqual(got, ["<removed>", "<removed> x", "epcot"])

    def everything(self) -> None:
        """Rows of every measurement, one that fails and one that a limit cuts short."""
        self.source.fields = {name: {"number": "float", "yes": "boolean", "note": "string", **dict.fromkeys(kind.text, "string")} for name, kind in export.SCHEMA.items()}
        self.source.tags = {name: ["host", *kind.tags] for name, kind in export.SCHEMA.items()}
        self.source.answers = {}
        for name, kind in export.SCHEMA.items():
            texts = {"sensor": "nic[home]", "session": "20261208-200000-mark-one", "process": "Game.exe", "version": "1.40.4"}
            columns = ["time", "number", "yes", *kind.tags, *kind.text]
            row = ["1.5e+06", "true", *(texts.get(c, f"{c} {name}") for c in columns[3:])]
            self.source.answers[f'"{name}"'] = ",".join(columns) + "\n" + "".join(",".join([str(1796760000000 + n), *row]) + "\n" for n in range(3))
        self.source.answers['"cpu"'] = export._Failed("InfluxDB answered HTTP 500")
        del self.source.fields["mem"]

    def test_no_word_of_an_export_makes_it_impossible(self):
        """Whoever is called like a word that LTFA writes, or like a part of one: with benchmarks and without, when parts failed or are missing."""
        self.everything()
        files = self.make()
        words = {w for text in files.values() for w in re.findall(r"\w+|[^\W_]+", text)} | {"custom", "full", "shareable", "txt", "zip"}
        words |= {w[a:a + n] for w in words if len(w) < 30 for n in (3, 4, 6) for a in range(len(w) - n + 1)}
        words |= {"01Z", "000Z", "12-08T", "2026", "2027", f"{datetime.now():%Y}", "20261208", "1796760000000", "1.5e", "true", "300s", "dead", "beef", "cafe"}
        def only_sensors() -> None:
            self.source.fields = {"wtf_sensor": {"value": "float"}}
            self.give("Game.exe")
        real = export.identify
        for rows, hours, some in ((export.ROWS, 1, self.everything), (2, 1, self.everything), (2, 24, self.everything), (2, 1, only_sensors)):
            some()
            # All of them in one: none of them may be found.
            with self.subTest(rows=rows, hours=hours, some=some.__name__), mock.patch("ltfa.export.ROWS", rows), mock.patch(
                    "ltfa.export.identify", lambda *a: export.Identity([*real(*a).names, *(("the user's name", w) for w in words)])):
                end = time.time()
                export.run(end - 3600 * hours, end, False)
        for failure in re.findall(r'_Failed\(f?"([^"{]+)', Path(export.__file__).read_text(encoding="utf-8")):
            self.assertIn(failure.strip(), export.FAILURES)

    def test_one_name_in_every_measurement(self):
        for name in ("mark", "bench", "Mark One", "benchmark", "down", "agent", "remo", "true", "Anna Groß", "2026", "nic"):
            with self.subTest(name):
                self.everything()
                settings.save_pc(settings.Pc("0f0f0f0f-1111-4222-8333-444444444444", name))
                files = self.make()
                self.assertEqual(len([f for f in files if f.startswith("metrics/")]), len(export.SCHEMA) - 2)
                if name == "mark":                       # as LTFA's own word it stays, in what was recorded it does not
                    rows = list(csv.DictReader(io.StringIO(files["metrics/wtf_benchmark.csv"], newline="")))
                    self.assertEqual((rows[0]["session"], rows[0]["status"]), ("20261208-200000", "status wtf_bench<removed>"))

    def test_the_sensor_of_a_game_with_the_name_in_it(self):
        """The collector makes its id from the name of the program, and what it leaves out can be any letter: the program beside it says what was there."""
        programs = {"Jörgs Desk-Top": "j_rgs_desk_top", "Jos\u00e9.exe": "jos_exe", "太郎のゲーム.exe": "exe", "Game.exe": "game_exe"}
        for name in ("joergs-desktop", "jose", "太郎"):
            settings.save_pc(settings.Pc("0f0f0f0f-1111-4222-8333-444444444444", name))
            for major, columns in ((1, "name,tags,time,value"), (3, "time,value,sensor,process")):
                with self.subTest(name, major=major):
                    rows = [f'wtf_sensor,"process={p},sensor=other[presentmon_{s}]",{n},1.5' if major == 1 else f"{n},1.5,other[presentmon_{s}],{p}"
                            for n, (p, s) in enumerate(programs.items())]
                    self.source.answers = {"wtf_sensor": "\n".join([columns, *rows]) + "\n"}
                    got = list(csv.DictReader(io.StringIO(self.make()["metrics/wtf_sensor.csv"], newline="")))
                    for row, sensor in zip(got, programs.values(), strict=True):
                        self.assertEqual(row["sensor"], f"other[presentmon_{'<removed>' if '<removed>' in row['process'] else sensor}]")
                    self.assertEqual(sum("<removed>" in row["process"] for row in got), 1)

    def test_a_short_password_of_digits(self):
        """It is a part of many numbers, and of the limits and times that LTFA writes itself. So it counts where it stands on its own."""
        for password in ("0000", "1000", "100000", "1000000", f"{datetime.now():%Y}", f"{datetime.now():%Y%m%d}", "2026", "10", "1", "1e5a", "dead"):
            settings.save_secrets(settings.Secrets(influx_write=settings.Login("writer7", password)))
            for full in (False, True):
                with self.subTest(password, full=full):
                    self.everything()
                    files = self.make(full)
                    self.assertEqual(len([f for f in files if f.startswith("metrics/")]), len(export.SCHEMA) - 2)
        settings.save_secrets(settings.Secrets(influx_write=settings.Login("writer7", "0000")))
        self.source.fields = {"wtf_sensor": {"value": "float"}}
        self.give("the password is 0000", "x0000", "10000")
        self.assertEqual(self.processes(self.make()), ["the password is <removed>", "x<removed>", "10000"])
        with self.assertRaisesRegex(Error, "found InfluxDB's password in metrics/wtf_sensor.csv, line 2"):
            self.make(True)

    def test_a_number_that_was_a_text_once(self):
        """InfluxDB can have both in one field, and names only one of them as its type."""
        self.source.answers = {"wtf_sensor": f'time,value,host,sensor,process\n1,"{PC}, x",,cpu,Game.exe\n'}
        self.assertIn("Z,cpu,Game.exe,\"<removed>, x\"\n", self.make()["metrics/wtf_sensor.csv"])

    def test_the_second_look(self):
        """What the first one did not take out stops the export, and the reason does not repeat it."""
        for text, kind in ((PC, "the PC's name"), (ADDRESS, "a network address"), (MAC, "a MAC address"), (SERIAL, "a serial number"), (PASSWORD, "InfluxDB's password"),
                           ("made-up-token-77", "Grafana's token"), ("/home/else/x", "a home folder"), ("j_rg_s_desk_top", "the PC's name")):
            with self.subTest(text), mock.patch.object(export.Check, "clean", lambda self, text: text):
                self.give("Game.exe", text)
                with self.assertRaisesRegex(Error, rf"found {kind} in metrics/wtf_sensor\.csv, line 3\. Nothing was saved") as caught:
                    self.make()
                self.assertNotIn(text, str(caught.exception))
                self.nothing_left()

    def test_the_second_look_at_names_of_files(self):
        check = export.Check(export.identify(settings.load_settings(), settings.load_secrets(), settings.load_pc()), False)
        path = self.base / "x.zip"
        for entry, name, why in ((f"metrics/{SERIAL}.csv", "a.zip", "does not belong"), ("metrics/workbench.csv", "a.zip", "PC's name in a file's name"),
                                 ("README.txt", "workbench.zip", "PC's name in the file's name")):
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr(entry, "x")
            with self.assertRaisesRegex(Error, why):
                export.check_archive(path, check, name)

    def test_times_are_no_addresses(self):
        self.give("Game.exe")
        end = time.time() // 3600 * 3600 - 3600 + 10 * 60 + 10          # ten past, and ten seconds
        export.run(end - 3600, end, False)

    def test_numbers_that_hold_an_address(self):
        self.source.answers = {"wtf_sensor": "time,value,host,sensor,process\n1,3221226029,,cpu,x\n"}
        with self.assertRaisesRegex(Error, "a network address"):
            self.make()
        self.nothing_left()

    def test_a_check_that_cannot_run(self):
        self.give("Game.exe")
        (self.root / "proc/net/fib_trie").unlink()
        with self.assertRaisesRegex(Error, r"The privacy check cannot run: .*(No such file|cannot find).*Nothing was saved"):
            self.make()
        self.assertEqual(self.source.asked, [])
        self.nothing_left()

    def test_homes_that_say_nothing(self):
        """/root is the same on every PC, and the word is part of many."""
        with mock.patch.dict(os.environ, {"HOME": "/root"}):
            self.give("root.exe", "/root/x", "Rooted")
            self.assertEqual(self.processes(self.make()), ["root.exe", "/root/x", "Rooted"])

    def test_no_registration(self):
        self.assertFalse({"wtf_pc", "wtf_pc_key"} & export.SCHEMA.keys())


class Account(Install):
    """The names of whoever uses the PC, as the system has them."""

    def use(self, login: str, full_name: str, pc: str = "box") -> None:
        account = SimpleNamespace(pw_name=login, pw_gecos=f"{full_name},room 7,,", pw_dir=f"/home/{login}")
        for patch in (mock.patch("ltfa.export.pwd", SimpleNamespace(getpwuid=lambda number: account)), mock.patch("os.getuid", lambda: 1000, create=True),
                      mock.patch.dict(os.environ, {"HOME": f"/home/{login}"})):
            patch.start()
            self.addCleanup(patch.stop)
        settings.save_pc(settings.Pc("0f0f0f0f-1111-4222-8333-444444444444", pc))

    def test_each_word_of_a_full_name(self):
        for login, full_name, programs in (
                ("anna", "Anna Kowalski", ("Kowalski Trainer.exe", "KowalskiLauncher.exe", "Anna Kowalski.exe", "Kowalski, Anna")),
                ("akowalski", "Anna Kowalski", ("Anna Tool.exe", "Anna.exe", "Kowalski.exe", "akowalski.exe")),
                ("user", "Jean-Luc O'Brien", ("Jean.exe", "Lucs Game.exe", "Brien.exe", "OBrien", "jeanluc")),
                ("x1", "Mu\u0308ller", ("Müller.exe", "mueller tool")), ("x2", "李 小明", ("小明的游戏.exe",)),
                ("tim", "", ("Tims Game.exe", "TimLauncher.exe", "Tim Game.exe")), ("zoë", "", ("Zoës Game.exe", "Zoes Game.exe")),
                ("joerg", "", ("JÃ¶rgs Game.exe", "J%F6rgs Game.exe"))):
            with self.subTest(login, full_name=full_name):
                self.use(login, full_name)
                rows = "".join(f'{n},1.5,,other[presentmon_{re.sub("[^a-z0-9]+", "_", p.lower())}],"{p}"\n' for n, p in enumerate((*programs, "Game.exe")))
                self.source.answers = {"wtf_sensor": "time,value,host,sensor,process\n" + rows}
                got = list(csv.DictReader(io.StringIO(self.make()["metrics/wtf_sensor.csv"], newline="")))
                for row, program in zip(got, programs):
                    self.assertIn("<removed>", row["process"], program)
                    self.assertEqual(row["sensor"], "other[presentmon_<removed>]", program)
                self.assertEqual((got[-1]["process"], got[-1]["sensor"]), ("Game.exe", "other[presentmon_game_exe]"))

    def test_words_that_say_nothing(self):
        """The account of SteamOS, and parts of names that are in many texts."""
        self.use("deck", "Steam Deck User")
        cases = ["Steam Tool.exe", "Deck.exe", "User.exe", "Li Game.exe", "de_dust"]
        self.give(*cases)
        self.assertEqual(self.processes(self.make()), cases)
        self.use("x1", "Li de Example")
        self.give(*cases, "Example.exe")
        self.assertEqual(self.processes(self.make()), [*cases, "<removed>.exe"])

    def test_what_the_readme_says_that_it_cannot_find(self):
        """Each limit that it names, so that nobody believes more of the check than it does. One that is found one day leaves the text too."""
        self.use("akowalski", "Anna Kowalski", "living-room-pc")
        text = " ".join(self.readme().split())
        for said, program in (("nicknames", "Annie.exe"), ("a part of the PC's or the account's name by itself", "Living.exe"), ("shortened", "AK_Kow.exe"),
                              ("another alphabet", "Анна.exe")):
            self.assertIn(said, text.partition("What the check cannot find:")[2])
            self.give(program)
            self.assertEqual(self.processes(self.make()), [program])
        self.use("tim", "")
        self.assertIn("a name of 2 or 3 letters inside a longer word, unless", text)
        self.give("timtool.exe", "TimTool.exe")
        self.assertEqual(self.processes(self.make()), ["timtool.exe", "<removed>Tool.exe"])
        self.assertIn("a name of 2 or 3 letters right before a number, as in Tim2", text.partition("What the check cannot find:")[2])
        self.give("Tim2.exe", "Tim2024 Trainer.exe", "Tims Game.exe")
        self.assertEqual(self.processes(self.make()), ["Tim2.exe", "Tim2024 Trainer.exe", "<removed> Game.exe"])
        # Spaces make no difference where a name has them, and from 6 letters on everywhere.
        self.assertNotIn("Capitals, spaces, punctuation", text)
        self.assertIn("spaces and punctuation between the words of a name, and in a name of 6 letters and more between any of its letters", text)
        self.assertIn("a name of up to 5 letters that is written as more words than it has, as J. Doe for jdoe", text.partition("What the check cannot find:")[2])
        for name, stays, goes in (("jdoe", ("J. Doe Save.exe", "J Doe.exe"), ("JDoe.exe",)), ("annak", ("Anna K Tool.exe", "Anna-K.exe"), ("AnnaK.exe",)),
                                  ("j.doe", (), ("J. Doe Save.exe", "JDoe.exe")), ("jdoeso", (), ("J. Doeso Save.exe", "JDoeso.exe"))):
            with self.subTest(name):
                self.use(name, "")
                self.give(*stays, *goes)
                got = self.processes(self.make())
                self.assertEqual(got[:len(stays)], list(stays))
                for program in got[len(stays):]:
                    self.assertRegex(program, r"^<removed>( Save)?\.exe$")
        self.assertIn("before you publish", text)
        self.assertNotIn("Left out: the names of the PC", text)

    def readme(self) -> str:
        self.give("Game.exe")
        return self.make()["README.txt"]


class Full(Install):
    def test_what_is_in_it(self):
        self.give(PC, ADDRESS)
        files = self.make(full=True)
        self.assertEqual(self.processes(files), [PC, ADDRESS])
        self.assertIn('"host"', self.source.asked[0].split("FROM")[0])
        self.assertIn("Privacy: FULL", files["README.txt"])
        self.assertIn("Do not post it publicly", files["README.txt"])

    def test_sign_ins_are_in_none(self):
        settings.save_secrets(settings.Secrets(influx_write=settings.Login("writer7", PASSWORD), influx_read=settings.Login("reader7", "4711004711"),
                                               grafana=settings.Login(token="made-up-token-77")))
        for text in (PASSWORD, "made-up-token-77", "cd" * 32, "ab" * 32, "4711004711"):
            self.give(text)
            with self.assertRaisesRegex(Error, "The privacy check found"):
                self.make(full=True)
            self.nothing_left()


class Made(Install):
    def test_a_measurement_that_fails_is_named(self):
        self.source.fields["mem"] = {"used": "integer"}
        self.give("Game.exe")
        self.source.answers["mem"] = export._Failed("InfluxDB answered HTTP 500")
        files = self.make()
        self.assertIn("Not exported (the query failed): mem (InfluxDB answered HTTP 500)", files["README.txt"])
        self.assertNotIn("metrics/mem.csv", files)

    def test_what_people_are_told(self):
        """Also that it is not complete: the README in the ZIP is not read before it is sent."""
        self.give(*["Game.exe"] * 2000)
        end = time.time()
        made = export.run(end - 600, end, False)
        self.assertEqual((made.truncated, made.failed, made.text()), ((), (), f"The export is saved: {made.path}"))
        self.source.fields |= {"mem": {"used": "integer"}, "cpu": {"used": "integer"}}
        self.source.answers |= {"mem": export._Failed("InfluxDB answered HTTP 500"), "cpu": export._Failed("InfluxDB answered HTTP 500")}
        with mock.patch("ltfa.export.BYTES", 20_000):
            made = export.run(end - 600, end, False)
        self.assertEqual((made.truncated, made.failed), (("wtf_sensor",), ("cpu", "mem")))
        self.assertEqual(made.text().splitlines(), [
            f"The export is saved: {made.path}", "Cut short by a limit, so it is not complete: wtf_sensor. Export a shorter time for all of it.",
            "Not exported, because InfluxDB did not give it: cpu, mem."])

    def test_memory_and_uptime(self):
        self.source.fields |= {"mem": {"used": "integer"}, "system": {"uptime": "integer", "uptime_format": "string"}}
        self.source.answers = {"mem": "time,used\n1,5\n", "system": "time,uptime\n1,7\n", "wtf_sensor": ""}
        files = self.make()
        self.assertEqual([files[f"metrics/{n}.csv"].splitlines()[1] for n in ("mem", "system")], ["1970-01-01T00:00:00.001Z,5", "1970-01-01T00:00:00.001Z,7"])
        self.assertNotIn("uptime_format", self.source.asked[-1])

    def test_nothing_can_be_read(self):
        self.source.answers = {"wtf_sensor": export._Failed("InfluxDB did not answer")}
        with self.assertRaisesRegex(Error, "Nothing could be read: InfluxDB did not answer"):
            self.make()
        self.nothing_left()

    def test_a_limit_is_named(self):
        self.give(*["Game.exe"] * 2000)
        with mock.patch("ltfa.export.BYTES", 20_000):
            files = self.make()
        manifest = json.loads(files["manifest.json"])["measurements"][0]
        self.assertEqual((manifest["status"], manifest["byteLimitReached"]), ("truncated", True))
        self.assertIn("CUT SHORT by a limit", files["README.txt"])
        self.assertTrue(files["metrics/wtf_sensor.csv"].endswith("Game.exe,1.5\n"))

    def test_a_full_disk_leaves_nothing(self):
        self.give(*["Game.exe"] * 5000)
        for where in ("shutil.copyfileobj", "pathlib.Path.write_text", "hashlib.file_digest"):
            with self.subTest(where), mock.patch(where, side_effect=OSError(28, "No space left on device")):
                with self.assertRaisesRegex(Error, r"could not be written \(No space left on device\)\. Nothing was saved"):
                    self.make()
                self.nothing_left()
        with mock.patch("shutil.disk_usage", return_value=mock.Mock(free=1000)), self.assertRaisesRegex(Error, "Less than 1 GB is free"):
            self.make()
        self.nothing_left()

    def test_cancelled(self):
        stop = threading.Event()

        def report(text: str) -> None:
            if text == "reading wtf_sensor":
                stop.set()
        self.give("Game.exe")
        with self.assertRaisesRegex(Error, "cancelled"):
            self.make(report=report, stop=stop)
        self.nothing_left()

    def test_what_was_left_is_removed_and_old_ones_go(self):
        self.give("Game.exe")
        left = export.folder() / ".work-left"
        left.mkdir(parents=True)
        (left / "raw").write_text("x", encoding="utf-8")
        with mock.patch("ltfa.export.KEPT", 2):
            for _ in range(3):
                self.make()
                time.sleep(0.02)
        self.assertFalse(left.exists())
        self.assertEqual(len(list(export.folder().glob("*.zip"))), 2)
        with mock.patch("ltfa.export.KEPT", 2):
            for old in export.folder().glob("*.zip"):           # the clock was set back since
                os.utime(old, (time.time() + 9999,) * 2)
            self.make()                                         # it reads the new one
            self.assertEqual(len(list(export.folder().glob("*.zip"))), 2)

    def test_one_at_a_time(self):
        if not export.fcntl:
            self.skipTest("locks of Linux")
        self.give("Game.exe")
        with export._alone(), self.assertRaisesRegex(Error, "Another export is running"):
            self.make()

    def test_little_memory(self):
        """150,000 rows, as they come, in a few MB."""
        def text():
            yield b"time,value,sensor,process\n"
            for i in range(0, 150_000, 1000):
                yield b"".join(b"%d,%d.5,cpu %d,Game.exe\n" % (1796760000000 + n, n, n % 100) for n in range(i, i + 1000))

        class Rows:
            parts, left = text(), b""

            def read(self, size):
                self.left = self.left or next(self.parts, b"")
                data, self.left = self.left[:size], self.left[size:]
                return data

            def close(self):
                pass
        self.source.answers = {"wtf_sensor": Rows()}
        tracemalloc.start()
        try:
            made = export.run(time.time() - 600, time.time(), False)
            peak = tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()
        with zipfile.ZipFile(made.path) as archive:
            self.assertEqual(archive.read("metrics/wtf_sensor.csv").count(b"\n"), 150_001)
        self.assertLess(peak, 12 * 1024 ** 2)


class Http(unittest.TestCase):
    """export.connect() and Source.stream() against a server."""

    def setUp(self):
        self.answer, self.seen = (200, {}, b"time,v\n1,2\n"), []
        case = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def do_GET(self):
                case.seen.append((self.path, dict(self.headers)))
                status, headers, body = case.answer
                if "wtf_pc" in self.path or "SHOW" in self.path:
                    status, headers, body = (401, {}, b"{}") if case.refuses in str(self.headers) else (200, {}, b'{"results":[{}]}')
                self.send_response(status)
                for name, value in {"Content-Length": str(len(body)), **headers}.items():
                    self.send_header(name, value)
                self.end_headers()
                self.wfile.write(body)
                self.close_connection = True
        self.refuses = "nothing"
        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_port}"

    def connect(self, major: int = 1) -> export.Source:
        login = settings.Login("reader", "made-up") if major == 1 else settings.Login(token="made-up")
        return export.connect(settings.Settings(influx_url=self.url, influx_major=major, org="o"), settings.Secrets(influx_read=login))

    def read(self, source: export.Source) -> bytes:
        with source.stream("SELECT 1") as answer:
            return io.BufferedReader(export._Counted(answer, 1000, threading.Event())).read()

    def test_each_version(self):
        for major, path, sign_in, accept in ((1, "/query?db=pcmetrics&epoch=ms", "Basic ", "application/csv"), (2, "/query?db=pcmetrics&epoch=ms", "Token made-up", "application/csv"),
                                             (3, "/api/v3/query_influxql?db=pcmetrics&format=csv", "Bearer made-up", "text/csv")):
            self.assertEqual(self.read(self.connect(major)), b"time,v\n1,2\n")
            asked, headers = self.seen[-1]
            self.assertTrue(asked.startswith(path) and asked.endswith("&q=SELECT%201"), asked)
            self.assertTrue(headers["Authorization"].startswith(sign_in))
            self.assertEqual(headers["Accept"], accept)

    def test_no_sign_in_can_read(self):
        self.refuses = "Accept"
        with self.assertRaisesRegex(Error, r"cannot be read: InfluxDB refused the sign-in \(401\)"):
            self.connect()

    def test_failures_tell_only_their_kind(self):
        source = self.connect()
        for answer, why in (((500, {}, b'{"error":"at 192.0.2.1"}'), "^InfluxDB answered HTTP 500$"), ((302, {"Location": "http://192.0.2.1/"}, b""), "^InfluxDB answered HTTP 302$"),
                            ((200, {"Content-Length": "5000"}, b"time,v\n1,2\n"), "^InfluxDB's answer was cut off$")):
            self.answer = answer
            with self.subTest(why), self.assertRaisesRegex(export._Failed, why):
                self.read(source)

    def test_json_instead_of_csv(self):
        export._no_rows(b'{"results":[{"statement_id":0}]}')
        for data in (b'{"error":"x"}', b'{"results":[{"error":"x"}]}', b'{"results":[{"series":[1]}]}', b"{"):
            with self.assertRaises(export._Failed):
                export._no_rows(data)


if __name__ == "__main__":
    unittest.main()
