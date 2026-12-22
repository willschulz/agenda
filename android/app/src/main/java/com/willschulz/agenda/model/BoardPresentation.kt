package com.willschulz.agenda.model

import java.time.Instant
import java.time.LocalDateTime
import java.time.OffsetDateTime
import java.time.ZoneOffset

/** A todo as a row shows it: its record plus what the board order and the outbox add. */
data class TodoView(
    val todo: TodoRecord,
    val running: Boolean = false,
    val touched: Boolean = false,
    /** A change to it is still waiting for the Mac. */
    val pending: Boolean = false,
    /** The phone made it and the Mac hasn't added it yet. */
    val pendingCreate: Boolean = false,
) {
    val id: String get() = todo.id
    val number: Int? get() = todo.number
    /** What the row shows, in the Mac's order of precedence. */
    val showsRunning: Boolean get() = running && !todo.inProgress && !todo.completed
    val showsTouched: Boolean
        get() = touched && !running && !todo.inProgress && !todo.completed && !todo.awaitingReview && !todo.flagged

    /** The Mac board's "Copy Task #…" text: `Task #12 "Title"`. */
    val copyLabel: String?
        get() = number?.let { "Task #$it \"${todo.text.replace(Regex("[\\r\\n]+"), " ").trim()}\"" }
}

data class TodoNode(val view: TodoView, val children: List<TodoNode>) {
    val id: String get() = view.id
    fun flattened(depth: Int = 0): List<TodoPlacement> =
        listOf(TodoPlacement(this, depth)) + children.flatMap { it.flattened(depth + 1) }
}

data class TodoPlacement(val node: TodoNode, val depth: Int) {
    val view: TodoView get() = node.view
}

data class ProjectCard(
    val project: ProjectRecord,
    /** Open todos plus recently completed ones, as a tree. */
    val roots: List<TodoNode>,
    val openTodos: List<TodoRecord>,
    val pending: Boolean,
) {
    val id: String get() = project.id
    val openCount: Int get() = openTodos.size
    val inProgressCount: Int get() = openTodos.count { it.inProgress }
    val blockerCount: Int get() = openTodos.count { it.isBlocker }
    val flaggedCount: Int get() = openTodos.count { it.flagged }
    val reviewCount: Int get() = openTodos.count { it.awaitingReview }
    val effort: Int get() = openTodos.sumOf { it.effort ?: 1 }
    val deadline: String? get() = openTodos.mapNotNull { it.deadline }.minOrNull()

    /** The user's own main list (not in Later, nobody else responsible). */
    val activeRoots: List<TodoNode> get() = roots.filter { !it.view.todo.forLater && it.view.todo.owner.isEmpty() }
    /** Others…: what other people are responsible for. */
    val othersRoots: List<TodoNode> get() = roots.filter { !it.view.todo.forLater && it.view.todo.owner.isNotEmpty() }
    val laterRoots: List<TodoNode> get() = roots.filter { it.view.todo.forLater }
    val laterOpenCount: Int get() = laterRoots.flatMap { it.flattened() }.count { !it.view.todo.completed }
}

data class BoardSection(val key: String, val title: String, val cards: List<ProjectCard>)

/**
 * Turns records into the board: rows in the Mac's order, project cards in each
 * row by the Mac's board order, and each card's todos as a tree. A port of the
 * iPhone's AgendaBoardPresentation.
 */
object BoardPresentation {
    fun sections(
        content: BoardContent,
        meta: BoardMeta,
        pendingTodoIds: Set<String> = emptySet(),
        pendingCreateIds: Set<String> = emptySet(),
        pendingProjectIds: Set<String> = emptySet(),
        now: Instant = Instant.now(),
        includeEmptyRows: Boolean = false,
    ): List<BoardSection> {
        val cards = cards(content, meta, pendingTodoIds, pendingCreateIds, pendingProjectIds, now)
        val rowOrder = rowOrder(meta.rowDefinitions, cards.map { it.project.category }.toSet())
        return rowOrder.mapNotNull { row ->
            val ranks = (meta.rows[row.key] ?: emptyList()).withIndex().associate { it.value to it.index }
            val rowCards = cards.filter { it.project.category == row.key }.sortedWith { a, b ->
                val ra = ranks[a.id]
                val rb = ranks[b.id]
                when {
                    ra != rb && ra != null && rb != null -> ra.compareTo(rb)
                    ra != rb -> if (ra != null) -1 else 1
                    a.project.displayOrder != b.project.displayOrder -> a.project.displayOrder.compareTo(b.project.displayOrder)
                    else -> a.project.name.compareTo(b.project.name, ignoreCase = true)
                }
            }
            if (rowCards.isEmpty() && !includeEmptyRows) null else BoardSection(row.key, row.label, rowCards)
        }
    }

    fun cards(
        content: BoardContent,
        meta: BoardMeta,
        pendingTodoIds: Set<String> = emptySet(),
        pendingCreateIds: Set<String> = emptySet(),
        pendingProjectIds: Set<String> = emptySet(),
        now: Instant = Instant.now(),
    ): List<ProjectCard> {
        val visibleFor = meta.retireHours.toLong() * 3600
        val byProject = content.todos.values
            .filter { !it.completed || recentlyCompleted(it, now, visibleFor) }
            .groupBy { it.projectId }
        return content.projects.values.filter { !it.archived }.map { project ->
            val todos = (byProject[project.id] ?: emptyList()).sortedWith(TODO_ORDER)
            val views = todos.map {
                TodoView(
                    todo = it.copy(number = it.number ?: meta.todoNumbers[it.id]),
                    running = it.id in meta.runningTodoIds,
                    touched = it.id in meta.touchedTodoIds,
                    pending = it.id in pendingTodoIds,
                    pendingCreate = it.id in pendingCreateIds,
                )
            }
            ProjectCard(
                project = project,
                roots = tree(views),
                openTodos = todos.filter { !it.completed },
                pending = project.id in pendingProjectIds || views.any { it.pending },
            )
        }
    }

    fun rowOrder(definitions: List<RowDefinition>?, used: Set<String>): List<RowDefinition> {
        val rows = (definitions?.takeIf { it.isNotEmpty() } ?: DefaultRows.all).toMutableList()
        val known = rows.map { it.key }.toSet()
        for (key in (used - known).sorted()) rows += RowDefinition(key, DefaultRows.fallbackTitle(key))
        return rows
    }

    fun recentlyCompleted(todo: TodoRecord, now: Instant, visibleForSeconds: Long): Boolean {
        if (!todo.completed) return false
        val at = todo.completedAt?.let(::parseTimestamp) ?: return false
        return now.epochSecond - at.epochSecond < visibleForSeconds
    }

    fun parseTimestamp(raw: String): Instant? = runCatching { OffsetDateTime.parse(raw).toInstant() }.getOrNull()
        ?: runCatching { Instant.parse(raw) }.getOrNull()
        // A naive timestamp: the Mac writes UTC.
        ?: runCatching { LocalDateTime.parse(raw.replace(' ', 'T')).toInstant(ZoneOffset.UTC) }.getOrNull()

    private fun tree(views: List<TodoView>): List<TodoNode> {
        val byId = views.associateBy { it.id }
        val children = views.filter { it.todo.parentId != null && it.todo.parentId in byId }
            .groupBy { it.todo.parentId!! }
        fun node(view: TodoView, ancestors: Set<String>): TodoNode {
            if (view.id in ancestors) return TodoNode(view, emptyList())
            val next = ancestors + view.id
            return TodoNode(view, (children[view.id] ?: emptyList()).map { node(it, next) })
        }
        return views.filter { it.todo.parentId == null || it.todo.parentId !in byId }.map { node(it, emptySet()) }
    }

    private val TODO_ORDER = compareBy<TodoRecord>({ it.displayOrder }, { it.id })
}
