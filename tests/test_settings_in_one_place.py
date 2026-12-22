"""Settings in one place (Agenda todo 2754): the board's Settings drawer is
Agenda's one Settings panel. Inside the Mac app its "This Mac" section holds
the app's own settings, reached through the agendaSettings bridge; in a
plain browser there's no bridge and the section stays hidden. The Swift side
is tested in mac/Agenda/Tests/AgendaTests/NativeSettingsBridgeTests.swift.

The section's logic is plain page JavaScript; these tests run the real
functions from static/index.html in Node against a tiny stand-in DOM."""

import json
import re
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HTML = (ROOT / "static" / "index.html").read_text()
APP_SWIFT = (ROOT / "mac" / "Agenda" / "Sources" / "Agenda" / "AgendaApp.swift").read_text()

STATE = {
    "version": "1.2.3", "build": "45", "localAddress": "http://127.0.0.1:8562/",
    "sync": {"available": False, "enabled": False, "status": None},
    "launchAtLogin": {"available": False, "enabled": False,
                      "message": "Not available in the sandbox copy.", "needsApproval": False},
    "canCheckForUpdates": False,
}


def page_function(name):
    match = re.search(rf"^(async )?function {name}\(.*?^\}}\n", HTML, re.S | re.M)
    assert match, name
    return match.group(0)


HARNESS = r"""
const els = {};
const document = { getElementById: id => (els[id] ||= { id, hidden: true, checked: false,
  disabled: false, textContent: '', children: [], replaceChildren(...kids) { this.children = kids; } }) };
const el = (tag, attrs, kids) => ({ tag, attrs, kids });
let _linkApps = [];
for (const id of ['setting-this-mac', 'setting-about']) document.getElementById(id).hidden = true;
const toasts = [];
function toast(m) { toasts.push(m); }
const window = {};
%(functions)s
(async () => {
  const out = {};
  out.noBridge = { available: thisMacSettingsAvailable() };
  await refreshThisMac();
  out.noBridge.thisMac = els['setting-this-mac'].hidden;
  out.noBridge.about = els['setting-about'].hidden;
  const sent = [];
  window.webkit = { messageHandlers: { agendaSettings: {
    postMessage: m => { sent.push(m); return Promise.resolve(%(state)s); } } } };
  await refreshThisMac();
  out.bridge = {
    thisMac: els['setting-this-mac'].hidden, about: els['setting-about'].hidden,
    sync: els['setting-mac-sync-status'].textContent,
    syncDisabled: els['setting-mac-sync'].disabled,
    login: els['setting-mac-login-status'].textContent,
    version: els['setting-about-version'].textContent, sent, toasts,
    linkApps: els['setting-link-apps'].hidden };
  console.log(JSON.stringify(out));
})();
"""


@unittest.skipUnless(shutil.which("node"), "needs Node to run the page's functions")
class ThisMacSectionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        functions = "\n".join(page_function(n) for n in (
            "agendaNativeSettingsBridge", "thisMacSettingsAvailable",
            "nativeSettingsRequest", "renderThisMac", "refreshThisMac", "renderLinkApps"))
        script = HARNESS % {"functions": functions, "state": json.dumps(STATE)}
        run = subprocess.run(["node", "-e", script], capture_output=True, text=True, timeout=30)
        if run.returncode:
            raise AssertionError(run.stderr)
        cls.out = json.loads(run.stdout)

    def test_hidden_without_the_mac_app_bridge(self):
        self.assertEqual(self.out["noBridge"], {"available": False, "thisMac": True, "about": True})

    def test_renders_whenever_the_bridge_reports_state(self):
        b = self.out["bridge"]
        self.assertFalse(b["thisMac"])
        self.assertFalse(b["about"])
        self.assertEqual(b["sync"], "Not available in this build.")
        self.assertTrue(b["syncDisabled"])
        self.assertEqual(b["login"], "Not available in the sandbox copy.")
        self.assertEqual(b["version"], "Agenda 1.2.3 (45)")
        self.assertEqual(b["sent"], [{"action": "state"}])
        self.assertEqual(b["toasts"], [])

    def test_open_links_in_is_hidden_for_a_mac_app_without_it(self):
        self.assertTrue(self.out["bridge"]["linkApps"])


@unittest.skipUnless(shutil.which("node"), "needs Node to run the page's functions")
class LinkAppNameTests(unittest.TestCase):
    """Open links in (docs/link_apps.md): the tooltip's rule is LinkApps.match's."""

    def names(self, apps, links):
        script = (f"let _linkApps = {json.dumps(apps)};\n{page_function('linkAppName')}\n"
                  f"console.log(JSON.stringify({json.dumps(links)}.map(linkAppName)));")
        run = subprocess.run(["node", "-e", script], capture_output=True, text=True, timeout=30)
        self.assertEqual(run.returncode, 0, run.stderr)
        return json.loads(run.stdout)

    def test_nothing_set_up_leaves_every_link_alone(self):
        self.assertEqual(self.names([], ["https://example.com/", "https://example.org/a", "mailto:a@example.com"]), ["", "", ""])

    def test_only_the_chosen_sites_links(self):
        apps = [{"address": "https://example.com/", "app": "Site", "installed": True},
                {"address": "https://example.com/docs", "app": "Docs", "installed": True},
                {"address": "https://gone.example/", "app": "Gone", "installed": False}]
        links = {"https://example.com": "Site", "https://EXAMPLE.com:443/#/p/a%2Fb": "Site", "https://example.com/docsx": "Site",
                 "https://example.com/docs/1?x=2": "Docs", "http://example.com/": "", "https://example.com.evil.test/": "",
                 "https://example.com@evil.test/": "", "https://evil.test/?example.com": "", "https://evil.test/example.com/": "",
                 "https://evil.test/#https://example.com/": "", "https://example.com/docs/../admin": "Site",
                 "https://gone.example/a": "", "mailto:a@example.com": "", "javascript://example.com/%0Aalert(1)": "", "": ""}
        self.assertEqual(dict(zip(links, self.names(apps, list(links)))), links)

    def test_a_gone_app_means_the_browser_not_a_broader_sites_app(self):
        apps = [{"address": "https://example.com/", "app": "Site", "installed": True},
                {"address": "https://example.com/docs", "app": "Docs", "installed": False}]
        self.assertEqual(self.names(apps, ["https://example.com/docs/1", "https://example.com/x"]), ["", "Site"])


class DrawerMarkupTests(unittest.TestCase):
    def test_sections_start_hidden_and_hold_every_native_item(self):
        for group in ("setting-this-mac", "setting-about"):
            self.assertRegex(HTML, rf'id="{group}"[^>]*\bhidden\b')
        section = HTML.split('id="setting-this-mac"', 1)[1].split("</aside>", 1)[0]
        for action in ("checkForUpdates", "revealBackups", "revealAgentPack", "reportProblem"):
            self.assertIn(f'data-mac-action="{action}"', section)
        for ident in ("setting-mac-sync", "setting-mac-login", "setting-mac-login-items",
                      "setting-about-version", "setting-about-address"):
            self.assertIn(f'id="{ident}"', section)

    def test_settings_command_needs_only_the_bridge(self):
        open_fn = re.search(r"window\.agendaOpenSettings = function \(\) \{(.*?)\};", HTML, re.S)
        self.assertIsNotNone(open_fn)
        self.assertIn("if (!thisMacSettingsAvailable()) return false;", open_fn.group(1))
        self.assertNotIn("api/features", APP_SWIFT)

    def test_fallback_window_keeps_what_works_without_the_board(self):
        view = APP_SWIFT.split("struct SettingsView: View {", 1)[1]
        for item in ("Check for Updates…", "Reveal Backups in Finder", "Report a Problem…"):
            self.assertIn(item, view)
        for gone in ("Toggle(", "Launch Agenda at login"):
            self.assertNotIn(gone, view)


if __name__ == "__main__":
    unittest.main()
