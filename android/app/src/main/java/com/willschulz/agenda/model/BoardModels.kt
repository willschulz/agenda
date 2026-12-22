package com.willschulz.agenda.model

import kotlinx.serialization.Serializable

/** One note on a todo or project, oldest first, as the Mac stores it. */
@Serializable
data class Note(
    val text: String,
    val ts: String? = null,
    val author: String? = null,
)

/** A project as the Mac last published it (its canonical-v2 envelope). */
@Serializable
data class ProjectRecord(
    val id: String,
    val name: String,
    val category: String,
    val displayOrder: Int,
    val archived: Boolean = false,
    val northstars: List<String> = emptyList(),
    val notes: List<Note> = emptyList(),
    val revision: Int = 0,
    val structureRevision: Int = 0,
)

/** A todo as the Mac last published it, or as the phone shows it with its own changes on top. */
@Serializable
data class TodoRecord(
    val id: String,
    val projectId: String,
    val parentId: String? = null,
    val text: String,
    val number: Int? = null,
    val isBlocker: Boolean = false,
    val forLater: Boolean = false,
    val inProgress: Boolean = false,
    val flagged: Boolean = false,
    val awaitingReview: Boolean = false,
    val owner: String = "",
    val brief: String = "",
    val displayOrder: Int = 0,
    val completed: Boolean = false,
    val completedAt: String? = null,
    val notes: List<Note> = emptyList(),
    val effort: Int? = null,
    val deadline: String? = null,
    val createdAt: String? = null,
    val revision: Int = 0,
)

@Serializable
data class RowDefinition(val key: String, val label: String)

/** Everything `GET /api/sync/board-order` says beyond the records themselves. */
@Serializable
data class BoardMeta(
    /** Project IDs per row, in the Mac board's order. */
    val rows: Map<String, List<String>> = emptyMap(),
    val rowDefinitions: List<RowDefinition>? = null,
    val pointsEnabled: Boolean = true,
    val runningTodoIds: Set<String> = emptySet(),
    val touchedTodoIds: Set<String> = emptySet(),
    val todoNumbers: Map<String, Int> = emptyMap(),
    /** How long a completed todo stays on the board, struck through. */
    val retireHours: Int = 24,
    val chainedScalarEdits: Boolean = false,
    /** When the phone last heard from the Mac (epoch millis), 0 = never. */
    val fetchedAtMillis: Long = 0,
)

/** The board's records, keyed by stable ID. */
data class BoardContent(
    val projects: Map<String, ProjectRecord> = emptyMap(),
    val todos: Map<String, TodoRecord> = emptyMap(),
) {
    fun todosOf(projectId: String): List<TodoRecord> = todos.values.filter { it.projectId == projectId }

    /** The todo and everything below it. */
    fun subtreeIds(rootId: String): Set<String> {
        val result = linkedSetOf(rootId)
        var changed = true
        while (changed) {
            changed = false
            for (todo in todos.values) {
                val parent = todo.parentId ?: continue
                if (parent in result && result.add(todo.id)) changed = true
            }
        }
        return result
    }

    fun withTodo(todo: TodoRecord) = copy(todos = todos + (todo.id to todo))
    fun withoutTodos(ids: Set<String>) = copy(todos = todos - ids)
    fun withProject(project: ProjectRecord) = copy(projects = projects + (project.id to project))
}

/** Default rows, for a Mac that hasn't sent its own (the same six as the iPhone). */
object DefaultRows {
    val all = listOf(
        RowDefinition("top_of_mind", "Top of Mind"),
        RowDefinition("near_publication", "Nearly Done"),
        RowDefinition("in_development", "In Development"),
        RowDefinition("early_stage", "Early Stage"),
        RowDefinition("side_project", "Side Projects"),
        RowDefinition("future_ideas", "Future Ideas"),
    )

    fun fallbackTitle(key: String): String = all.firstOrNull { it.key == key }?.label
        ?: key.split('_').filter { it.isNotEmpty() }.joinToString(" ") { it.replaceFirstChar(Char::uppercaseChar) }
}

val EFFORT_POINTS = listOf(1, 2, 3, 5, 8, 13)
