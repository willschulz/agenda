# Agenda on your iPhone

Agenda for iPhone and iPad shows your Agenda board and lets you change it
when you're away from your Mac. It syncs through your own private iCloud, so
there's no account to make and nothing goes to the developer. Your Mac stays
the master copy.

The iPhone app is in testing, so it comes through Apple's TestFlight app
rather than the App Store.

## What you need

- A Mac with Apple silicon (M1 or later) on macOS 14 Sonoma or later.
- An iPhone or iPad on iOS 17 or later.
- The same Apple ID signed in to iCloud on both.

## Set it up

1. **Update Agenda on your Mac to 0.11.0 or later.** Open Agenda, then
   choose **Agenda → Check for Updates…** from the menu bar and install the
   update. If you don't have Agenda yet, download it from the
   [download page](https://willschulz.github.io/agenda-releases/).
2. **Turn on sync on the Mac.** Open Settings (⌘,), find **This Mac**, and
   turn on **Sync with iPhone and iPad**. It's off until you turn it on.
3. **Install TestFlight** on your iPhone from the App Store. It's Apple's
   free app for trying apps before they're released.
4. **Get Agenda in TestFlight.** Open the invitation email or the TestFlight
   link you were sent, on the iPhone, and follow TestFlight's steps to
   accept and install Agenda.
5. **Open Agenda on the iPhone.** After the first sync your projects and
   todos appear. The first time, your Mac has to upload your whole board, so
   give it a few minutes with Agenda open on the Mac. A large board can take
   longer, because Apple slows down big first uploads and Agenda waits and
   carries on by itself.

That's it. From then on, changes go both ways whenever both apps have been
open and online. The phone keeps a copy, so you can read your board offline.
Pull down on the board to check for changes right away.

## "Waiting for your Mac"

The iPhone shows this when it can't find a board in your iCloud yet. Usually
one of these is the reason:

- The first upload from your Mac is still going. Leave Agenda open on the
  Mac for a few minutes.
- **Sync with iPhone and iPad** is off on the Mac, or the Mac still runs a
  version older than 0.11.0.
- The Mac and the iPhone are signed in to iCloud with different Apple IDs.
- Agenda on the Mac is closed, or the Mac is asleep or offline.

Pull down on the screen to check again. While you wait, **Try a sample
board** opens made-up projects to try the app on. They stay on the iPhone and
are never synced. When your real board arrives, the banner at the top says
so; tap **Open your board**.

A todo marked "waiting for your Mac" means the change is saved on the phone
and will show on the Mac the next time Agenda there syncs.

## Labs

Some features are still being tried out. On the iPhone they're in
**Settings › Labs** (⋯, then the gear), each off until you switch it on, and
each with a **Show me** tour. They're this iPhone's own choice: the Mac's
Labs switches don't change them. Right now Labs holds one: the
[calendar](features/calendar.md#on-your-iphone).

## Privacy

Your board goes only to your own private iCloud database, which only your
Apple ID can read. The developer can't see it. Turning sync off stops it and
deletes nothing, on the Mac or in iCloud. The full policy is in
[PRIVACY.md](../PRIVACY.md).

## If something goes wrong

- **On the Mac:** Settings (⌘,) → **This Mac** → **Report a Problem…** opens
  a prefilled form in your browser. You see everything before you send it.
  Please leave out private project names and notes.
- **On the iPhone:** send feedback through TestFlight (open the TestFlight
  app and choose Agenda). A screenshot helps.
- If you built Agenda yourself (for example with
  `scripts/install-my-build.sh`), that copy can't sync with the iPhone.
  Install the download from the download page to use the iPhone app. (Your
  agent's changes can still run in the official app; see
  [Start here](START.md).)

---

## Technical appendix (for agents)

This section is for an agent helping someone set this up or work out why it
isn't syncing. Agenda todo 1403.

**Builds that can sync.** Only the official notarized Mac release from
0.11.0 on carries the Production iCloud entitlement for container
`iCloud.com.willschulz.Agenda`. Builds from `install.sh`,
`scripts/install-my-build.sh`, `scripts/dev.sh` and the Agenda Sandbox have
no iCloud entitlement; their **This Mac** section says sync is not available
in this build. The official release running a contributor's own code
(`scripts/use-my-code.sh`) keeps its entitlement and syncs normally. The iPhone app from TestFlight (`com.willschulz.Agenda.iOS`)
always uses the Production environment. A Development-signed build reads a
separate database and never sees Production data, in either direction.

Check the installed Mac app:

```bash
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' ~/Applications/Agenda.app/Contents/Info.plist
codesign -d --entitlements - --xml ~/Applications/Agenda.app \
  | plutil -extract com\\.apple\\.developer\\.icloud-container-environment raw -
# Expect 0.11.0 or later, and Production
```

Agenda may live in `/Applications` instead of `~/Applications`.

**The switch.** Settings → This Mac → Sync with iPhone and iPad is stored in
the Mac app's defaults as `AgendaSyncWithiPhone`. It's off for a new
install, and on for a Mac that already has sync state from an earlier build.
Off stops syncing and deletes nothing. Sync needs macOS 14 or later.

**Sync state on the Mac** is in
`~/Library/Application Support/Agenda/CloudKit/`. `engine-state.json`
changes after each successful cycle, so a recent modification time means
sync is running. That folder belongs to one iCloud environment; don't copy
it between Macs or builds.

**First upload.** The Mac uploads every project and todo, then publishes a
manifest the iPhone reads. The iPhone shows the board only once the manifest
is up, so it says "waiting for your Mac to publish" until then. iCloud
throttles large first uploads; the Mac waits for the retry time Apple gives
and continues on later cycles, so a board of a few thousand items can take
several minutes. No action is needed unless the Mac reports a sync error in
Settings → This Mac.

**Don't** read or change the user's real database
(`~/Library/Application Support/Agenda/agenda.db`), and don't delete the
`CloudKit` folder to "reset" sync; ask the user to report the problem
instead. The rules for working on this repository are in
[CLAUDE.md](../CLAUDE.md).
