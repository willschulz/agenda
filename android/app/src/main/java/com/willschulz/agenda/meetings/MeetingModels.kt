package com.willschulz.agenda.meetings

import kotlinx.serialization.Serializable

/** Who is in a recording, which tells the Mac how many voices to look for (as on the iPhone). */
@Serializable
enum class MeetingMode(val label: String, val expectedSpeakers: Int?) {
    JUST_ME("Just me", 1),
    ONE_ON_ONE("One-on-one", 2),
    GROUP("Group", null),
}

/** What you can fill in before pressing Record, while recording, or afterwards. All optional. */
@Serializable
data class MeetingDetails(
    val title: String = "",
    /** The project's stable id on the board, and its name when chosen (for the list). */
    val projectId: String? = null,
    val projectName: String? = null,
    val attendees: List<String> = emptyList(),
    val mode: MeetingMode = MeetingMode.ONE_ON_ONE,
    val sensitive: Boolean = false,
) {
    fun select(mode: MeetingMode): MeetingDetails =
        if (mode == MeetingMode.JUST_ME) copy(mode = mode, attendees = emptyList()) else copy(mode = mode)

    fun add(name: String): MeetingDetails {
        val clean = name.trim().replace(Regex("\\s+"), " ")
        if (clean.isEmpty() || attendees.any { it.equals(clean, ignoreCase = true) }) return this
        val people = attendees + clean
        val mode = when {
            people.size > 1 -> MeetingMode.GROUP
            mode == MeetingMode.JUST_ME -> MeetingMode.ONE_ON_ONE
            else -> mode
        }
        return copy(attendees = people, mode = mode)
    }

    fun remove(name: String): MeetingDetails = copy(attendees = attendees - name)
}

/** Why recording stopped for a while. The Mac writes these into the meeting's notes. */
@Serializable
enum class PauseReason(val wire: String, val label: String) {
    USER("user", "Paused"),
    CALL("call", "Paused for a phone call"),
    SILENCED("silenced", "Paused: another app is using the microphone"),
    FOCUS("focus", "Paused: another app took the audio"),
    INTERRUPTED("interrupted", "The recording stopped unexpectedly"),
    STORAGE("storage", "Stopped: the phone is almost out of storage"),
}

/** A stretch the recording didn't capture: at [atMillis] into the audio, for [gapMillis] of wall time. */
@Serializable
data class Pause(val atMillis: Long, val gapMillis: Long, val reason: PauseReason)

/**
 * Where a recording is on its way to the Mac. What the Meetings list shows:
 * Recording, Waiting for your Mac, Uploading, Sent, Transcribed.
 */
@Serializable
enum class Stage {
    RECORDING,
    /** Stopped; not yet confirmed by the Mac (never tried, or the Mac is unreachable). */
    WAITING,
    UPLOADING,
    /** Filed on the Mac; its meeting helper transcribes it next. */
    SENT,
    TRANSCRIBED,
    /** Deleted, trashed or shredded on the Mac. Kept here until deleted (Send again brings it back). */
    REMOVED,
    /** Nothing was recorded (stopped at once, or the microphone gave nothing). Never sent. */
    EMPTY,
}

@Serializable
data class Meeting(
    val id: String,
    val startedAtMillis: Long,
    val details: MeetingDetails = MeetingDetails(),
    val stage: Stage = Stage.RECORDING,
    /** Audio recorded, in milliseconds (pauses not included). */
    val durationMillis: Long = 0,
    val pauses: List<Pause> = emptyList(),
    val endedAtMillis: Long? = null,
    /** Set when the recording is finished: the file the Mac must receive, exactly. */
    val audioBytes: Long = 0,
    val audioSha256: String? = null,
    val bytesSent: Long = 0,
    val audioDeleted: Boolean = false,
    val macMeetingId: Long? = null,
    val macFolder: String? = null,
    /** Bumped on every details edit; [detailsSent] is the one the Mac has. */
    val detailsRevision: Int = 0,
    val detailsSent: Int = -1,
    val lastError: String? = null,
    val attempts: Int = 0,
    val nextAttemptAtMillis: Long = 0,
    /** Status checks since it was sent, for spacing them out. */
    val checks: Int = 0,
    /** Asked to send again after the Mac removed it. */
    val resend: Boolean = false,
    /** Why it ended, when it wasn't the Stop button. */
    val endNote: String? = null,
) {
    val title: String get() = details.title
    val isFinished: Boolean get() = stage != Stage.RECORDING
    val detailsPending: Boolean get() = detailsSent < detailsRevision
    /** The Mac has it safely: the phone's audio is no longer the only copy. */
    val onMac: Boolean get() = stage == Stage.SENT || stage == Stage.TRANSCRIBED
}

/** The title a meeting shows: the typed one, else one made from the people, else the time (as on the iPhone). */
fun resolvedTitle(details: MeetingDetails, startedAt: String): String {
    val typed = details.title.trim()
    if (typed.isNotEmpty()) return typed
    if (details.attendees.isNotEmpty()) return "Meeting with " + details.attendees.joinToString(", ")
    return (if (details.mode == MeetingMode.JUST_ME) "Note " else "Meeting ") + startedAt
}
