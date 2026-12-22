package com.willschulz.agenda

import com.willschulz.agenda.data.Connection
import com.willschulz.agenda.data.InMemoryBoardStore
import com.willschulz.agenda.data.MacBoardRepository
import com.willschulz.agenda.model.DropIntent
import com.willschulz.agenda.remote.HttpMacTransport
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

/**
 * The same flows against a real Agenda server: the Python contract, not the
 * fake. Skipped unless AGENDA_LIVE_URL names a throwaway dev server (or the
 * fake remote Mac in front of one; AGENDA_LIVE_TOKEN then carries its token):
 *
 *     AGENDA_DEV_PORT=8586 scripts/dev.sh --fresh --no-open &
 *     AGENDA_LIVE_URL=http://127.0.0.1:8586 ./gradlew test --tests '*LiveMacTest*'
 */
class LiveMacTest {
    @Test fun createEditMoveAndDeleteOnARealServer() = runBlocking {
        val url = System.getenv("AGENDA_LIVE_URL")?.trimEnd('/')
        assumeTrue("AGENDA_LIVE_URL not set", !url.isNullOrEmpty())
        check(!url!!.endsWith(":8552") && !url.endsWith(":8562")) { "Never test against an installed Agenda" }
        val token = System.getenv("AGENDA_LIVE_TOKEN") ?: "dev-server-ignores-this-token"
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val repo = MacBoardRepository(InMemoryBoardStore(), { HttpMacTransport(url, token) }, scope, syncOnChange = false)
            repo.sync()
            assertEquals(Connection.ONLINE, repo.status.value.connection)
            val project = repo.board.value.content.projects.values.filter { !it.archived }.minBy { it.name }

            val id = repo.createTodo(project.id, "Android live test todo")!!
            repo.updateTodo(id, mapOf("text" to JsonPrimitive("Android live test todo, renamed")))
            repo.sync()
            repo.updateTodo(id, mapOf("in_progress" to JsonPrimitive(true)))
            repo.updateTodo(id, mapOf("effort" to JsonPrimitive(3)))
            repo.updateTodo(id, mapOf("deadline" to JsonPrimitive("2030-06-01")))
            repo.sync()
            var todo = repo.board.value.macContent.todos.getValue(id)
            assertEquals("Android live test todo, renamed", todo.text)
            assertTrue(todo.inProgress)
            assertEquals(3, todo.effort)
            assertEquals("2030-06-01", todo.deadline)

            repo.moveTodo(project.id, id, DropIntent.Root(forLater = true))
            repo.sync()
            assertTrue(repo.board.value.macContent.todos.getValue(id).forLater)
            repo.moveTodo(project.id, id, DropIntent.Root(forLater = false))
            repo.updateTodo(id, mapOf("completed" to JsonPrimitive(true)))
            repo.sync()
            todo = repo.board.value.macContent.todos.getValue(id)
            assertTrue(todo.completed)
            assertTrue(!todo.forLater)

            repo.deleteTodo(id)
            repo.sync()
            assertTrue(id !in repo.board.value.macContent.todos)
            assertTrue(repo.board.value.issues.toString(), repo.board.value.issues.isEmpty())
            assertEquals(0, repo.status.value.pendingCount)
        } finally {
            scope.cancel()
        }
    }
}
