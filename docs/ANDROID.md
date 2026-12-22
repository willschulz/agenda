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
  the person running the test, not from the Play Store. See "Installing the
  test version" below.

## Installing the test version (a Pixel, or any Android phone)

Installing an app from a file instead of the Play Store is called
"side-loading". It takes a minute the first time. The exact words on screen
differ a little between Android versions; the steps don't.

1. **Get the file** onto the phone: the person running the test sends you a
   file named like `agenda-android-0.1.0-2.apk`, with a long code called its
   SHA-256. Save the file to the phone (from email, a chat app, or Google
   Drive, say) and open it from the notification or the **Files** app.
2. **Allow installs from there.** The first time, Android says that for your
   security the phone isn't allowed to install unknown apps from this source.
   Tap **Settings**, turn on **Allow from this source** for the app you opened
   the file with (Files, Chrome, Gmail…), then go back. You can turn it off
   again afterwards.
3. **Install.** Tap **Install**.
4. **Play Protect** may then say it hasn't seen this app before, or suggest
   scanning it. That's expected for an app that isn't in the Play Store:
   choose **Install anyway** (on some phones it's under **More details**), or
   let it scan and then install. If it says the app is *harmful*, stop and tell
   the person running the test.
5. **Updates** come the same way: open the new file and tap **Update**. Your
   pairing and board stay. If the phone says the app "conflicts with an
   existing package", the new file was signed differently (a debug test build,
   usually): uninstall Agenda first (Settings › Apps), then install it, and
   pair again.

To check the file is the one you were sent: on a Mac, `shasum -a 256` followed
by the file's path prints its SHA-256; it should match the code you got with it.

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
- **Settings** (the gear) shows which Mac you're paired with and when the
  phone last heard from it, light or dark appearance, and **Unpair this
  phone**.

## When your Mac is away

If your Mac is asleep, off, or Tailscale isn't on, the board says so and
shows what your Mac had when the phone last reached it. Changes you make wait
on the phone ("1 change waiting for your Mac") and go when your Mac is back,
in the order you made them. Keep Agenda open for a moment once you're back
in reach; it checks every 30 seconds while it's open, and right away when
the phone's network comes back.

## When a change needs a decision

If you change a todo on the phone and someone (or you, on the Mac) changed
the same thing on the Mac first, the Mac keeps its version and the phone
shows **1 change needs a decision**. Tap it to see what the Mac kept and what
you wanted, then choose **Keep Mac** (drop your change) or **Retry Mine**
(send yours again on top). Changes to different parts of a todo don't clash:
the phone and the Mac can each change something different at the same time.

## Sending feedback

While Agenda is being tested, tell us what you find straight from the phone:

- **Settings › Send feedback**: write what happened, what you expected, or
  what you'd like. It attaches a picture of the screen you opened Settings
  from (switch **Include a screenshot** off if you'd rather not), and says
  which screen it was, the app's version and the phone's model.
- **After a screenshot** (Android 14 and newer): take one as usual (power and
  volume down) and Agenda offers, at the top of the screen, to send that
  screen as feedback. Turn the offer off in **Settings › Offer it after a
  screenshot**. Agenda never sees your screenshot itself; it takes its own
  picture of its own screen, and only when you tap **Send…** and then
  **Send**.

Feedback goes to your Mac and nowhere else, over the same private connection
as your board. If your Mac can't be reached, it waits on the phone and goes
when it's back. On the Mac it's kept in a `feedback` folder next to your
board, where the person running the test (or their agent, with
`scripts/android-feedback.sh`) reads it. Unpairing deletes any that hasn't
been sent.

## Unpairing

**Settings › Unpair this phone** makes the phone forget your Mac and its copy
of the board. Your board on the Mac isn't touched. To stop the phone reaching
your Mac completely, also remove it in Agenda's Settings on the Mac.

## What's not there yet

- Meetings (recording on the phone) are coming next.
- Adding notes, creating projects and dragging todos to reorder are Mac-only
  for now (use Move up / Move down on the phone).
- The phone only syncs while the app is open.
