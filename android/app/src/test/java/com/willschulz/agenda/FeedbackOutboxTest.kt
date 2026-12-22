package com.willschulz.agenda

import com.willschulz.agenda.feedback.FeedbackOutbox
import com.willschulz.agenda.feedback.HttpFeedbackSender
import com.willschulz.agenda.feedback.Screenshot
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.nio.file.Files
import java.util.Base64

/** The feedback outbox against a stand-in Mac: what's sent, with what, and what waits. */
class FeedbackOutboxTest {
    private val server = MockWebServer()
    private val dir = Files.createTempDirectory("feedback").toFile()
    private var paired = true
    private val token = "feedback-test-token"
    private lateinit var outbox: FeedbackOutbox
    private val png = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 1, 2, 3)

    @Before fun setUp() {
        server.start()
        outbox = FeedbackOutbox(dir, sender = {
            if (paired) HttpFeedbackSender(server.url("/").toString(), token) else null
        })
    }

    @After fun tearDown() {
        runCatching { server.shutdown() }
        dir.deleteRecursively()
    }

    private suspend fun addOne(note: String = "The add field hides behind the keyboard.", shot: Boolean = true) =
        outbox.add(note, "Project: Reading group", "0.1.0-debug", "Google Pixel 8", "16", if (shot) Screenshot(png, "png") else null)

    @Test fun sendsNoteScreenshotVersionAndScreenWithTheToken() = runBlocking {
        server.enqueue(MockResponse().setBody("""{"ok":true,"duplicate":false}"""))
        val id = addOne()
        assertEquals(1, outbox.pending.value)
        assertEquals(1, outbox.flush())
        assertEquals(0, outbox.pending.value)

        val request = server.takeRequest()
        assertEquals("POST", request.method)
        assertEquals("/api/remote/feedback", request.path)
        assertEquals("Bearer $token", request.getHeader("Authorization"))
        val body = Json.parseToJsonElement(request.body.readUtf8()).jsonObject
        assertEquals(id, body["id"]!!.jsonPrimitive.content)
        assertEquals("The add field hides behind the keyboard.", body["note"]!!.jsonPrimitive.content)
        assertEquals("Project: Reading group", body["screen"]!!.jsonPrimitive.content)
        assertEquals("0.1.0-debug", body["app_version"]!!.jsonPrimitive.content)
        assertEquals("Google Pixel 8", body["device_model"]!!.jsonPrimitive.content)
        assertTrue(Base64.getDecoder().decode(body["screenshot_base64"]!!.jsonPrimitive.content).contentEquals(png))
    }

    @Test fun waitsWhileTheMacCantBeReachedThenSendsInOrder() = runBlocking {
        addOne("first")
        addOne("second", shot = false)
        server.shutdown()
        assertEquals(0, outbox.flush())
        assertEquals(2, outbox.pending.value)

        // Back: a new server on another port stands in for the Mac waking up.
        val back = MockWebServer().apply {
            enqueue(MockResponse().setBody("{}")); enqueue(MockResponse().setBody("{}")); start()
        }
        val later = FeedbackOutbox(dir, sender = { HttpFeedbackSender(back.url("/").toString(), token) })
        assertEquals(2, later.pending.value)
        assertEquals(2, later.flush())
        val bodies = (1..2).map { Json.parseToJsonElement(back.takeRequest().body.readUtf8()).jsonObject }
        assertEquals(listOf("first", "second"), bodies.map { it["note"]!!.jsonPrimitive.content })
        assertFalse(bodies[1].containsKey("screenshot_base64"))
        back.shutdown()
    }

    @Test fun aRefusedPhoneKeepsItsFeedbackAndATooLargeOneIsDropped() = runBlocking {
        addOne("too big")
        addOne("kept")
        server.enqueue(MockResponse().setResponseCode(413).setBody("""{"detail":"That feedback is too large for this Mac."}"""))
        server.enqueue(MockResponse().setResponseCode(403).setBody("""{"detail":"This device isn't paired"}"""))
        assertEquals(0, outbox.flush())
        assertEquals(listOf("kept"), outbox.items().map { it.note })
    }

    @Test fun nothingIsSentWhileUnpairedAndUnpairingClearsIt() = runBlocking {
        paired = false
        addOne()
        assertEquals(0, outbox.flush())
        assertEquals(0, server.requestCount)
        outbox.clear()
        assertEquals(0, outbox.pending.value)
        assertTrue(outbox.items().isEmpty())
    }

    @Test fun aServerErrorKeepsItForLater() = runBlocking {
        addOne()
        server.enqueue(MockResponse().setResponseCode(507))
        assertEquals(0, outbox.flush())
        assertEquals(1, outbox.pending.value)
    }
}
