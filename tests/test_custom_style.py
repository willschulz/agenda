"""Custom style (Settings › Appearance): custom_style.py, /api/style,
static/custom_style.js, and the styling API (tokens and hooks).

- The server sanitizer and storage run here directly.
- The styling API checks work like tests/test_tutorial_sync.py: every token
  and hook custom styles are promised must still exist in the app, and the
  doc page must list exactly those, so a style written against them can't
  silently break in an update.
- The browser helpers run under Node (skipped when Node isn't installed;
  GitHub's runners have it). The full page check, with a real browser and
  network monitoring, is tests/browser/custom_style.mjs.
"""
from __future__ import annotations

import asyncio
import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from fastapi import HTTPException

import custom_style
import db
import features
import main

ROOT = Path(__file__).resolve().parent.parent
STATIC = ROOT / "static"
DOC = ROOT / "docs" / "custom_style.md"
NODE = shutil.which("node")

HOSTILE = """@import url("https://example.invalid/import.css");
@font-face { font-family: Leak; src: url("https://example.invalid/font.woff2"); }
body { background-image: url("https://example.invalid/bg.png"); color: red; }
.card-title { font-family: Leak, serif; background: image-set("https://example.invalid/set.png" 1x); }
:root { --leak: url(//example.invalid/var.png); }
.card { border-image: u\\72l("https://example.invalid/escaped.png") 30; }
@media (prefers-color-scheme: dark) { .a { color: blue; b: url(http://x) } .n { & .m { c: url(x) } } }
@namespace svg url(http://www.w3.org/2000/svg);
/* from https://example.invalid */
.card { outline: 2px dashed var(--accent); }
"""

REMOTE = [
    'url("https://example.com/a.png")', "url(//example.com/a.png)", 'url("a.png")', "URL(a.png)",
    'image-set("https://example.com/a.png" 1x)', '-webkit-image-set(url("x.png") 1x)',
    'src("https://example.com/f.woff2")', '"//example.com/x"', 'url("\\68ttps://x")',
    'cross-fade(url("x.png"), red)', "url (x.png)", '@import "x.css"', "-moz-binding: url(x)",
]
LOCAL = [
    "red", "1px solid var(--border)", "ui-serif, Georgia, serif",
    'url("data:image/png;base64,AAAA")',
    "url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg'/>\")",
    "calc(100% / 3)", '"—"', "local(Georgia)",
]


class SanitizerTests(unittest.TestCase):
    def test_everything_that_could_fetch_is_removed(self):
        clean, dropped = custom_style.sanitize(HOSTILE)
        self.assertNotIn("example.invalid", clean)
        self.assertNotIn("http", clean)
        self.assertFalse(custom_style.loads_remote(clean))
        for kept in ("color: red", "font-family: Leak, serif", "outline: 2px dashed var(--accent)",
                     "color: blue", "@media (prefers-color-scheme: dark)"):
            self.assertIn(kept, clean)
        whys = " ".join(d["why"] for d in dropped)
        self.assertIn("@import", whys)
        self.assertIn("web font", whys)
        self.assertIn("backslash", whys)
        self.assertEqual(len(dropped), 10)

    def test_a_clean_style_comes_back_as_written(self):
        css = custom_style.EXAMPLE
        clean, dropped = custom_style.sanitize(css)
        self.assertEqual(dropped, [])
        self.assertEqual(clean, css.strip() + "\n")

    def test_python_and_browser_agree_on_what_fetches(self):
        for v in REMOTE:
            self.assertTrue(custom_style.loads_remote(v), v)
        for v in LOCAL:
            self.assertFalse(custom_style.loads_remote(v), v)

    def test_data_urls_survive(self):
        css = ".card { background: url(\"data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg'/>\"); }"
        self.assertEqual(custom_style.sanitize(css)[0].strip(), css)

    def test_malformed_css_is_refused_not_guessed_at(self):
        for bad in ['a { b: "x }', "a { b: c", "/* x", "a ( { }", "}", "a { b: (c; }"]:
            with self.assertRaises(custom_style.StyleError, msg=bad):
                custom_style.sanitize(bad)

    def test_too_long_is_refused(self):
        with self.assertRaises(custom_style.StyleError):
            custom_style.sanitize("a{}" * (custom_style.MAX_CSS // 3 + 1))

    def test_only_listed_at_rules(self):
        clean, dropped = custom_style.sanitize(
            "@page { margin: 0 } @charset \"utf-8\"; @layer base, top; @supports (display: grid) { a { b: c } }")
        self.assertNotIn("@page", clean)
        self.assertNotIn("@charset", clean)
        self.assertIn("@layer base, top;", clean)
        self.assertIn("@supports", clean)
        self.assertEqual(len(dropped), 2)


class StyleApiTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old_path, self.old_conn = db.DB_PATH, db._conn
        db.DB_PATH = Path(self.tmp.name) / "agenda.db"
        db._conn = db._connect(db.DB_PATH)
        db.init_schema()

    def tearDown(self):
        db._conn.close()
        db._conn, db.DB_PATH = self.old_conn, self.old_path
        self.tmp.cleanup()

    def put(self, css, **kw):
        return asyncio.run(main.put_style(main.StyleUpdate(css=css, **kw)))

    def test_store_sanitize_history_and_undo(self):
        empty = asyncio.run(main.get_style())
        self.assertEqual((empty["version"], empty["css"]), (0, ""))
        one = self.put(":root[data-custom-style][data-scheme] { --radius: 4px; }", summary="Square", source="agent")
        self.assertTrue(one["changed"])
        two = self.put(HOSTILE, summary="Hostile")
        self.assertNotIn("example.invalid", two["css"])
        self.assertEqual(len(two["dropped"]), 10)
        self.assertEqual(asyncio.run(main.get_style())["css"], two["css"])
        same = self.put(two["css"])
        self.assertFalse(same["changed"])
        self.assertEqual(same["version"], two["version"])
        dry = self.put("a { color: red }", dry_run=True)
        self.assertEqual(asyncio.run(main.get_style())["version"], two["version"])
        self.assertEqual(dry["css"].strip(), "a { color: red }")

        back = asyncio.run(main.revert_style(main.StyleRevert()))
        self.assertEqual(back["reverted_to"], one["version"])
        self.assertIn("--radius: 4px", back["css"])
        again = asyncio.run(main.revert_style(main.StyleRevert()))  # undo the undo
        self.assertEqual(again["css"], two["css"])
        hist = asyncio.run(main.get_style_history(limit=10, css=True))["versions"]
        self.assertEqual([h["version"] for h in hist][:2], [again["version"], back["version"]])
        self.assertEqual(hist[-1]["source"], "agent")

    def test_first_style_undoes_to_none_and_errors_are_400(self):
        with self.assertRaises(HTTPException):
            asyncio.run(main.revert_style(main.StyleRevert()))
        self.put("a { color: red }")
        self.assertEqual(asyncio.run(main.revert_style(main.StyleRevert()))["css"], "")
        with self.assertRaises(HTTPException) as cm:
            self.put("a { color: red")
        self.assertEqual(cm.exception.status_code, 400)
        with self.assertRaises(HTTPException):
            asyncio.run(main.revert_style(main.StyleRevert(version=999)))

    def test_history_is_capped(self):
        for i in range(custom_style.HISTORY_KEEP + 5):
            self.put(f"a {{ z-index: {i} }}")
        n = db.get_conn().execute("SELECT COUNT(*) FROM custom_style_versions").fetchone()[0]
        self.assertEqual(n, custom_style.HISTORY_KEEP)

    def test_reference_is_served(self):
        ref = asyncio.run(main.get_style(reference=True))["reference"]
        self.assertEqual(ref["style_root"], custom_style.STYLE_ROOT)
        self.assertEqual(len(ref["tokens"]), len(custom_style.TOKENS))
        self.assertEqual(len(ref["hooks"]), len(custom_style.HOOKS))


class StylingApiStaysTests(unittest.TestCase):
    """The promise to people's custom styles: documented tokens and hooks exist."""

    @classmethod
    def setUpClass(cls):
        cls.html = (STATIC / "index.html").read_text()
        cls.js = (STATIC / "custom_style.js").read_text()
        cls.doc = DOC.read_text()
        cls.appendix = cls.doc[cls.doc.index("## Agent appendix"):]

    def test_every_token_is_read_by_the_app(self):
        for _group, name, _what in custom_style.TOKENS:
            self.assertRegex(self.html, re.escape(f"var({name}") + r"[,)]",
                             f"{name} is a documented token but static/index.html no longer reads it")

    def test_every_hook_exists(self):
        for selector, _what in custom_style.HOOKS:
            for ident in re.findall(r"#([\w-]+)", selector):
                self.assertIn(f'id="{ident}"', self.html, f"hook {selector}: no element #{ident}")
            for cls_ in re.findall(r"\.([\w-]+)", selector):
                self.assertRegex(self.html, r"\." + re.escape(cls_) + r"\b", f"hook {selector}: class gone")
                self.assertRegex(self.html, r"""['" ]""" + re.escape(cls_) + r"""['" ]""",
                                 f"hook {selector}: nothing sets class {cls_}")
            for attr in re.findall(r"\[([\w-]+)", selector):
                self.assertTrue(attr in self.html or attr in self.js, f"hook {selector}: {attr} gone")
        for attr in ("data-custom-style", "data-scheme"):
            self.assertIn(f"setAttribute('{attr}'", self.js)

    def test_doc_lists_exactly_the_tokens_and_hooks(self):
        listed_tokens = set(re.findall(r"`(--[\w-]+)`", self.appendix))
        self.assertEqual(listed_tokens, {n for _g, n, _w in custom_style.TOKENS})
        for selector, _what in custom_style.HOOKS:
            self.assertIn(f"`{selector}`", self.appendix, f"hook {selector} missing from the doc")
        self.assertIn(custom_style.STYLE_ROOT, self.doc)

    def test_new_tokens_default_to_todays_values(self):
        for rule in ("font-size: var(--todo-size, 14px)", "font-size: var(--card-title-size, 18px)",
                     "font-size: var(--row-title-size, 17px)", "gap: var(--card-gap, 14px)"):
            self.assertIn(rule, self.html)
        alt = (STATIC / "alternate.css").read_text()
        for rule in ("font-size: var(--card-title-size, 15px)", "font-size: var(--row-title-size, 15px)",
                     "gap: var(--card-gap, 16px)"):
            self.assertIn(rule, alt)


# A tiny DOM stand-in: enough for custom_style.js's apply().
HARNESS = r"""
const path = process.argv[1];
class El {
  constructor(tag) { this.tagName = tag; this.id = ''; this.textContent = ''; this.parent = null; this.attrs = {}; }
  remove() { if (this.parent) this.parent.children.splice(this.parent.children.indexOf(this), 1); this.parent = null; }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  getAttribute(k) { return k in this.attrs ? this.attrs[k] : null; }
  removeAttribute(k) { delete this.attrs[k]; }
}
const html = new El('html');
const head = { children: [],
  appendChild(e) { if (e.parent) e.remove(); e.parent = this; this.children.push(e); return e; } };
const store = {};
globalThis.localStorage = { getItem: k => (k in store ? store[k] : null), setItem: (k, v) => { store[k] = String(v); },
  removeItem: k => { delete store[k]; } };
globalThis.document = {
  head, documentElement: html,
  createElement: t => new El(t),
  getElementById: id => head.children.find(c => c.id === id) || null,
  implementation: { createHTMLDocument() { throw new Error('no CSSOM here'); } },
};
globalThis.location = { search: '' };
globalThis.matchMedia = () => ({ matches: false, addEventListener() {} });
globalThis.sessionStorage = { getItem: () => null, setItem() {}, removeItem() {} };
const CS = require(path);
const out = {};
const cases = JSON.parse(process.argv[2]);
for (const [name, fn] of Object.entries(cases)) out[name] = eval(fn);
console.log(JSON.stringify(out));
"""


def run_node(cases: dict[str, str]) -> dict:
    proc = subprocess.run(
        [NODE, "-e", HARNESS, str(STATIC / "custom_style.js"), json.dumps(cases)],
        capture_output=True, text=True, timeout=30, check=False,
    )
    if proc.returncode != 0:
        raise AssertionError(proc.stderr)
    return json.loads(proc.stdout)


class CustomStyleStaticTests(unittest.TestCase):
    def setUp(self):
        self.html = (STATIC / "index.html").read_text()
        self.js = (STATIC / "custom_style.js").read_text()

    def test_loaded_after_the_looks_css(self):
        alt = self.html.index('href="/static/alternate.css"')
        script = self.html.index('src="/static/custom_style.js"')
        self.assertLess(alt, script)
        self.assertLess(script, self.html.index("</head>"))

    def test_css_reaches_the_page_only_through_the_browser_check(self):
        self.assertIn("sanitizeCustomCSS(current.css)", self.js)
        self.assertEqual(self.js.count("setStyle(clean.css)"), 1)

    def test_the_section_is_always_in_appearance_and_not_a_switch(self):
        self.assertIn('<div id="setting-custom-style">', self.html)
        self.assertIsNone(features.get_feature("custom_style"))
        self.assertIn("custom_style", features.RETIRED_KEYS)


@unittest.skipUnless(NODE, "needs Node.js")
class CustomStyleNodeTests(unittest.TestCase):
    def test_empty_custom_style_changes_nothing(self):
        """Someone who never writes a style: no <style>, no hooks on <html>,
        no cached copy. So the board renders exactly as it does without the
        feature (the browser test compares computed styles too). The same
        once a style is cleared."""
        r = run_node({
            "empty": "CS.apply({css: '', version: 0}); [head.children.length, Object.keys(html.attrs).length, "
                     "localStorage.getItem(CS.CACHE_KEY)]",
            "refused": "CS.apply({css: 'a { color: red }', version: 3}); "
                       "[head.children.length, Object.keys(html.attrs).length, !!localStorage.getItem(CS.CACHE_KEY)]",
            "cleared": "CS.apply({css: '', version: 4}); [head.children.length, Object.keys(html.attrs).length, "
                       "localStorage.getItem(CS.CACHE_KEY)]",
        })
        self.assertEqual(r["empty"], [0, 0, None])
        # No CSSOM in this stand-in, so the browser check refuses the CSS:
        # nothing reaches the page, not even the hooks (the style is cached).
        self.assertEqual(r["refused"], [0, 0, True])
        self.assertEqual(r["cleared"], [0, 0, None])

    def test_python_and_browser_agree_on_what_fetches(self):
        r = run_node({f"r{i}": f"CS.valueLoadsRemote({json.dumps(v)})" for i, v in enumerate(REMOTE)}
                     | {f"l{i}": f"CS.valueLoadsRemote({json.dumps(v)})" for i, v in enumerate(LOCAL)})
        for i, v in enumerate(REMOTE):
            self.assertTrue(r[f"r{i}"], v)
        for i, v in enumerate(LOCAL):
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
            const removed = CS.stripRemote(sheet);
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
