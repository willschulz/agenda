package com.willschulz.agenda

import com.willschulz.agenda.contract.EntityKind
import com.willschulz.agenda.contract.MutationCodec
import com.willschulz.agenda.contract.Operation
import com.willschulz.agenda.data.Connection
import com.willschulz.agenda.data.InMemoryBoardStore
import com.willschulz.agenda.data.MacBoardRepository
import com.willschulz.agenda.data.SyncIssue
import com.willschulz.agenda.model.BoardPresentation
import com.willschulz.agenda.model.DropIntent
import com.willschulz.agenda.remote.HttpMacTransport
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.OkHttpClient
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.TimeUnit

/** The repository against a fake Mac serving a recorded starter board. */
class MacBoardRepositoryTest {
    private lateinit var mac: FakeMac
    private lateinit var scope: CoroutineScope
    private lateinit var store: InMemoryBoardStore
    private lateinit var repo: MacBoardRepository

    private val client = OkHttpClient.Builder()
        .connectTimeout(2, TimeUnit.SECONDS).readTimeout(2, TimeUnit.SECONDS).retryOnConnectionFailure(false).build()

    @Before fun setUp() {
        mac = FakeMac()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        store = InMemoryBoardStore()
        repo = newRepository()
    }

    @After fun tearDown() {
        scope.cancel()
        mac.shutdown()
    }

    private fun newRepository() = MacBoardRepository(
        store = store,
        transport = { HttpMacTransport(mac.url, mac.token, client) },
        scope = scope,
        syncOnChange = false,
    )

    private fun todo(text: String) = repo.board.value.content.todos.values.first { it.text == text }

    @Test fun pullFillsTheBoardInTheMacsOrder() = runBlocking {
        repo.sync()
        val status = repo.status.value
        assertEquals(Connection.ONLINE, status.connection)
        val board = repo.board.value
        val sections = BoardPresentation.sections(board.content, board.meta)
        assertEquals(listOf("Top of Mind", "In Development"), sections.map { it.title })
        assertEquals(listOf("Correspondence", "Life Stuff", "Work Miscellany"), sections[0].cards.map { it.project.name })
        val card = sections[0].cards[0]
        val draft = card.activeRoots.first { it.view.todo.text == "Draft the quarterly update" }
        assertEquals(setOf("Collect the figures", "Ask for comments"), draft.children.map { it.view.todo.text }.toSet())
        assertEquals(listOf("Wait for the signed form"), card.othersRoots.map { it.view.todo.text })
        assertEquals(listOf("Tidy the reading list"), card.laterRoots.map { it.view.todo.text })
        assertTrue(board.meta.pointsEnabled)
        assertTrue(board.meta.chainedScalarEdits)
        // The stored copy is what a relaunch shows.
        assertEquals(board.content.todos.size, store.state.content.todos.size)
    }

    @Test fun completingSendsAScalarEditTheMacAccepts() = runBlocking {
        repo.sync()
        val id = todo("Book the meeting room").id
        val base = mac.revision(id)!!
        repo.updateTodo(id, mapOf("completed" to JsonPrimitive(true)))
        assertTrue("shows at once", todo("Book the meeting room").completed)
        assertEquals(1, repo.status.value.pendingCount)
        repo.sync()

        val sent = mac.postedProposals().single()
        assertEquals(Operation.SCALAR_EDIT, sent.operation)
        assertEquals(EntityKind.TODO, sent.entityKind)
        assertEquals(base, sent.baseRevision)
        assertEquals(1, sent.deviceSequence)
        assertEquals("""{"completed":true}""", sent.proposedPayload)
        assertEquals(true, mac.todo(id)!!["completed"]!!.jsonPrimitive.booleanOrNull)
        assertEquals(false, mac.todo(id)!!["flagged"]!!.jsonPrimitive.booleanOrNull)
        assertEquals(0, repo.status.value.pendingCount)
        assertEquals(base + 1, repo.board.value.macContent.todos[id]!!.revision)
    }

    @Test fun editsMadeWhileTheMacIsAwayWaitAndReplayInOrder() = runBlocking {
        repo.sync()
        val id = todo("Reply to the venue about dates").id
        val base = mac.revision(id)!!
        mac.offline = true
        repo.updateTodo(id, mapOf("text" to JsonPrimitive("Reply to the venue")))
        repo.updateTodo(id, mapOf("effort" to JsonPrimitive(2)))
        repo.sync()
        assertEquals(Connection.UNREACHABLE, repo.status.value.connection)
        assertEquals(2, repo.status.value.pendingCount)
        assertEquals("Reply to the venue", repo.board.value.content.todos[id]!!.text)
        assertEquals(2, repo.board.value.content.todos[id]!!.effort)
        assertTrue(id in repo.board.value.pendingTodoIds)

        // A relaunch while still offline keeps the queue.
        repo = newRepository()
        repo.sync()
        assertEquals(2, repo.status.value.pendingCount)

        mac.offline = false
        repo.sync()
        assertEquals(Connection.ONLINE, repo.status.value.connection)
        assertEquals(0, repo.status.value.pendingCount)
        val sent = mac.postedProposals()
        assertEquals(2, sent.size)
        // Both built on what the phone saw, chained by device sequence, the second carrying the first.
        assertEquals(listOf(base, base), sent.map { it.baseRevision })
        assertEquals(listOf(1, 2), sent.map { it.deviceSequence })
        assertEquals("""{"effort":2,"text":"Reply to the venue"}""", sent[1].proposedPayload)
        assertEquals("Reply to the venue", mac.todo(id)!!["text"]!!.jsonPrimitive.content)
        assertEquals(2, mac.todo(id)!!["effort"]!!.jsonPrimitive.content.toInt())
        assertTrue(repo.board.value.issues.isEmpty())
    }

    @Test fun aLostReplyIsReplayedWithTheSameBytes() = runBlocking {
        repo.sync()
        val id = todo("Check the shared calendar").id
        mac.dropNextReply = true
        repo.updateTodo(id, mapOf("awaiting_review" to JsonPrimitive(false)))
        repo.sync()
        assertEquals(1, repo.status.value.pendingCount)
        repo.sync()
        assertEquals(0, repo.status.value.pendingCount)
        assertEquals(2, mac.posted.size)
        assertEquals(mac.posted[0], mac.posted[1])
        assertTrue(repo.board.value.issues.isEmpty())
    }

    @Test fun aConflictIsSurfacedAndCanBeRetried() = runBlocking {
        repo.sync()
        val id = todo("Find two more examples").id
        // The Mac changes the text after the phone last looked.
        mac.editOnMac(id, "text" to JsonPrimitive("Find three more examples"))
        repo.updateTodo(id, mapOf("text" to JsonPrimitive("Find one more example")))
        repo.sync()

        val issue = repo.board.value.issues.single()
        assertEquals(SyncIssue.Kind.CONFLICT, issue.kind)
        assertEquals("stale_revision", issue.reason)
        assertEquals("Edit “Find one more example” not made: this todo changed on your Mac first", issue.summary)
        assertEquals("Find three more examples", repo.board.value.content.todos[id]!!.text)
        assertTrue(issue.canRetry)

        repo.retryMine(issue.id)
        repo.sync()
        assertTrue(repo.board.value.issues.isEmpty())
        assertEquals("Find one more example", mac.todo(id)!!["text"]!!.jsonPrimitive.content)
    }

    @Test fun editsToOtherFieldsMeanwhileChainCleanly() = runBlocking {
        repo.sync()
        val id = todo("Sketch the first screen").id
        mac.editOnMac(id, "deadline" to JsonPrimitive("2030-01-01"))
        repo.updateTodo(id, mapOf("flagged" to JsonPrimitive(true)))
        repo.sync()
        assertTrue(repo.board.value.issues.isEmpty())
        assertEquals(true, mac.todo(id)!!["flagged"]!!.jsonPrimitive.booleanOrNull)
        assertEquals("2030-01-01", repo.board.value.content.todos[id]!!.deadline)
    }

    @Test fun keepMacDropsTheChange() = runBlocking {
        repo.sync()
        val id = todo("Find two more examples").id
        mac.editOnMac(id, "text" to JsonPrimitive("Mac text"))
        repo.updateTodo(id, mapOf("text" to JsonPrimitive("Phone text")))
        repo.sync()
        repo.keepMac(repo.board.value.issues.single().id)
        assertTrue(repo.board.value.issues.isEmpty())
        assertEquals("Mac text", repo.board.value.content.todos[id]!!.text)
    }

    @Test fun aTodoMadeOfflineIsCreatedWithItsLatestText() = runBlocking {
        repo.sync()
        val project = mac.projectIdByName("Life Stuff")
        mac.offline = true
        val id = repo.createTodo(project, "Water the plants")!!
        repo.updateTodo(id, mapOf("text" to JsonPrimitive("Water the plants on Friday")))
        repo.updateTodo(id, mapOf("is_blocker" to JsonPrimitive(true)))
        val shown = repo.board.value.content.todos[id]!!
        assertEquals("Water the plants on Friday", shown.text)
        assertTrue(shown.isBlocker)
        assertTrue(id in repo.board.value.pendingCreateIds)
        mac.offline = false
        repo.sync()

        val sent = mac.postedProposals()
        assertEquals(listOf(Operation.CREATE, Operation.SCALAR_EDIT), sent.map { it.operation })
        assertEquals(0, sent[0].baseRevision)
        assertEquals("""{"project_stable_id":"$project","text":"Water the plants on Friday"}""", sent[0].proposedPayload)
        assertEquals(0, sent[1].baseRevision)
        assertEquals(true, mac.todo(id)!!["is_blocker"]!!.jsonPrimitive.booleanOrNull)
        assertTrue(repo.board.value.issues.isEmpty())
        assertEquals(0, repo.status.value.pendingCount)
        // It went to the top of the main list, as on the Mac.
        val top = BoardPresentation.cards(repo.board.value.content, repo.board.value.meta)
            .first { it.id == project }.activeRoots.first()
        assertEquals("Water the plants on Friday", top.view.todo.text)
    }

    @Test fun aTodoMadeAndDeletedOfflineNeverReachesTheMac() = runBlocking {
        repo.sync()
        val project = mac.projectIdByName("Life Stuff")
        mac.offline = true
        val id = repo.createTodo(project, "Never mind")!!
        repo.deleteTodo(id)
        mac.offline = false
        repo.sync()
        assertTrue(mac.posted.isEmpty())
        assertNull(repo.board.value.content.todos[id])
    }

    @Test fun movingToLaterSendsAContractValidStructureEdit() = runBlocking {
        repo.sync()
        val id = todo("Book the meeting room").id
        val project = todo("Book the meeting room").projectId
        val baseRevision = mac.revision(project)!!
        val baseStructure = mac.structureRevision(project)!!
        repo.moveTodo(project, id, DropIntent.Root(forLater = true))
        assertTrue("shows at once", repo.board.value.content.todos[id]!!.forLater)
        repo.sync()

        val sent = mac.postedProposals().single()
        assertEquals(Operation.STRUCTURE_EDIT, sent.operation)
        assertEquals(EntityKind.PROJECT, sent.entityKind)
        assertEquals(project, sent.entityId)
        assertEquals(baseRevision, sent.baseRevision)
        assertEquals(baseStructure, sent.baseStructureRevision)
        val updates = MutationCodec.json.parseToJsonElement(sent.proposedPayload!!).jsonObject["updates"]!!
        assertTrue(updates.toString().contains("\"parent_stable_id\":null"))
        assertTrue(repo.board.value.issues.isEmpty())
        assertEquals(true, mac.todo(id)!!["for_later"]!!.jsonPrimitive.booleanOrNull)
        assertEquals(baseStructure + 1, repo.board.value.macContent.projects[project]!!.structureRevision)
    }

    @Test fun aMoveAfterACreateIsPlannedAgainstTheMacsNewList() = runBlocking {
        repo.sync()
        val project = mac.projectIdByName("Work Miscellany")
        mac.offline = true
        val id = repo.createTodo(project, "Write the summary")!!
        val other = todo("Sketch the first screen").id
        repo.moveTodo(project, id, DropIntent.ChildOf(other))
        mac.offline = false
        repo.sync()
        assertTrue(repo.board.value.issues.toString(), repo.board.value.issues.isEmpty())
        assertEquals(other, mac.todo(id)!!["parent_stable_id"]!!.jsonPrimitive.contentOrNull)
    }

    @Test fun indentAndOutdentRoundTrip() = runBlocking {
        repo.sync()
        val project = todo("Find two more examples").projectId
        val moved = todo("Outline the next chapter").id
        val parent = todo("Find two more examples").id
        repo.moveTodo(project, moved, DropIntent.ChildOf(parent))
        repo.sync()
        assertEquals(parent, mac.todo(moved)!!["parent_stable_id"]!!.jsonPrimitive.contentOrNull)
        repo.moveTodo(project, moved, DropIntent.Root(false))
        repo.sync()
        assertEquals(null, mac.todo(moved)!!["parent_stable_id"]!!.jsonPrimitive.contentOrNull)
        assertTrue(repo.board.value.issues.isEmpty())
    }

    @Test fun deletingSendsADeleteWithTheCurrentRevision() = runBlocking {
        repo.sync()
        val draft = todo("Draft the quarterly update")
        repo.deleteTodo(draft.id)
        assertNull(repo.board.value.content.todos.values.firstOrNull { it.text == "Collect the figures" })
        repo.sync()
        val sent = mac.postedProposals().single()
        assertEquals(Operation.DELETE, sent.operation)
        assertEquals(mac.postedProposals().single().baseRevision, draft.revision)
        assertNull(mac.todo(draft.id))
        assertTrue(repo.board.value.issues.isEmpty())
    }

    @Test fun aRefusingMacKeepsTheQueue() = runBlocking {
        repo.sync()
        mac.refuseWith = 403
        repo.updateTodo(todo("Book the meeting room").id, mapOf("flagged" to JsonPrimitive(false)))
        repo.sync()
        assertEquals(Connection.REFUSED, repo.status.value.connection)
        assertEquals(1, repo.status.value.pendingCount)
    }

    @Test fun aQuarantinedChangeIsShownAndDropped() = runBlocking {
        repo.sync()
        mac.quarantineAll = true
        repo.updateTodo(todo("Book the meeting room").id, mapOf("flagged" to JsonPrimitive(false)))
        repo.sync()
        val issue = repo.board.value.issues.single()
        assertEquals(SyncIssue.Kind.QUARANTINE, issue.kind)
        assertFalse(issue.canRetry)
        assertEquals(0, repo.status.value.pendingCount)
    }

    @Test fun forgetClearsEverything() = runBlocking {
        repo.sync()
        repo.updateTodo(todo("Book the meeting room").id, mapOf("flagged" to JsonPrimitive(false)))
        repo.forget()
        assertTrue(repo.board.value.content.todos.isEmpty())
        assertEquals(0, repo.status.value.pendingCount)
        assertTrue(store.state.outbox.isEmpty())
    }
}
