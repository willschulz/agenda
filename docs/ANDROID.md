# Agenda on Android (early test version)

Agenda for Android shows your board on an Android phone and lets you change
it there. It's an early test version: it works, but expect rough edges, and
tell us what you find.

Your board stays on your Mac. The phone keeps a copy so it can show the
board, and sends your changes to your Mac over Tailscale, your own private
network. Nothing goes anywhere else: no Google services, no analytics, no
cloud copy.

## What you need

- A Mac running Agenda, with **Use Agenda on your other devices** available
  in **Agenda › Settings › Labs**.
- Tailscale on the Mac and on the phone, signed in to the same account.
- An Android phone running Android 12 or newer.
- The app itself. While it's in testing, you get it as a file (an APK) from
  the person running the test, not from the Play Store.

## Set it up

1. **On your Mac,** open **Agenda › Settings › Labs** and turn on **Use
   Agenda on your other devices**. Follow its steps: it shows the command
   that lets Tailscale reach Agenda, and your Mac's Tailscale name (it ends
   in ts.net).
2. **Add this phone** there. Agenda shows a QR code and a code you can copy.
3. **On the phone,** open Agenda and choose **Scan the QR code** (it asks to
   use the camera), or **Paste a code** if you sent yourself the copied code.
4. The phone checks it can reach your Mac and shows your board.

The code works once: it holds this phone's own key to your Mac. If you lose
it, add the phone again on the Mac.

## Using it

- **The board** shows your rows and project cards, like the Mac. Tap a card
  to open the project. Pull down to refresh.
- **In a project,** type in **Add todo…** to add one at the top. Tap a todo's
  circle to move it along: open, working, done. Tap its text for details:
  text, status, blocker, effort, deadline and who's responsible. Touch and
  hold a todo for more: flag it, mark it for review, move it up or down,
  indent it under the one above, move it to **Later…**, copy it, or delete it.
- **Notes** on a todo show in its details. For now you add notes on your Mac
  (or with an agent), not on the phone.
- **Search** (the magnifying glass) finds projects and todos on this phone's
  copy.
- **Meetings** (the microphone) records meetings for your Mac to transcribe
  (see below).
- **Settings** (the gear) shows which Mac you're paired with and when the
  phone last heard from it, light or dark appearance, two meeting choices,
  and **Unpair this phone**.

## Recording a meeting

Ask the people in the room before you record.

1. Tap the **microphone** at the top of the board, then **Record a meeting**.
2. Fill in what you know: a title, the project, who's there (**Just me**,
   **One-on-one** or **Group**, and their names), and **Sensitive** if it is.
   You can change all of this before, during or after the recording.
3. Tap **Record**. The first time, the phone asks to use the microphone and
   to show notifications. Recording carries on with the screen off; the
   notification shows how long it's been going and has Pause and Stop.
4. Tap **Stop** when you're done.

A phone call pauses the recording and it carries on by itself afterwards;
so does another app taking over the microphone or the sound for a moment.
Each pause is noted in the meeting's notes on your Mac. If the phone gets
very low on storage, it stops and keeps what it has. If the app is closed
or the phone restarts mid-recording, everything up to then is kept.

**What happens to the audio.** The recording stays on the phone, in
Agenda's own storage that other apps can't read, until your Mac has it. The
phone sends it to your Mac over Tailscale, and nowhere else. Your Mac files
it with your other meetings, tagged to the project you chose, and Agenda for
Mac transcribes it with the same on-device transcription it uses for its
own recordings (it checks for new ones every few minutes while it's open).
Once the transcript is done, the phone deletes its copy of the audio; your
Mac keeps its copy. If you'd rather keep audio on the phone too, turn on
**Settings › Keep audio after it's transcribed**.

The **Meetings** list shows where each one is: **Recording**, **Waiting for
your Mac**, **Uploading**, **Sent** (your Mac has it), **Transcribed**. You
can delete a recording from the phone at any time; if your Mac doesn't have
it yet, the phone warns you first.

## When your Mac is away

If your Mac is asleep, off, or Tailscale isn't on, the board says so and
shows what your Mac had when the phone last reached it. Changes you make wait
on the phone ("1 change waiting for your Mac") and go when your Mac is back,
in the order you made them. Meeting recordings wait too, and go by
themselves when the phone can reach your Mac, even if the app is closed. Keep Agenda open for a moment once you're back
in reach; it checks every 30 seconds while it's open, and right away when
the phone's network comes back.

## When a change needs a decision

If you change a todo on the phone and someone (or you, on the Mac) changed
the same thing on the Mac first, the Mac keeps its version and the phone
shows **1 change needs a decision**. Tap it to see what the Mac kept and what
you wanted, then choose **Keep Mac** (drop your change) or **Retry Mine**
(send yours again on top). Changes to different parts of a todo don't clash:
the phone and the Mac can each change something different at the same time.

## Unpairing

**Settings › Unpair this phone** makes the phone forget your Mac and its copy
of the board. Your board on the Mac isn't touched. To stop the phone reaching
your Mac completely, also remove it in Agenda's Settings on the Mac.

## What's not there yet

- Transcripts are read on your Mac; the phone shows only that a meeting
  was transcribed. Joining a recording another device is making isn't
  possible from the phone.
- Adding notes, creating projects and dragging todos to reorder are Mac-only
  for now (use Move up / Move down on the phone).
- The phone only syncs while the app is open.
