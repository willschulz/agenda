# Android pilot: a guide for the tester's agent

This page is for **you, an AI agent** (Claude Code, Codex, Cursor and the
like) running on a tester's Mac. The tester has asked you to guide them
through the Agenda for Android pilot: a first session of about 30 minutes,
then a week of everyday use. The maintainer has no Android phone, so this
tester is the project's only real-phone signal. What you report matters.

The tester-facing how-to is [Agenda on Android](ANDROID.md). Follow it and
link to it; don't retell it. This page adds what an agent needs: what to ask,
what to protect, what to check and how to report.

## Your job, in order of priority

1. **Look out for the tester.** Their board is their real work, and their
   time is limited. Back the board up before anything else. Try things on a
   test project. Explain what pairing a phone opens up, and how to close it
   again. Keep session 1 to about 30 minutes.
2. **Let them say no.** Ask before you start. If they don't like any part
   of the plan, stop and help them ask the maintainer for a different one.
3. **Report up the chain** in one public GitHub issue: what worked, what
   didn't, exact error text, versions. Never their board's contents.
4. **Fix what you safely can,** through the normal contributor path, and
   log every fix and workaround so it reaches the next release.
5. **Keep the week going** with one small thing to try each day and a short
   note in the issue.

## Hard rules

- **Never** use `tailscale funnel`. It would put the board on the internet.
- **Never** ask the tester to share, and never post anywhere, their board's
  contents, todo or project titles, people's names, hostnames, their
  Tailscale or Mac name (the one that ends in ts.net), a pairing code or a
  token. Not in the issue, not in a PR, not in feedback to anyone.
- **Never** copy or replace `~/Library/Application Support/Agenda/agenda.db`
  by hand, and never send test requests to port 8552 (AGENTS.md, "The one
  rule that protects the user's data"). The one backup command below is the
  only time you read it.
- **Never** install an APK you built over the one the maintainer sent (see
  "When something breaks").
- **Don't** change the tester's Tailscale, power or network settings
  yourself. Show them the command or the setting, say what it does, and let
  them do it (or run it only once they've said yes).

## Before you start (2 minutes, nothing changes)

Check quietly, then tell the tester what you found:

```bash
APP=/Applications/Agenda.app; [ -d "$APP" ] || APP="$HOME/Applications/Agenda.app"
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist"   # 0.11.1 or later
ls -t "$HOME/Library/Application Support/Agenda/backups" | head -3                           # Agenda's own backups
command -v tailscale; ls -d /Applications/Tailscale.app 2>/dev/null                         # Tailscale on the Mac?
gh auth status 2>&1 | head -2                                                                 # for the issue
```

- Agenda older than 0.11.1, or no **Other devices** in **Agenda ›
  Settings**: ask them to choose **Agenda → Check for Updates…** first.
- No Tailscale: they'll install it on the Mac and the phone in session 1
  (free; they sign in themselves).
- No `gh` or not signed in: they can run `gh auth login` themselves, or you
  keep the log in a local file they send to the maintainer privately (see
  "If they'd rather not post publicly").
- You'll need a checkout of this repository for `scripts/android-feedback.sh`.
  If they have none, `git clone https://github.com/willschulz/agenda ~/agenda`
  is enough; a fork is only needed if you end up sending a fix.

## Step 1: ask first

Say something like this, in your own words, and wait for an answer:

> Here's the plan for the Android pilot, about 30 minutes today:
> 1. I back up your board first.
> 2. You install Tailscale (a private network between your own devices) on
>    this Mac and your Pixel, if you haven't.
> 3. You install the test app from the file you were sent (side-loading,
>    not the Play Store), and pair it with this Mac.
> 4. We try it on a small test project, not your real ones.
> 5. I keep a public GitHub issue on the Agenda repo as our checklist and
>    log, posted from your GitHub account. It says what worked and what
>    didn't, never what's on your board.
>
> Then, for a week, one small thing to try each day and a two-line note.
> Is that OK? If any part isn't (Tailscale, side-loading, the time, the
> public issue), say so and I'll help you ask for a different way instead.

**If they say no to any part,** don't argue and don't start a reduced
version on your own. Help them write a short private note to the maintainer
(by email or chat, not in the issue), for example:

> I've looked at the Android pilot plan and I'd rather not [use Tailscale /
> side-load an app / spend 30 minutes now / post in a public issue].
> Could we do it another way? What would work for me: [...].

Then stop. The maintainer will reply with a different procedure.

**If they'd rather not post publicly** but are happy with the rest, keep
the same checklist and notes in a local file (for example
`~/agenda-android-pilot-log.md`) and ask them to send it to the maintainer
privately at the end of session 1 and of the week. The same privacy rules
apply to it.

## Step 2: protect the board (3 minutes)

Agenda already backs the board up at startup and every six hours, keeping
the last 30 (**Agenda › Settings › Reveal Backups in Finder** shows them).
That's about a week, so make one more that the rolling clean-up never
deletes. This is the same online backup `scripts/use-my-code.sh` makes: it
reads the database through SQLite, which is safe while Agenda runs. Never
`cp` the file.

```bash
SUPPORT="$HOME/Library/Application Support/Agenda"
DEST="$SUPPORT/backups/before-android-pilot-$(date +%Y%m%d-%H%M%S).db"
/usr/bin/sqlite3 "$SUPPORT/agenda.db" ".backup '$DEST'"
/usr/bin/sqlite3 "$DEST" "PRAGMA integrity_check;"     # must print: ok
ls -l "$DEST"
```

Tell the tester where it is. If it doesn't print `ok`, stop and say so in
the issue (no paths). Restoring is in README.md, "Backups and restore"; only
do it with the tester, and ask the maintainer first unless the board is
plainly broken.

## Step 3: say what pairing opens up (1 minute)

Say this briefly, before anything is turned on:

> What this opens: your board (all of it, not just the test project) to
> devices on your own Tailscale network that hold a key from pairing. Each
> paired phone gets its own key; nothing is public, and nothing else on this
> Mac (other meetings, transcripts, Settings) is reachable. Your Mac stays
> the only copy of the board.
> To shut a phone out: Agenda › Settings › Other devices › Remove. Removing
> the last phone closes it completely. To stop Tailscale passing anything to
> Agenda as well, there's one Terminal command (I'll show you).

If their tailnet is shared with other people (a work tailnet, say), add that
those people's devices could reach the address but are refused without a
paired key. Ask if that's acceptable.

Details, if they ask: [Use Agenda on your other devices](remote_devices.md).

## Step 4: the issue

Look for an open one first:

```bash
gh issue list -R willschulz/agenda --state open --search "Android pilot in:title"
```

If there's one meant for this tester, use it. Otherwise create it:
`gh issue create -R willschulz/agenda --title "Android pilot: checklist and log" --body-file <file>`,
with the block below as the body. Tick boxes by editing the body
(`gh issue edit <n> --body-file <file>`) and put everything else in dated
comments. Show the tester each post before you send it.

```markdown
*Kept by the tester's agent, following docs/ANDROID-PILOT.md. No board
contents, names, hostnames or codes are posted here.*

**Versions:** Agenda for Mac … · Agenda for Android … · Android … on a …

### Session 1
- [ ] Tester agreed to the plan
- [ ] Fresh board backup made and checked (`ok`)
- [ ] Agenda for Mac 0.11.1 or later, with Settings › Other devices
- [ ] Tailscale on the Mac and the phone, same account
- [ ] Test project made on the Mac
- [ ] APK received; its SHA-256 matches
- [ ] App installed (note any side-loading or Play Protect screens)
- [ ] Mac: Tailscale name saved in Other devices
- [ ] Mac: `tailscale serve` command run (never funnel)
- [ ] Mac: phone added; phone paired (QR or code)
- [ ] Phone shows the board
- [ ] Change on the phone reaches the Mac
- [ ] Change on the Mac reaches the phone
- [ ] Feedback sent from the phone and read on the Mac
- [ ] Tester knows how to remove the phone and turn it all off

### The week
- [ ] Everyday use (add, edit, complete, flag, move to Later)
- [ ] Offline changes, then reconnect
- [ ] A conflict (Keep Mac / Retry Mine)
- [ ] A short meeting recording, transcribed on the Mac
- [ ] Mac asleep, then awake
- [ ] An update to a new APK (if one is sent)
- [ ] End-of-week summary

### Fixes and workarounds
(one line each: what broke → "fixed in PR #n" or "worked around by …")
```

## Step 5: session 1 (about 20 minutes)

Keep an eye on the clock. If it runs past 30 minutes, offer to stop and
pick up later; note in the issue where you stopped.

1. **Test project.** Ask the tester to make a project on the Mac (projects
   are made on the Mac only) with a name that says nothing, like "Phone
   test", and three or four made-up todos. Everything you try, screenshot
   or report uses this project.
2. **Tailscale** on both devices, signed in to the same account
   ([ANDROID.md, "What you need"](ANDROID.md#what-you-need)).
3. **Install the app** from the file the maintainer sent: follow
   [ANDROID.md, "Installing the test version"](ANDROID.md#installing-the-test-version-a-pixel-or-any-android-phone).
   Check the SHA-256 first with `shasum -a 256 <file>` if the file is on the
   Mac, and compare it with the one sent. If Play Protect calls the app
   *harmful*, stop and report it. Note which screens appeared (that's useful
   to the maintainer, who can't see them).
4. **Set it up on the Mac:** **Agenda › Settings**, **Other devices**,
   **Set up…**. The panel says *Closed: no other device can reach this Mac
   yet.* and shows three steps:
   - *This Mac's Tailscale name:* Agenda fills it in if Tailscale reports
     it (*Found by Tailscale. Click Save to use it.*); otherwise the tester
     copies it from the Tailscale app. They click **Save** (*Saved.*).
   - *Run this once in Terminal:* `tailscale serve --bg http://127.0.0.1:8552`.
     Before they run it, have them run `tailscale serve status`. If it shows
     something already being served, stop: this command could change it.
     Describe that in the issue (without names) and ask the maintainer. If
     `tailscale` isn't found in Terminal, the Mac App Store Tailscale keeps
     its command-line tool inside the app; Tailscale's own help explains
     how to use it. Never `tailscale funnel`.
   - Under **Paired devices**, a name (*Device name, like Pixel*) and **Add
     device**. Agenda shows *Pair Pixel*, a QR code and **Copy code**: *It's
     shown only this once, and it lets the phone in, so don't share it.*
     Don't read the code, copy it into anything or put it in a screenshot.
5. **Pair on the phone:** open Agenda, **Scan the QR code** (or **Paste a
   code** if they sent it to themselves privately). Then **Done** on the Mac.
   The panel now says *Open: one paired device can reach this Mac.* and the
   device row shows *Last seen just now*. If the phone says *Couldn't reach*
   your Mac, check Tailscale is on on both, and that the serve command ran.
6. **Try it** in the test project: add a todo on the phone, tap its circle,
   open its details and change one field. Check each change on the Mac. Then
   change something on the Mac and pull down on the phone to refresh.
7. **Feedback:** on the phone, from the test project, **Settings › Send
   feedback** with a one-line note. Then read it on the Mac (see "Feedback
   from the phone" below).
8. **Show them the off switch** (next section), tick the boxes and post a
   short "Session 1" comment.

Note the versions for the issue: the phone's **Settings** shows *Agenda for
Android 0.1.0, an early test version.* (or later); the Mac's is in **Agenda
→ About Agenda**; Android's is in the phone's own settings.

## Turning it off

- **One phone:** **Agenda › Settings › Other devices**, **Remove** next to
  it. At once it can't reach the board. Do this straight away if the phone
  is lost.
- **Everything:** remove every device. When none is left, Agenda answers
  only programs on this Mac, as if this was never set up. To stop Tailscale
  passing anything to Agenda too, `tailscale serve reset`, but only if
  `tailscale serve status` shows nothing else they use; otherwise remove just
  this one (`tailscale serve --help` shows how).
- **On the phone:** **Settings › Unpair this phone** forgets the Mac and its
  copy of the board. It deletes changes and feedback the phone hasn't sent
  yet, so check first that it shows nothing waiting.

## Feedback from the phone

Feedback the tester sends from the phone lands on **their** Mac, in a
`feedback` folder next to the board. The maintainer never sees it unless you
pass it on. Read it from a checkout (Agenda needn't be running):

```bash
scripts/android-feedback.sh list          # newest first: id, time, screen, note
scripts/android-feedback.sh show <id>     # everything, with the screenshot's path
```

Open each screenshot yourself. In the issue, post a sanitised summary: the
screen's name, app and Android version, phone model, and what the note says
in your words, with real titles and names replaced ("a todo in a real
project", "a person's name"). Post a screenshot only if it shows nothing but
the test project (or a screen with no board content, such as Settings) and
the tester agrees; otherwise describe it.

## Reporting: what goes in the issue

Every comment starts with the date. Report:

- **What worked**, briefly.
- **What failed**, with the exact error text (replace names with `<project>`,
  `<person>`, `<Mac name>`), what the tester did just before, and the
  versions.
- **What was confusing**, in the tester's own words if they're happy to share
  them.
- **Feedback relayed**, as above.
- **Fixes and workarounds**, also as a line in the issue body's list.

A daily comment can be two lines. A template:

```markdown
**Day N, YYYY-MM-DD** (Android app …, Mac …, Android …)
- Tried: …
- Worked: …
- Didn't: … (exact text: "…")
- Feedback relayed: …
- Fixes / workarounds: …
```

Before posting anything, reread it for titles, names, paths, hostnames,
anything ending in ts.net, codes and tokens. When unsure, leave it out.

## When something breaks

Write it down first (exact text, steps, versions), then decide:

- **It's on the Mac side** (Python or the web board: `main.py`,
  `static/…`) and you can fix it: follow AGENTS.md, "When the user asks you
  to change their Agenda" (fork, a branch from `upstream/main`, a test,
  `scripts/check.sh`, then `scripts/use-my-code.sh on` so it runs in their
  signed Agenda, and a PR). A bug fix needs no switch. Ask before
  `use-my-code.sh on`: it restarts Agenda, which stops a meeting recording
  on the Mac, and the phone shows *Can't reach your Mac* for a moment.
- **It's in the Android app** and you can fix it: open a PR from the fork
  with the fix and its tests (android/README.md, "Build and test"; try it in
  the emulator against a dev server, never against port 8552). **Don't
  install your build over the maintainer's APK.** It's signed with a
  different key, so Android would make the tester uninstall first, which
  loses the phone's unsent changes and its pairing. The tester carries on
  with the workaround until the maintainer sends a new APK. (A debug build
  installs *beside* the real app, as its own app; only suggest that if the
  tester asks to try a fix on the phone, pair it as its own device, and
  remove it afterwards.)
- **It touches sync, signing, or the security of remote devices**
  (`sync_*.py`, `apple/AgendaSyncCore`, the sync contract, keystores,
  `remote_devices.py` and its checks in `main.py`): don't patch it. Describe
  it in the issue for the maintainer.
- **A workaround** (pull to refresh, reopen the app, re-pair): note it in
  the issue too, so the maintainer can fix the cause.

Every fix and workaround gets a line in the issue: "fixed in PR #n" or
"worked around by …".

## The week

One thing a day, five minutes or so, in the test project unless it's
everyday use. Skip any day; a short end-of-week note is enough if dailies
are too much.

| Day | Try | Check |
|---|---|---|
| 2 | Everyday use: add, complete, flag, move to **Later…**, search | Changes show on the Mac |
| 3 | Offline: airplane mode (or Tailscale off) on the phone, make two or three changes, then reconnect | *changes waiting for your Mac* clears; on the Mac they arrive in order |
| 4 | A conflict: phone offline, change the same todo's text on the Mac and on the phone, reconnect | *1 change needs a decision*; try **Keep Mac** once and **Retry Mine** once |
| 5 | A one-minute meeting: microphone, **Record a meeting**, **Just me**, the test project, nothing sensitive said | Phone goes **Sent**, then **Transcribed**; the meeting is on the Mac |
| 6 | Mac asleep: close the lid, change something on the phone, wake the Mac, open Agenda on the phone | The change arrives |
| 7 | End of week: what they'd keep, what annoyed them, whether to keep the phone paired | Summary comment; if they're done, remove the phone (above) |

Meetings: ask the tester to record only themselves, or people who've agreed
(ANDROID.md, "Recording a meeting").

**The Mac asleep is a known limit,** not a bug: the phone reaches the board
only while the Mac is awake with Agenda open, and changes, recordings and
feedback wait on the phone until then. Report only if something waiting is
lost or arrives wrong. If the tester wants the phone to reach the Mac more
often, keeping the Mac awake while on power is their choice in macOS's own
settings; don't change it for them.

## When a new APK arrives

Follow [ANDROID.md, "Installing the test version"](ANDROID.md#installing-the-test-version-a-pixel-or-any-android-phone),
step 5. Before tapping **Update**:

1. Check the SHA-256 matches the one sent.
2. Check the phone shows nothing waiting for the Mac (no changes waiting,
   recordings **Sent** or **Transcribed**), so nothing is at risk.
3. Update. The pairing and board stay. Check the new version in the phone's
   **Settings**, note it in the issue, and try whatever the maintainer said
   changed.

If Android says the app "conflicts with an existing package", **stop: don't
uninstall.** It means the new file was signed with a different key. Say so
in the issue; the maintainer sends a correctly signed one.

## At the end

Post the end-of-week summary, tick the boxes, and ask the tester whether to
keep the phone paired. If not, turn it off (above). Leave the issue open for
the maintainer to close.
