package com.willschulz.agenda.data

import com.willschulz.agenda.model.BoardContent
import com.willschulz.agenda.model.BoardMeta
import com.willschulz.agenda.model.ProjectRecord
import com.willschulz.agenda.model.TodoRecord

/** Everything the phone keeps between launches. */
data class StoredBoard(
    val content: BoardContent = BoardContent(),
    val meta: BoardMeta = BoardMeta(),
    val outbox: List<OutboxEntry> = emptyList(),
    val issues: List<SyncIssue> = emptyList(),
    val values: Map<String, String> = emptyMap(),
)

/**
 * Local persistence for the Mac's last published board, the outbox and open
 * issues. [RoomBoardStore] on the phone; [InMemoryBoardStore] in tests.
 */
interface BoardStore {
    suspend fun load(): StoredBoard
    /** Replaces the Mac's records with a fresh pull. */
    suspend fun replaceContent(content: BoardContent, meta: BoardMeta)
    suspend fun saveMeta(meta: BoardMeta)
    suspend fun upsert(projects: Collection<ProjectRecord>, todos: Collection<TodoRecord>, deletedTodoIds: Collection<String>)
    suspend fun putOutbox(entry: OutboxEntry)
    suspend fun deleteOutbox(seqs: Collection<Long>)
    suspend fun putIssue(issue: SyncIssue)
    suspend fun deleteIssue(id: String)
    suspend fun putValue(key: String, value: String)
    /** Forgets everything (unpairing). */
    suspend fun clear()
}

/** Calls arrive one at a time (the repository holds its lock), so no locking here. */
class InMemoryBoardStore(initial: StoredBoard = StoredBoard()) : BoardStore {
    @Volatile var state: StoredBoard = initial
        private set

    override suspend fun load() = state
    override suspend fun replaceContent(content: BoardContent, meta: BoardMeta) {
        state = state.copy(content = content, meta = meta)
    }
    override suspend fun saveMeta(meta: BoardMeta) { state = state.copy(meta = meta) }
    override suspend fun upsert(
        projects: Collection<ProjectRecord>,
        todos: Collection<TodoRecord>,
        deletedTodoIds: Collection<String>,
    ) {
        val c = state.content
        state = state.copy(
            content = BoardContent(
                projects = c.projects + projects.associateBy { it.id },
                todos = (c.todos - deletedTodoIds.toSet()) + todos.associateBy { it.id },
            ),
        )
    }
    override suspend fun putOutbox(entry: OutboxEntry) {
        state = state.copy(outbox = (state.outbox.filter { it.seq != entry.seq } + entry).sortedBy { it.seq })
    }
    override suspend fun deleteOutbox(seqs: Collection<Long>) {
        state = state.copy(outbox = state.outbox.filter { it.seq !in seqs })
    }
    override suspend fun putIssue(issue: SyncIssue) {
        state = state.copy(issues = state.issues.filter { it.id != issue.id } + issue)
    }
    override suspend fun deleteIssue(id: String) {
        state = state.copy(issues = state.issues.filter { it.id != id })
    }
    override suspend fun putValue(key: String, value: String) {
        state = state.copy(values = state.values + (key to value))
    }
    override suspend fun clear() { state = StoredBoard() }
}
