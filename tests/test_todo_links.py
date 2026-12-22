"""Open todos from links (Labs switch todo_links). The page's own functions
from static/index.html run in Node against a small stand-in board; the whole
flow in a real browser is tests/browser/todo_links.mjs, and the Mac app's
side is mac/Agenda/Tests/AgendaTests/TodoLinkTests.swift."""

import json
import re
import shutil
import subprocess
import unittest
from pathlib import Path

import features

ROOT = Path(__file__).resolve().parent.parent
HTML = (ROOT / "static" / "index.html").read_text(encoding="utf-8")


def page_function(name):
    match = re.search(rf"^(async )?function {name}\(.*?^\}}\n", HTML, re.S | re.M)
    assert match, name
    return match.group(0)


HARNESS = r"""
let _boardReady = false, _todoLinkWaiting = null, _todoDialogAsOpened = 'clean';
let on, dialog, dirty, editingRows, log;
const modal = { close() { log.push('close'); dialog = null; } };
const state = { modalTodoId: null };
const document = { querySelector: () => dialog, body: { classList: { contains: () => editingRows } } };
const location = { hash: '', pathname: '/', search: '' };
const history = { replaceState(a, b, url) { log.push('address ' + url); location.hash = ''; } };
const board = [{ id: 12 }, { id: 13, completed: true }];
const agendaFeature = key => key === 'todo_links' && on;
const linkNotice = m => log.push('toast ' + m);
const _allBoardTodos = () => board, findProjectByTodo = () => ({});
const _isUserEntering = () => false, reload = async () => { log.push('reload'); };
const todoDialogState = () => dirty ? 'edited' : 'clean';
const scrollToTodo = t => log.push('scroll ' + t.id);
const openTodoContextModal = async t => { log.push('open ' + t.id); dialog = modal; state.modalTodoId = t.id; };
%(functions)s
function reset(o = {}) {
  on = o.on ?? true; dialog = o.dialog ? modal : (o.other ? {} : null); dirty = !!o.dirty;
  editingRows = !!o.rows; state.modalTodoId = o.dialog || null; location.hash = o.hash || ''; log = [];
}
const settle = () => new Promise(r => setTimeout(r, 5));
(async () => {
  const out = {};
  const run = async (name, o, what) => { reset(o); await what(); await settle(); out[name] = log; };
  reset(); agendaOpenTodo('12'); await settle();
  out.beforeReady = [...log];
  boardReadyForLinks(); await settle();
  out.afterReady = log;
  for (const v of ['0', '-1', '1.5', '1e3', ' 12', '12;x', '', null, 'x', '9'.repeat(16)]) {
    await run('bad ' + v, {}, () => agendaOpenTodo(v));
  }
  await run('open', {}, () => agendaOpenTodo(12));
  await run('completed', {}, () => agendaOpenTodo(13));
  await run('unknown', {}, () => agendaOpenTodo(99));
  await run('same', { dialog: 12, dirty: true }, () => agendaOpenTodo(12));
  await run('replace', { dialog: 13 }, () => agendaOpenTodo(12));
  await run('edited', { dialog: 13, dirty: true }, () => agendaOpenTodo(12));
  await run('otherDialog', { other: true }, () => agendaOpenTodo(12));
  await run('rows', { rows: true }, () => agendaOpenTodo(12));
  await run('hash', { hash: '#todo=12' }, openTodoFromAddress);
  await run('otherHash', { hash: '#todos' }, openTodoFromAddress);
  await run('offHash', { on: false, hash: '#todo=12' }, openTodoFromAddress);
  out.offHashKept = location.hash;
  await run('offLink', { on: false }, () => agendaOpenTodo(12));
  console.log(JSON.stringify(out));
})();
"""


class TodoLinkSwitchTests(unittest.TestCase):
    def test_registered_off_in_labs(self):
        feature = features.get_feature("todo_links")
        self.assertEqual((feature.default, feature.stage, feature.scope), (False, "labs", "board"))


@unittest.skipUnless(shutil.which("node"), "needs Node to run the page's functions")
class TodoLinkPageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        functions = "\n".join(page_function(n) for n in (
            "todoNumberFrom", "agendaOpenTodo", "openTodoFromAddress", "boardReadyForLinks"))
        run = subprocess.run(["node", "-e", HARNESS % {"functions": functions}],
                             capture_output=True, text=True, timeout=30)
        if run.returncode:
            raise AssertionError(run.stderr)
        cls.out = json.loads(run.stdout)

    def test_todo_links_off_unchanged(self):
        """Switch off: the address is left alone and no todo opens."""
        self.assertEqual(self.out["offHash"], [])
        self.assertEqual(self.out["offHashKept"], "#todo=12")
        self.assertEqual(len(self.out["offLink"]), 1)
        self.assertIn("turn on", self.out["offLink"][0])

    def test_opens_the_todo(self):
        self.assertEqual(self.out["open"], ["scroll 12", "open 12"])
        self.assertEqual(self.out["completed"], ["open 13"])
        self.assertEqual(self.out["hash"], ["address /", "scroll 12", "open 12"])
        self.assertEqual(self.out["otherHash"], [])

    def test_waits_for_the_board(self):
        self.assertEqual(self.out["beforeReady"], [])
        self.assertEqual(self.out["afterReady"], ["scroll 12", "open 12"])

    def test_unknown_or_malformed_links_only_say_so(self):
        self.assertEqual(self.out["unknown"], ["reload", "toast There's no todo #99 on this board"])
        bad = {k: v for k, v in self.out.items() if k.startswith("bad ")}
        self.assertEqual(len(bad), 10)
        for name, log in bad.items():
            self.assertEqual(log, ["toast That link doesn't name a todo"], name)

    def test_never_over_unfinished_work(self):
        self.assertEqual(self.out["replace"], ["close", "scroll 12", "open 12"])
        self.assertEqual(self.out["same"], [])
        for name in ("edited", "otherDialog", "rows"):
            self.assertEqual(self.out[name], ["toast Finish what's open here first, then click the link to #12 again"])


if __name__ == "__main__":
    unittest.main()
