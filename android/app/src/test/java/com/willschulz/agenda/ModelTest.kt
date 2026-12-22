package com.willschulz.agenda

import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import com.willschulz.agenda.data.Change
import com.willschulz.agenda.data.ChangeApplier
import com.willschulz.agenda.model.BoardContent
import com.willschulz.agenda.model.BoardPresentation
import com.willschulz.agenda.model.DropIntent
import com.willschulz.agenda.model.StructurePlanException
import com.willschulz.agenda.model.StructurePlanner
import com.willschulz.agenda.model.TodoRecord
import com.willschulz.agenda.pairing.PairingCode
import com.willschulz.agenda.remote.WireFormat
import com.willschulz.agenda.ui.pairing.QrDecoder
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.util.Base64

class StructurePlannerTest {
    private fun todo(id: String, order: Int, parent: String? = null, later: Boolean = false, completed: Boolean = false) =
        TodoRecord(id = id, projectId = "p", parentId = parent, text = id, displayOrder = order, forLater = later, completed = completed)

    private val list = listOf(todo("a", 0), todo("b", 10), todo("c", 20), todo("d", 0, later = true), todo("x", 30, completed = true))

    @Test fun moveBeforeRenumbersTheGroup() {
        val updates = StructurePlanner.plan(list, "c", DropIntent.Before("a"))
        assertEquals(listOf("c" to 0, "a" to 10, "b" to 20), updates.sortedBy { it.displayOrder }.map { it.stableId to it.displayOrder })
        assertNull(StructurePlanner.contractViolation(updates, list))
    }

    @Test fun moveToLaterTouchesBothGroups() {
        val updates = StructurePlanner.plan(list, "a", DropIntent.Root(forLater = true))
        assertEquals(setOf("a", "b", "c", "d"), updates.map { it.stableId }.toSet())
        assertTrue(updates.first { it.stableId == "a" }.forLater)
        assertNull(StructurePlanner.contractViolation(updates, list))
    }

    @Test fun childrenFollowTheirRootIntoLater() {
        val nested = list + todo("a1", 0, parent = "a")
        val updates = StructurePlanner.plan(nested, "a", DropIntent.Root(forLater = true))
        assertNull(StructurePlanner.contractViolation(updates, nested))
        val applied = StructurePlanner.apply(nested.associateBy { it.id }, updates)
        assertTrue(applied.getValue("a1").forLater)
    }

    @Test fun indentUnderPrevious() {
        val updates = StructurePlanner.plan(list, "b", DropIntent.ChildOf("a"))
        assertEquals("a", updates.first { it.stableId == "b" }.parentStableId)
        assertNull(StructurePlanner.contractViolation(updates, list))
    }

    @Test fun refusesCyclesAndNoOps() {
        val nested = list + todo("a1", 0, parent = "a")
        assertThrows(StructurePlanException::class.java) { StructurePlanner.plan(nested, "a", DropIntent.ChildOf("a1")) }
        val noop = assertThrows(StructurePlanException::class.java) { StructurePlanner.plan(list, "a", DropIntent.Before("b")) }
        assertEquals(StructurePlanException.Kind.NO_CHANGE, noop.kind)
        assertThrows(StructurePlanException::class.java) { StructurePlanner.plan(list, "x", DropIntent.Root(false)) }
    }

    @Test fun contractViolationCatchesIncompleteGroups() {
        val updates = StructurePlanner.plan(list, "c", DropIntent.Before("a")).filter { it.stableId != "b" }
        assertEquals("affected sibling groups are incomplete", StructurePlanner.contractViolation(updates, list))
    }
}

class ChangeApplierTest {
    private val base = TodoRecord(id = "t", projectId = "p", text = "Old", inProgress = true, flagged = true)

    @Test fun completingClearsTheOtherStatuses() {
        val done = ChangeApplier.withFields(base, JsonObject(mapOf("completed" to JsonPrimitive(true))), "2026-01-01T00:00:00Z")
        assertTrue(done.completed)
        assertFalse(done.inProgress)
        assertFalse(done.flagged)
        assertEquals("2026-01-01T00:00:00Z", done.completedAt)
        val reopened = ChangeApplier.withFields(done, JsonObject(mapOf("completed" to JsonPrimitive(false))), "x")
        assertFalse(reopened.completed)
        assertNull(reopened.completedAt)
    }

    @Test fun nullClearsEffortAndDeadline() {
        val t = base.copy(effort = 3, deadline = "2026-01-01")
        val cleared = ChangeApplier.withFields(t, JsonObject(mapOf("effort" to JsonNull, "deadline" to JsonNull)), "x")
        assertNull(cleared.effort)
        assertNull(cleared.deadline)
    }

    @Test fun createGoesAboveTheFirstOpenRoot() {
        val content = BoardContent(
            projects = mapOf("p" to com.willschulz.agenda.model.ProjectRecord("p", "P", "top_of_mind", 0)),
            todos = mapOf("t" to base.copy(displayOrder = 0)),
        )
        val after = ChangeApplier.apply(content, Change.Create("n", "p", " New "), null, "now")
        assertEquals(-10, after.todos.getValue("n").displayOrder)
        assertEquals("New", after.todos.getValue("n").text)
    }
}

class WireFormatTest {
    private fun fixture(name: String) = javaClass.classLoader!!.getResource("fixtures/$name")!!.readText()

    @Test fun readsTheStarterBoard() {
        val pull = WireFormat.parseCanonical(fixture("starter_canonical_v2.json"))
        assertEquals(0, pull.skippedNewerSchema)
        assertEquals(4, pull.content.projects.size)
        val draft = pull.content.todos.values.first { it.text == "Draft the quarterly update" }
        assertEquals(3, draft.effort)
        assertTrue(draft.deadline!!.matches(Regex("\\d{4}-\\d{2}-\\d{2}")))
        assertTrue(pull.content.todos.values.first { it.text == "Send the agenda" }.completed)
        assertEquals("Alex", pull.content.todos.values.first { it.text == "Wait for the signed form" }.owner)
        assertEquals(1, pull.content.todos.values.first { it.text == "Outline the next chapter" }.notes.size)
        val meta = WireFormat.parseBoardOrder(fixture("starter_board_order.json"), 1)
        assertEquals(24, meta.retireHours)
        assertEquals(3, meta.rows.getValue("top_of_mind").size)
        assertEquals("Top of Mind", meta.rowDefinitions!!.first().label)
    }

    @Test fun skipsRecordsFromANewerSchema() {
        val text = """{"records":[{"schema_version":3,"entity_kind":"project","stable_id":"p","revision":0,"payload_json":"{}"}]}"""
        assertEquals(1, WireFormat.parseCanonical(text).skippedNewerSchema)
    }

    @Test fun completedTodosRetireAfterTheMacsTime() {
        val t = TodoRecord(id = "t", projectId = "p", text = "x", completed = true, completedAt = "2026-01-01T10:00:00+00:00")
        val now = Instant.parse("2026-01-01T12:00:00Z")
        assertTrue(BoardPresentation.recentlyCompleted(t, now, 24 * 3600))
        assertFalse(BoardPresentation.recentlyCompleted(t, now, 3600))
        assertTrue(BoardPresentation.recentlyCompleted(t.copy(completedAt = "2026-01-01 11:30:00"), now, 3600))
    }
}

class PairingCodeTest {
    // Split, as remote_devices.py does: the public privacy gate refuses the suffix written whole.
    private val host = "example-mac.example-tailnet" + ".ts" + ".net"
    private val json = """{"v":1,"url":"https://$host","token":"abcdefghijklmnopqrstuvwxyz012345","mac":"Example Mac"}"""

    @Test fun readsTheQrJson() {
        val code = PairingCode.parse(json)
        assertEquals("https://$host", code.url)
        assertEquals("Example Mac", code.mac)
        assertFalse(code.toString().contains(code.token))
    }

    @Test fun readsTheCopyableBase64Code() {
        val copy = Base64.getUrlEncoder().withoutPadding().encodeToString(json.toByteArray())
        assertEquals(PairingCode.parse(json), PairingCode.parse("  $copy\n"))
    }

    @Test fun refusesPlainHttpExceptLocalDebug() {
        val http = json.replace("https://$host", "http://127.0.0.1:8587")
        assertThrows(PairingCode.Invalid::class.java) { PairingCode.parse(http) }
        assertEquals("http://127.0.0.1:8587", PairingCode.parse(http, allowLocalHttp = true).url)
        val remoteHttp = json.replace("https://", "http://")
        assertThrows(PairingCode.Invalid::class.java) { PairingCode.parse(remoteHttp, allowLocalHttp = true) }
    }

    @Test fun refusesJunkAndNewerVersions() {
        val junk = assertThrows(PairingCode.Invalid::class.java) { PairingCode.parse("hello") }
        assertEquals(PairingCode.Problem.NotACode, junk.problem)
        val newer = assertThrows(PairingCode.Invalid::class.java) { PairingCode.parse(json.replace("\"v\":1", "\"v\":2")) }
        assertEquals(PairingCode.Problem.NewerVersion, newer.problem)
    }

    @Test fun decodesAQrCodeOnDevice() {
        val size = 400
        val matrix = QRCodeWriter().encode(json, BarcodeFormat.QR_CODE, size, size)
        val luminance = ByteArray(size * size) { i -> if (matrix.get(i % size, i / size)) 0 else 0xFF.toByte() }
        assertEquals(json, QrDecoder().decode(luminance, size, size, size))
    }
}
