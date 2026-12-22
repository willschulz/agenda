package com.willschulz.agenda.ui.meetings

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import com.willschulz.agenda.container
import com.willschulz.agenda.meetings.Live
import com.willschulz.agenda.meetings.LiveRecording
import com.willschulz.agenda.meetings.Meeting
import com.willschulz.agenda.meetings.MeetingDetails
import com.willschulz.agenda.meetings.RecorderService
import com.willschulz.agenda.meetings.Stage
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import java.util.UUID

/** What the Meetings screens use. Recording itself runs in [RecorderService]; uploads in MeetingUploads. */
class MeetingsModel(application: Application) : AndroidViewModel(application) {
    private val app = application.container
    private val store = app.meetingStore

    val meetings: StateFlow<List<Meeting>> = store.meetings
    val live: StateFlow<Live?> = LiveRecording.state
    val keepScreenOn: StateFlow<Boolean> = app.keepScreenOn

    /** The New meeting screen's details, kept while it's open. */
    val draft = MutableStateFlow(MeetingDetails())

    /** Starts recording with the draft's details; the new meeting's id, or why it can't start. */
    fun record(): Result<String> {
        if (live.value != null) return Result.failure(IllegalStateException("A meeting is already recording."))
        if (store.usableSpace() < RecorderService.START_BELOW_BYTES) {
            return Result.failure(IllegalStateException("This phone is almost out of storage. Free some space to record."))
        }
        val meeting = Meeting(id = UUID.randomUUID().toString(), startedAtMillis = System.currentTimeMillis(), details = draft.value)
        store.create(meeting)
        RecorderService.start(getApplication(), meeting.id)
        draft.value = MeetingDetails()
        return Result.success(meeting.id)
    }

    fun pause() = RecorderService.send(getApplication(), RecorderService.ACTION_PAUSE)
    fun resume() = RecorderService.send(getApplication(), RecorderService.ACTION_RESUME)
    fun stop() = RecorderService.send(getApplication(), RecorderService.ACTION_STOP)

    fun updateDetails(id: String, details: MeetingDetails) {
        val updated = store.update(id) {
            if (it.details == details) it
            else it.copy(details = details, detailsRevision = it.detailsRevision + 1,
                nextAttemptAtMillis = if (it.onMac) 0 else it.nextAttemptAtMillis)
        }
        if (updated?.onMac == true && updated.detailsPending) app.meetingUploads.kick()
    }

    fun sendNow() = app.meetingUploads.kick()
    fun refresh() = app.meetingUploads.nudge()

    /** For a meeting removed on the Mac: send it again (the Mac files it anew). */
    fun sendAgain(id: String) {
        store.update(id) { it.copy(resend = true, attempts = 0, nextAttemptAtMillis = 0, lastError = null) }
        app.meetingUploads.kick()
    }

    fun delete(id: String) = store.delete(id)

    /** People from earlier meetings, most frequent first. */
    fun recentPeople(exclude: List<String>): List<String> {
        val counts = linkedMapOf<String, Pair<String, Int>>()
        meetings.value.forEach { m ->
            m.details.attendees.forEach { name ->
                val key = name.lowercase()
                counts[key] = name to ((counts[key]?.second ?: 0) + 1)
            }
        }
        val excluded = exclude.map { it.lowercase() }.toSet()
        return counts.filterKeys { it !in excluded }.values.sortedByDescending { it.second }.map { it.first }.take(8)
    }

    fun isUnsent(m: Meeting) = m.stage in setOf(Stage.RECORDING, Stage.WAITING, Stage.UPLOADING)
}
