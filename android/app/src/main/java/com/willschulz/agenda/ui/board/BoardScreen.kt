package com.willschulz.agenda.ui.board

import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.WarningAmber
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.willschulz.agenda.model.BoardPresentation
import com.willschulz.agenda.model.ProjectCard
import com.willschulz.agenda.ui.AgendaViewModel
import com.willschulz.agenda.ui.Screen
import com.willschulz.agenda.ui.components.Gap
import com.willschulz.agenda.ui.components.PendingMark
import com.willschulz.agenda.ui.components.SectionLabel
import com.willschulz.agenda.ui.components.SyncBanner
import com.willschulz.agenda.ui.components.TodoDialogs
import com.willschulz.agenda.ui.components.TodoListState
import com.willschulz.agenda.ui.components.TodoRowItem
import com.willschulz.agenda.ui.components.collectAsStateOnMain
import com.willschulz.agenda.ui.components.rememberTodoListState
import com.willschulz.agenda.ui.theme.Agenda
import java.time.LocalDate
import java.time.format.DateTimeFormatter
import java.util.Locale

private const val ROWS_ON_CARD = 5

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BoardScreen(vm: AgendaViewModel, snackbar: SnackbarHostState) {
    val board by vm.board.collectAsStateOnMain()
    val status by vm.status.collectAsStateOnMain()
    val pairing by vm.pairing.collectAsStateOnMain()
    val refreshing by vm.refreshing.collectAsStateOnMain()
    val list = rememberTodoListState(vm, collapsedByDefault = true)
    val mac = pairing?.mac ?: "your Mac"
    val p = Agenda.palette
    val sections = BoardPresentation.sections(
        board.content, board.meta, board.pendingTodoIds, board.pendingCreateIds, board.pendingProjectIds,
    )

    Scaffold(
        containerColor = p.background,
        snackbarHost = { SnackbarHost(snackbar) },
        topBar = {
            TopAppBar(
                title = { Text("Agenda", fontWeight = FontWeight.SemiBold) },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = p.background),
                actions = {
                    com.willschulz.agenda.ui.meetings.MeetingsButton(vm)
                    IconButton(onClick = { vm.open(Screen.Search) }) { Icon(Icons.Outlined.Search, "Search") }
                    IconButton(onClick = { vm.open(Screen.Settings) }, modifier = Modifier.testTag("open-settings")) {
                        Icon(Icons.Outlined.Settings, "Settings")
                    }
                },
            )
        },
    ) { padding ->
        PullToRefreshBox(
            isRefreshing = refreshing,
            onRefresh = vm::refresh,
            modifier = Modifier.fillMaxSize().padding(padding),
        ) {
            LazyColumn(
                modifier = Modifier.fillMaxSize().testTag("board"),
                contentPadding = PaddingValues(start = 16.dp, end = 16.dp, bottom = 32.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                item(key = "banner") { SyncBanner(status, mac) }
                if (board.issues.isNotEmpty()) {
                    item(key = "issues") { IssuesBanner(board.issues.size) { vm.open(Screen.Issues) } }
                }
                if (sections.isEmpty()) {
                    item(key = "empty") { EmptyBoard(loaded = board.loaded && status.lastFetchMillis > 0, mac = mac) }
                }
                sections.forEach { section ->
                    item(key = "row-${section.key}") {
                        SectionLabel(section.title, Modifier.padding(top = 12.dp).semantics { heading() })
                    }
                    items(section.cards, key = { "card-${it.id}" }) { card ->
                        ProjectCardView(card, board.meta.pointsEnabled, list, board) { vm.open(Screen.Project(card.id)) }
                    }
                }
            }
        }
    }
    TodoDialogs(board, list, vm)
}

@Composable
private fun IssuesBanner(count: Int, onClick: () -> Unit) {
    val p = Agenda.palette
    Row(
        Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .clickable(onClick = onClick)
            .border(1.dp, p.flagged.copy(alpha = 0.5f), RoundedCornerShape(10.dp))
            .padding(horizontal = 14.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(Icons.Outlined.WarningAmber, contentDescription = null, tint = p.flagged)
        Text(
            if (count == 1) "1 change needs a decision" else "$count changes need a decision",
            style = MaterialTheme.typography.bodyMedium,
        )
    }
}

@Composable
private fun EmptyBoard(loaded: Boolean, mac: String) {
    val p = Agenda.palette
    Column(Modifier.fillMaxWidth().padding(top = 64.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        if (!loaded) {
            CircularProgressIndicator()
            Gap(16)
            Text("Getting your board from $mac…", color = p.muted, textAlign = TextAlign.Center)
        } else {
            Text("Your board is empty", style = MaterialTheme.typography.titleMedium)
            Gap(8)
            Text("Projects you add in Agenda on your Mac show here.", color = p.muted, textAlign = TextAlign.Center)
        }
    }
}

/** "4 open · 1 working · 1 blocker · 7 pts · due Dec 24" */
fun metrics(card: ProjectCard, points: Boolean): String = buildList {
    add("${card.openCount} open")
    if (card.inProgressCount > 0) add("${card.inProgressCount} working")
    if (card.blockerCount > 0) add("${card.blockerCount} blocker${if (card.blockerCount == 1) "" else "s"}")
    if (card.reviewCount > 0) add("${card.reviewCount} to review")
    if (points && card.openCount > 0) add("${card.effort} pts")
    card.deadline?.let { d ->
        runCatching { LocalDate.parse(d) }.getOrNull()?.let {
            add("due " + it.format(DateTimeFormatter.ofPattern("MMM d", Locale.getDefault())))
        }
    }
}.joinToString(" · ")

@Composable
fun ProjectCardView(
    card: ProjectCard,
    points: Boolean,
    list: TodoListState,
    board: com.willschulz.agenda.data.BoardData,
    onOpen: () -> Unit,
) {
    val p = Agenda.palette
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = p.elevated,
        modifier = Modifier
            .fillMaxWidth()
            .border(1.dp, p.border, RoundedCornerShape(12.dp))
            .testTag("card-${card.project.name}"),
    ) {
        Column {
            Row(
                Modifier.fillMaxWidth().clickable(onClickLabel = "Open project", onClick = onOpen)
                    .padding(start = 14.dp, end = 14.dp, top = 12.dp, bottom = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f)) {
                    Text(card.project.name, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                    Text(metrics(card, points), style = MaterialTheme.typography.bodySmall, color = p.muted)
                }
                if (card.pending) PendingMark()
            }
            val placements = list.visible(card.activeRoots)
            placements.take(ROWS_ON_CARD).forEach { placement ->
                TodoRowItem(placement, board, list)
            }
            val hidden = placements.size - ROWS_ON_CARD
            val footer = buildList {
                if (hidden > 0) add("$hidden more")
                if (card.othersRoots.isNotEmpty()) add("Others… ${card.othersRoots.size}")
                if (card.laterOpenCount > 0) add("Later… ${card.laterOpenCount}")
            }
            Text(
                if (footer.isEmpty()) "Add todo…" else footer.joinToString("  ·  "),
                style = MaterialTheme.typography.bodyMedium,
                color = p.accent,
                modifier = Modifier.fillMaxWidth().clickable(onClick = onOpen).padding(horizontal = 14.dp, vertical = 12.dp),
            )
        }
    }
}
