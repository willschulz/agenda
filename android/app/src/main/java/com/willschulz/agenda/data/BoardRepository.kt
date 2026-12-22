package com.willschulz.agenda.data

import com.willschulz.agenda.model.BoardContent
import com.willschulz.agenda.model.BoardMeta
import com.willschulz.agenda.model.DropIntent
import kotlinx.coroutines.flow.StateFlow
import kotlinx.serialization.json.JsonElement

/** What the screens show: the board with the phone's own pending changes on top. */
data class BoardData(
    val content: BoardContent = BoardContent(),
    val meta: BoardMeta = BoardMeta(),
    /** The Mac's own records, without pending changes (for "Mac kept" in a conflict). */
    val macContent: BoardContent = BoardContent(),
    val pendingTodoIds: Set<String> = emptySet(),
    val pendingCreateIds: Set<String> = emptySet(),
    val pendingProjectIds: Set<String> = emptySet(),
    val issues: List<SyncIssue> = emptyList(),
    /** False until the stored board has been read. */
    val loaded: Boolean = false,
)

enum class Connection {
    /** Nothing has been tried yet this launch. */
    UNKNOWN,
    ONLINE,
    /** The Mac didn't answer: asleep, Tailscale off, or no network. */
    UNREACHABLE,
    /** The Mac answered and refused this phone: unpaired, revoked, or the switch is off. */
    REFUSED,
}

data class SyncStatus(
    val connection: Connection = Connection.UNKNOWN,
    val syncing: Boolean = false,
    /** Changes made here the Mac hasn't confirmed yet. */
    val pendingCount: Int = 0,
    /** When the board was last fetched from the Mac (epoch millis), 0 = never. */
    val lastFetchMillis: Long = 0,
    /** The Mac sent records from a newer Agenda than this app reads. */
    val newerMac: Boolean = false,
    val detail: String? = null,
)

/**
 * The board and everything that changes it. The screens only talk to this.
 * v1 is [MacBoardRepository] over [com.willschulz.agenda.remote.MacTransport];
 * a relay transport later slots in behind the same interface.
 *
 * Each change shows at once and is queued; methods return a short message
 * for the person when a change can't be made, or null.
 */
interface BoardRepository {
    val board: StateFlow<BoardData>
    val status: StateFlow<SyncStatus>

    /** Sends what's queued and fetches the Mac's board. Returns when done or failed. */
    suspend fun sync()

    /** Asks for a sync soon, without waiting for it. */
    fun requestSync()

    /** Returns the new todo's ID. */
    suspend fun createTodo(projectId: String, text: String): String?

    /** Changes scalar fields, named as the Mac names them (text, completed, in_progress, effort…). */
    suspend fun updateTodo(todoId: String, fields: Map<String, JsonElement>): String?

    suspend fun moveTodo(projectId: String, todoId: String, intent: DropIntent): String?

    suspend fun deleteTodo(todoId: String): String?

    /** Conflicts: leave the Mac's version and forget the change. */
    suspend fun keepMac(issueId: String)

    /** Conflicts: send the change again on top of the Mac's version now. */
    suspend fun retryMine(issueId: String): String?

    /** Forgets the board, the queue and the issues (unpairing). */
    suspend fun forget()
}
