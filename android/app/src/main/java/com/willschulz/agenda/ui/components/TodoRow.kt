package com.willschulz.agenda.ui.components

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Notes
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.PriorityHigh
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.outlined.CloudUpload
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import com.willschulz.agenda.model.TodoNode
import com.willschulz.agenda.model.TodoView
import com.willschulz.agenda.ui.theme.Agenda
import com.willschulz.agenda.ui.theme.AgendaPalette
import java.time.LocalDate
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import java.util.Locale

/** Status colour, check fill and bar, in the Mac's order of precedence (iPhone: AgendaRowTint). */
object RowTint {
    fun fill(view: TodoView, p: AgendaPalette): Color? = when {
        view.todo.completed -> p.green
        view.todo.inProgress -> p.inProgress
        view.showsRunning -> p.running
        view.todo.awaitingReview -> p.review
        view.todo.flagged -> p.flagged
        else -> null
    }

    fun bar(view: TodoView, p: AgendaPalette): Color? = when {
        view.todo.completed -> null
        view.todo.inProgress -> p.inProgress
        view.showsRunning -> p.running
        view.todo.awaitingReview -> p.reviewBar
        view.todo.flagged -> p.flagged
        else -> null
    }

    fun background(view: TodoView, p: AgendaPalette): Color = when {
        view.todo.completed -> p.elevated
        view.todo.inProgress -> p.inProgressBackground
        view.showsRunning -> p.runningBackground
        view.todo.awaitingReview -> p.reviewBackground
        view.todo.flagged -> p.flaggedBackground
        view.showsTouched -> p.touchedBackground
        else -> p.elevated
    }
}

fun statusWords(view: TodoView): String = buildList {
    val t = view.todo
    when {
        t.completed -> add("done")
        t.inProgress -> add("working")
        view.showsRunning -> add("an agent is on it")
        t.awaitingReview -> add("needs review")
        t.flagged -> add("flagged")
        else -> add("open")
    }
    if (t.isBlocker) add("blocker")
    if (view.pending) add("waiting for your Mac")
}.joinToString(", ")

/** The round status check: open ring, purple play (working), gold star (review), orange ! (flagged), green tick (done). */
@Composable
fun StatusCheck(view: TodoView, onClick: () -> Unit, modifier: Modifier = Modifier) {
    val p = Agenda.palette
    val fill = RowTint.fill(view, p)
    val label = when {
        view.todo.completed -> "Reopen"
        view.todo.inProgress -> "Complete"
        else -> "Start working"
    }
    Box(
        modifier = modifier
            .size(44.dp)
            .clickable(onClickLabel = label, role = Role.Button, onClick = onClick)
            .semantics { contentDescription = label },
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier
                .size(20.dp)
                .then(
                    if (fill != null) Modifier.background(fill, CircleShape)
                    else Modifier.border(1.7.dp, if (view.todo.isBlocker) p.blocker else p.faint, CircleShape),
                ),
            contentAlignment = Alignment.Center,
        ) {
            val icon = when {
                view.todo.completed -> Icons.Filled.Check
                view.todo.inProgress || view.showsRunning -> Icons.Filled.PlayArrow
                view.todo.awaitingReview -> Icons.Filled.Star
                view.todo.flagged -> Icons.Filled.PriorityHigh
                else -> null
            }
            if (icon != null) {
                Icon(icon, contentDescription = null, tint = Color.White, modifier = Modifier.size(13.dp))
            } else if (view.showsTouched) {
                Box(Modifier.size(7.dp).background(p.touchedDot, CircleShape))
            }
        }
    }
}

/** A deadline as a short chip: "Today", "Tomorrow", "Fri", "Dec 24", red once overdue. */
@Composable
fun DeadlineChip(deadline: String, today: LocalDate = LocalDate.now()) {
    val p = Agenda.palette
    val date = runCatching { LocalDate.parse(deadline) }.getOrNull() ?: return
    val days = ChronoUnit.DAYS.between(today, date)
    val text = when {
        days < 0 -> "Overdue · ${date.format(SHORT)}"
        days == 0L -> "Today"
        days == 1L -> "Tomorrow"
        days < 7 -> date.format(DateTimeFormatter.ofPattern("EEE", Locale.getDefault()))
        else -> date.format(SHORT)
    }
    val color = if (days <= 0) p.blocker else p.muted
    Text(
        text,
        style = MaterialTheme.typography.labelSmall,
        color = color,
        modifier = Modifier
            .border(1.dp, if (days <= 0) p.blocker.copy(alpha = 0.5f) else p.border, RoundedCornerShape(6.dp))
            .padding(horizontal = 6.dp, vertical = 2.dp)
            .semantics { contentDescription = "Deadline ${date.format(LONG)}" },
    )
}

private val SHORT = DateTimeFormatter.ofPattern("MMM d", Locale.getDefault())
private val LONG = DateTimeFormatter.ofPattern("EEEE, MMMM d", Locale.getDefault())

/**
 * One todo row, laid out like the iPhone's: check, text with its accessories
 * (sub-items, deadline, notes, waiting mark), effort on the right. Tap the text
 * for details, long-press for every action.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun TodoRow(
    node: TodoNode,
    depth: Int,
    pointsEnabled: Boolean,
    expanded: Boolean?,
    onCheck: () -> Unit,
    onOpen: () -> Unit,
    onLongPress: () -> Unit,
    onToggleExpanded: () -> Unit,
    modifier: Modifier = Modifier,
    menu: @Composable () -> Unit = {},
) {
    val p = Agenda.palette
    val view = node.view
    val todo = view.todo
    val bar = RowTint.bar(view, p)
    Box(modifier) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(RowTint.background(view, p))
                .drawBehind {
                    if (bar != null) drawRect(bar, size = Size(3.dp.toPx(), size.height))
                    drawRect(p.softBorder, topLeft = Offset(0f, size.height - 1f), size = Size(size.width, 1f))
                }
                .padding(start = (minOf(depth, 4) * 18).dp, end = 12.dp),
            verticalAlignment = Alignment.Top,
        ) {
            StatusCheck(view, onCheck)
            Column(
                modifier = Modifier
                    .weight(1f)
                    .heightIn(min = 44.dp)
                    .combinedClickable(onClickLabel = "Details", onLongClickLabel = "Actions", onClick = onOpen, onLongClick = onLongPress)
                    .semantics { stateDescription = statusWords(view) }
                    .padding(top = 11.dp, bottom = 10.dp),
                verticalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                Text(
                    todo.text,
                    style = MaterialTheme.typography.bodyLarge,
                    color = if (todo.completed) p.muted else p.text,
                    textDecoration = if (todo.completed) TextDecoration.LineThrough else null,
                    fontWeight = if (todo.isBlocker && !todo.completed) FontWeight.Medium else null,
                )
                val hasAccessories = node.children.isNotEmpty() || todo.deadline != null ||
                    todo.notes.isNotEmpty() || view.pending || todo.owner.isNotEmpty() || todo.isBlocker
                if (hasAccessories) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                        if (node.children.isNotEmpty() && expanded != null) {
                            Row(
                                Modifier.clickable(onClickLabel = if (expanded) "Hide sub-items" else "Show sub-items", onClick = onToggleExpanded),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Icon(
                                    if (expanded) Icons.Outlined.KeyboardArrowDown else Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                                    contentDescription = null, tint = p.faint, modifier = Modifier.size(16.dp),
                                )
                                Text("${node.children.size}", style = MaterialTheme.typography.labelSmall, color = p.muted)
                            }
                        }
                        if (todo.isBlocker && !todo.completed) {
                            Text("Blocker", style = MaterialTheme.typography.labelSmall, color = p.blocker)
                        }
                        todo.deadline?.let { DeadlineChip(it) }
                        if (todo.owner.isNotEmpty()) {
                            Text(todo.owner, style = MaterialTheme.typography.labelSmall, color = p.muted)
                        }
                        if (todo.notes.isNotEmpty()) {
                            Icon(Icons.AutoMirrored.Outlined.Notes, contentDescription = "Notes", tint = p.faint, modifier = Modifier.size(14.dp))
                        }
                        if (view.pending) PendingMark()
                    }
                }
            }
            if (pointsEnabled && node.children.isEmpty() && todo.effort != null) {
                Text(
                    "${todo.effort}",
                    style = MaterialTheme.typography.labelMedium,
                    color = p.faint,
                    modifier = Modifier.padding(top = 13.dp, start = 8.dp).widthIn(min = 14.dp)
                        .semantics { contentDescription = "Effort ${todo.effort}" },
                )
            }
        }
        menu()
    }
}

/** The small cloud: this change is still on its way to the Mac. */
@Composable
fun PendingMark() {
    Icon(
        Icons.Outlined.CloudUpload,
        contentDescription = "Waiting for your Mac",
        tint = Agenda.palette.faint,
        modifier = Modifier.size(14.dp),
    )
}

@Composable
fun SectionLabel(text: String, modifier: Modifier = Modifier) {
    Text(
        text.uppercase(Locale.getDefault()),
        style = MaterialTheme.typography.labelMedium.copy(letterSpacing = MaterialTheme.typography.labelMedium.letterSpacing * 1.5f),
        color = Agenda.palette.muted,
        fontWeight = FontWeight.SemiBold,
        modifier = modifier,
    )
}

@Composable
fun Gap(height: Int) = Spacer(Modifier.height(height.dp))

@Composable
fun HGap(width: Int) = Spacer(Modifier.width(width.dp))
