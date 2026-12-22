# Meeting transcripts (Agenda for iPhone)

Agenda for iPhone can record an in-person meeting, transcribe it on the
phone, separate the speakers, and send the transcript to Agenda on your
Mac, which stores it tagged with its project.

## Using it

1. Open **Meetings** (the waveform button at the top left of the board, or
   **Record a meeting** on a project page).
2. Optional, once: **Settings > Your voice**. Read the passage aloud for
   about 30 seconds. This saves a voice profile so transcripts label you by
   name. Set **Your name in transcripts** too.
3. **Record a meeting**: give a title, pick a project, list who else is
   there, and leave **One-on-one** on for two-person meetings. Tap
   **Record**. Ask the other people first.
4. Put the phone face up between you. You can lock the screen. A phone call
   pauses recording, which resumes when the call ends. ★ bookmarks a moment.
5. **Stop**. Transcription and speaker separation run on the phone: a few
   minutes for an hour. Keep Agenda open; if it's closed, the work restarts
   next time.
6. Check the speakers. If the names are the wrong way round, **Swap the two
   names**. **This is me** fixes and teaches your voice profile. Long-press a
   line to move it to another speaker.
7. With a project chosen and **Send automatically** on, the transcript goes
   to your Mac by itself; otherwise tap **Send to Mac**. The meeting shows
   **Filed on Mac** with the folder once Agenda for Mac has filed it. Edits
   after that can be sent again; the Mac rewrites the same folder.

**Import a recording instead…** on the New meeting screen transcribes an
existing file (a Voice Memo, for example) the same way.

## Where the files go

Agenda for Mac writes `<YYYY-MM-DD>_<title>/` containing `transcript.md`,
`meeting.json` (speakers, turns with timestamps, the transcription engines)
and `audio.m4a` (if **Include audio** is on) in
`~/Documents/Agenda Meetings/` (every meeting gets its own folder there,
whatever its projects). The transcript is also stored in Agenda's database,
tagged with the project chosen on the phone; Agenda suggests other projects
it seems to concern, ranked, in the meeting's dialog (Meetings button on the
board). It adds one project note: "Meeting filed: … Agenda meeting M12, not
yet reviewed", with the opening of the on-device summary.

The first time Agenda for Mac writes to `~/Documents` or a network share,
macOS asks for permission.

## How it works

| Step | Where | What |
|---|---|---|
| Record | iPhone | 16 kHz mono WAV in `Application Support/Meetings/<id>/` (repaired after a crash) |
| Words | iPhone | Apple `SpeechAnalyzer` + `SpeechTranscriber` (iOS 26+), `SFSpeechRecognizer` on-device before that. Attendee and project names are passed as hints. |
| Who spoke when | iPhone | [FluidAudio](https://github.com/FluidInference/FluidAudio)'s offline pipeline: pyannote segmentation, WeSpeaker embeddings, VBx clustering. One-on-ones ask for exactly two voices. |
| Which voice is you | iPhone | Cosine similarity between each voice and your profile (same embedding model). A clear winner is labelled with your name; a close call is left for you. |
| Two similar voices | iPhone | When clustering doesn't separate a one-on-one, 1.5 s windows are re-split into "you / not you", anchored on your profile. |
| Transcript | iPhone | Words go to the speaker whose segment overlaps them most, with corrections at turn edges. |
| Transport | iCloud | A record in the `AgendaMeetings` zone of your private database, apart from the board's sync zone. |
| Filing | Mac | `MeetingInbox` fetches that zone every minute and posts to `POST /api/meetings/import`. |

The iPhone keeps the audio and transcript until you delete the meeting. The
Mac removes the audio from iCloud once it has a copy, by clearing the
record's audio field. Meeting records and their zone are never deleted: the
board's sync engines see every zone and treat deletions as alarms.

## Recording on the Mac, and on several devices at once

Agenda for Mac records too: the round mic button in the board header (or
File ▸ Record a Meeting…, ⇧⌘R) opens its recorder in a popover under the
button, laid out like the iPhone's. Title, project, who's talking and
participants can be changed while recording (the details chip above the
timer). The bundled
`AgendaMeetingHelper` transcribes with the same pipeline as the iPhone and
files the meeting directly, without iCloud. It never downloads the speaker
models; without them, a Mac recording has one speaker.

While one device records, the others offer **Join** in place of Record
(the Mac's recorder, the iPhone's Meetings screen); recording separately
stays available as a small link. Each looks every 15 s while Agenda is
open, and marks it with a red dot on the board's record button (Mac) or
Meetings button (iPhone), so there's no need to open the recorder to find
out. Both recorders show the same scrolling waveform while recording. A joined recording takes the
meeting's title, project, who's talking and participants, and shares its
recording session, so Agenda
lists the recordings as one meeting recorded twice, and the post-meeting
review uses each to settle what the other heard badly. Live recordings
are announced in one iCloud record (`live-recordings`, type
`AgendaLiveRecordings`) with a heartbeat each minute; an entry without a
heartbeat for 3 minutes stops being offered. The voice profile is shared
the same way (`voice-profile`, type `AgendaVoiceProfile`), the newer one
winning, so enrolling on either device labels you on both. Both records
live in the `AgendaMeetings` zone and are never deleted.

### Combining the recordings

When two or more recordings of one meeting are filed (joined, or simply
overlapping by more than half), the Mac combines them, from what was filed
and without changing any of it:

1. **Line up the audio.** Each recording's loudness (10 ms frames) is
   matched against the others' around the offset the clocks suggest; the
   best match gives the offset to a hundredth of a second. If nothing
   matches there (a device clock that is minutes off), the whole meeting
   is searched. A recording that was paused part way sits later after the
   pause: the jump is found from the sound and put back as a gap, so what
   follows still lines up. If the audio doesn't match clearly, the clocks
   are used.
2. **Line up the words.** The transcripts are aligned word by word, only
   matching words within 1.5 s of each other. Most words agree. Where they
   don't:
   - what only one recording heard fills the gap;
   - otherwise the recording nearer the speaker wins: each speaker's level
     above each device's noise floor, over the words both heard alike,
     shows which device sits nearer them;
   - otherwise the one that heard that moment 6 dB more clearly wins;
   - otherwise the passage stays **open**, with every reading kept.

   With three or more recordings, every recording's reading of a disputed
   place is lined up word by word, and each word goes to the reading most
   recordings agree on (two of three), then by the rules above.
3. **Speakers.** Each recording's speakers are matched by the words they
   share, so a recording with speaker separation names the speakers for one
   without (a Mac without the speaker models), and each device's owner keeps
   their own name.

The result (`MeetingCombined`, with Markdown) is stored with the meeting,
shown above its transcript, and given to agents by `get_meeting`. The
post-meeting review reads the combined transcript and asks only about its
open passages. Filing a recording again recombines the group.

A recording dropped on the board without a transcript (Zoom's local
recording is audio and video, no captions) joins in too: the Mac's
meeting helper transcribes its largest audio file like one of its own
recordings (owner's voice profile included), files a `meeting.json` beside
it, and from then on it combines with the iPhone's or Mac's recording of
the same meeting, labelled "Zoom". On a 57-minute two-person meeting the
iPhone and Zoom recordings agreed on 96% of words and left nothing open.

Each transcript carries the recognizer's words with their times
(`words`), so recordings line up word by word. Older iPhone transcripts
have turns only: their words are spread evenly over each turn and matched
within a wider window (8 s instead of 1.5 s). Turns edited by hand keep the
edited text. What one recording heard before another started (or after
it stopped) is simply that recording's, and two speakers who are both a
device's owner with the same name are one person.

## Sharing a meeting with someone else's iPhone (Labs)

With **Settings › Labs › Shared meetings** on, up to six people can each
record the same in-person meeting on their own iPhones: the host shows a
code (**Invite people in the room** while recording), the others scan it
(**Join someone's meeting…**) and agree, and the host lets each in. As each
phone finishes transcribing, its transcript (never audio) goes to everyone
over the local network, encrypted, relayed by the host's phone. Each person
files the others' transcripts as more recordings of the meeting, which
their own Mac combines with everyone named. See
`docs/features/shared_meetings.md` and
`apple/AgendaMeetingCore/SHARED_MEETINGS.md`.

## Marking a meeting sensitive (Labs)

With **Settings › Labs › Sensitive meetings** on, a **Sensitive** switch
joins the meeting's details (before recording, while recording, and on the
meeting afterwards), and marked meetings show **Sensitive** in the list.
The mark travels to the Mac as `sensitive` in the transcript, and the Mac
marks the meeting sensitive there, so an agent reviewing it keeps the
review on the user's own board. A meeting marked here is shared as
Sensitive. See `docs/features/sensitive_meetings.md`, "On your iPhone".

## Privacy

- Audio is transcribed and separated on the iPhone. It goes nowhere unless
  you send it, and then only to your own private iCloud database and Mac.
- Two downloads happen once: Apple's speech model (from Apple) and the
  speaker models, about 30 MB, from Hugging Face
  (`FluidInference/speaker-diarization-coreml`). Neither carries your audio.
- The voice profile is 256 numbers describing your voice, stored only on the
  iPhone.

## Limits

- Speaker separation is automatic and imperfect: check the names, and check
  anything you act on against the audio.
- People who sound alike to the model can merge. The voice profile helps in
  one-on-ones; in groups, move lines by hand or redo separation with the
  right number of people.
- Overlapping speech is attributed to one person.
- Transcription quality depends on distance: keep the phone between
  speakers.

## Testing on a Mac

`apple/AgendaMeetingPipeline` builds a command-line harness that runs the
same pipeline on a Mac (macOS 26 for `SpeechAnalyzer`):

```bash
cd apple/AgendaMeetingPipeline
python3 scripts/make_test_dialogue.py /tmp/dialogue    # synthetic two-voice meeting
swift run meeting-harness /tmp/dialogue/dialogue.wav \
  --enroll /tmp/dialogue/enroll_A.wav --speakers 2 --owner Me \
  --truth /tmp/dialogue/truth.json --owner-truth A --md /tmp/dialogue/out.md
```

It prints the speakers found, the owner match, and the share of words given
to the right speaker. On synthetic voices from different speech engines it
scores 98-99%. Two variants of the same synthetic voice still merge, a
harder case than most pairs of real people.

To try combining, synthesize one meeting as two devices heard it (each near
one speaker, the Mac starting 2.37 s late and drowned out once on the
phone), process both, combine, and score:

```bash
python3 scripts/make_two_device_dialogue.py /tmp/two   # add --far 0.9 for equal distance
# process phone.wav and mac.wav with `agenda-meeting-helper process <job.json>`
# (owner "Sam", attendee "Robin"), then `agenda-meeting-helper combine <job.json>`
python3 scripts/score_two_device.py /tmp/two
```

On this test the combined transcript has 7% word errors against 15% and
20% for the recordings alone, and every line goes to the right speaker; at
equal distance, half the disagreements stay open, as they should.

Unit tests: `swift test` in `apple/AgendaMeetingCore` (alignment, labelling,
combining, Markdown, record codec) and `tests/test_meetings.py` (filing,
combined groups).

In a Debug build in the simulator, launch arguments load a fixture:
`-AgendaOpenMeetings YES -AgendaMeetingFixture /path/to/audio.wav
-AgendaMeetingEnrollFixture /path/to/enroll.wav -AgendaOpenFirstMeeting YES`.
Keep fixtures outside `~/Documents`.

## Meeting files dropped on the Mac board

Drag files or a folder (a Zoom recording folder, a `.vtt` transcript, chat,
notes) onto the board in Agenda for Mac. Onto a project card's header, the
meeting is tagged with that project; anywhere else, Agenda tags the project
the meeting is clearly about, if one stands out. The drop area outlines while
files are over it. The files are copied to `~/Documents/Agenda Meetings/
<date>_<title>/`; the meeting dialog opens with its tags, ranked
suggestions ("Also about?"), and the summary once it's ready. Agenda writes
`summary.md` (overview, decisions, action items, who spoke, file list) and a
note on each tagged project. Zoom folder and file names give the title and
time. The summary comes from Apple's on-device model when Apple Intelligence
is on; without it the note still lists participants and files. Readable
formats: WebVTT/SRT transcripts (Zoom's "Name: text" speaker prefix or
`<v Name>` tags), Zoom's `closed_caption.txt`, Zoom chat files, and
`.txt`/`.md` notes. Audio is kept; it isn't transcribed. To give the
reviewing agent Zoom's own summary and next steps, paste them into a `.txt`
file and drop it with the recording.

### Video: the screens are kept, the video goes

A video (`.mp4`, `.mov`, `.m4v`) is large and rarely needed. When one is
dropped, Agenda reads it on the Mac (AVFoundation and Vision, nothing leaves
the Mac): every 3 seconds it looks at a frame, and keeps a still when the
picture changed and shows a lot of text, such as a shared screen or a slide.
Stills go to `frames/<h-mm-ss>.jpg` in the meeting's folder, and their text
is stored with the meeting, so the reviewing agent can tell what was on
screen when ("[0:12:34] screen: …"). The meeting dialog shows them as
**Screens**. The video itself is kept for 30 days and then moved to the
Trash; **Keep video** keeps it for good, **Remove video now** trashes it
right away. If the screens can't be read, the video is kept until you
remove it.

### Corrections and duplicate recordings

Transcripts get names and terms wrong. The reviewing agent fixes obvious
ones against the projects' context (`correct_meeting_transcript`); the
original text is kept, and the dialog's **Show original** shows it. When
two recordings cover the same time (the phone and Zoom), each meeting
shows "Also recorded as M…", and the review uses the better transcript.

Meetings filed before Agenda kept them in its database are imported on
startup, from wherever their folders are.

## Reviewing a meeting with an agent

The on-device summary is a first pass. For the real review, ask an agent
connected to Agenda's MCP server to "review meeting M12" (or run
`/mcp__agenda__meeting_review` in Claude Code). It reads the transcript and
the projects, asks you its clarifying questions first (mis-heard names,
unclear references, who owns what, whether something was decided), then
drafts the summary, decisions, ideas, action items and lab notes for your
approval, writes them to Agenda (your todos in place; other people's in the
project's Others section), and offers to start agents on your action items.

So none are forgotten, the Mac's recorder (the header mic) lists every
meeting that hasn't been reviewed yet under **To review**, with a count on
the mic. Each has **Copy prompt**: paste it into Claude Code or any agent
connected to Agenda's MCP server, and it runs this review on that meeting.
The prompt only names the meeting and points at `start_meeting_review`, so
it always follows the current review steps. Recordings of one meeting (on
several devices, or with Zoom's files) are listed once, and the meeting
leaves the list when the agent marks it reviewed.

A test or accidental recording can go straight to the trash: the trash
button beside Copy prompt (with Undo), or Move to Trash in the meeting's
window on the board. Trashed meetings are hidden everywhere and can be
restored for 30 days from the Trash section at the bottom of Past Meetings.
After that Agenda removes them and moves their folders to the macOS Trash.
