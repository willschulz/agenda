package com.willschulz.agenda

import com.willschulz.agenda.meetings.Adts
import com.willschulz.agenda.meetings.Meeting
import com.willschulz.agenda.meetings.MeetingDetails
import com.willschulz.agenda.meetings.MeetingMode
import com.willschulz.agenda.meetings.MeetingRecovery
import com.willschulz.agenda.meetings.MeetingStore
import com.willschulz.agenda.meetings.MeetingUploader
import com.willschulz.agenda.meetings.Pause
import com.willschulz.agenda.meetings.PauseReason
import com.willschulz.agenda.meetings.Stage
import com.willschulz.agenda.remote.HttpMacTransport
import com.willschulz.agenda.remote.MacTransport
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.OkHttpClient
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.concurrent.TimeUnit

/** The upload state machine against a fake Mac: resume, retries, idempotency, and when audio may go. */
class MeetingUploaderTest {
    @get:Rule val temp = TemporaryFolder()

    private lateinit var mac: FakeMeetingMac
    private lateinit var store: MeetingStore
    private var clock = 1_000_000L
    private var keepAudio = false
    private var transport: MacTransport? = null
    private lateinit var uploader: MeetingUploader

    @Before fun setUp() {
        mac = FakeMeetingMac()
        store = MeetingStore(temp.newFolder("meetings"))
        val client = OkHttpClient.Builder().connectTimeout(2, TimeUnit.SECONDS).readTimeout(2, TimeUnit.SECONDS)
            .retryOnConnectionFailure(false).build()
        transport = HttpMacTransport(mac.url, mac.token, client)
        // Small chunks, so a short test recording is several of them.
        uploader = MeetingUploader(store, { transport }, { keepAudio }, now = { clock }, chunkBytes = 700)
    }

    @After fun tearDown() = mac.shutdown()

    /** A finished recording of [seconds] of made-up ADTS frames. */
    private fun recorded(
        seconds: Double = 3.0,
        details: MeetingDetails = MeetingDetails(title = "Weekly sync", projectId = "p-1", projectName = "Reading group",
            attendees = listOf("Sam"), mode = MeetingMode.ONE_ON_ONE),
    ): Meeting {
        val m = store.create(Meeting(id = java.util.UUID.randomUUID().toString(), startedAtMillis = clock, details = details))
        writeFrames(store.audioFile(m.id), seconds)
        return store.update(m.id) {
            it.copy(stage = Stage.WAITING, durationMillis = (seconds * 1000).toLong(),
                pauses = listOf(Pause(1000, 60_000, PauseReason.CALL)))
        }!!
    }

    private fun writeFrames(file: File, seconds: Double) {
        val frames = (seconds * Adts.SAMPLE_RATE / Adts.SAMPLES_PER_FRAME).toInt()
        file.outputStream().use { out ->
            repeat(frames) { i ->
                val payload = ByteArray(80) { j -> ((i * 31 + j) % 251).toByte() }
                out.write(Adts.header(payload.size) + payload)
            }
        }
    }

    private fun stage(id: String) = store.get(id)!!.stage

    @Test fun sendsInChunksAndFilesOnce() = runBlocking {
        val m = recorded()
        val audio = store.audioFile(m.id).readBytes()
        val next = uploader.runOnce()
        assertEquals(Stage.SENT, stage(m.id))
        val filed = mac.filed[m.id]!!
        assertArrayEquals(audio, filed.audio)
        assertTrue(mac.requests.count { it.startsWith("PUT") } > 2)
        assertEquals("Weekly sync", filed.details["title"]!!.jsonPrimitive.content)
        assertEquals("p-1", filed.details["project_stable_id"]!!.jsonPrimitive.content)
        assertEquals("2", filed.details["expected_speakers"]!!.jsonPrimitive.content)
        assertEquals("call", filed.details["pauses"]!!.jsonArray[0].let { (it as kotlinx.serialization.json.JsonObject)["reason"]!!.jsonPrimitive.content })
        // Sent isn't the end: the audio stays until the Mac has transcribed it.
        assertTrue(store.audioFile(m.id).exists())
        assertEquals(MeetingUploader.checkDelay(0), next)
        assertEquals(1L, store.get(m.id)!!.macMeetingId)
    }

    @Test fun waitsWhileTheMacIsAwayAndBacksOff() = runBlocking {
        val m = recorded()
        mac.offline = true
        val first = uploader.runOnce()
        assertEquals(Stage.WAITING, stage(m.id))
        assertEquals("Waiting for your Mac", store.get(m.id)!!.lastError)
        assertEquals(MeetingUploader.retryDelay(1), first)
        // Not due yet: nothing is tried.
        uploader.runOnce()
        assertEquals(1, store.get(m.id)!!.attempts)
        clock += first!!
        val second = uploader.runOnce()
        assertEquals(MeetingUploader.retryDelay(2), second)
        assertTrue(second!! > first)
        assertTrue(store.audioFile(m.id).exists())
        mac.offline = false
        clock += second
        uploader.runOnce()
        assertEquals(store.get(m.id).toString(), Stage.SENT, stage(m.id))
        assertNull(store.get(m.id)!!.lastError)
    }

    @Test fun resumesFromWhereTheMacSaysAfterALostReply() = runBlocking {
        val m = recorded()
        val audio = store.audioFile(m.id).readBytes()
        mac.dropRepliesAfterChunks = 2 // the second chunk arrives, its reply doesn't
        uploader.runOnce()
        assertEquals(Stage.WAITING, stage(m.id))
        val partial = mac.uploads[m.id]!!.bytes.size()
        assertEquals(1400, partial)
        clock += 60_000
        uploader.runOnce()
        assertEquals(Stage.SENT, stage(m.id))
        assertArrayEquals(audio, mac.filed[m.id]!!.audio)
        // Each byte went over once, except none: the declare told it where to go on.
        val puts = mac.requests.count { it.startsWith("PUT") }
        assertEquals((audio.size + 699) / 700, puts)
    }

    @Test fun aDamagedUploadIsSentAgain() = runBlocking {
        val m = recorded()
        mac.corruptNextChunk = true
        uploader.runOnce()
        assertEquals(Stage.SENT, stage(m.id))
        assertArrayEquals(store.audioFile(m.id).readBytes(), mac.filed[m.id]!!.audio)
    }

    @Test fun aRepeatedFinishOrDeclareFilesNothingNew() = runBlocking {
        val m = recorded()
        uploader.runOnce()
        // The phone lost track (its state reset to waiting): the Mac says it's filed already.
        store.update(m.id) { it.copy(stage = Stage.WAITING, bytesSent = 0, nextAttemptAtMillis = 0) }
        uploader.runOnce()
        assertEquals(Stage.SENT, stage(m.id))
        assertEquals(1, mac.filed.size)
        assertEquals(1, mac.requests.count { it == "POST /api/remote/meetings/finish" })
    }

    @Test fun audioGoesOnlyOnceTranscribedAndOnlyIfNotKept() = runBlocking {
        val m = recorded()
        uploader.runOnce()
        clock += MeetingUploader.checkDelay(0)
        uploader.runOnce()
        assertEquals(Stage.SENT, stage(m.id))
        assertTrue(store.audioFile(m.id).exists())
        mac.filed[m.id]!!.transcribed = true
        clock += MeetingUploader.checkDelay(1)
        val next = uploader.runOnce()
        assertEquals(Stage.TRANSCRIBED, stage(m.id))
        assertFalse(store.audioFile(m.id).exists())
        assertTrue(store.get(m.id)!!.audioDeleted)
        assertNull(next)
    }

    @Test fun keepAudioKeepsIt() = runBlocking {
        keepAudio = true
        val m = recorded()
        uploader.runOnce()
        mac.filed[m.id]!!.transcribed = true
        clock += MeetingUploader.checkDelay(0)
        assertNull(uploader.runOnce())
        assertEquals(Stage.TRANSCRIBED, stage(m.id))
        assertTrue(store.audioFile(m.id).exists())
    }

    @Test fun detailsEditedAfterSendingFollow() = runBlocking {
        val m = recorded()
        uploader.runOnce()
        store.update(m.id) {
            it.copy(details = it.details.copy(title = "Planning", sensitive = true), detailsRevision = it.detailsRevision + 1,
                nextAttemptAtMillis = 0)
        }
        uploader.runOnce()
        val details = mac.filed[m.id]!!.details
        assertEquals("Planning", details["title"]!!.jsonPrimitive.content)
        assertEquals("true", details["sensitive"]!!.jsonPrimitive.content)
        assertFalse(store.get(m.id)!!.detailsPending)
    }

    @Test fun removedOnTheMacStopsAndSendAgainBringsItBack() = runBlocking {
        val m = recorded()
        uploader.runOnce()
        mac.filed.remove(m.id)
        mac.removed += m.id
        clock += MeetingUploader.checkDelay(0)
        uploader.runOnce()
        assertEquals(Stage.REMOVED, stage(m.id))
        assertTrue(store.audioFile(m.id).exists())
        assertNull(uploader.runOnce())
        store.update(m.id) { it.copy(resend = true) }
        uploader.runOnce()
        assertEquals(Stage.SENT, stage(m.id))
    }

    @Test fun aRefusingMacKeepsTheRecording() = runBlocking {
        val m = recorded()
        mac.refuseWith = 403
        uploader.runOnce()
        assertEquals(Stage.WAITING, stage(m.id))
        assertTrue(store.get(m.id)!!.lastError!!.contains("Pair it again"))
        assertTrue(store.audioFile(m.id).exists())
    }

    @Test fun unpairedNothingHappens() = runBlocking {
        val m = recorded()
        transport = null
        assertNull(uploader.runOnce())
        assertEquals(Stage.WAITING, stage(m.id))
    }

    @Test fun aRecordingInProgressIsNeverSent() = runBlocking {
        val m = store.create(Meeting(id = "rec", startedAtMillis = clock))
        writeFrames(store.audioFile(m.id), 1.0)
        assertNull(uploader.runOnce())
        assertTrue(mac.requests.isEmpty())
    }

    @Test fun recoveryKeepsWholeFramesAfterACrash() {
        val m = store.create(Meeting(id = "crashed", startedAtMillis = clock))
        val file = store.audioFile(m.id)
        writeFrames(file, 2.0)
        val whole = file.length()
        file.appendBytes(Adts.header(80) + ByteArray(20)) // half a frame, then the crash
        val empty = store.create(Meeting(id = "empty", startedAtMillis = clock - 1))
        MeetingRecovery.recover(store)
        val after = store.get(m.id)!!
        assertEquals(Stage.WAITING, after.stage)
        assertEquals(whole, file.length())
        assertEquals(31L * 1024 * 1000 / 16000, after.durationMillis)
        assertEquals(PauseReason.INTERRUPTED, after.pauses.last().reason)
        assertNotNull(after.endNote)
        assertEquals(Stage.EMPTY, store.get(empty.id)!!.stage)
        // And it then sends like any other.
        runBlocking { uploader.runOnce() }
        assertEquals(Stage.SENT, store.get(m.id)!!.stage)
    }

    @Test fun storeSurvivesARestart() {
        val m = recorded()
        val again = MeetingStore(File(temp.root, "meetings"))
        assertEquals(m, again.get(m.id))
    }

    @Test fun detailsFollowTheIphonesRules() {
        var d = MeetingDetails()
        d = d.add("Sam")
        assertEquals(MeetingMode.ONE_ON_ONE, d.mode)
        d = d.add(" sam ")
        assertEquals(listOf("Sam"), d.attendees)
        d = d.add("Robin")
        assertEquals(MeetingMode.GROUP, d.mode)
        d = d.select(MeetingMode.JUST_ME)
        assertTrue(d.attendees.isEmpty())
        val m = Meeting(id = "x", startedAtMillis = 0, details = MeetingDetails(attendees = listOf("Sam", "Robin")))
        assertEquals("Meeting with Sam, Robin", MeetingUploader.displayTitle(m))
        assertEquals("Note Jan 1, 00:00",
            MeetingUploader.displayTitle(m.copy(details = MeetingDetails(mode = MeetingMode.JUST_ME)), java.time.ZoneOffset.UTC))
    }
}
