package com.willschulz.agenda.ui.components

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.FormatIndentDecrease
import androidx.compose.material.icons.automirrored.outlined.FormatIndentIncrease
import androidx.compose.material.icons.outlined.Archive
import androidx.compose.material.icons.outlined.ArrowDownward
import androidx.compose.material.icons.outlined.ArrowUpward
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Flag
import androidx.compose.material.icons.outlined.Pause
import androidx.compose.material.icons.outlined.PlayArrow
import androidx.compose.material.icons.outlined.Report
import androidx.compose.material.icons.outlined.StarOutline
import androidx.compose.material.icons.outlined.Tag
import androidx.compose.material.icons.outlined.Tune
import androidx.compose.material.icons.automirrored.outlined.Undo
import androidx.compose.material.icons.outlined.Unarchive
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import com.willschulz.agenda.model.BoardContent
import com.willschulz.agenda.model.DropIntent
import com.willschulz.agenda.model.TodoRecord
import com.willschulz.agenda.model.TodoView
import com.willschulz.agenda.ui.theme.Agenda

/** A todo's neighbours in its own list, for Move Up / Move Down / Indent / Outdent (iPhone: AgendaTodoRowContext). */
data class RowContext(
    val previousSiblingId: String?,
    val nextSiblingId: String?,
    val nextNextSiblingId: String?,
    val parent: TodoRecord?,
    val parentNextSiblingId: String?,
    val grandparentId: String?,
    val rootForLater: Boolean,
) {
    companion object {
        fun of(content: BoardContent, todo: TodoRecord): RowContext {
            val open = content.todosOf(todo.projectId).filter { !it.completed }
            fun siblings(of: TodoRecord): List<TodoRecord> = open
                .filter {
                    it.parentId == of.parentId &&
                        (of.parentId != null || (it.forLater == of.forLater && it.owner.isEmpty() == of.owner.isEmpty()))
                }
                .sortedWith(compareBy({ it.displayOrder }, { it.id }))
            val mine = siblings(todo)
            val index = mine.indexOfFirst { it.id == todo.id }
            val parent = todo.parentId?.let { content.todos[it] }
            val parentSiblings = parent?.let(::siblings) ?: emptyList()
            val parentIndex = parent?.let { p -> parentSiblings.indexOfFirst { it.id == p.id } } ?: -1
            var root = todo
            val seen = mutableSetOf<String>()
            while (root.parentId != null && seen.add(root.id)) root = content.todos[root.parentId!!] ?: break
            return RowContext(
                previousSiblingId = mine.getOrNull(index - 1)?.id,
                nextSiblingId = mine.getOrNull(index + 1)?.id,
                nextNextSiblingId = mine.getOrNull(index + 2)?.id,
                parent = parent,
                parentNextSiblingId = if (parentIndex >= 0) parentSiblings.getOrNull(parentIndex + 1)?.id else null,
                grandparentId = parent?.parentId,
                rootForLater = root.forLater,
            )
        }
    }
}

/** What a menu action asks for; the screen carries it out. */
interface TodoActions {
    fun set(todoId: String, vararg fields: Pair<String, Any?>)
    fun move(projectId: String, todoId: String, intent: DropIntent)
    fun openDetails(todoId: String)
    fun requestDelete(todoId: String)
}

/** The long-press menu: statuses, moves, details, copy and delete, as on the iPhone. */
@Composable
fun TodoMenu(
    expanded: Boolean,
    onDismiss: () -> Unit,
    view: TodoView,
    context: RowContext,
    actions: TodoActions,
) {
    val todo = view.todo
    val clipboard = LocalClipboardManager.current
    val p = Agenda.palette
    fun go(block: () -> Unit) {
        onDismiss()
        block()
    }
    @Composable
    fun item(label: String, icon: ImageVector, block: () -> Unit) = DropdownMenuItem(
        text = { Text(label) },
        leadingIcon = { Icon(icon, contentDescription = null) },
        onClick = { go(block) },
    )
    DropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
        if (todo.completed) {
            item("Reopen", Icons.AutoMirrored.Outlined.Undo) { actions.set(todo.id, "completed" to false) }
        } else {
            item("Complete", Icons.Outlined.CheckCircle) { actions.set(todo.id, "completed" to true) }
            if (todo.inProgress) {
                item("Stop working", Icons.Outlined.Pause) { actions.set(todo.id, "in_progress" to false) }
            } else {
                item("Working", Icons.Outlined.PlayArrow) {
                    actions.set(todo.id, "in_progress" to true, "flagged" to false, "awaiting_review" to false)
                }
            }
            item(if (todo.flagged) "Unflag" else "Flag", Icons.Outlined.Flag) { actions.set(todo.id, "flagged" to !todo.flagged) }
            if (todo.awaitingReview) {
                item("Reviewed", Icons.Outlined.StarOutline) { actions.set(todo.id, "awaiting_review" to false) }
            } else {
                item("Needs review", Icons.Outlined.StarOutline) {
                    actions.set(todo.id, "awaiting_review" to true, "in_progress" to false)
                }
            }
            item(if (todo.isBlocker) "Unblock" else "Blocker", Icons.Outlined.Report) {
                actions.set(todo.id, "is_blocker" to !todo.isBlocker)
            }
            HorizontalDivider(color = p.softBorder)
            context.previousSiblingId?.let { previous ->
                item("Move up", Icons.Outlined.ArrowUpward) { actions.move(todo.projectId, todo.id, DropIntent.Before(previous)) }
            }
            if (context.nextSiblingId != null) {
                item("Move down", Icons.Outlined.ArrowDownward) {
                    val intent = context.nextNextSiblingId?.let { DropIntent.Before(it) }
                        ?: context.parent?.let { DropIntent.ChildOf(it.id) }
                        ?: DropIntent.Root(context.rootForLater)
                    actions.move(todo.projectId, todo.id, intent)
                }
            }
            context.previousSiblingId?.let { previous ->
                item("Indent", Icons.AutoMirrored.Outlined.FormatIndentIncrease) {
                    actions.move(todo.projectId, todo.id, DropIntent.ChildOf(previous))
                }
            }
            if (context.parent != null) {
                item("Outdent", Icons.AutoMirrored.Outlined.FormatIndentDecrease) {
                    val intent = context.parentNextSiblingId?.let { DropIntent.Before(it) }
                        ?: context.grandparentId?.let { DropIntent.ChildOf(it) }
                        ?: DropIntent.Root(context.rootForLater)
                    actions.move(todo.projectId, todo.id, intent)
                }
            }
            if (context.parent == null) {
                if (todo.forLater) {
                    item("Move to main list", Icons.Outlined.Unarchive) {
                        actions.move(todo.projectId, todo.id, DropIntent.Root(false))
                    }
                } else {
                    item("Move to Later", Icons.Outlined.Archive) {
                        actions.move(todo.projectId, todo.id, DropIntent.Root(true))
                    }
                }
            }
        }
        HorizontalDivider(color = p.softBorder)
        item("Details…", Icons.Outlined.Tune) { actions.openDetails(todo.id) }
        item("Copy text", Icons.Outlined.ContentCopy) { clipboard.setText(AnnotatedString(todo.text)) }
        view.copyLabel?.let { label ->
            item("Copy Task #${view.number}", Icons.Outlined.Tag) { clipboard.setText(AnnotatedString(label)) }
        }
        item("Delete…", Icons.Outlined.Delete) { actions.requestDelete(todo.id) }
    }
}
