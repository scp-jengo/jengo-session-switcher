"""Read-only WhatsApp Web adapter (Playwright). Own browser profile = own linked device.
It never types in a message box and has no send function. It fails closed: when a chat
cannot be identified with certainty, it raises instead of guessing.
Opening a chat marks its messages as read."""
import os

URL = os.environ.get("WA_MONITOR_URL", "https://web.whatsapp.com/")
ROWS = '#pane-side [role="row"], #pane-side [role="listitem"]'
SEARCH = '#side [contenteditable="true"], #side input[type="text"]'

ROWS_JS = """(sel) => [...document.querySelectorAll(sel)].map((r, i) => {
  const t = r.querySelector('span[title]');
  return {index: i, name: t ? t.getAttribute('title') : '', top: r.getBoundingClientRect().top};
}).filter(r => r.name).sort((a, b) => a.top - b.top)"""

HEADER_JS = """() => [...document.querySelectorAll('#main header span[title], #main header span[dir="auto"]')]
  .map(e => (e.getAttribute('title') || e.textContent || '').trim()).filter(Boolean)"""

MESSAGES_JS = """() => [...document.querySelectorAll('#main [data-id]')].map(el => {
  const meta = el.querySelector('[data-pre-plain-text]');
  const body = meta ? meta.querySelector('span.selectable-text') : el.querySelector('span.selectable-text');
  const out = el.matches('.message-out') || !!el.querySelector('.message-out');
  const inc = el.matches('.message-in') || !!el.querySelector('.message-in');
  return {id: el.getAttribute('data-id'), meta: meta ? meta.getAttribute('data-pre-plain-text').trim() : '',
          text: body ? body.innerText : '', direction: out ? 'out' : (inc ? 'in' : '')};
})"""


class WhatsAppError(Exception):
    pass


def jid_of(data_id):
    """'false_31612345678@c.us_ABC' -> '31612345678@c.us'; '' when the id carries no chat id."""
    parts = (data_id or "").split("_")
    return parts[1] if len(parts) > 2 and "@" in parts[1] else ""


def normalise(raw):
    """Rows from the page -> messages. Direction falls back to the data-id prefix.
    Rows without any direction are system notices and are dropped."""
    out = []
    for m in raw:
        direction = m.get("direction") or {"true": "out", "false": "in"}.get((m.get("id") or "").split("_")[0], "")
        if not m.get("id") or not direction:
            continue
        out.append({"id": m["id"], "direction": direction, "meta": m.get("meta", ""),
                    "text": m.get("text") or "[media of ander bericht zonder tekst]", "jid": jid_of(m["id"])})
    return out


class WhatsAppWeb:
    def __init__(self, profile_dir, visible=False, timeout=60):
        self.profile_dir, self.visible, self.timeout = profile_dir, visible, timeout * 1000

    def __enter__(self):
        from playwright.sync_api import sync_playwright
        self._pw = sync_playwright().start()
        # A real (not headless) window, parked off screen: WhatsApp Web rejects headless browsers.
        args = [] if self.visible else ["--window-position=-32000,-32000"]
        kw = dict(user_data_dir=self.profile_dir, headless=bool(os.environ.get("WA_MONITOR_HEADLESS")),
                  args=args, viewport={"width": 1280, "height": 900})
        try:
            try:
                self.context = self._pw.chromium.launch_persistent_context(channel="chrome", **kw)
            except Exception:
                self.context = self._pw.chromium.launch_persistent_context(**kw)
            self.page = self.context.pages[0] if self.context.pages else self.context.new_page()
            self.page.goto(URL, timeout=self.timeout)
        except Exception:
            self._pw.stop()
            raise
        return self

    def __exit__(self, *exc):
        try:
            self.context.close()
        finally:
            self._pw.stop()

    def wait_ready(self, seconds=None):
        try:
            self.page.wait_for_selector("#pane-side", timeout=(seconds * 1000) if seconds else self.timeout)
        except Exception:
            raise WhatsAppError("WhatsApp is niet gekoppeld of laadt niet. Klik op 'WhatsApp koppelen'.")
        self.page.wait_for_timeout(1500)

    def recent_chats(self, limit=30):
        names = []
        for row in self.page.evaluate(ROWS_JS, ROWS):
            if row["name"] not in names:
                names.append(row["name"])
        return names[:limit]

    def _matches(self, name):
        return [r for r in self.page.evaluate(ROWS_JS, ROWS) if r["name"] == name]

    def open_chat(self, name):
        found = self._matches(name)
        box = self.page.locator(SEARCH).first
        if not found:
            box.click()
            box.fill(name)
            self.page.wait_for_timeout(2000)
            found = self._matches(name)
        if not found:
            raise WhatsAppError(f"Geen chat met precies de naam '{name}'.")
        if len(found) > 1:
            raise WhatsAppError(f"Meer dan een chat of zoekresultaat heet '{name}'; niet geopend.")
        self.page.locator(ROWS).nth(found[0]["index"]).click()
        self.page.wait_for_timeout(1500)
        header = self.page.evaluate(HEADER_JS)
        if not header or header[0] != name:
            raise WhatsAppError(f"Geopende chat is niet '{name}'; niets gelezen.")

    def read_messages(self, name):
        self.open_chat(name)
        messages = normalise(self.page.evaluate(MESSAGES_JS))
        if not messages:
            raise WhatsAppError(f"Geen berichten gevonden in '{name}' (WhatsApp Web kan veranderd zijn).")
        # the chat may have changed while we were reading
        header = self.page.evaluate(HEADER_JS)
        if not header or header[0] != name:
            raise WhatsAppError(f"Chat wisselde tijdens het lezen van '{name}'; resultaat weggegooid.")
        return messages
