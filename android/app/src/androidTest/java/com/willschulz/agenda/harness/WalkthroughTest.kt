package com.willschulz.agenda.harness

import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performImeAction
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.test.core.app.ActivityScenario
import androidx.test.espresso.Espresso
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.willschulz.agenda.container
import com.willschulz.agenda.ui.MainActivity
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.time.LocalDate

/**
 * The emulator walkthrough: pair with a dev server through the stand-in for
 * `tailscale serve`, then every screen and main action, a screenshot per
 * step (android/tools/walkthrough.sh runs it in light and dark, at 1.0× and
 * 1.5× font, and pulls the pictures). Each change is also checked on the
 * Mac's side, through its own API, not only in the app.
 *
 * Runs on the fixture board make_fixture_board.py fills (made-up todos).
 */
@RunWith(AndroidJUnit4::class)
class WalkthroughTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val mac = Mac()
    private lateinit var shots: Shots

    @Before fun setUp() {
        HarnessArgs.requirePaired()
        runBlocking { context.container.unpair() }
        airplane(false)
        mac.offline(false)
        shots = Shots(compose)
    }

    @After fun tearDown() {
        runCatching { airplane(false) }
        runCatching { mac.offline(false) }
    }

    private fun shot(name: String) = shots.take(name)
    private fun tag(t: String) = compose.onNodeWithTag(t, useUnmergedTree = false)
    private fun text(t: String) = compose.onNodeWithText(t)
    private fun inProject(rowText: String) = compose.onNodeWithTag("project").performScrollToNode(hasTestTag("todo-$rowText"))
    private fun row(rowText: String) = tag("todo-$rowText")
    private fun longPress(rowText: String) {
        inProject(rowText)
        row(rowText).performTouchInput { longClick() }
        compose.waitForText("Details…")
    }
    private fun menu(item: String) = text(item).performScrollTo().performClick()
    /** Save in the details sheet, with the keyboard out of the way (at 1.5× it can cover the button). */
    private fun save() {
        // Espresso gives up when the sheet's window, not the activity's, has focus; that's fine.
        runCatching { Espresso.closeSoftKeyboard() }
        compose.waitForIdle()
        tag("details-save").performScrollTo().performClick()
        compose.waitGone(hasTestTag("details-save"), 10_000)
    }
    private fun sync() = runBlocking { context.container.repository.sync() }

    @Test fun everyScreenAndMainAction() {
        val code = HarnessArgs.requirePaired()
        ActivityScenario.launch(MainActivity::class.java).use {
            try {
                walk(code)
            } catch (error: Throwable) {
                runCatching { shot("FAILED") } // what the screen showed when it stopped
                throw error
            }
        }
    }

    private fun walk(code: String) {
        run {
            // ---- Pairing ------------------------------------------------------------------
            compose.waitFor(hasTestTag("pairing-paste"))
            shot("pairing-welcome")
            tag("pairing-paste").performScrollTo().performClick()
            tag("pairing-code").performTextInput(code)
            shot("pairing-code-pasted")
            tag("pairing-connect").performScrollTo().performClick()

            // ---- Board --------------------------------------------------------------------
            compose.waitFor(hasTestTag("card-Correspondence"), 30_000)
            shot("board")
            tag("board").performScrollToNode(hasTestTag("card-Reading group"))
            shot("board-scrolled")
            tag("board").performScrollToNode(hasTestTag("card-Correspondence"))
            tag("board").performTouchInput { swipeDown() }
            compose.waitForText("Correspondence")

            // ---- Project ------------------------------------------------------------------
            text("Correspondence").performClick()
            compose.waitFor(hasTestTag("add-todo"))
            shot("project")

            // Add
            tag("add-todo").performTextInput("Call the caterer")
            shot("add-todo-typed")
            tag("add-todo").performImeAction()
            compose.waitFor(hasTestTag("todo-Call the caterer"))
            Espresso.closeSoftKeyboard()
            mac.eventually("the new todo") { it.todo("Call the caterer") != null }
            shot("add-todo-on-mac")

            // Edit: text, effort, deadline
            inProject("Call the caterer")
            compose.onNode(hasText("Call the caterer") and hasAnyAncestorTag("todo-Call the caterer")).performClick()
            compose.waitFor(hasTestTag("details-text"))
            shot("details")
            tag("details-text").performTextReplacement("Call the caterer about numbers")
            tag("effort-2").performScrollTo().performClick()
            shot("details-edited")
            tag("details-deadline").performScrollTo().performClick()
            compose.waitForText("Set")
            shot("deadline-picker")
            text("Set").performClick()
            save()
            compose.waitFor(hasTestTag("todo-Call the caterer about numbers"))
            mac.eventually("the edit, effort and deadline") {
                val t = it.todo("Call the caterer about numbers") ?: return@eventually false
                t.optInt("effort") == 2 && t.optString("deadline") == LocalDate.now().toString()
            }
            inProject("Call the caterer about numbers")
            shot("edited-on-mac")

            // Status cycle: open → working → done
            val caterer = "Call the caterer about numbers"
            compose.onNode(checkOf(caterer, "Start working")).performClick()
            compose.waitFor(checkOf(caterer, "Complete"))
            mac.eventually("working") { it.todo(caterer)?.optBoolean("in_progress") == true }
            shot("status-working")
            compose.onNode(checkOf(caterer, "Complete")).performClick()
            compose.waitFor(checkOf(caterer, "Reopen"))
            mac.eventually("done") { it.todo(caterer)?.optBoolean("completed") == true }
            shot("status-done")

            // Long-press menu, Later
            longPress("Book the meeting room")
            shot("menu")
            menu("Move to Later")
            mac.eventually("moved to Later") { it.todo("Book the meeting room")?.optBoolean("for_later") == true }
            compose.onNodeWithTag("project").performScrollToNode(hasText("LATER…", substring = true))
            compose.onNode(hasText("LATER… (2)")).performClick()
            inProject("Book the meeting room")
            shot("later")

            // Indent: under the todo above it
            val reply = "Reply to the venue about dates"
            val calendar = "Check the shared calendar"
            longPress(reply)
            menu("Indent")
            mac.eventually("indented") {
                val todos = it.todos()
                todos[reply]?.opt("parent_id") == todos[calendar]?.get("id")
            }
            inProject(reply)
            shot("indented")

            // Outdent, then reorder: up above it
            longPress(reply)
            menu("Outdent")
            mac.eventually("outdented") { it.todo(reply)?.opt("parent_id") == JSONObject.NULL }
            longPress(reply)
            menu("Move up")
            mac.eventually("moved up") {
                val t = it.todos()
                t[reply]!!.getInt("display_order") < t[calendar]!!.getInt("display_order")
            }
            inProject(reply)
            shot("moved-up")

            // ---- A Mac edit shows on the phone -------------------------------------------
            mac.edit("Ask for comments", JSONObject().put("text", "Ask two people for comments"))
            compose.onNodeWithTag("project").performTouchInput { swipeDown() }
            compose.waitFor(hasTestTag("todo-Ask two people for comments"), 20_000)
            inProject("Ask two people for comments")
            shot("mac-edit-on-phone")

            // ---- A conflict: the Mac and the phone edit the same text --------------------
            // (Before the offline step: the network coming back sets off refreshes that could
            // pick up the Mac's edit first.)
            // The phone opens the todo and types; meanwhile the Mac changes it; then the
            // phone saves an edit based on the old text. (Mac edit last, just before Save,
            // so the phone's own refresh can't pick it up first.)
            sync()
            compose.onNodeWithTag("project").performScrollToNode(hasText("OTHERS…", substring = true))
            inProject("Wait for the signed form")
            compose.onNode(hasText("Wait for the signed form") and hasAnyAncestorTag("todo-Wait for the signed form")).performClick()
            compose.waitFor(hasTestTag("details-text"))
            tag("details-text").performTextReplacement("Wait for the form from Alex")
            mac.edit("Wait for the signed form", JSONObject().put("text", "Wait for the countersigned form"))
            save()
            // The issue row sits at the top of the list, maybe scrolled out of view (and out of the tree).
            compose.waitUntil(20_000) { context.container.repository.board.value.issues.isNotEmpty() }
            compose.onNodeWithTag("project").performScrollToNode(hasText("changed on your Mac first", substring = true))
            shot("conflict")
            compose.onNode(hasText("changed on your Mac first", substring = true)).performClick()
            compose.waitForText("Resolve conflict")
            shot("conflict-dialog")
            text("Retry Mine").performClick()
            mac.eventually("the phone's version, retried") { it.todo("Wait for the form from Alex") != null }
            compose.waitGone(hasText("changed on your Mac first", substring = true), 20_000)
            shot("conflict-resolved")

            // ---- Offline: airplane mode and the Mac out of reach, then back ----------------
            airplane(true)
            mac.offline(true)
            longPress("Reply to the venue about dates")
            menu("Flag")
            compose.waitUntil(30_000) {
                context.container.repository.status.value.let { it.pendingCount == 1 && it.connection == com.willschulz.agenda.data.Connection.UNREACHABLE }
            }
            compose.onNodeWithTag("project").performScrollToNode(hasTestTag("sync-banner"))
            shot("offline-waiting")
            assertTrue(mac.todo("Reply to the venue about dates")!!.optBoolean("flagged").not())
            mac.offline(false)
            airplane(false)
            mac.eventually("the change made offline, replayed", 45_000) {
                it.todo("Reply to the venue about dates")?.optBoolean("flagged") == true
            }
            compose.waitUntil(20_000) { context.container.repository.status.value.pendingCount == 0 }
            compose.onNodeWithTag("project").performScrollToNode(hasTestTag("todo-Reply to the venue about dates"))
            compose.waitGone(hasTestTag("sync-banner"), 20_000)
            shot("back-online")

            // ---- Search -------------------------------------------------------------------
            compose.onNode(hasContentDescription("Back")).performClick()
            compose.waitFor(hasTestTag("board"))
            compose.onNode(hasContentDescription("Search")).performClick()
            compose.waitFor(hasSetTextAction())
            compose.onNode(hasSetTextAction()).performTextInput("book")
            compose.waitForText("Choose the next book")
            shot("search")
            compose.onNode(hasContentDescription("Back")).performClick()

            // ---- Meetings: record, pause, wait for the Mac, send, transcribed ---------------
            compose.waitFor(hasTestTag("board"))
            meetings()

            // ---- Settings and feedback -----------------------------------------------------
            compose.waitFor(hasTestTag("board"))
            tag("open-settings").performClick()
            compose.waitForText("Settings")
            shot("settings")
            tag("send-feedback").performScrollTo().performClick()
            compose.waitFor(hasTestTag("feedback-note"))
            tag("feedback-note").performTextInput("The board's cards could show who's responsible.")
            shot("feedback")
            compose.waitFor(hasTestTag("feedback-send") and androidx.compose.ui.test.isEnabled())
            tag("feedback-send").performScrollTo().performClick()
            mac.eventually("the feedback, on the Mac") {
                val items = it.feedback()
                items.length() == 1 && items.getJSONObject(0).getString("screen") == "Board" &&
                    !items.getJSONObject(0).isNull("screenshot_path")
            }
            compose.waitForText("Settings")
            tag("send-feedback").performScrollTo()
            shot("feedback-sent")

            // ---- Feedback offered after a screenshot (Android 14+) --------------------------
            compose.onNode(hasContentDescription("Back")).performClick()
            compose.waitFor(hasTestTag("board"))
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                shell("input keyevent 120") // the system screenshot, as power + volume down
                compose.waitFor(hasTestTag("feedback-offer"), 10_000)
                shot("feedback-offer")
                text("Not now").performClick()
                compose.waitGone(hasTestTag("feedback-offer"))
                Thread.sleep(8_000) // the system's screenshot preview, gone before the next shots
            }

            // ---- Revoked on the Mac: the phone says so ------------------------------------
            tag("open-settings").performClick()
            compose.waitForText("Check now")
            mac.revoke()
            text("Check now").performScrollTo().performClick()
            compose.waitForText("Didn’t accept this phone", substring = true, timeoutMillis = 20_000)
            compose.onNode(hasContentDescription("Back")).performClick()
            compose.waitFor(hasText("didn’t accept this phone", substring = true), 20_000)
            shot("revoked")

            // ---- Unpair -------------------------------------------------------------------
            tag("open-settings").performClick()
            tag("unpair").performScrollTo().performClick()
            compose.waitForText("Unpair this phone?")
            shot("unpair-confirm")
            text("Unpair").performClick()
            compose.waitFor(hasTestTag("pairing-paste"))
            shot("unpaired")
            assertEquals(null, context.container.pairing.value)
        }
    }

    /**
     * The Meetings screens. Recording reads a made-up WAV instead of the
     * microphone (DebugAudio, debug builds; the harness build records the
     * emulator's silent microphone), with the permissions granted up front so
     * no system dialog comes up. The Mac's side is the dev server: it files
     * the upload like Agenda for Mac, and [Mac.transcribe] stands in for its
     * meeting helper.
     */
    private fun meetings() {
        grantRecordingPermissions()
        DebugSpeech.write(java.io.File(context.filesDir, "debug-input.wav"))
        val title = "Planning with Sam"
        val back = { compose.onNode(hasContentDescription("Back")).performClick() }

        tag("open-meetings").performClick()
        compose.waitFor(hasTestTag("new-meeting"))
        shot("meetings-empty")

        // New meeting: its details, then Record.
        tag("new-meeting").performClick()
        compose.waitFor(hasTestTag("record"))
        shot("meeting-new")
        tag("meeting-title").performTextInput(title)
        tag("meeting-project").performScrollTo().performClick()
        compose.waitFor(hasTestTag("project-picker"))
        shot("meeting-project-picker")
        compose.onNode(hasText("Reading group") and hasAnyAncestorTag("project-picker")).performClick()
        compose.waitGone(hasTestTag("project-picker"))
        tag("meeting-person").performScrollTo().performTextInput("Sam")
        tag("meeting-add-person").performClick()
        compose.waitFor(hasText("Sam") and hasAnyAncestorTag("meeting"))
        runCatching { Espresso.closeSoftKeyboard() }
        tag("meeting-sensitive").performScrollTo()
        shot("meeting-details-filled")

        // Recording, paused, and the list while it records.
        tag("record").performScrollTo().performClick()
        compose.waitFor(hasTestTag("recorder"), 15_000)
        compose.waitFor(hasText("0:03"), 15_000)
        shot("meeting-recording")
        tag("pause").performClick()
        compose.waitFor(hasTestTag("resume"))
        shot("meeting-paused")
        tag("resume").performClick()
        compose.waitFor(hasTestTag("pause"))
        back()
        compose.waitFor(hasTestTag("live-banner"))
        shot("meetings-live")

        // Stopped while the Mac is out of reach: it waits on the phone.
        mac.offline(true)
        tag("live-banner").performClick()
        compose.waitFor(hasTestTag("stop"))
        tag("stop").performClick()
        compose.waitFor(hasTestTag("status-card"), 20_000)
        compose.waitFor(hasText("Waiting for your Mac") and hasAnyAncestorTag("status-card"), 20_000)
        shot("meeting-waiting")
        back()
        compose.waitFor(hasText("Can’t reach", substring = true), 30_000)
        shot("meetings-waiting")
        assertTrue(mac.meeting(title) == null)

        // Back in reach: Send now, filed on the Mac with its project and people.
        mac.offline(false)
        tag("meeting-row").performClick()
        compose.waitFor(hasTestTag("send-now"))
        tag("send-now").performClick()
        compose.waitFor(hasText("Filed on", substring = true), 30_000)
        shot("meeting-sent")
        mac.eventually("the recording, filed on the Mac") { m ->
            val filed = m.meeting(title) ?: return@eventually false
            val projects = filed.optJSONArray("projects")
            projects != null && (0 until projects.length()).any { projects.getJSONObject(it).optString("name") == "Reading group" }
        }

        // The Mac transcribes it; the phone learns that next time it looks.
        mac.transcribe(mac.meeting(title)!!.getInt("id"), listOf(
            "Me" to "Let's pick the next book by Friday.",
            "Sam" to "I'll bring three suggestions.",
        ))
        back()
        compose.waitFor(hasTestTag("stage-transcribed"), 30_000)
        shot("meetings-transcribed")
        tag("meeting-row").performClick()
        compose.waitFor(hasTestTag("status-card"))
        shot("meeting-transcribed")
        tag("delete-meeting").performScrollTo()
        shot("meeting-about")
        tag("delete-meeting").performClick()
        compose.waitForText("Delete this recording from the phone?")
        shot("meeting-delete-confirm")
        text("Cancel").performClick()
        back()
        compose.waitFor(hasTestTag("meeting-row"))
        back()
    }

    private fun grantRecordingPermissions() {
        val app = context.packageName
        shell("pm grant $app android.permission.RECORD_AUDIO")
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
            shell("pm grant $app android.permission.POST_NOTIFICATIONS")
        }
    }
}

fun hasAnyAncestorTag(tag: String) = androidx.compose.ui.test.hasAnyAncestor(hasTestTag(tag))

/**
 * A made-up recording for DebugAudio: 16 kHz mono 16-bit PCM, a few seconds
 * of voice-like bursts (a low tone with its overtones, in syllables of
 * varying loudness), so the level meter moves and the upload has real bytes.
 */
object DebugSpeech {
    fun write(file: java.io.File, seconds: Int = 20) {
        val rate = 16_000
        val samples = rate * seconds
        val pcm = java.nio.ByteBuffer.allocate(samples * 2).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        val random = java.util.Random(7)
        val syllable = rate / 4
        var loudness = 0.5
        for (i in 0 until samples) {
            if (i % syllable == 0) loudness = if (random.nextInt(5) == 0) 0.0 else 0.25 + 0.6 * random.nextDouble()
            val t = i.toDouble() / rate
            val envelope = kotlin.math.sin(Math.PI * (i % syllable) / syllable)
            val voice = 0.6 * kotlin.math.sin(2 * Math.PI * 140 * t) + 0.3 * kotlin.math.sin(2 * Math.PI * 280 * t) +
                0.1 * kotlin.math.sin(2 * Math.PI * 560 * t)
            pcm.putShort((voice * envelope * loudness * 26_000).toInt().toShort())
        }
        val data = pcm.array()
        val header = java.nio.ByteBuffer.allocate(44).order(java.nio.ByteOrder.LITTLE_ENDIAN).apply {
            put("RIFF".toByteArray()); putInt(36 + data.size); put("WAVE".toByteArray())
            put("fmt ".toByteArray()); putInt(16); putShort(1); putShort(1); putInt(rate); putInt(rate * 2)
            putShort(2); putShort(16)
            put("data".toByteArray()); putInt(data.size)
        }.array()
        file.outputStream().use { it.write(header); it.write(data) }
    }
}
