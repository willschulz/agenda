package com.willschulz.agenda.feedback

import com.willschulz.agenda.remote.MacException
import com.willschulz.agenda.remote.WireFormat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.File
import java.io.IOException
import java.util.Base64
import java.util.UUID

/** What the tester wrote, and where they were. The screenshot is kept beside it as a file. */
@Serializable
data class FeedbackItem(
    val id: String,
    val note: String,
    val screen: String,
    val appVersion: String,
    val deviceModel: String,
    val androidVersion: String,
    val createdAt: String,
    /** File name of the screenshot in the item's folder, or null. */
    val screenshot: String? = null,
)

/** Sends one piece of feedback to the paired Mac. */
fun interface FeedbackSender {
    /** Throws [MacException] when the Mac didn't take it. */
    suspend fun send(body: String)
}

/**
 * Feedback waiting for the paired Mac: one folder per item under [dir]
 * (`item.json`, `screenshot.png`), sent oldest first, removed once the Mac
 * keeps it. Nothing is sent anywhere but the paired Mac; while it can't be
 * reached, items wait here and go on the next sync. The Mac keeps a replay of
 * the same id once, so a reply lost on the way is harmless.
 */
class FeedbackOutbox(
    private val dir: File,
    private val sender: () -> FeedbackSender?,
    private val now: () -> String = { java.time.Instant.now().toString() },
) {
    private val lock = Mutex()
    private val _pending = MutableStateFlow(count())
    /** How many pieces of feedback haven't reached the Mac yet. */
    val pending: StateFlow<Int> = _pending.asStateFlow()

    private fun folders(): List<File> =
        (dir.listFiles() ?: emptyArray()).filter { File(it, ITEM).isFile }.sortedBy { it.name }

    private fun count() = folders().size

    /** Keeps the feedback on this phone; [flush] sends it. Returns its id. */
    suspend fun add(
        note: String,
        screen: String,
        appVersion: String,
        deviceModel: String,
        androidVersion: String,
        screenshot: Screenshot?,
    ): String = withContext(Dispatchers.IO) {
        lock.withLock {
            val id = UUID.randomUUID().toString()
            val created = now()
            // Folder names sort by time, oldest first; strictly increasing even within one millisecond.
            val last = folders().lastOrNull()?.name?.substringBefore('-')?.toLongOrNull() ?: 0L
            val stamp = maxOf(System.currentTimeMillis(), last + 1)
            val folder = File(dir, "%015d-%s".format(stamp, id)).apply { mkdirs() }
            val shotName = screenshot?.let { "screenshot.${it.extension}" }
            if (screenshot != null) File(folder, shotName!!).writeBytes(screenshot.bytes)
            val item = FeedbackItem(id, note.trim().take(MAX_NOTE), screen, appVersion, deviceModel, androidVersion, created, shotName)
            File(folder, ITEM).writeText(JSON.encodeToString(FeedbackItem.serializer(), item))
            _pending.value = count()
            id
        }
    }

    fun items(): List<FeedbackItem> = folders().mapNotNull { read(it) }

    private fun read(folder: File): FeedbackItem? =
        runCatching { JSON.decodeFromString(FeedbackItem.serializer(), File(folder, ITEM).readText()) }.getOrNull()

    /** The request body the Mac reads (`POST /api/remote/feedback`). */
    fun body(folder: File): String? {
        val item = read(folder) ?: return null
        val shot = item.screenshot?.let { File(folder, it) }?.takeIf { it.isFile }?.readBytes()
        return buildJsonObject {
            put("id", item.id)
            put("note", item.note)
            put("screen", item.screen)
            put("app_version", item.appVersion)
            put("device_model", item.deviceModel)
            put("android_version", item.androidVersion)
            put("created_at", item.createdAt)
            if (shot != null) put("screenshot_base64", Base64.getEncoder().encodeToString(shot))
        }.toString()
    }

    /**
     * Sends everything waiting, oldest first. Stops at the first item the Mac
     * can't be reached for (the rest wait too). An item the Mac refuses to
     * read (too large, malformed) is dropped, so it can't block the others.
     * Returns how many reached the Mac.
     */
    suspend fun flush(): Int = withContext(Dispatchers.IO) {
        lock.withLock {
            val send = sender() ?: return@withLock 0
            var sent = 0
            for (folder in folders()) {
                val body = body(folder)
                if (body == null) {
                    android.util.Log.w(TAG, "unreadable feedback item ${folder.name}: dropped")
                    folder.deleteRecursively(); continue
                }
                try {
                    send.send(body)
                    folder.deleteRecursively()
                    sent++
                } catch (rejected: MacException.Rejected) {
                    android.util.Log.w(TAG, "the Mac refused feedback ${folder.name} (${body.length} bytes): ${rejected.detail}")
                    folder.deleteRecursively()
                } catch (error: MacException) {
                    android.util.Log.i(TAG, "feedback waits: ${error.message}")
                    break
                }
            }
            _pending.value = count()
            sent
        }
    }

    /** On unpairing: feedback meant for that Mac never goes to another. */
    suspend fun clear() = withContext(Dispatchers.IO) {
        lock.withLock {
            dir.deleteRecursively()
            _pending.value = 0
        }
    }

    companion object {
        private const val ITEM = "item.json"
        private const val TAG = "AgendaFeedback"
        const val MAX_NOTE = 4000
        private val JSON = Json { ignoreUnknownKeys = true }
    }
}

/** An encoded screenshot. */
class Screenshot(val bytes: ByteArray, val extension: String)

/**
 * `POST /api/remote/feedback` with the device token, like every remote call.
 * The Mac answers 413 for a body over its cap; the outbox drops that item.
 */
class HttpFeedbackSender(
    baseUrl: String,
    private val token: String,
    private val client: OkHttpClient = OkHttpClient(),
) : FeedbackSender {
    private val url = baseUrl.trimEnd('/') + "/api/remote/feedback"

    override suspend fun send(body: String) = withContext(Dispatchers.IO) {
        val request = Request.Builder().url(url)
            .header("Authorization", "Bearer $token")
            .post(body.toRequestBody("application/json".toMediaType()))
            .build()
        val response = try {
            client.newCall(request).execute()
        } catch (error: IOException) {
            throw MacException.Unreachable(error)
        }
        response.use {
            val text = it.body?.string()
            when {
                it.isSuccessful -> Unit
                it.code == 401 || it.code == 403 || it.code == 429 -> throw MacException.Refused(it.code, WireFormat.detail(text))
                it.code == 400 || it.code == 413 || it.code == 422 -> throw MacException.Rejected(WireFormat.detail(text))
                else -> throw MacException.Failed(it.code, WireFormat.detail(text))
            }
        }
    }
}
