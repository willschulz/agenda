"""Appearance panel (Labs switch appearance_panel): static/appearance.js.

The pure helpers run under Node (skipped when Node isn't installed; GitHub's
runners have it). The full page check, with a real browser and network
monitoring, is tests/browser/appearance_panel.mjs.
"""
from __future__ import annotations

import json
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STATIC = ROOT / "static"
NODE = shutil.which("node")

# A tiny DOM stand-in: enough for appearance.js's setStyle() and apply().
HARNESS = r"""
const path = process.argv[1];
class El {
  constructor(tag) { this.tagName = tag; this.id = ''; this.textContent = ''; this.parent = null; }
  remove() { if (this.parent) this.parent.children.splice(this.parent.children.indexOf(this), 1); this.parent = null; }
}
const head = { children: [],
  appendChild(e) { if (e.parent) e.remove(); e.parent = this; this.children.push(e); return e; },
  insertBefore(e, ref) { if (e.parent) e.remove(); e.parent = this; this.children.splice(this.children.indexOf(ref), 0, e); return e; } };
globalThis.document = {
  head, documentElement: head,
  createElement: t => new El(t),
  getElementById: id => head.children.find(c => c.id === id) || null,
};
globalThis.location = { search: '' };
globalThis.sessionStorage = { getItem: () => null, setItem() {}, removeItem() {} };
const AP = require(path);
const out = {};
const cases = JSON.parse(process.argv[2]);
for (const [name, fn] of Object.entries(cases)) out[name] = eval(fn);
console.log(JSON.stringify(out));
"""


def run_node(cases: dict[str, str]) -> dict:
    proc = subprocess.run(
        [NODE, "-e", HARNESS, str(STATIC / "appearance.js"), json.dumps(cases)],
        capture_output=True, text=True, timeout=30, check=False,
    )
    if proc.returncode != 0:
        raise AssertionError(proc.stderr)
    return json.loads(proc.stdout)


class AppearancePanelStaticTests(unittest.TestCase):
    def setUp(self):
        self.html = (STATIC / "index.html").read_text()
        self.js = (STATIC / "appearance.js").read_text()

    def test_loaded_after_the_looks_css(self):
        alt = self.html.index('href="/static/alternate.css"')
        script = self.html.index('src="/static/appearance.js"')
        self.assertLess(alt, script)
        self.assertLess(script, self.html.index("</head>"))

    def test_look_storage_keeps_the_two_old_values(self):
        # The panel's presets write the same key with the same two values.
        self.assertIn("look = local.look === 'alternate' ? 'alternate' : 'classic';", self.html)
        self.assertNotIn("look: 'compact'", self.js)
        self.assertIn("compact: { look: 'classic'", self.js)

    def test_custom_css_reaches_the_page_only_through_the_sanitizer(self):
        self.assertIn("sanitizeCustomCSS(s.css)", self.js)
        self.assertEqual(self.js.count("setStyle(CUSTOM_ID, custom.css)"), 1)
        self.assertNotIn("appearance-custom-css", self.html)


@unittest.skipUnless(NODE, "needs Node.js")
class AppearancePanelNodeTests(unittest.TestCase):
    def test_appearance_panel_off_unchanged(self):
        """Switch off: no styles on the page, whatever was saved. On with
        nothing changed: also nothing, so Classic/Alternate render exactly
        as they do without the panel."""
        r = run_node({
            "off": "AP.apply(true, {font:'mono', accent:'#123456', css:''}); AP.apply(false, {font:'mono', accent:'#123456'}); head.children.length",
            "defaults_css": "AP.buildCSS(AP.DEFAULTS)",
            "on_defaults": "AP.apply(true, AP.DEFAULTS); head.children.length",
            "classic_is_default": "AP.matchPreset('classic', AP.DEFAULTS)",
            "alternate_user": "AP.matchPreset('alternate', AP.normalize(null))",
        })
        self.assertEqual(r["off"], 0)
        self.assertEqual(r["defaults_css"], "")
        self.assertEqual(r["on_defaults"], 0)
        self.assertEqual(r["classic_is_default"], "classic")
        self.assertEqual(r["alternate_user"], "alternate")

    def test_presets_round_trip_and_keep_custom_css(self):
        r = run_node({
            name: f"(() => {{ const p = AP.presetState('{name}', {{css: 'a{{}}'}}); "
                  f"return [AP.matchPreset(p.look, p.state), p.state.css]; }})()"
            for name in ("classic", "alternate", "compact")
        })
        for name, (matched, css) in r.items():
            self.assertEqual(matched, name)
            self.assertEqual(css, "a{}")

    def test_bad_values_fall_back_to_defaults(self):
        r = run_node({
            "n": "AP.normalize({font:'comic', size:'huge', accent:'red;}body{display:none', corners:1, css:5})",
            "css": "AP.buildCSS({accent:'#ABCDEF', font:'serif', size:'large', density:'compact', corners:'round'})",
        })
        self.assertEqual(r["n"], {"font": "default", "size": "default", "density": "default",
                                  "corners": "default", "accent": "default", "css": ""})
        css = r["css"]
        self.assertIn("--accent: #abcdef;", css)
        self.assertIn("ui-serif", css)
        self.assertIn("--radius: 18px;", css)
        self.assertIn('[data-theme="dark"]', css)
        self.assertIn("prefers-color-scheme: dark", css)

    def test_values_that_could_load_remotely_are_caught(self):
        remote = [
            'url("https://example.com/a.png")', "url(//example.com/a.png)", 'url("a.png")',
            'image-set("https://example.com/a.png" 1x)', '-webkit-image-set(url("x.png") 1x)',
            'src("https://example.com/f.woff2")', '"//example.com/x"', 'url("\\68ttps://x")',
            'cross-fade(url("x.png"), red)',
        ]
        local = [
            "red", "1px solid var(--border)", "ui-serif, Georgia, serif",
            'url("data:image/png;base64,AAAA")',
            "url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg'/>\")",
            "calc(100% / 3)", '"—"',
        ]
        r = run_node({f"r{i}": f"AP.valueLoadsRemote({json.dumps(v)})" for i, v in enumerate(remote)}
                     | {f"l{i}": f"AP.valueLoadsRemote({json.dumps(v)})" for i, v in enumerate(local)})
        for i, v in enumerate(remote):
            self.assertTrue(r[f"r{i}"], v)
        for i, v in enumerate(local):
            self.assertFalse(r[f"l{i}"], v)

    def test_strip_remote_walks_rules(self):
        """stripRemote on a stand-in CSSOM: @import and remote @font-face go,
        remote declarations go (nested ones too), everything else stays."""
        setup = r"""
          (() => {
            class Style { constructor(o) { this.o = {...o}; this.sync(); }
              sync() { Object.keys(this).filter(k => /^\d+$/.test(k)).forEach(k => delete this[k]);
                       Object.keys(this.o).forEach((k, i) => this[i] = k); this.length = Object.keys(this.o).length; }
              getPropertyValue(p) { return this.o[p] || ''; }
              removeProperty(p) { delete this.o[p]; this.sync(); } }
            class CSSImportRule { constructor() { this.cssText = '@import url("https://x/y.css");'; } }
            class CSSFontFaceRule { constructor(src) { this.cssText = '@font-face {}'; this.style = new Style({'font-family': 'X', src}); } }
            class CSSStyleRule { constructor(o) { this.cssText = 'a {}'; this.style = new Style(o); } }
            class CSSMediaRule { constructor(rules) { this.cssText = '@media screen {}'; this.cssRules = rules; }
              deleteRule(i) { this.cssRules.splice(i, 1); } }
            const nested = new CSSStyleRule({color: 'red', 'background-image': 'url("https://x/b.png")'});
            const sheet = { cssRules: [
              new CSSImportRule(),
              new CSSFontFaceRule('url("https://x/f.woff2")'),
              new CSSFontFaceRule('local("Georgia")'),
              new CSSStyleRule({color: 'blue', '--bg': 'url(http://x/y.png)'}),
              new CSSMediaRule([nested]),
            ], deleteRule(i) { this.cssRules.splice(i, 1); } };
            const removed = AP.stripRemote(sheet);
            return { removed, kinds: sheet.cssRules.map(r => r.constructor.name),
                     plain: sheet.cssRules[1].style.o, nested: nested.style.o };
          })()
        """
        r = run_node({"x": setup})["x"]
        self.assertEqual(r["removed"], 4)
        self.assertEqual(r["kinds"], ["CSSFontFaceRule", "CSSStyleRule", "CSSMediaRule"])
        self.assertEqual(r["plain"], {"color": "blue"})
        self.assertEqual(r["nested"], {"color": "red"})


if __name__ == "__main__":
    unittest.main()
