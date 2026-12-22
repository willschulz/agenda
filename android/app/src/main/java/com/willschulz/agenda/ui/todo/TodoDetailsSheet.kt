package com.willschulz.agenda.ui.todo

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.DatePicker
import androidx.compose.material3.DatePickerDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberDatePickerState
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import com.willschulz.agenda.model.BoardPresentation
import com.willschulz.agenda.model.EFFORT_POINTS
import com.willschulz.agenda.model.TodoView
import com.willschulz.agenda.ui.AgendaViewModel
import com.willschulz.agenda.ui.components.Gap
import com.willschulz.agenda.ui.components.SectionLabel
import com.willschulz.agenda.ui.theme.Agenda
import kotlinx.serialization.json.JsonElement
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/** The status a todo shows, one at a time, as the details sheet sets it. */
enum class TodoStatus(val label: String) { OPEN("Open"), WORKING("Working"), REVIEW("Needs review"), FLAGGED("Flagged"), DONE("Done") }

fun TodoView.status(): TodoStatus = when {
    todo.completed -> TodoStatus.DONE
    todo.inProgress -> TodoStatus.WORKING
    todo.awaitingReview -> TodoStatus.REVIEW
    todo.flagged -> TodoStatus.FLAGGED
    else -> TodoStatus.OPEN
}

/** The fields that differ from the todo, as the Mac's scalar edit names them. */
fun changedFields(
    view: TodoView,
    text: String,
    status: TodoStatus,
    blocker: Boolean,
    effort: Int?,
    deadline: String?,
    owner: String,
): Map<String, JsonElement> {
    val t = view.todo
    val out = linkedMapOf<String, JsonElement>()
    fun put(key: String, value: Any?) { out[key] = AgendaViewModel.json(value) }
    val clean = text.trim()
    if (clean.isNotEmpty() && clean != t.text) put("text", clean)
    if (status != view.status()) {
        if (status == TodoStatus.DONE) {
            put("completed", true)
        } else {
            if (t.completed) put("completed", false)
            put("in_progress", status == TodoStatus.WORKING)
            put("awaiting_review", status == TodoStatus.REVIEW)
            put("flagged", status == TodoStatus.FLAGGED)
        }
    }
    if (blocker != t.isBlocker) put("is_blocker", blocker)
    if (effort != t.effort) put("effort", effort)
    if (deadline != t.deadline) put("deadline", deadline)
    val cleanOwner = owner.split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ").take(60)
    if (cleanOwner != t.owner) put("owner", cleanOwner)
    return out
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
fun TodoDetailsSheet(
    view: TodoView,
    pointsEnabled: Boolean,
    onDismiss: () -> Unit,
    onSave: (Map<String, JsonElement>) -> Unit,
    onDelete: () -> Unit,
) {
    val p = Agenda.palette
    val t = view.todo
    var text by rememberSaveable(t.id) { mutableStateOf(t.text) }
    var status by rememberSaveable(t.id) { mutableStateOf(view.status()) }
    var blocker by rememberSaveable(t.id) { mutableStateOf(t.isBlocker) }
    var effort by rememberSaveable(t.id) { mutableStateOf(t.effort) }
    var deadline by rememberSaveable(t.id) { mutableStateOf(t.deadline) }
    var owner by rememberSaveable(t.id) { mutableStateOf(t.owner) }
    var pickingDate by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf(false) }
    val sheet = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = sheet, containerColor = p.background) {
        Column(
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp)
                .imePadding()
                .navigationBarsPadding(),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    view.number?.let { "Task #$it" } ?: if (view.pendingCreate) "New todo" else "Todo",
                    style = MaterialTheme.typography.titleMedium,
                    modifier = Modifier.weight(1f),
                )
                if (view.pending) Text("Waiting for your Mac", style = MaterialTheme.typography.labelMedium, color = p.muted)
            }
            Gap(12)
            OutlinedTextField(
                value = text,
                onValueChange = { text = it },
                modifier = Modifier.fillMaxWidth().testTag("details-text"),
                label = { Text("Todo") },
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences),
            )
            if (t.brief.isNotBlank()) {
                Gap(16)
                SectionLabel("Brief")
                Gap(6)
                Text(
                    t.brief,
                    style = MaterialTheme.typography.bodyMedium,
                    modifier = Modifier.fillMaxWidth().border(1.dp, p.border, RoundedCornerShape(8.dp)).padding(12.dp),
                )
            }
            Gap(16)
            SectionLabel("Status")
            Gap(6)
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                TodoStatus.entries.forEach { option ->
                    FilterChip(selected = status == option, onClick = { status = option }, label = { Text(option.label) }, modifier = Modifier.testTag("status-${option.name.lowercase()}"))
                }
            }
            Row(Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text("Blocker", style = MaterialTheme.typography.bodyLarge)
                    Text("Holds up the rest of the project", style = MaterialTheme.typography.bodySmall, color = p.muted)
                }
                Switch(checked = blocker, onCheckedChange = { blocker = it })
            }
            if (pointsEnabled) {
                Gap(16)
                SectionLabel("Effort")
                Gap(6)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    FilterChip(selected = effort == null, onClick = { effort = null }, label = { Text("None") })
                    EFFORT_POINTS.forEach { points ->
                        FilterChip(selected = effort == points, onClick = { effort = points }, label = { Text("$points") }, modifier = Modifier.testTag("effort-$points"))
                    }
                }
            }
            Gap(16)
            SectionLabel("Deadline")
            Gap(6)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton(colors = ButtonDefaults.outlinedButtonColors(contentColor = Agenda.palette.accent), onClick = { pickingDate = true }, modifier = Modifier.testTag("details-deadline")) {
                    Text(deadline?.let(::longDate) ?: "No deadline")
                }
                if (deadline != null) TextButton(onClick = { deadline = null }) { Text("Clear") }
            }
            Gap(16)
            OutlinedTextField(
                value = owner,
                onValueChange = { owner = it.take(60) },
                modifier = Modifier.fillMaxWidth(),
                singleLine = true,
                label = { Text("Someone else is responsible") },
                supportingText = { Text("Leave empty if it’s yours. Others’ todos show under Others….") },
            )
            if (t.notes.isNotEmpty()) {
                Gap(16)
                SectionLabel("Notes")
                Gap(6)
                t.notes.forEach { note ->
                    Column(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
                        note.ts?.let(BoardPresentation::parseTimestamp)?.let {
                            Text(noteTime(it), style = MaterialTheme.typography.labelSmall, color = p.muted)
                        }
                        Text(note.text, style = MaterialTheme.typography.bodyMedium)
                    }
                }
                Text(
                    "Add notes on your Mac or with an agent; they show here.",
                    style = MaterialTheme.typography.bodySmall,
                    color = p.faint,
                )
            }
            Gap(20)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                TextButton(onClick = { confirmDelete = true }) { Text("Delete…", color = p.blocker) }
                Row(Modifier.weight(1f)) {}
                TextButton(onClick = onDismiss) { Text("Cancel") }
                Button(
                    onClick = { onSave(changedFields(view, text, status, blocker, effort, deadline, owner)) },
                    modifier = Modifier.testTag("details-save"),
                ) { Text("Save") }
            }
            Gap(16)
        }
    }

    if (pickingDate) {
        val initial = deadline?.let { runCatching { LocalDate.parse(it) }.getOrNull() } ?: LocalDate.now()
        val state = rememberDatePickerState(
            initialSelectedDateMillis = initial.atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli(),
        )
        DatePickerDialog(
            onDismissRequest = { pickingDate = false },
            confirmButton = {
                TextButton(onClick = {
                    state.selectedDateMillis?.let {
                        deadline = Instant.ofEpochMilli(it).atZone(ZoneOffset.UTC).toLocalDate().toString()
                    }
                    pickingDate = false
                }) { Text("Set") }
            },
            dismissButton = { TextButton(onClick = { pickingDate = false }) { Text("Cancel") } },
        ) { DatePicker(state = state) }
    }

    if (confirmDelete) {
        DeleteDialog(text = t.text, onConfirm = { confirmDelete = false; onDelete() }, onDismiss = { confirmDelete = false })
    }
}

@Composable
fun DeleteDialog(text: String, subItems: Int = 0, onConfirm: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Delete todo?") },
        text = {
            Text(
                buildString {
                    append("Delete “$text”?")
                    if (subItems > 0) append(" This also deletes $subItems sub-item${if (subItems == 1) "" else "s"}.")
                    append(" Your Mac keeps a recoverable copy.")
                },
            )
        },
        confirmButton = { TextButton(onClick = onConfirm) { Text("Delete", color = Agenda.palette.blocker) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

private fun longDate(iso: String): String = runCatching {
    LocalDate.parse(iso).format(DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(Locale.getDefault()))
}.getOrDefault(iso)

private fun noteTime(instant: Instant): String =
    instant.atZone(ZoneId.systemDefault()).format(DateTimeFormatter.ofLocalizedDateTime(FormatStyle.MEDIUM, FormatStyle.SHORT))
