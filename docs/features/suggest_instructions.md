# Suggest instructions

## What it does

Drafts the **Instructions** for you when you start an agent on a todo, in grey, the
way a phone suggests the rest of a sentence. Press **Tab** to accept the
suggestion, or keep typing to ignore it. Pause while typing and it offers to
finish your sentence.

A suggestion is a guess. It can be wrong about what you want, so read it
before you accept it. Text you haven't accepted is never sent or saved.

It uses [Ollama](https://ollama.com), a separate free app that runs language
models on this Mac. Without Ollama, or a model installed in it, the box
simply stays empty. With several models, choose one under **Suggestions
from** in Settings. A model takes a few seconds the first time, then about a
second.

The model sees the todo, its notes, brief, deadline and steps, the project's
goals and latest notes, and the titles of nearby and recently finished todos.
From the chosen folder it gets file names, the last few commit messages, and
up to four short passages that mention what the todo is about. Passages come
from text and code files such as Markdown, LaTeX, R and Python. Files whose
names look private, lines that look like a password or key, and files that
are only online (in Dropbox or iCloud) are skipped. With nothing to go on
beyond a short title, the box stays empty.

All of this stays on your Mac: Agenda contacts only Ollama on this computer,
and leaves out the models Ollama runs in its cloud.

## How to turn it on

Turn on **Start with Claude or Codex** first. Then open **Settings** and
switch on **Suggest instructions** under **Labs**. The choice is shared by
every window on this Mac.

## Turning it off

Switch it off in the same place. The Instructions box goes back to being an
ordinary text box, and Agenda stops contacting Ollama.

## Agent appendix

- **Setting key:** `suggest_instructions` (in `FEATURES`, `features.py`)
- **Kind and default:** `bool`, default `False`
- **Scope:** `board` (stored in the `feature_flags` table)
- **Stage:** `labs`
- **Reading it:** `agendaFeature('suggest_instructions')` in
  `static/index.html`; `features.effective_value(conn,
  'suggest_instructions')` in `main.py`
- **API:** `GET /api/suggest/models` (installed local models and the
  default), `POST /api/todos/<id>/agent-start/suggest` (one suggestion). Both
  are 404 while the switch is off. The second also needs `start_with_agent`.
- **Files touched:** `suggest.py` (new), `main.py`, `features.py`,
  `static/index.html`, `static/tutorial/tutorial.json`,
  `mac/Agenda/scripts/assemble-app.sh` (bundles `suggest.py`),
  `tests/test_suggest.py`, `tests/browser/tutorial_walkthrough.mjs`
- **Data it stores:** nothing in the database. The chosen model is in
  `localStorage`, key `agenda.suggestModel`.
- **Invariants:** connects only to `127.0.0.1:11434`, follows no redirects
  and uses no proxy; asks only models listed as installed and local; never
  writes to the folder; reads at most 60 text files there, two levels deep,
  and follows no symbolic links; a sentence naming a file that isn't in the
  folder or the todo is dropped; nothing is sent, saved or copied unless the
  user accepts it.
- **Off test:** `test_suggest_instructions_off_unchanged` in
  `tests/test_suggest.py`
- **Tutorial:** `web:suggest-instructions`
