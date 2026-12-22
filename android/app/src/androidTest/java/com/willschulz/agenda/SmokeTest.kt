package com.willschulz.agenda

import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.hasText
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.willschulz.agenda.pairing.Pairing
import com.willschulz.agenda.ui.MainActivity
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.CopyOnWriteArrayList

/**
 * On the emulator: a fake Mac on this device serves the recorded starter
 * board; the app, paired with it, shows the board, opens a project, and sends
 * a status change as a mutation.
 */
@RunWith(AndroidJUnit4::class)
class SmokeTest {
    @get:Rule val compose = createEmptyComposeRule()

    private val server = MockWebServer()
    private val posted = CopyOnWriteArrayList<String>()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val token = "smoke-test-token-0123456789"

    private fun asset(name: String) =
        InstrumentationRegistry.getInstrumentation().context.assets.open(name).bufferedReader().readText()

    @Before fun setUp() {
        val canonical = asset("fixtures/starter_canonical_v2.json")
        val order = asset("fixtures/starter_board_order.json")
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.getHeader("Authorization") != "Bearer $token") return MockResponse().setResponseCode(403)
                return when (request.path) {
                    "/api/remote/hello" -> json("""{"ok":true,"mac":"Test Mac","sync_schema":2}""")
                    "/api/sync/canonical-v2" -> json(canonical)
                    "/api/sync/board-order" -> json(order)
                    "/api/sync/mutations" -> {
                        val body = request.body.readUtf8()
                        posted += body
                        val m = JSONObject(body)
                        json(
                            JSONObject()
                                .put("schema_version", 2).put("mutation_id", m.getString("mutation_id"))
                                .put("mutation_fingerprint", "x").put("device_id", m.getString("device_id"))
                                .put("entity_id", m.getString("entity_id")).put("outcome", "accept")
                                .put("reason", "accepted").put("canonical_revision", m.getInt("base_revision") + 1)
                                .put("canonical_structure_revision", 0).toString(),
                        )
                    }
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()
        val container = context.container
        runBlocking { container.unpair() }
        container.pairWith(Pairing(server.url("/").toString().trimEnd('/'), token, "Test Mac", System.currentTimeMillis()))
    }

    @After fun tearDown() {
        runBlocking { context.container.unpair() }
        server.shutdown()
    }

    private fun json(body: String) = MockResponse().setHeader("Content-Type", "application/json").setBody(body)

    @Test fun showsTheBoardAndSendsAChange() {
        ActivityScenario.launch(MainActivity::class.java).use {
            compose.waitUntil(15_000) { compose.onAllNodesWithText("Correspondence").fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithText("Top of Mind".uppercase()).assertExists()
            compose.onNodeWithTag("board").performScrollToNode(hasText("Reading group"))
            compose.onNodeWithText("Reading group").assertExists()

            compose.onNodeWithTag("board").performScrollToNode(hasText("Correspondence"))
            compose.onNodeWithText("Correspondence").performClick()
            compose.waitUntil(5_000) { compose.onAllNodesWithText("Add todo…").fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithText("Book the meeting room").assertExists()

            // Tapping a todo's circle starts work on it: one scalar edit to the Mac.
            compose.onAllNodesWithText("Start working", useUnmergedTree = true).fetchSemanticsNodes()
            compose.onNodeWithTag("todo-Book the meeting room").assertExists()
            compose.onAllNodes(androidx.compose.ui.test.hasContentDescription("Start working"))[0].performClick()
            compose.waitUntil(10_000) { posted.isNotEmpty() }
            val sent = JSONObject(posted.first())
            assertEquals("scalar_edit", sent.getString("operation"))
            assertEquals("todo", sent.getString("entity_kind"))
            assertEquals(true, JSONObject(sent.getString("proposed_payload")).getBoolean("in_progress"))
        }
    }
}
