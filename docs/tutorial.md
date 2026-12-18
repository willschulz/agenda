# Learn Agenda: keeping the tutorial in step with the app

Agenda teaches itself with **Learn Agenda**, a hands-on tutorial: a card
rings the real control and waits until the person uses it. There are two:

| Client | Steps (data) | Engine | Walkthrough test |
|---|---|---|---|
| Board (browser and Mac app) | `static/tutorial/tutorial.json` | `static/tutorial/tutorial.js` | `tests/browser/tutorial_walkthrough.mjs` |
| iPhone | `ios/Sources/Tutorial/tutorial-chapters.json` | `ios/Sources/Tutorial/` | `ios/UITests/TutorialWalkthroughUITests.swift` |

A tutorial step that names a button, label or shortcut the app no longer
has is a bug, the same as a failing test. So every change someone can see
comes with its tutorial, in the same pull request.

## The rule

Every pull request does one of these:

1. **Teaches what it adds or changes.** A new or changed control, label,
   shortcut or flow gets a new or updated tutorial step, written in the same
   words the screen uses.
   - A **feature switch** (`features.py`) gets a short chapter of its own,
     marked `"feature": "<key>"`. Settings shows **Show me** next to the
     switch's **Learn more** once it's on, and that opens the chapter. Name
     it in the switch's `tutorial=` (`"web:<chapter>"`) and on the doc page's
     `**Tutorial:**` line. Two to five steps is plenty.
   - A **fix or a change to existing behavior** updates the steps of the
     main chapters it touches, or adds one (`"web:<chapter>.<step>"`).
2. **Or says why it needs none:** "No tutorial needed: tests only", or
   tooling, or an internal fix with nothing new on screen. For a switch, put
   the reason in `no_tutorial=` and on its doc page's `**Tutorial:**` line
   (`none: <why>`).

**Changing something a step points at updates that step in the same PR.**
Before you rename, move or remove an element, search both step files for its
id, its class, and its on-screen words:

```bash
rg -n 'meetings-btn|Mark sensitive' static/tutorial/tutorial.json ios/Sources/Tutorial/tutorial-chapters.json
```

**Can't write the tutorial yourself?** Say so in the PR. The maintainer's
agent writes it before merging: a contribution is never merged without one.

## What CI checks for you

`tests/test_tutorial_sync.py` (part of `scripts/check.sh`) fails when:

- a board step points at an id, class or `data-*` attribute that is no
  longer in `static/index.html` or `tutorial.js` (its `anchor`, extra rings,
  and the selectors its conditions and `onStart` use);
- an iPhone step names an anchor that isn't a `TutorialAnchorID`, or an
  anchor is declared but no view attaches it any more;
- an iPhone step has a field the app doesn't read (a typo is otherwise
  silently ignored), waits for an event nothing emits any more, or runs an
  `onStart` action no screen registers;
- a feature switch names neither `tutorial=` nor `no_tutorial=`, its
  reference names a chapter or step that doesn't exist, its doc page's
  `**Tutorial:**` line is missing or disagrees, or a feature chapter belongs
  to no registered switch.

`tests/test_tutorial_content.py` checks each step's shape and that the
browser walkthrough has an action for every step that waits.

These checks catch a step pointing at something that's gone. They can't tell
whether the words still match the screen. Only playing it does that.

## Writing a step (board)

A chapter has `id`, `title`, `summary`, `wrapUp` and `steps`. A step:

| Field | Meaning |
|---|---|
| `id`, `title`, `body` | Required. `body` may use `<b>` and `<kbd>`. |
| `anchor` | CSS selector of the control to ring. Placeholders such as `{proj:@top}` or `{made:todo1}` are listed at the top of `tutorial.js`. |
| `doThis` + `completeOn` | For a step that waits: what to do, and how the tutorial knows it's done (`api:`, `appear:`, `gone:`, `js:`, `event:`). Look-only steps have neither and show **Next**. |
| `show` | `{"do": "click"}` (or `type`, `drag`, `hold`, `key`) for the **Show me** demo. |
| `onStart` | Run before the step: `close`, `top`, `settings`, `scroll:<css>`, `click:<css>` (open what the step is about), `focus`, `zoom:<n>`, … |
| `when` | A JS condition; the step is skipped when false. |
| `missingHint` | What to say when the target isn't on screen (no meetings yet, say). |
| `also`, `keepClear`, `placement`, `padding`, `still`, `allowOutside` | Extra rings, what the card must not cover, and layout. |

Copy the closest existing step and change it. Every step that waits needs an
action in `ACT` in `tests/browser/tutorial_walkthrough.mjs`; a feature
chapter that needs something on a fresh board (a meeting, say) also gets a
`FEATURE_SETUP` entry there.

On iPhone, steps name anchors from `TutorialAnchorID` (`TutorialModel.swift`)
that views attach with `.tutorialAnchor(...)`; a new anchor is added to both,
and a step that needs more than a tap gets a case in `act(_:)` in
`TutorialWalkthroughUITests`. A step about something only some boards
show (the sample board's banner, a todo's number once the Mac has sent it)
names it in `onlyIfPresent` and is skipped where it isn't drawn;
`skipIfVisible` does the opposite. The walkthrough plays the tour on both
the preview board and Try a sample board, so such a step is seen on one of
them.

## Check it by playing it

```bash
node tests/browser/tutorial_walkthrough.mjs /tmp/agenda-tutorial-shots
```

It needs Node 22 and Chrome. It starts its own server on a free port with a
throwaway board, plays every chapter as a person would (feature chapters
too, from **Show me**), and saves a screenshot per step. It never touches
your own board or your meeting folders.

A green run isn't the end. **Look at the screenshots of every step you
added or changed** and check:

- the card doesn't cover the control the step teaches, or the result of
  doing it;
- only the thing to click, drag or type pulses (look-only steps get a steady
  ring);
- the card doesn't collide with bars, dialogs or notices;
- the words match what's on screen, and don't assume default row or project
  names.

Fix what you find before opening the PR, and put a screenshot of a new step
in the PR description.
