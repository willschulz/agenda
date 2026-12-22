package com.willschulz.agenda.ui.issues

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.willschulz.agenda.data.BoardData
import com.willschulz.agenda.data.Change
import com.willschulz.agenda.data.SyncIssue
import com.willschulz.agenda.model.DropIntent
import com.willschulz.agenda.model.TodoRecord
import com.willschulz.agenda.ui.AgendaViewModel
import com.willschulz.agenda.ui.components.Gap
import com.willschulz.agenda.ui.components.SectionLabel
import com.willschulz.agenda.ui.components.checkedTime
import com.willschulz.agenda.ui.components.collectAsStateOnMain
import com.willschulz.agenda.ui.theme.Agenda
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull

private val LABELS = linkedMapOf(
    "text" to "Text", "completed" to "Done", "in_progress" to "Working", "awaiting_review" to "Needs review",
    "flagged" to "Flagged", "is_blocker" to "Blocker", "effort" to "Effort", "deadline" to "Deadline",
    "owner" to "Responsible", "for_later" to "In Later",
)

private fun show(value: Any?): String = when (value) {
    null, JsonNull -> "none"
    is Boolean -> if (value) "yes" else "no"
    is JsonPrimitive -> value.booleanOrNull?.let(::show) ?: value.contentOrNull?.ifEmpty { "none" } ?: "none"
    is String -> value.ifEmpty { "none" }
    else -> value.toString()
}

private fun macValue(todo: TodoRecord?, key: String): Any? = todo?.let {
    when (key) {
        "text" -> it.text; "completed" -> it.completed; "in_progress" -> it.inProgress
        "awaiting_review" -> it.awaitingReview; "flagged" -> it.flagged; "is_blocker" -> it.isBlocker
        "effort" -> it.effort; "deadline" -> it.deadline; "owner" -> it.owner; "for_later" -> it.forLater
        else -> null
    }
}

/** "Mac kept" and "Your change", side by side in words. */
fun describe(issue: SyncIssue, board: BoardData): Pair<String, String> {
    val todo = board.macContent.todos[issue.change.todoId]
    return when (val change = issue.change) {
        is Change.Fields -> {
            val keys = LABELS.keys.filter { it in change.fields }
            val mac = if (todo == null) "The todo isn’t on your Mac any more."
            else keys.joinToString("\n") { "${LABELS[it]}: ${show(macValue(todo, it))}" }
            val mine = keys.joinToString("\n") { "${LABELS[it]}: ${show(change.fields[it] as JsonElement?)}" }
            mac to mine
        }
        is Change.Move -> "The list as your Mac has it." to when (val i = change.intent) {
            is DropIntent.Root -> if (i.forLater) "Move it to Later." else "Move it to the main list."
            is DropIntent.ChildOf -> "Make it a sub-item of “${board.content.todos[i.parentId]?.text ?: "another todo"}”."
            is DropIntent.Before -> "Move it above “${board.content.todos[i.targetId]?.text ?: "another todo"}”."
        }
        is Change.Delete -> (if (todo == null) "The todo is gone on your Mac." else "The todo, as it is.") to "Delete it."
        is Change.Create -> "No such todo." to "Add “${change.text}”."
    }
}

@Composable
fun IssueDialog(
    issue: SyncIssue,
    board: BoardData,
    onKeepMac: () -> Unit,
    onRetry: () -> Unit,
    onDismiss: () -> Unit,
) {
    val (mac, mine) = describe(issue, board)
    val p = Agenda.palette
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Resolve conflict") },
        text = {
            Column {
                Text(issue.summary, style = MaterialTheme.typography.bodyLarge)
                Gap(12)
                SectionLabel("Mac kept")
                Text(mac, style = MaterialTheme.typography.bodyMedium)
                Gap(12)
                SectionLabel("Your change")
                Text(mine, style = MaterialTheme.typography.bodyMedium)
                Gap(12)
                Text(issue.nextStep, style = MaterialTheme.typography.bodySmall, color = p.muted)
            }
        },
        confirmButton = {
            if (issue.canRetry) TextButton(onClick = { onDismiss(); onRetry() }) { Text("Retry Mine") }
        },
        dismissButton = {
            TextButton(onClick = { onDismiss(); onKeepMac() }) {
                Text(if (issue.kind == SyncIssue.Kind.CONFLICT) "Keep Mac" else "Dismiss")
            }
        },
    )
}

/** Every change the Mac didn't take, newest first. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun IssuesScreen(vm: AgendaViewModel) {
    val board by vm.board.collectAsStateOnMain()
    val p = Agenda.palette
    var open by rememberSaveable { mutableStateOf<String?>(null) }
    Scaffold(
        containerColor = p.background,
        topBar = {
            TopAppBar(
                title = { Text("Needs a decision") },
                navigationIcon = { IconButton(onClick = { vm.back() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") } },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = p.background),
            )
        },
    ) { padding ->
        LazyColumn(Modifier.fillMaxSize().padding(padding), contentPadding = PaddingValues(16.dp)) {
            if (board.issues.isEmpty()) {
                item { Text("Nothing needs a decision. Your Mac took every change.", color = p.muted) }
            }
            items(board.issues, key = { it.id }) { issue ->
                Column(
                    Modifier.fillMaxWidth().clickable { open = issue.id }.padding(vertical = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Text(issue.summary, style = MaterialTheme.typography.bodyLarge)
                    val project = issue.projectId?.let { board.content.projects[it]?.name }
                    Text(
                        listOfNotNull(project, checkedTime(issue.createdAtMillis)).joinToString(" · "),
                        style = MaterialTheme.typography.bodySmall,
                        color = p.muted,
                    )
                }
                HorizontalDivider(color = p.softBorder)
            }
        }
    }
    open?.let { id ->
        val issue = board.issues.firstOrNull { it.id == id }
        if (issue == null) open = null
        else IssueDialog(issue, board, onKeepMac = { vm.keepMac(id) }, onRetry = { vm.retryMine(id) }, onDismiss = { open = null })
    }
}
