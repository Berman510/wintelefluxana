"""Tests of ltfa/pcidentity.py: every case of fixtures/pc-identity.json (the contract of docs/data-model.md, which the Windows
setup passes too), and what Linux asks the database, tells it, and shows to people."""
import json
import re
import unittest
from datetime import UTC, datetime, timedelta
from pathlib import Path

from ltfa import pcidentity as pci
from ltfa.influx import InfluxError

CASES = json.loads((Path(__file__).parent / "fixtures/pc-identity.json").read_text(encoding="utf-8"))
NOW = datetime(2027, 2, 1, 12, tzinfo=UTC)
ID = "1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e"
KEY_1, KEY_2 = (CASES["hardwareMarks"][i]["key"] for i in (0, 3))


def here(case: dict) -> pci.Here:
    h = case["here"]
    return pci.Here(id=h["id"] or "", name=h["name"] or "", system_name=h["systemName"], new_id=h["newId"], platform=h["platform"],
                    marks=tuple(h["hardware"] or ()), cpu=h["cpu"] or "", gpu=h["gpu"] or "")


def database(data: dict) -> pci.Database:
    return pci.Database(readable=data["readable"], failed=bool(data.get("failed")), registrations=data.get("registrations") or [], names=data.get("names") or [])


class Contract(unittest.TestCase):
    def test_these_are_the_cases_the_rules_were_made_for(self):
        """The number is raised whenever a rule, an answer or a field changes: then compare with docs/data-model.md."""
        self.assertEqual(CASES["schemaVersion"], pci.SCHEMA)

    def test_every_decision(self):
        self.assertGreaterEqual(len(CASES["decisions"]), 130)
        for case in CASES["decisions"]:
            with self.subTest(f"{case['row']}: {case['name']}"):
                given, want = case["given"], case["expected"]
                got = pci.decide(here(case), database(case["database"]), datetime.fromisoformat(case["now"]), attended=case["attended"],
                                 pc_name=given["pcName"] or "", continue_pc=given["continuePc"] or "")
                self.assertEqual({"action": got.action, "reason": got.reason, "name": got.name, "id": got.id, "options": list(got.options),
                                  "selected": got.selected, "running": list(got.running), "checked": got.checked, "shared": got.shared}, want)

    def test_names(self):
        for name in CASES["names"]["allowed"]:
            self.assertEqual(pci.name_problem(name), "", name)
        for name in CASES["names"]["refused"]:
            self.assertRegex(pci.name_problem(name), r"\.$", repr(name))
            known = pci.known_pcs(pci.Database(True, [{"host": name, "id": ID, "time": "2027-01-29T12:00:00Z"}],
                                               [{"host": name}, {"host": "TEST-GOOD-PC"}]), NOW)
            self.assertEqual([p.name for p in known], ["TEST-GOOD-PC"], repr(name))

    def test_proposed_names(self):
        for case in CASES["names"]["proposed"]:
            self.assertEqual(pci.propose_name(case["name"], case["id"], case["taken"]), case["expected"])

    def test_hardware_marks(self):
        for case in CASES["hardwareMarks"]:
            with self.subTest(case["name"]):
                text = pci.hardware_text(case["systemUuid"] or "", *(part or "" for part in case["board"]))
                self.assertEqual(text, case["message"] or "")
                self.assertEqual(pci.hardware_mark(case["key"], text), case["mark"] or "")

    def test_keys(self):
        for case in CASES["keys"]:
            with self.subTest(case["name"]):
                keys = pci.select_keys(case["points"])
                self.assertEqual((keys[0].key if keys else None, [k.key for k in keys]), (case["key"], case["all"]))

    def test_models(self):
        for case in CASES["models"]:
            h, r = case["here"], case["recorded"]
            same = pci.same_model(h["cpu"], h["gpu"], r["model"]) if "model" in r else pci.same_parts(h["cpu"], h["gpu"], r["cpu"], r["gpu"])
            self.assertEqual(same, case["same"], case)

    def test_shown_texts(self):
        for case in CASES["shownTexts"]:
            self.assertEqual(pci.shown(case["text"]), case["expected"], case)

    def test_what_the_shared_cases_leave_open(self):
        """Found by comparing with PcIdentity.psm1 on random input: both decide the same here."""
        mark, other = "a" * 64, "7f3ac0de-2e84-4fa1-8d43-6e428e3f5071"
        held = [{"host": "deck", "id": other, "platform": "windows", "hardware": mark, "time": "2027-01-20T00:00:00Z"},
                {"host": "pc", "id": "7f3ac0de-2e84-4fa1-8d43-6e428e3f5072", "platform": "linux", "time": "2027-01-20T00:00:00Z"}]
        db = pci.Database(True, held)

        def got(**known):
            given = known.pop("pc_name", "")
            d = pci.decide(pci.Here(system_name="deck", new_id=ID, marks=known.pop("marks", (mark,)), **known), db, NOW, attended=False, pc_name=given)
            return d.action, d.reason, d.options
        # The same hardware under another system is not continued by a name that was given, or for an ID that was lost.
        self.assertEqual(got(pc_name="deck"), ("stop", "other-platform", ("deck",)))
        self.assertEqual(got(name="deck"), ("stop", "other-platform", ("deck",)))
        # The other PCs are listed only where nothing tells whose the name is.
        self.assertEqual(got(marks=("b" * 64,)), ("stop", "name-taken", ("deck",)))
        self.assertEqual(got(marks=()), ("stop", "unregistered-data", ("deck", "pc")))


class Fake:
    """A database that answers with what match says, and remembers what it was asked."""

    def __init__(self, *answers: tuple[str, object]):
        self.answers, self.asked = answers, []

    def __call__(self, query: str) -> list[dict]:
        self.asked.append(query)
        for pattern, answer in self.answers:
            if re.search(pattern, query):
                if isinstance(answer, Exception):
                    raise answer
                return answer
        return []


class Reading(unittest.TestCase):
    def test_a_database_that_refuses_is_not_readable_and_says_why(self):
        reader = Fake((".", InfluxError("not authorized")))
        got = pci.read_database(reader, 1, pause=self.fail)
        self.assertEqual((got.readable, got.failed, got.problem, got.keys), (False, False, "not authorized", ()))
        self.assertEqual(len(reader.asked), 1)              # asking again changes nothing
        # One that sees nothing when it asks for the data itself. 2.x answers the first query of a token that can only write.
        for error in (InfluxError("InfluxDB: database not found: pcs"), InfluxError("user not authorized to read from database x"),
                      InfluxError("authorization failed"), InfluxError("no", 401), InfluxError("no", 403), InfluxError("no", 404)):
            got = pci.read_database(Fake(('"wtf_pc', error)), 2, pause=self.fail)
            self.assertEqual((got.readable, got.failed, got.problem), (False, False, str(error)))

    def test_a_look_up_that_fails_is_tried_once_more(self):
        for failures, want in ((1, (True, False, "")), (9, (False, True, "timeout [2J reached"))):
            left, waited = [InfluxError("timeout\x1b[2J\nreached")] * failures, []

            def reader(query):
                if '"wtf_pc" ' in query and left:
                    raise left.pop()
                return []
            got = pci.read_database(reader, 1, pause=waited.append)
            self.assertEqual((got.readable, got.failed, got.problem), want)
            self.assertEqual((len(waited), failures - len(left)), (1, min(failures, 2)))

    def test_influxdb_3_is_asked_as_far_back_as_it_lets_setup_and_says_how_far(self):
        def refuses_more_than(registrations, values, text="Query would scan 432 Parquet files, exceeding the file limit."):
            def reader(query):
                asked.append(query)
                if (m := re.search(r"- (\d+)d", query)) and int(m[1]) > (registrations if '"wtf_pc' in query else values):
                    raise InfluxError(text)
                return []
            return reader

        def days(what):
            return [int(m[1]) for q in asked if what in q and (m := re.search(r"- (\d+)d", q))]
        asked = []
        got = pci.read_database(refuses_more_than(90, 7), 3, "x")
        self.assertEqual((got.readable, got.looked_back), (True, (90, 7)))
        self.assertEqual((days('"wtf_pc_key"'), days('"wtf_pc" ')), ([365, 90], [90]))      # what was refused once is not asked again
        self.assertEqual((days("SHOW TAG VALUES"), days("readings")), ([30, 14, 7], [7]))
        asked = []
        got = pci.read_database(refuses_more_than(0, 0), 3, pause=lambda s: None)
        self.assertEqual((got.failed, days("wtf_pc")), (True, [365, 90, 30, 7, 3, 1] * 2))
        asked = []                                          # another error is not answered by asking for less
        got = pci.read_database(refuses_more_than(0, 0, "timeout reached"), 3, pause=lambda s: None)
        self.assertEqual((got.failed, days("wtf_pc")), (True, [365, 365]))
        reader = Fake()
        self.assertIsNone(pci.read_database(reader, 1).looked_back)
        pci.read_database(reader, 1, "x")
        self.assertFalse([q for q in reader.asked if "time >" in q or "{" in q])

    def test_registrations_names_last_values_and_keys(self):
        reader = Fake(("wtf_pc_key", [{"host": "A", "time": "2027-01-30T00:00:00Z", "key": KEY_1, "created": 1000}]),
                      ('FROM "wtf_pc" ', [{"host": "A", "time": "2027-01-30T00:00:00Z", "id": ID, "platform": "windows", "os_name": "A",
                                           "hardware": None, "model": "m", "version": "2.2.0"}]),
                      ('SHOW TAG VALUES FROM "wtf_sensor"', [{"key": "host", "value": "A"}, {"key": "host", "value": "B"}]),
                      ('internal_agent" GROUP', [{"host": "B", "time": "2027-02-01T11:59:30.123456789Z", "v": 5}]))
        got = pci.read_database(reader, 1)
        self.assertEqual([(p.name, p.registered, p.running) for p in pci.known_pcs(got, NOW)], [("B", False, True), ("A", True, False)])
        self.assertEqual(got.keys[0], pci.Key(KEY_1, 1000))

    def test_cpu_and_gpu_of_data_without_a_registration(self):
        reader = Fake(('SHOW TAG VALUES FROM "wtf_sensor"', [{"value": "deck"}, {"value": "other"}]),
                      ('FROM "hwinfo" WITH KEY = "sensorName"', [{"value": "CPU [#0]: AMD Ryzen 7 9800X3D: Enhanced"}, {"value": "dGPU [#0]: GeForce X: y"}]))
        got = {n["host"]: n for n in pci.read_database(reader, 1, "DECK").names}
        self.assertEqual((got["deck"]["cpu"], got["deck"]["gpu"], got["other"].get("cpu")), ("AMD Ryzen 7 9800X3D", "GeForce X", None))
        self.assertTrue(all("'deck'" in q for q in reader.asked if "sensorName" in q))

    def test_a_key_is_made_only_when_there_is_none_and_the_earlier_of_two_wins(self):
        sent, there = [], []
        reader = lambda query: list(there)
        made = pci.ensure_key(reader, sent.append, 1, "my pc", pause=lambda s: None)
        self.assertRegex(made[0].key, "^[0-9a-f]{64}$")
        self.assertRegex(sent[0], rf'^wtf_pc_key,host=my\\ pc created=\d{{19}}i,key="{made[0].key}" \d{{19}}$')
        # Another install's, from a moment before, arrives while this one waits.
        sent.clear()
        late = pci.ensure_key(reader, sent.append, 1, "PC", pause=lambda s: there.append({"key": KEY_2, "created": 1000}))
        self.assertEqual((late[0].key, len(late)), (KEY_2, 2))
        sent.clear()
        self.assertEqual(pci.ensure_key(reader, sent.append, 1, "PC", pause=self.fail)[0].key, KEY_2)
        self.assertEqual(sent, [])

    def test_the_registration_as_setup_sends_it_and_as_the_collector_repeats_it(self):
        one = pci.registration(ID, "deck", "2.2.0", KEY_1, 'C"P\\U; GPU', pci.Key(KEY_2, 1000))
        self.assertEqual(one, f'wtf_pc hardware="{KEY_1}",id="{ID}",model="C\\"P\\\\U; GPU",os_name="deck",platform="linux",version="2.2.0"\n'
                              f'wtf_pc_key created=1000i,key="{KEY_2}"\n')
        # Every field is always there: Telegraf drops a point that only has a field more than the one before.
        self.assertEqual(pci.registration(ID, "deck", "2.2.0"),
                         f'wtf_pc hardware="",id="{ID}",model="",os_name="deck",platform="linux",version="2.2.0"\n')
        sent = pci.registration(ID, "deck", "2.2.0", host="a b,c=d", time_ns=5).splitlines()
        self.assertEqual(len(sent), 1)
        self.assertTrue(sent[0].startswith("wtf_pc,host=a\\ b\\,c\\=d ") and sent[0].endswith(" 5"), sent)


class Asking(unittest.TestCase):
    """answer(): the question, and what follows from what is chosen."""

    def setUp(self):
        self.here = pci.Here(system_name="deck", new_id=ID)
        self.taken = pci.Database(True, [{"host": "deck", "id": "7f3ac0de-2e84-4fa1-8d43-6e428e3f5071", "platform": "linux",
                                          "time": "2027-01-30T00:00:00Z"}], [])

    def answer(self, database=None, **more):
        more.setdefault("clock", lambda: NOW)
        return pci.answer(more.pop("here", self.here), database or self.taken, **more)

    def test_without_somebody_to_ask_it_stops_and_names_the_options(self):
        with self.assertRaisesRegex(pci.IdentityError, "--continue-pc deck.*--pc-name deck-1f0e"):
            self.answer()

    def test_an_answer_is_followed(self):
        asked = []
        got = self.answer(ask=lambda q: asked.append(q) or pci.Answer(pc_name="deck-oled"))
        self.assertEqual((got.action, got.name, got.id), ("register", "deck-oled", ID))
        self.assertEqual((asked[0].proposed, [o.name for o in asked[0].options], asked[0].selected), ("deck-1f0e", ["deck"], None))
        got = self.answer(ask=lambda q: pci.Answer(continue_pc="deck"))
        self.assertEqual((got.action, got.name, got.id), ("continue", "deck", "7f3ac0de-2e84-4fa1-8d43-6e428e3f5071"))

    def test_a_name_that_is_taken_or_wrong_is_asked_again_with_the_reason(self):
        answers, said = [pci.Answer(pc_name="DECK"), pci.Answer(pc_name="a b"), pci.Answer(pc_name="free")], []
        got = self.answer(ask=lambda q: answers.pop(0), say=said.append)
        self.assertEqual((got.name, len(said)), ("free", 2))

    def test_nothing_chosen_cancels(self):
        with self.assertRaises(pci.Cancelled):
            self.answer(ask=lambda q: None)

    def test_its_own_last_values_are_waited_for(self):
        """Until nothing new came for 2 minutes, or something does: a collector may send only once a minute."""
        mark = "a" * 64
        me = pci.Here(system_name="deck", new_id=ID, marks=(mark,))

        def db(last):
            return pci.Database(True, [{"host": "deck", "id": "7f3ac0de-2e84-4fa1-8d43-6e428e3f5071", "platform": "linux", "hardware": mark}],
                                [{"host": "deck", "lastSeen": last}])
        def after(seconds, then):
            """What a look finds once so many seconds went by, and how long setup waited."""
            waited.clear()
            return self.answer(db("2027-02-01T11:59:00Z"), here=me, pause=waited.append, clock=lambda: NOW + timedelta(seconds=sum(waited)),
                               again=lambda: then if sum(waited) >= seconds else db("2027-02-01T11:59:00Z"))
        waited = []
        got = after(0, db("2027-02-01T11:59:00Z"))          # nothing new came: that was this PC
        self.assertEqual((got.action, got.name), ("continue", "deck"))
        self.assertTrue(60 < sum(waited) <= 75, waited)     # the last value was a minute old
        with self.assertRaisesRegex(pci.IdentityError, "still send"):
            after(50, db("2027-02-01T12:00:45Z"))
        self.assertEqual(sum(waited), 50)                   # not longer than needed
        with self.assertRaisesRegex(pci.IdentityError, "still send"):
            after(0, pci.Database())                        # looks that fail say nothing
        ahead = db("2027-02-01T12:30:00Z")                  # a server whose clock is ahead
        waited.clear()
        got = self.answer(ahead, here=me, pause=waited.append, clock=lambda: NOW + timedelta(seconds=sum(waited)), again=lambda: ahead)
        self.assertTrue(120 < sum(waited) <= 131, waited)

    def test_somebody_who_chooses_is_told_how_far_back_setup_looked(self):
        asked = []
        for back in (None, (90, 7)):
            self.answer(pci.Database(True, self.taken.registrations, looked_back=back), pick=True, ask=lambda q: asked.append(q) or pci.Answer(pc_name="free"))
        self.assertNotIn("look back", asked[0].text)
        self.assertRegex(asked[1].text, "look back 90 days .* and 7 days")


class Texts(unittest.TestCase):
    def test_every_question_and_every_stop_names_the_pc_the_choices_and_the_options(self):
        for case in CASES["decisions"]:
            e = case["expected"]
            d = pci.Decision(e["action"], e["reason"], e["name"], e["id"], tuple(e["options"]), e["selected"], tuple(e["running"]),
                             e["checked"], e["shared"])
            with self.subTest(case["name"]):
                if d.action == "ask":
                    q = pci.question(d, pci.known_pcs(database(case["database"]), NOW), NOW)
                    self.assertTrue(q.title and q.text)
                    self.assertEqual([o.name for o in q.options], e["options"])
                    self.assertTrue(all(o.text.startswith("last seen ") for o in q.options))
                elif d.action == "stop":
                    text = pci.stop_message(d, (case["given"]["pcName"] or "") + (case["given"]["continuePc"] or ""))
                    self.assertRegex(text, r"\.$")
                    self.assertNotIn("could not be decided", text)
                    if d.reason != "not-found":
                        self.assertRegex(text, "--pc-name|--continue-pc")
                    self.assertTrue(text.isprintable())

    def test_ages(self):
        for back, text in ((timedelta(seconds=30), "now"), (timedelta(minutes=3), "3 minutes ago"), (timedelta(hours=1, minutes=59), "119 minutes ago"),
                           (timedelta(hours=3), "3 hours ago"), (timedelta(days=3), "3 days ago")):
            self.assertEqual(pci.age(NOW - back, NOW), text)
        self.assertEqual(pci.age(None, NOW), "at an unknown time")

    def test_a_new_id_is_a_lowercase_uuid(self):
        self.assertRegex(pci.new_id(), "^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")


if __name__ == "__main__":
    unittest.main()
