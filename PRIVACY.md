# Agenda privacy policy

Agenda (the Mac app, and Agenda for iPhone and iPad) is built so that your
board stays yours. There is no Agenda account, no Agenda server and no
analytics. The developer never receives your data.

## What stays on your device

- **Your board** (projects, todos, notes, settings) lives in a database on
  your Mac. The Mac is the master copy.
- **Meeting recordings** are recorded, transcribed and split into speakers on
  the device that made them. Audio is never sent to the developer.
- **The local API and agent tools (MCP)** listen only on your own Mac
  (`127.0.0.1`). Nothing outside your Mac can reach them.
- **AI usage tracking**, if you turn it on, reads token counts from AI tools'
  log files on your Mac. It stores counts, not prompt text, and keeps them on
  your Mac.

## What leaves your device, and only when you choose

- **iPhone and iPad sync** (off unless you turn it on, under Settings → This
  Mac → Sync with iPhone and iPad) keeps a copy of your board and meeting
  recordings in **your own private iCloud database**. Only your Apple ID can
  read it. Apple stores it under Apple's privacy policy; the developer can't
  see it. Turning sync off stops it and deletes nothing.
- **Shared meetings** (a Labs feature, off by default) let two people in the
  same room join one meeting by QR code. With both people's consent, the
  phones exchange encrypted transcripts directly over the local network.
  Audio is never shared, and nobody's board is shared.
- **Your own AI agent.** If you connect an AI agent (for example Claude Code)
  to Agenda, that agent can read and change your board and meetings, and it
  sends what it reads to the AI provider you chose, under that provider's
  terms. Agenda does not do this on its own.
- **Report a Problem** opens a prefilled issue on GitHub in your browser. You
  see everything before you submit it, and logs are never attached
  automatically.

## Network requests Agenda makes by itself

- **Update checks** (Mac): Agenda checks
  `willschulz.github.io/agenda-releases` for new versions and downloads
  updates from GitHub. GitHub sees your IP address, as with any web request.
- **One-time model downloads:** speech recognition models come from Apple,
  and the speaker-separation models download once from Hugging Face. No
  audio or board content is sent with these downloads.

That's the complete list. Agenda contains no advertising, tracking or
analytics code.

## Children

Agenda isn't directed at children and collects no data about anyone.

## Changes and contact

Changes to this policy are made in this file, so its history is public.
Questions: open an issue at
<https://github.com/willschulz/agenda-releases/issues>.
