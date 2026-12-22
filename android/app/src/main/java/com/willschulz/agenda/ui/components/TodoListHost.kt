package com.willschulz.agenda.ui.components

import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import com.willschulz.agenda.data.BoardData
import com.willschulz.agenda.model.BoardPresentation
import com.willschulz.agenda.model.DropIntent
import com.willschulz.agenda.model.TodoNode
import com.willschulz.agenda.model.TodoPlacement
import com.willschulz.agenda.model.TodoView
import com.willschulz.agenda.ui.AgendaViewModel
import com.willschulz.agenda.ui.todo.DeleteDialog
import com.willschulz.agenda.ui.todo.TodoDetailsSheet

/** Which row's menu, details sheet or delete question is open; shared by the board and project screens. */
@Stable
class TodoListState(private val vm: AgendaViewModel, private val collapsedByDefault: Boolean) : TodoActions {
    var menuFor by mutableStateOf<String?>(null)
    var detailsFor by mutableStateOf<String?>(null)
    var deleteFor by mutableStateOf<String?>(null)
    /** Todos whose sub-items are shown the other way from the default. */
    private var toggled by mutableStateOf<Set<String>>(emptySet())

    fun isCollapsed(id: String) = collapsedByDefault xor (id in toggled)

    override fun set(todoId: String, vararg fields: Pair<String, Any?>) = vm.set(todoId, *fields)
    override fun move(projectId: String, todoId: String, intent: DropIntent) = vm.move(projectId, todoId, intent)
    override fun openDetails(todoId: String) { detailsFor = todoId }
    override fun requestDelete(todoId: String) { deleteFor = todoId }

    /** The Mac's click cycle: open → working → done → open. */
    fun cycle(view: TodoView) {
        val t = view.todo
        when {
            t.completed -> vm.set(t.id, "completed" to false)
            t.inProgress -> vm.set(t.id, "completed" to true)
            else -> vm.set(t.id, "in_progress" to true, "flagged" to false, "awaiting_review" to false)
        }
    }

    fun toggle(id: String) { toggled = if (id in toggled) toggled - id else toggled + id }

    /** Placements with collapsed sub-items left out. */
    fun visible(roots: List<TodoNode>): List<TodoPlacement> {
        val out = mutableListOf<TodoPlacement>()
        fun walk(node: TodoNode, depth: Int) {
            out += TodoPlacement(node, depth)
            if (!isCollapsed(node.id)) node.children.forEach { walk(it, depth + 1) }
        }
        roots.forEach { walk(it, 0) }
        return out
    }
}

/** Sub-items start hidden on the board's cards and shown on a project's own screen. */
@Composable
fun rememberTodoListState(vm: AgendaViewModel, collapsedByDefault: Boolean = false) =
    remember(vm) { TodoListState(vm, collapsedByDefault) }

/** Rows for a list of todos, each with its long-press menu. */
fun LazyListScope.todoRows(
    keyPrefix: String,
    placements: List<TodoPlacement>,
    board: BoardData,
    state: TodoListState,
) {
    items(placements, key = { keyPrefix + it.view.id }) { placement ->
        TodoRowItem(placement, board, state)
    }
}

@Composable
fun TodoRowItem(placement: TodoPlacement, board: BoardData, state: TodoListState, modifier: Modifier = Modifier) {
    val view = placement.view
    TodoRow(
        node = placement.node,
        depth = placement.depth,
        pointsEnabled = board.meta.pointsEnabled,
        expanded = if (placement.node.children.isEmpty()) null else !state.isCollapsed(view.id),
        onCheck = { state.cycle(view) },
        onOpen = { state.detailsFor = view.id },
        onLongPress = { state.menuFor = view.id },
        onToggleExpanded = { state.toggle(view.id) },
        modifier = modifier.testTag("todo-${view.todo.text}"),
        menu = {
            if (state.menuFor == view.id) {
                TodoMenu(
                    expanded = true,
                    onDismiss = { state.menuFor = null },
                    view = view,
                    context = RowContext.of(board.content, view.todo),
                    actions = state,
                )
            }
        },
    )
}

/** The details sheet and delete question, for whichever todo asked for them. */
@Composable
fun TodoDialogs(board: BoardData, state: TodoListState, vm: AgendaViewModel) {
    state.detailsFor?.let { id ->
        val view = findView(board, id)
        if (view == null) {
            state.detailsFor = null
        } else {
            TodoDetailsSheet(
                view = view,
                pointsEnabled = board.meta.pointsEnabled,
                onDismiss = { state.detailsFor = null },
                onSave = { fields ->
                    state.detailsFor = null
                    vm.update(id, fields)
                },
                onDelete = {
                    state.detailsFor = null
                    vm.delete(id)
                },
            )
        }
    }
    state.deleteFor?.let { id ->
        val todo = board.content.todos[id]
        if (todo == null) {
            state.deleteFor = null
        } else {
            DeleteDialog(
                text = todo.text,
                subItems = board.content.subtreeIds(id).size - 1,
                onConfirm = { state.deleteFor = null; vm.delete(id) },
                onDismiss = { state.deleteFor = null },
            )
        }
    }
}

fun findView(board: BoardData, id: String): TodoView? {
    val todo = board.content.todos[id] ?: return null
    return TodoView(
        todo = todo.copy(number = todo.number ?: board.meta.todoNumbers[id]),
        running = id in board.meta.runningTodoIds,
        touched = id in board.meta.touchedTodoIds,
        pending = id in board.pendingTodoIds,
        pendingCreate = id in board.pendingCreateIds,
    )
}

/** The board's cards, for whichever screen needs them. */
fun cardsOf(board: BoardData) = BoardPresentation.cards(
    board.content, board.meta, board.pendingTodoIds, board.pendingCreateIds, board.pendingProjectIds,
)
