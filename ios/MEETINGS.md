# Meeting transcripts (Agenda for iPhone)

Agenda for iPhone can record an in-person meeting, transcribe it on the
phone, separate the speakers, and file the transcript in a project's folder
on your Mac.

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
and `audio.m4a` (if **Include audio** is on), inside the first of:

1. a project path whose last folder is named `meetings` (add one to choose
   the folder yourself);
2. the first project path that's an existing folder outside any git
   repository, plus `meetings/` (recordings are notes, not code);
3. `~/Documents/Agenda Meetings/<project>/`.

It also adds one project note: "Meeting transcript filed: …" with the path.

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

Unit tests: `swift test` in `apple/AgendaMeetingCore` (alignment, labelling,
Markdown, record codec) and `tests/test_meetings.py` (filing).

In a Debug build in the simulator, launch arguments load a fixture:
`-AgendaOpenMeetings YES -AgendaMeetingFixture /path/to/audio.wav
-AgendaMeetingEnrollFixture /path/to/enroll.wav -AgendaOpenFirstMeeting YES`.
Keep fixtures outside `~/Documents`.

## Meeting files dropped on the Mac board

Drag files or a folder (a Zoom recording folder, a `.vtt` transcript, chat,
notes) onto a project card's header in Agenda for Mac. The header outlines
while files are over it. The files are copied into the same `meetings/`
folder as above, under `<date>_<title>/`, and Agenda writes `summary.md`
(overview, decisions, action items, who spoke, file list) and adds a project
note. Zoom folder and file names give the title and time. The summary comes
from Apple's on-device model when Apple Intelligence is on; without it the
note still lists participants, talk time and the files. Readable formats:
WebVTT/SRT transcripts (Zoom's "Name: text" speaker prefix or `<v Name>`
tags), Zoom's `closed_caption.txt`, Zoom chat files, and `.txt`/`.md`
notes. Audio and video are stored but not transcribed.
