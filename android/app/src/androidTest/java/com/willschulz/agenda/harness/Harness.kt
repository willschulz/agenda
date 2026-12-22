package com.willschulz.agenda.harness

import android.graphics.Bitmap
import android.os.ParcelFileDescriptor
import android.util.Log
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.ComposeTestRule
import androidx.test.platform.app.InstrumentationRegistry
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assume.assumeTrue
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.TimeUnit

/**
 * What android/tools/walkthrough.sh and e2e.sh pass to the instrumented
 * tests (`am instrument -e <name> <value>`). Without a pairing code the
 * harness tests are skipped, so a plain `connectedAndroidTest` runs only the
 * self-contained ones.
 */
object HarnessArgs {
    private val args get() = InstrumentationRegistry.getArguments()
    /** The pairing code the stand-in for tailscale serve wrote (its URL is the stand-in on 127.0.0.1). */
    val pairingCode: String? get() = args.getString("pairingCode")
    /** The dev server's own local API, through `adb reverse` (for checks and edits "on the Mac"). */
    val macApi: String get() = args.getString("macApi") ?: "http://127.0.0.1:8595"
    /** The stand-in itself, for its offline/online switch. */
    val standin: String get() = args.getString("standin") ?: "http://127.0.0.1:8596"
    /** The folder name for this run's screenshots: light-1.0x, dark-1.5x… */
    val variant: String get() = args.getString("variant") ?: "default"

    fun requirePaired(): String {
        val code = pairingCode
        assumeTrue("No pairing code: run through android/tools/walkthrough.sh or e2e.sh", !code.isNullOrBlank())
        return code!!
    }
}

/** Runs a shell command as the shell user (airplane mode, font scale). */
fun shell(command: String): String {
    val pfd: ParcelFileDescriptor = InstrumentationRegistry.getInstrumentation().uiAutomation.executeShellCommand(command)
    return ParcelFileDescriptor.AutoCloseInputStream(pfd).bufferedReader().readText()
}

fun airplane(on: Boolean) {
    shell("cmd connectivity airplane-mode ${if (on) "enable" else "disable"}")
}

/**
 * Numbered screenshots of the whole display (dialogs, menus and the system
 * bars included) in the app's external files folder:
 * `walkthrough/<variant>/NN-<name>.png`. The script pulls the folder.
 */
class Shots(private val compose: ComposeTestRule, variant: String = HarnessArgs.variant) {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    val dir: File = File(context.getExternalFilesDir(null), "walkthrough/$variant").apply {
        deleteRecursively(); mkdirs()
    }
    private var n = 0

    fun take(name: String) {
        compose.waitForIdle()
        Thread.sleep(SETTLE_MILLIS) // ripples, the keyboard, sheet motion
        compose.waitForIdle()
        n += 1
        val bitmap: Bitmap = InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot()
            ?: error("no screenshot")
        val file = File(dir, "%02d-%s.png".format(n, name))
        FileOutputStream(file).use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        Log.i("AgendaWalkthrough", "shot ${file.name}")
    }

    companion object { const val SETTLE_MILLIS = 700L }
}

/**
 * The Mac side of a round trip: the dev server's local API, as programs on
 * the Mac use it (no proxy, no token), plus the stand-in's offline switch.
 */
class Mac(private val api: String = HarnessArgs.macApi, private val standin: String = HarnessArgs.standin) {
    private val client = OkHttpClient.Builder().readTimeout(20, TimeUnit.SECONDS).build()
    private val json = "application/json".toMediaType()

    private fun call(method: String, url: String, body: Any? = null): String {
        val builder = Request.Builder().url(url)
        val payload = body?.toString()?.toRequestBody(json)
        when (method) {
            "GET" -> builder.get()
            "DELETE" -> builder.delete(payload)
            else -> builder.method(method, payload ?: "{}".toRequestBody(json))
        }
        client.newCall(builder.build()).execute().use {
            val text = it.body?.string() ?: ""
            check(it.isSuccessful) { "$method $url → ${it.code} $text" }
            return text
        }
    }

    /** Every todo on the Mac, by its text (the last one wins if two share it). */
    fun todos(): Map<String, JSONObject> {
        val out = linkedMapOf<String, JSONObject>()
        val projects = JSONObject(call("GET", "$api/api/projects")).getJSONObject("projects")
        projects.keys().forEach { row ->
            val list = projects.getJSONArray(row)
            for (i in 0 until list.length()) {
                val project = list.getJSONObject(i)
                val todos = project.getJSONArray("todos")
                for (j in 0 until todos.length()) {
                    val t = todos.getJSONObject(j)
                    t.put("project_name", project.getString("name"))
                    out[t.getString("text")] = t
                }
            }
        }
        return out
    }

    fun todo(text: String): JSONObject? = todos()[text]

    fun edit(text: String, fields: JSONObject) {
        val id = todo(text)?.getInt("id") ?: error("no todo “$text” on the Mac")
        call("PATCH", "$api/api/todos/$id", fields)
    }

    fun revoke(deviceName: String = "Emulator") {
        val devices = JSONObject(call("GET", "$api/api/remote?detect=false")).getJSONArray("devices")
        val ids = (0 until devices.length()).map { devices.getJSONObject(it) }.filter { it.getString("name") == deviceName }
        check(ids.isNotEmpty()) { "no paired device named $deviceName" }
        ids.forEach { call("DELETE", "$api/api/remote/devices/${it.getInt("id")}") }
    }

    fun feedback(): JSONArray = JSONObject(call("GET", "$api/api/feedback")).getJSONArray("items")

    /** The meetings the Mac has filed, newest first (its local API, as Agenda for Mac lists them). */
    fun meetings(): List<JSONObject> {
        val list = JSONObject(call("GET", "$api/api/meetings")).getJSONArray("meetings")
        return (0 until list.length()).map { list.getJSONObject(it) }
    }

    fun meeting(title: String): JSONObject? = meetings().firstOrNull { it.optString("title") == title }

    /**
     * Stands in for Agenda for Mac's meeting helper: files a made-up
     * transcript for a recording that's waiting for one, the way the helper
     * does when it has transcribed the audio.
     */
    fun transcribe(macMeetingId: Int, lines: List<Pair<String, String>>) {
        val speakers = JSONArray()
        val turns = JSONArray()
        lines.map { it.first }.distinct().forEachIndexed { i, who ->
            speakers.put(JSONObject().put("key", "S${i + 1}").put("label", who).put("speakingSeconds", 2))
        }
        val keys = lines.map { it.first }.distinct()
        lines.forEachIndexed { i, (who, said) ->
            turns.put(JSONObject().put("speakerKey", "S${keys.indexOf(who) + 1}").put("start", i * 2.0)
                .put("end", i * 2.0 + 1.8).put("text", said))
        }
        val transcript = JSONObject().put("speakers", speakers).put("turns", turns).put("recordedOn", "mac")
        call("PUT", "$api/api/meeting-transcriptions/$macMeetingId", JSONObject().put("transcript", transcript).put("markdown", ""))
    }

    fun offline(on: Boolean) { call("POST", "$standin/__standin/${if (on) "offline" else "online"}") }

    /** Waits for the Mac to agree, or fails with what it last said. */
    fun eventually(what: String, timeoutMillis: Long = 20_000, check: (Mac) -> Boolean) {
        val end = System.currentTimeMillis() + timeoutMillis
        var last: Throwable? = null
        while (System.currentTimeMillis() < end) {
            try {
                if (check(this)) return
            } catch (error: Throwable) {
                last = error
            }
            Thread.sleep(300)
        }
        throw AssertionError("The Mac never showed: $what", last)
    }
}

/**
 * Waits for something on the phone's side to hold (polling, with a deadline),
 * or fails with [what]. For state another thread settles: the Mac can apply a
 * change before the phone has read its answer and emptied the outbox.
 */
fun phoneEventually(what: String, timeoutMillis: Long = 20_000, check: () -> Boolean) {
    val end = System.currentTimeMillis() + timeoutMillis
    while (!check()) {
        if (System.currentTimeMillis() > end) throw AssertionError("The phone never showed: $what")
        Thread.sleep(100)
    }
}

/** A todo row's status circle ("Start working", "Complete", "Reopen"). */
fun checkOf(text: String, label: String): SemanticsMatcher =
    hasContentDescription(label) and hasAnyAncestor(hasTestTag("todo-$text"))

fun ComposeTestRule.waitFor(matcher: SemanticsMatcher, timeoutMillis: Long = 15_000) {
    waitUntil(timeoutMillis) { onAllNodes(matcher, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
}

fun ComposeTestRule.waitGone(matcher: SemanticsMatcher, timeoutMillis: Long = 15_000) {
    waitUntil(timeoutMillis) { onAllNodes(matcher, useUnmergedTree = true).fetchSemanticsNodes().isEmpty() }
}

fun ComposeTestRule.waitForText(text: String, substring: Boolean = false, timeoutMillis: Long = 15_000) =
    waitFor(hasText(text, substring = substring), timeoutMillis)
