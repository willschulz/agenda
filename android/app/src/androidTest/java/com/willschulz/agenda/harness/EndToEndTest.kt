package com.willschulz.agenda.harness

import android.os.Build
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isEnabled
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.willschulz.agenda.container
import com.willschulz.agenda.data.Connection
import com.willschulz.agenda.feedback.Screenshot
import com.willschulz.agenda.model.DropIntent
import com.willschulz.agenda.model.TodoRecord
import com.willschulz.agenda.pairing.PairingCode
import com.willschulz.agenda.ui.MainActivity
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonPrimitive
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.FixMethodOrder
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.runners.MethodSorters

/**
 * Round trips between the app and the real Mac code (a dev server behind
 * the stand-in for `tailscale serve`; android/tools/e2e.sh runs it with
 * plain forwarding and again with every header tailscale serve adds). Each
 * change is checked on the Mac's side through its own API. The UI for the
 * same actions is in WalkthroughTest; here the app's repository makes the
 * changes, so a failure points at the transport and the Mac, not a tap.
 *
 * In name order; the last one revokes the device.
 */
@RunWith(AndroidJUnit4::class)
@FixMethodOrder(MethodSorters.NAME_ASCENDING)
class EndToEndTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val app get() = context.container
    private val repo get() = app.repository
    private val mac = Mac()

    @Before fun setUp() {
        val code = HarnessArgs.requirePaired()
        airplane(false)
        mac.offline(false)
        runBlocking {
            app.unpair()
            app.pair(PairingCode.parse(code, allowLocalHttp = true))
        }
        assertEquals(Connection.ONLINE, repo.status.value.connection)
    }

    @After fun tearDown() {
        runCatching { airplane(false) }
        runCatching { mac.offline(false) }
    }

    private fun phoneTodo(text: String): TodoRecord =
        repo.board.value.content.todos.values.firstOrNull { it.text == text } ?: error("no todo “$text” on the phone")

    private fun project(name: String) =
        repo.board.value.content.projects.values.first { it.name == name }.id

    private fun sync() = runBlocking { repo.sync() }

    @Test fun a_createEditCompleteAndReorderFromThePhoneReachTheMac() = runBlocking {
        val id = repo.createTodo(project("Life Stuff"), "Renew the library card") ?: error("not created")
        mac.eventually("created") { it.todo("Renew the library card")?.getString("project_name") == "Life Stuff" }

        repo.updateTodo(id, mapOf("text" to JsonPrimitive("Renew the library card online"), "effort" to JsonPrimitive(3)))
        mac.eventually("edited") { it.todo("Renew the library card online")?.optInt("effort") == 3 }

        repo.updateTodo(id, mapOf("completed" to JsonPrimitive(true)))
        mac.eventually("completed") { it.todo("Renew the library card online")?.optBoolean("completed") == true }

        // Reorder: "Find two more examples" above "Outline the next chapter", and back.
        val find = phoneTodo("Find two more examples").id
        val outline = phoneTodo("Outline the next chapter").id
        repo.moveTodo(project("Life Stuff"), outline, DropIntent.Before(find))
        mac.eventually("reordered") {
            val t = it.todos()
            t["Outline the next chapter"]!!.getInt("display_order") < t["Find two more examples"]!!.getInt("display_order")
        }
        repo.moveTodo(project("Life Stuff"), find, DropIntent.ChildOf(outline))
        mac.eventually("made a sub-item") {
            val t = it.todos()
            t["Find two more examples"]!!.opt("parent_id") == t["Outline the next chapter"]!!.get("id")
        }
        repo.moveTodo(project("Life Stuff"), find, DropIntent.Root(forLater = true))
        mac.eventually("moved to Later") { it.todo("Find two more examples")?.optBoolean("for_later") == true }
        // The Mac applies a change before the phone has its answer: wait for the outbox to empty.
        phoneEventually("the outbox empty, every change acknowledged") { repo.status.value.pendingCount == 0 }
        Unit
    }

    @Test fun b_macEditsShowOnThePhone() {
        mac.edit("Sketch the first screen", JSONObject().put("text", "Sketch the first two screens").put("flagged", true))
        sync()
        val t = phoneTodo("Sketch the first two screens")
        assertTrue(t.flagged)
        // And on screen, after a launch.
        ActivityScenario.launch(MainActivity::class.java).use {
            compose.waitFor(hasTestTag("card-Work Miscellany"), 20_000)
            compose.waitFor(hasText("Sketch the first two screens"))
        }
    }

    @Test fun c_conflictsResolveEitherWay() = runBlocking {
        // Keep Mac
        mac.edit("Choose the next book", JSONObject().put("text", "Choose the next two books"))
        repo.updateTodo(phoneTodo("Choose the next book").id, mapOf("text" to JsonPrimitive("Choose a short book")))
        repo.sync()
        val keep = repo.board.value.issues.single()
        repo.keepMac(keep.id)
        repo.sync()
        assertTrue(repo.board.value.issues.isEmpty())
        assertEquals("Choose the next two books", phoneTodo("Choose the next two books").text)
        mac.eventually("the Mac's version kept") { it.todo("Choose the next two books") != null }

        // Retry Mine
        mac.edit("Send the discussion questions", JSONObject().put("text", "Send the questions"))
        repo.updateTodo(phoneTodo("Send the discussion questions").id, mapOf("text" to JsonPrimitive("Send the questions on Monday")))
        repo.sync()
        val retry = repo.board.value.issues.single()
        assertTrue(retry.canRetry)
        repo.retryMine(retry.id)
        repo.sync()
        assertTrue(repo.board.value.issues.isEmpty())
        mac.eventually("the phone's version, retried") { it.todo("Send the questions on Monday") != null }
        Unit
    }

    @Test fun d_offlineChangesWaitAndReplay() = runBlocking {
        airplane(true)
        mac.offline(true)
        val id = phoneTodo("Collect the figures").id
        repo.updateTodo(id, mapOf("in_progress" to JsonPrimitive(true)))
        repo.createTodo(project("Correspondence"), "Written on the train")
        repo.sync()
        assertEquals(Connection.UNREACHABLE, repo.status.value.connection)
        assertEquals(2, repo.status.value.pendingCount)
        assertTrue(mac.todo("Written on the train") == null)

        mac.offline(false)
        airplane(false)
        repo.sync()
        phoneEventually("both replayed from the outbox") { repo.status.value.pendingCount == 0 }
        mac.eventually("both replayed") {
            it.todo("Collect the figures")?.optBoolean("in_progress") == true && it.todo("Written on the train") != null
        }
        Unit
    }

    @Test fun e_feedbackReachesTheMacAndWaitsWhileItCant() = runBlocking {
        val before = mac.feedback().length()
        val png = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0)
        mac.offline(true)
        app.feedback.add("Sent while the Mac was away.", "Board", "test", "Emulator", "16", Screenshot(png, "png"))
        assertEquals(0, app.feedback.flush())
        assertEquals(1, app.feedback.pending.value)
        mac.offline(false)
        assertEquals(1, app.feedback.flush())
        assertEquals(0, app.feedback.pending.value)
        mac.eventually("the feedback") { it.feedback().length() == before + 1 }
        val item = mac.feedback().getJSONObject(0)
        assertEquals("Sent while the Mac was away.", item.getString("note"))
        assertEquals("Emulator", item.getString("device"))
        Unit
    }

    /** Android 14+: taking a system screenshot offers to send that screen as feedback. */
    @Test fun f_aScreenshotOffersFeedback() {
        assumeTrue(Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
        val before = mac.feedback().length()
        ActivityScenario.launch(MainActivity::class.java).use {
            compose.waitFor(hasTestTag("board"), 20_000)
            shell("input keyevent 120") // KEYCODE_SYSRQ: the system screenshot, as power + volume down
            compose.waitFor(hasTestTag("feedback-offer"), 10_000)
            compose.onNodeWithTag("feedback-offer-send").performClick()
            compose.waitFor(hasTestTag("feedback-note"))
            // The system's screenshot preview takes window focus for a few seconds; typing
            // before the app has it back can be dropped, leaving Send disabled, and a tap on
            // a disabled Send does nothing, silently (a CI flake). So: focus, text, enabled.
            phoneEventually("the app's window focused again after the system screenshot", 20_000) {
                var focused = false
                it.onActivity { activity -> focused = activity.hasWindowFocus() }
                focused
            }
            compose.onNodeWithTag("feedback-note").performTextInput("Offered after a screenshot.")
            compose.waitFor(hasTestTag("feedback-note") and hasText("Offered after a screenshot.", substring = true))
            compose.waitFor(hasTestTag("feedback-send") and isEnabled())
            compose.onNodeWithTag("feedback-send").performScrollTo().performClick()
            phoneEventually("the feedback screen closed, the note kept or sent") {
                compose.onAllNodes(hasTestTag("feedback-note")).fetchSemanticsNodes().isEmpty()
            }
            // Encoding a full-screen PNG and sending it is slow on a software-rendered CI emulator.
            try {
                mac.eventually("the offered feedback, with its screenshot", 60_000) {
                    val items = it.feedback()
                    items.length() == before + 1 && items.getJSONObject(0).getString("screen") == "Board" &&
                        !items.getJSONObject(0).isNull("screenshot_path")
                }
            } catch (error: AssertionError) {
                throw AssertionError("${error.message}; the Mac has ${mac.feedback()}; the phone still holds " +
                    "${app.feedback.items().map { it.screen }}", error)
            }
            compose.waitFor(hasText("Feedback sent to", substring = true))
        }
    }

    @Test fun z_aRevokedPhoneIsLockedOutAndSaysSo() {
        mac.revoke()
        sync()
        assertEquals(Connection.REFUSED, repo.status.value.connection)
        // Its changes wait rather than vanish, and nothing more reaches the Mac.
        runBlocking { repo.updateTodo(phoneTodo("Draft the quarterly update").id, mapOf("flagged" to JsonPrimitive(true))) }
        sync()
        assertEquals(1, repo.status.value.pendingCount)
        assertTrue(mac.todo("Draft the quarterly update")!!.optBoolean("flagged").not())
        ActivityScenario.launch(MainActivity::class.java).use {
            compose.waitFor(hasText("didn’t accept this phone", substring = true), 20_000)
        }
    }
}
