package com.willschulz.agenda.meetings

import com.willschulz.agenda.remote.MacException
import com.willschulz.agenda.remote.MacTransport
import com.willschulz.agenda.remote.MeetingReply
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.io.RandomAccessFile
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

/**
 * Sends finished recordings to the Mac and follows them until they're
 * transcribed. The rules, so a recording is never lost:
 *
 * - The audio stays on the phone until the Mac says the meeting is filed
 *   (it checked the size and SHA-256 of what it received). With "Keep
 *   audio" off, the phone deletes it only once the Mac reports it
 *   transcribed; until then it stays, whatever happens.
 * - Every step can be repeated: the Mac keys everything on the meeting id,
 *   says where an interrupted upload stopped, and answers a repeated finish
 *   with the meeting it already filed.
 * - When the Mac can't be reached, the recording waits ("Waiting for your
 *   Mac") and is tried again with growing gaps ([retryDelay]).
 *
 * [runOnce] does one pass over every recording and returns how long until
 * the next pass is wanted, or null when nothing is left to do.
 */
class MeetingUploader(
    private val store: MeetingStore,
    private val transport: () -> MacTransport?,
    private val keepAudio: () -> Boolean,
    private val now: () -> Long = System::currentTimeMillis,
    private val chunkBytes: Int = CHUNK_BYTES,
) {
    private val mutex = Mutex()

    suspend fun runOnce(): Long? = mutex.withLock {
        val mac = transport() ?: return@withLock null
        for (meeting in store.meetings.value.sortedBy { it.startedAtMillis }) {
            if (!needsWork(meeting) || meeting.nextAttemptAtMillis > now()) continue
            try {
                step(mac, meeting.id)
            } catch (error: MacException.Unreachable) {
                fail(meeting.id, "Waiting for your Mac")
                break // the others can't get there either
            } catch (error: MacException.Refused) {
                fail(meeting.id, "Your Mac didn’t accept this phone. Pair it again in Settings.")
                break
            } catch (error: MacException.Rejected) {
                fail(meeting.id, error.detail ?: "Your Mac couldn’t take this recording.")
            } catch (error: MacException) {
                fail(meeting.id, error.detail() ?: error.message ?: "Your Mac had a problem.")
            } catch (error: java.io.IOException) {
                fail(meeting.id, "Couldn’t read the recording on this phone: ${error.message}")
            }
        }
        nextDelay()
    }

    /** Try everything now (the app opened, the network came back, the person tapped Send now). */
    fun clearWaits() {
        store.meetings.value.filter { needsWork(it) && it.nextAttemptAtMillis > 0 }.forEach { m ->
            store.update(m.id) { it.copy(nextAttemptAtMillis = 0) }
        }
    }

    fun needsWork(m: Meeting): Boolean = when (m.stage) {
        Stage.WAITING, Stage.UPLOADING -> !m.audioDeleted
        Stage.SENT -> true
        Stage.TRANSCRIBED -> m.detailsPending || (!keepAudio() && !m.audioDeleted)
        Stage.REMOVED -> m.resend && !m.audioDeleted
        Stage.RECORDING, Stage.EMPTY -> false
    }

    private fun nextDelay(): Long? = store.meetings.value
        .filter(::needsWork)
        .minOfOrNull { (it.nextAttemptAtMillis - now()).coerceAtLeast(0) }

    private suspend fun step(mac: MacTransport, id: String) {
        val meeting = store.get(id) ?: return
        when (meeting.stage) {
            Stage.WAITING, Stage.UPLOADING, Stage.REMOVED -> upload(mac, meeting)
            Stage.SENT -> {
                sendDetailsIfChanged(mac, meeting)
                check(mac, id)
            }
            Stage.TRANSCRIBED -> {
                sendDetailsIfChanged(mac, meeting)
                tidy(id)
            }
            else -> Unit
        }
    }

    private suspend fun upload(mac: MacTransport, start: Meeting) {
        val audio = store.audioFile(start.id)
        if (!audio.exists()) {
            store.update(start.id) { it.copy(lastError = "The audio isn’t on this phone any more.", audioDeleted = true) }
            return
        }
        var meeting = start
        if (meeting.audioSha256 == null || meeting.audioBytes != audio.length()) {
            val size = audio.length()
            val sha = Adts.sha256(audio)
            meeting = store.update(meeting.id) { it.copy(audioBytes = size, audioSha256 = sha) } ?: return
        }
        repeat(MAX_RESTARTS) {
            val declared = mac.meetingUpload(declareBody(meeting))
            when (declared.state) {
                "filed", "transcribed" -> { filed(meeting.id, declared, meeting.detailsRevision, detailsSent = false); return }
                "removed" -> { removed(meeting.id); return }
            }
            var offset = declared.received ?: 0
            store.update(meeting.id) { it.copy(stage = Stage.UPLOADING, bytesSent = offset, lastError = null) }
            RandomAccessFile(audio, "r").use { raf ->
                val buffer = ByteArray(chunkBytes)
                while (offset < meeting.audioBytes) {
                    raf.seek(offset)
                    val n = raf.read(buffer, 0, minOf(chunkBytes.toLong(), meeting.audioBytes - offset).toInt())
                    if (n <= 0) throw java.io.IOException("the file ended early")
                    val reply = mac.meetingAudio(meeting.id, offset, buffer, n)
                    offset = reply.received ?: if (reply.conflict) 0 else offset + n
                    store.update(meeting.id) { it.copy(bytesSent = offset) }
                }
            }
            val revision = store.get(meeting.id)?.detailsRevision ?: meeting.detailsRevision
            val current = store.get(meeting.id) ?: return
            val finished = mac.meetingFinish(finishBody(current))
            if (!finished.conflict) {
                when (finished.state) {
                    "filed", "transcribed" -> { filed(meeting.id, finished, revision, detailsSent = true); return }
                    "removed" -> { removed(meeting.id); return }
                }
            }
            // 409: incomplete, or damaged on the way and thrown away. Go again from where it says.
            store.update(meeting.id) { it.copy(bytesSent = finished.received ?: 0) }
        }
        throw MacException.Failed(409, "The audio didn’t arrive intact. Trying again later.")
    }

    private fun filed(id: String, reply: MeetingReply, revision: Int, detailsSent: Boolean) {
        val transcribed = reply.state == "transcribed"
        store.update(id) {
            it.copy(
                stage = if (transcribed) Stage.TRANSCRIBED else Stage.SENT,
                bytesSent = it.audioBytes,
                macMeetingId = reply.macMeetingId ?: it.macMeetingId,
                macFolder = reply.folder ?: it.macFolder,
                // A repeated declare found it filed already: send the details again to be sure.
                detailsSent = if (detailsSent) revision else it.detailsSent,
                lastError = null,
                attempts = 0,
                checks = 0,
                resend = false,
                nextAttemptAtMillis = if (transcribed) 0 else now() + checkDelay(0),
            )
        }
        if (transcribed) tidy(id)
    }

    private fun removed(id: String) {
        store.update(id) { it.copy(stage = Stage.REMOVED, resend = false, lastError = null, attempts = 0) }
    }

    private suspend fun check(mac: MacTransport, id: String) {
        val reply = mac.meetingStatus(listOf(id))[id] ?: return
        when (reply.state) {
            "transcribed" -> {
                store.update(id) { it.copy(stage = Stage.TRANSCRIBED, lastError = null, nextAttemptAtMillis = 0) }
                tidy(id)
            }
            "removed" -> removed(id)
            "filed" -> store.update(id) {
                it.copy(checks = it.checks + 1, lastError = null, nextAttemptAtMillis = now() + checkDelay(it.checks + 1))
            }
            // The Mac lost it (its folder was restored from a backup, say): send it again.
            else -> store.update(id) { it.copy(stage = Stage.WAITING, bytesSent = 0, nextAttemptAtMillis = 0) }
        }
    }

    private suspend fun sendDetailsIfChanged(mac: MacTransport, meeting: Meeting) {
        if (!meeting.detailsPending) return
        val revision = meeting.detailsRevision
        val reply = mac.meetingDetails(detailsBody(meeting))
        if (reply.state == "removed") { removed(meeting.id); return }
        store.update(meeting.id) { it.copy(detailsSent = maxOf(it.detailsSent, revision)) }
    }

    private fun tidy(id: String) {
        val m = store.get(id) ?: return
        if (m.stage == Stage.TRANSCRIBED && !keepAudio() && !m.audioDeleted) store.deleteAudio(id)
    }

    private fun fail(id: String, message: String) {
        store.update(id) {
            val attempts = it.attempts + 1
            it.copy(
                stage = if (it.stage == Stage.UPLOADING) Stage.WAITING else it.stage,
                lastError = message,
                attempts = attempts,
                nextAttemptAtMillis = now() + retryDelay(attempts),
            )
        }
    }

    // ---- Bodies ------------------------------------------------------------------------------

    private fun declareBody(m: Meeting) = buildJsonObject {
        put("meeting_id", m.id)
        put("size", m.audioBytes)
        put("sha256", m.audioSha256)
        put("content_type", "audio/aac")
        if (m.resend) put("resend", true)
    }.toString()

    private fun detailsJson(m: Meeting) = buildJsonObject {
        put("meeting_id", m.id)
        put("title", displayTitle(m))
        put("project_stable_id", m.details.projectId?.let(::JsonPrimitive) ?: JsonNull)
        put("attendees", JsonArray(m.details.attendees.map(::JsonPrimitive)))
        put("expected_speakers", m.details.mode.expectedSpeakers?.let(::JsonPrimitive) ?: JsonNull)
        put("sensitive", m.details.sensitive)
    }

    private fun detailsBody(m: Meeting) = detailsJson(m).toString()

    private fun finishBody(m: Meeting) = buildJsonObject {
        detailsJson(m).forEach { (k, v) -> put(k, v) }
        put("started_at", Instant.ofEpochMilli(m.startedAtMillis).toString())
        put("duration_seconds", m.durationMillis / 1000.0)
        put("pauses", JsonArray(m.pauses.map { p ->
            buildJsonObject {
                put("at_seconds", p.atMillis / 1000.0)
                put("gap_seconds", p.gapMillis / 1000.0)
                put("reason", p.reason.wire)
            }
        }))
    }.toString()

    private fun MacException.detail(): String? = when (this) {
        is MacException.Failed -> detail
        is MacException.Rejected -> detail
        is MacException.Refused -> detail
        else -> null
    }

    companion object {
        const val CHUNK_BYTES = 1 shl 20
        const val MAX_RESTARTS = 3
        private val RETRIES = longArrayOf(15_000, 30_000, 60_000, 120_000, 300_000, 600_000, 900_000)
        private val CHECKS = longArrayOf(60_000, 120_000, 300_000, 600_000, 1_800_000, 3_600_000, 10_800_000, 21_600_000)

        /** Gaps between tries while the Mac can't be reached: 15 s, growing to 15 min. */
        fun retryDelay(attempts: Int): Long = RETRIES[(attempts - 1).coerceIn(0, RETRIES.size - 1)]

        /** Gaps between asking whether it's transcribed yet: 1 min, growing to 6 h. */
        fun checkDelay(checks: Int): Long = CHECKS[checks.coerceIn(0, CHECKS.size - 1)]

        private val TIME = DateTimeFormatter.ofPattern("MMM d, HH:mm", Locale.US)

        /** What the meeting is called here and on the Mac. */
        fun displayTitle(m: Meeting, zone: ZoneId = ZoneId.systemDefault()): String =
            resolvedTitle(m.details, TIME.format(Instant.ofEpochMilli(m.startedAtMillis).atZone(zone)))
    }
}
