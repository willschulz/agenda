package com.willschulz.agenda

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.put
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import java.io.ByteArrayOutputStream
import java.security.MessageDigest

/**
 * A stand-in Mac for the meeting routes, answering as remote_meetings.py does
 * (tests/test_remote_meetings.py checks the real one): declare, chunks at an
 * exact offset (409 with where it stands otherwise), finish (SHA-256 checked;
 * a mismatch throws the upload away and answers 409), status, details.
 */
class FakeMeetingMac(val token: String = "test-token-0123456789abcdef") {
    class Upload(val size: Long, val sha: String) {
        val bytes = ByteArrayOutputStream()
    }

    class Filed(val id: Long, val audio: ByteArray, var details: JsonObject, var transcribed: Boolean = false)

    val uploads = mutableMapOf<String, Upload>()
    val filed = mutableMapOf<String, Filed>()
    val removed = mutableSetOf<String>()
    val requests = mutableListOf<String>()
    private var nextId = 1L

    /** While true, nothing answers (the Mac is asleep). */
    @Volatile var offline = false
    /** Take this many chunks, then drop the connection before the phone reads the reply. */
    @Volatile var dropRepliesAfterChunks: Int? = null
    /** Damage the next chunk on the way in (one flipped byte). */
    @Volatile var corruptNextChunk = false
    @Volatile var refuseWith: Int? = null
    private var chunksTaken = 0

    val server = MockWebServer()

    init {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = synchronized(this@FakeMeetingMac) { answer(request) }
        }
        // One address only: with "localhost", OkHttp would try ::1 after a
        // dropped connection and find nothing there.
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
    }

    val url: String get() = "http://127.0.0.1:${server.port}"

    fun shutdown() = server.shutdown()

    private fun json(code: Int, body: JsonObject) = MockResponse().setResponseCode(code)
        .setHeader("Content-Type", "application/json").setBody(body.toString())

    private fun state(id: String): JsonObject {
        filed[id]?.let {
            return buildJsonObject {
                put("state", if (it.transcribed) "transcribed" else "filed")
                put("mac_meeting_id", it.id)
                put("folder", "2026-12-21_meeting")
            }
        }
        if (id in removed) return buildJsonObject { put("state", "removed") }
        uploads[id]?.let { return buildJsonObject { put("state", "uploading"); put("received", it.bytes.size().toLong()) } }
        return buildJsonObject { put("state", "unknown") }
    }

    private fun answer(r: RecordedRequest): MockResponse {
        // No answer at all (nothing stored either): what the phone sees when the Mac is asleep.
        if (offline) return MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
        refuseWith?.let { return json(it, buildJsonObject { put("detail", "refused") }) }
        if (r.getHeader("Authorization") != "Bearer $token") return json(403, buildJsonObject { put("detail", "not paired") })
        val url = r.requestUrl!!
        requests += "${r.method} ${url.encodedPath}"
        val body = if (r.method == "PUT") null else runCatching { Json.parseToJsonElement(r.body.readUtf8()).jsonObject }.getOrNull()
        return when ("${r.method} ${url.encodedPath}") {
            "POST /api/remote/meetings/upload" -> {
                val id = body!!["meeting_id"]!!.jsonPrimitive.content
                if (body["resend"]?.jsonPrimitive?.content == "true") removed -= id
                val current = state(id)
                if (current["state"]!!.jsonPrimitive.content in setOf("filed", "transcribed", "removed")) return json(200, current)
                val size = body["size"]!!.jsonPrimitive.long
                val sha = body["sha256"]!!.jsonPrimitive.content
                val existing = uploads[id]
                if (existing == null || existing.size != size || existing.sha != sha) uploads[id] = Upload(size, sha)
                json(200, state(id))
            }
            "PUT /api/remote/meetings/audio" -> {
                val id = url.queryParameter("meeting_id")!!
                val offset = url.queryParameter("offset")!!.toLong()
                val upload = uploads[id] ?: return json(404, buildJsonObject { put("detail", "start first") })
                if (r.getHeader("Content-Type")?.startsWith("application/octet-stream") != true) {
                    return json(415, buildJsonObject { put("detail", "octets please") })
                }
                if (offset != upload.bytes.size().toLong()) {
                    return json(409, buildJsonObject { put("detail", "wrong offset"); put("received", upload.bytes.size().toLong()) })
                }
                val data = r.body.readByteArray()
                if (corruptNextChunk && data.isNotEmpty()) {
                    data[0] = (data[0].toInt() xor 0xFF).toByte()
                    corruptNextChunk = false
                }
                upload.bytes.write(data)
                chunksTaken++
                val reply = json(200, buildJsonObject { put("state", "uploading"); put("received", upload.bytes.size().toLong()) })
                val limit = dropRepliesAfterChunks
                if (limit != null && chunksTaken >= limit) {
                    dropRepliesAfterChunks = null
                    reply.setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
                } else reply
            }
            "POST /api/remote/meetings/finish" -> {
                val id = body!!["meeting_id"]!!.jsonPrimitive.content
                val current = state(id)
                if (current["state"]!!.jsonPrimitive.content in setOf("filed", "transcribed", "removed")) return json(200, current)
                val upload = uploads[id] ?: return json(404, buildJsonObject { put("detail", "start first") })
                if (upload.bytes.size().toLong() != upload.size) {
                    return json(409, buildJsonObject { put("detail", "incomplete"); put("received", upload.bytes.size().toLong()) })
                }
                val audio = upload.bytes.toByteArray()
                if (sha256(audio) != upload.sha) {
                    uploads.remove(id)
                    return json(409, buildJsonObject { put("detail", "damaged"); put("received", 0) })
                }
                uploads.remove(id)
                filed[id] = Filed(nextId++, audio, body)
                json(200, state(id))
            }
            "GET /api/remote/meetings/status" -> {
                val ids = url.queryParameter("ids").orEmpty().split(",").filter { it.isNotBlank() }
                json(200, buildJsonObject { put("meetings", JsonObject(ids.associateWith { state(it) })) })
            }
            "POST /api/remote/meetings/details" -> {
                val id = body!!["meeting_id"]!!.jsonPrimitive.content
                val f = filed[id] ?: return json(404, buildJsonObject { put("detail", "not filed") })
                f.details = JsonObject(f.details + body)
                json(200, state(id))
            }
            else -> json(403, buildJsonObject { put("detail", "not on the allowlist") })
        }
    }

    companion object {
        fun sha256(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    }
}
