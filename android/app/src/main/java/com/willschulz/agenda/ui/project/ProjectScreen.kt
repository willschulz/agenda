package com.willschulz.agenda.ui.project

import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.WarningAmber
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import com.willschulz.agenda.model.BoardPresentation
import com.willschulz.agenda.ui.AgendaViewModel
import com.willschulz.agenda.ui.board.metrics
import com.willschulz.agenda.ui.components.SectionLabel
import com.willschulz.agenda.ui.components.SyncBanner
import com.willschulz.agenda.ui.components.TodoDialogs
import com.willschulz.agenda.ui.components.collectAsStateOnMain
import com.willschulz.agenda.ui.components.rememberTodoListState
import com.willschulz.agenda.ui.components.todoRows
import com.willschulz.agenda.ui.issues.IssueDialog
import com.willschulz.agenda.ui.theme.Agenda

/** One project: its todos with sub-items, Others…, Later…, and anything waiting for a decision. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ProjectScreen(vm: AgendaViewModel, projectId: String, snackbar: SnackbarHostState) {
    val board by vm.board.collectAsStateOnMain()
    val status by vm.status.collectAsStateOnMain()
    val pairing by vm.pairing.collectAsStateOnMain()
    val refreshing by vm.refreshing.collectAsStateOnMain()
    val list = rememberTodoListState(vm)
    val p = Agenda.palette
    val card = BoardPresentation.cards(
        board.content, board.meta, board.pendingTodoIds, board.pendingCreateIds, board.pendingProjectIds,
    ).firstOrNull { it.id == projectId }
    var newText by rememberSaveable(projectId) { mutableStateOf("") }
    var laterOpen by rememberSaveable(projectId) { mutableStateOf(false) }
    var othersOpen by rememberSaveable(projectId) { mutableStateOf(true) }
    var issueOpen by rememberSaveable { mutableStateOf<String?>(null) }

    Scaffold(
        containerColor = p.background,
        snackbarHost = { SnackbarHost(snackbar) },
        topBar = {
            TopAppBar(
                title = { Text(card?.project?.name ?: "Project", maxLines = 2) },
                navigationIcon = {
                    IconButton(onClick = { vm.back() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") }
                },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = p.background),
            )
        },
    ) { padding ->
        if (card == null) {
            Text(
                "This project is no longer on the board.",
                modifier = Modifier.padding(padding).padding(24.dp),
                color = p.muted,
            )
            return@Scaffold
        }
        PullToRefreshBox(
            isRefreshing = refreshing,
            onRefresh = vm::refresh,
            modifier = Modifier.fillMaxSize().padding(padding).imePadding(),
        ) {
            LazyColumn(
                modifier = Modifier.fillMaxSize().testTag("project"),
                contentPadding = PaddingValues(bottom = 48.dp),
            ) {
                item(key = "head") {
                    Column(Modifier.padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        SyncBanner(status, pairing?.mac ?: "your Mac")
                        Text(metrics(card, board.meta.pointsEnabled), style = MaterialTheme.typography.bodySmall, color = p.muted)
                        card.project.northstars.forEach {
                            Text("★ $it", style = MaterialTheme.typography.bodyMedium, fontStyle = FontStyle.Italic, color = p.muted)
                        }
                    }
                }
                val issues = board.issues.filter { it.projectId == projectId }
                items(issues, key = { "issue-${it.id}" }) { issue ->
                    Row(
                        Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 16.dp, vertical = 4.dp)
                            .border(1.dp, p.flagged.copy(alpha = 0.5f), RoundedCornerShape(10.dp))
                            .clickable { issueOpen = issue.id }
                            .padding(12.dp),
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(Icons.Outlined.WarningAmber, contentDescription = null, tint = p.flagged)
                        Text(issue.summary, style = MaterialTheme.typography.bodyMedium)
                    }
                }
                item(key = "add") {
                    OutlinedTextField(
                        value = newText,
                        onValueChange = { newText = it },
                        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp).testTag("add-todo"),
                        placeholder = { Text("Add todo…") },
                        leadingIcon = { Icon(Icons.Outlined.Add, contentDescription = null) },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(
                            capitalization = KeyboardCapitalization.Sentences,
                            imeAction = ImeAction.Done,
                        ),
                        keyboardActions = KeyboardActions(onDone = {
                            if (newText.isNotBlank()) {
                                vm.createTodo(projectId, newText)
                                newText = ""
                            }
                        }),
                    )
                }
                todoRows("main-", list.visible(card.activeRoots), board, list)
                if (card.activeRoots.isEmpty()) {
                    item(key = "none") {
                        Text("Nothing on the main list.", color = p.muted, modifier = Modifier.padding(16.dp))
                    }
                }
                if (card.othersRoots.isNotEmpty()) {
                    item(key = "others-head") {
                        Disclosure("Others… (${card.othersRoots.size})", othersOpen) { othersOpen = !othersOpen }
                    }
                    if (othersOpen) todoRows("others-", list.visible(card.othersRoots), board, list)
                }
                item(key = "later-head") {
                    Disclosure(
                        if (card.laterRoots.isEmpty()) "Later… (empty)" else "Later… (${card.laterOpenCount})",
                        laterOpen,
                    ) { laterOpen = !laterOpen }
                }
                if (laterOpen) {
                    todoRows("later-", list.visible(card.laterRoots), board, list)
                    if (card.laterRoots.isEmpty()) {
                        item(key = "later-none") {
                            Text(
                                "Long-press a todo and choose Move to Later to park it here.",
                                color = p.muted,
                                style = MaterialTheme.typography.bodySmall,
                                modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                            )
                        }
                    }
                }
            }
        }
    }
    TodoDialogs(board, list, vm)
    issueOpen?.let { id ->
        val issue = board.issues.firstOrNull { it.id == id }
        if (issue == null) issueOpen = null
        else IssueDialog(issue, board, onKeepMac = { vm.keepMac(id) }, onRetry = { vm.retryMine(id) }, onDismiss = { issueOpen = null })
    }
}

@Composable
private fun Disclosure(title: String, open: Boolean, onToggle: () -> Unit) {
    Row(
        Modifier
            .fillMaxWidth()
            .clickable(onClickLabel = if (open) "Hide" else "Show", onClick = onToggle)
            .padding(horizontal = 16.dp, vertical = 14.dp)
            .semantics { heading() },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Icon(
            if (open) Icons.Outlined.KeyboardArrowDown else Icons.AutoMirrored.Outlined.KeyboardArrowRight,
            contentDescription = null,
            tint = Agenda.palette.muted,
            modifier = Modifier.size(18.dp),
        )
        SectionLabel(title)
    }
}
