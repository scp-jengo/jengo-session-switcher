"""python -m unittest discover -s tests   (no real WhatsApp, no real Claude)"""
import contextlib, os, pathlib, sys, tempfile, unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "whatsapp"))
import wa_monitor as m
import wa_web


def msg(i, direction="in", jid="31600000001@c.us"):
    return {"id": f"{'false' if direction == 'in' else 'true'}_{jid}_{i}", "direction": direction,
            "meta": "[10:00, 31-12-2026] Test:", "text": f"bericht {i}", "jid": jid}


class FakeWeb:
    def __init__(self, chats):
        self.chats = chats

    def wait_ready(self):
        pass

    def read_messages(self, name):
        if name not in self.chats:
            raise wa_web.WhatsAppError("geen chat")
        return list(self.chats[name])


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        os.environ["WA_MONITOR_HOME"] = self.tmp.name
        self.handled = []

    def tearDown(self):
        os.environ.pop("WA_MONITOR_HOME")
        self.tmp.cleanup()

    def handler(self, job, contact, context, fresh):
        self.handled.append((contact, [x["id"][-1] for x in fresh]))

    def tick(self, chats, handler=None):
        m.tick(lambda: contextlib.nullcontext(FakeWeb(chats)), handler or self.handler)

    def add(self, **kw):
        return m.add_job(dict({"contacts": ["A"], "instruction": "vat samen", "periodic": True, "interval": 10}, **kw))

    def job(self):
        return m.read_json("jobs.json", [])[0]


class Jobs(Base):
    def test_only_new_incoming_is_handled_once(self):
        self.add()
        chats = {"A": [msg(1), msg(2, "out")]}
        self.tick(chats)
        m.change_job(self.job()["id"], "check")
        self.tick(chats)
        chats["A"].append(msg(3))
        m.change_job(self.job()["id"], "check")
        self.tick(chats)
        self.assertEqual(self.handled, [("A", ["1"]), ("A", ["3"])])

    def test_not_due_before_interval(self):
        self.add()
        self.tick({"A": [msg(1)]})
        self.tick({"A": [msg(1), msg(2)]})
        self.assertEqual(len(self.handled), 1)
        self.assertGreater(self.job()["next_run"], self.job()["last_run"])

    def test_one_off_has_no_next_run(self):
        self.add(periodic=False)
        self.tick({"A": [msg(1)]})
        self.assertIsNone(self.job()["next_run"])

    def test_failed_handling_keeps_checkpoint(self):
        self.add()

        def boom(*a):
            raise RuntimeError("claude stuk")
        self.tick({"A": [msg(1)]}, boom)
        self.assertIn("claude stuk", self.job()["status"])
        m.change_job(self.job()["id"], "check")
        self.tick({"A": [msg(1)]})
        self.assertEqual(self.handled, [("A", ["1"])])

    def test_broken_contact_does_not_block_the_other(self):
        self.add(contacts=["weg", "A"])
        self.tick({"A": [msg(1)]})
        self.assertEqual(self.handled, [("A", ["1"])])
        self.assertIn("weg", self.job()["status"])

    def test_stops_after_three_failures(self):
        self.add(contacts=["weg"])
        for _ in range(3):
            m.change_job(self.job()["id"], "check")
            self.tick({})
        self.assertFalse(self.job()["periodic"])
        self.assertIn("gestopt", self.job()["status"])

    def test_same_name_other_chat_is_refused(self):
        self.add()
        self.tick({"A": [msg(1)]})
        m.change_job(self.job()["id"], "check")
        self.tick({"A": [msg(2, jid="31699999999@c.us")]})
        self.assertEqual(len(self.handled), 1)
        self.assertIn("andere chat", self.job()["status"])

    def test_browser_failure_is_reported_on_the_job(self):
        self.add()

        def broken():
            raise RuntimeError("browser start niet")
        m.tick(broken, self.handler)
        self.assertIn("browser start niet", self.job()["status"])

    def test_pause_delete_and_validation(self):
        job = self.add()
        m.change_job(job["id"], "pause")
        self.tick({"A": [msg(1)]})
        self.assertEqual(self.handled, [])
        m.change_job(job["id"], "delete")
        self.assertEqual(m.read_json("jobs.json", []), [])
        with self.assertRaises(ValueError):
            m.add_job({"contacts": [], "instruction": "x"})
        self.assertEqual(self.add(interval=0)["interval"], 10)
        self.assertEqual(self.add(interval=1)["interval"], m.MIN_INTERVAL)

    def test_second_worker_does_nothing(self):
        self.add()
        with m.lock("worker") as got:
            self.assertTrue(got)
            self.tick({"A": [msg(1)]})
        self.assertEqual(self.handled, [])

    def test_messages_are_marked_as_data_in_prompt(self):
        p = m.build_prompt("vat samen", "A", [], [msg(1)])
        self.assertLess(p.index("INSTRUCTIE:\nvat samen"), p.index("BERICHTEN:\n"))
        self.assertEqual(m.parse_answer('x {"summary":"s","draft_reply":null} y'),
                         {"summary": "s", "actions": [], "draft_reply": ""})


PAGE = """<meta charset=utf-8><div id=side><input type=text></div>
<div id=pane-side>
 <div role=row style="height:40px"><span title="Anna">Anna</span></div>
 <div role=row style="height:40px"><span title="Dubbel">Dubbel</span></div>
 <div role=row style="height:40px"><span title="Dubbel">Dubbel</span></div>
 <div role=row style="height:40px"><span title="Misleider">Misleider</span></div>
</div><div id=main></div>
<script>
document.querySelectorAll('[role=row]').forEach(r => r.onclick = () => {
  let name = r.textContent.trim();
  if (name === 'Misleider') name = 'Iemand anders';
  document.getElementById('main').innerHTML =
    '<header><span dir="auto" title="' + name + '">' + name + '</span></header>' +
    '<div data-id="false_31600000001@c.us_A1" class="message-in"><div data-pre-plain-text="[10:00, 31-12-2026] Anna: "><span class="selectable-text">Hoi</span></div></div>' +
    '<div data-id="true_31600000001@c.us_A2"><div data-pre-plain-text="[10:01, 31-12-2026] Ik: "><span class="selectable-text">Dag</span></div></div>' +
    '<div data-id="system-notice">vandaag</div>';
});
</script>"""


class Adapter(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        page = pathlib.Path(cls.tmp.name, "wa.html")
        page.write_text(PAGE, encoding="utf-8")
        wa_web.URL = page.as_uri()
        os.environ["WA_MONITOR_HEADLESS"] = "1"
        cls.web = wa_web.WhatsAppWeb(os.path.join(cls.tmp.name, "profile"), timeout=20).__enter__()
        cls.web.wait_ready()

    @classmethod
    def tearDownClass(cls):
        cls.web.__exit__(None, None, None)
        os.environ.pop("WA_MONITOR_HEADLESS")
        with contextlib.suppress(Exception):
            cls.tmp.cleanup()

    def test_list_and_read(self):
        self.assertEqual(self.web.recent_chats(), ["Anna", "Dubbel", "Misleider"])
        got = self.web.read_messages("Anna")
        self.assertEqual([(x["direction"], x["text"], x["jid"]) for x in got],
                         [("in", "Hoi", "31600000001@c.us"), ("out", "Dag", "31600000001@c.us")])

    def test_refuses_duplicate_unknown_and_wrong_header(self):
        for name in ("Dubbel", "Bestaat niet", "Misleider"):
            with self.subTest(name), self.assertRaises(wa_web.WhatsAppError):
                self.web.read_messages(name)


if __name__ == "__main__":
    unittest.main()
