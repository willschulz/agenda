package com.willschulz.agenda.ui.meetings

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.FiberManualRecord
import androidx.compose.material.icons.outlined.Mic
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.viewmodel.compose.viewModel
import com.willschulz.agenda.meetings.Live
import com.willschulz.agenda.meetings.Meeting
import com.willschulz.agenda.meetings.MeetingUploader
import com.willschulz.agenda.meetings.Stage
import com.willschulz.agenda.ui.AgendaViewModel
import com.willschulz.agenda.ui.Screen
import com.willschulz.agenda.ui.components.Gap
import com.willschulz.agenda.ui.components.collectAsStateOnMain
import com.willschulz.agenda.ui.theme.Agenda
import com.willschulz.agenda.ui.theme.AgendaPalette
import kotlinx.coroutines.delay
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/** The board's top-bar button: Meetings, red while a meeting is recording. */
@Composable
fun MeetingsButton(vm: AgendaViewModel) {
    val model: MeetingsModel = viewModel()
    val live by model.live.collectAsStateOnMain()
    val p = Agenda.palette
    IconButton(onClick = { vm.open(Screen.Meetings) }, modifier = Modifier.testTag("open-meetings")) {
        Box {
            Icon(Icons.Outlined.Mic, "Meetings", tint = if (live != null) p.blocker else MaterialTheme.colorScheme.onSurfaceVariant)
            if (live != null) {
                Box(Modifier.align(Alignment.TopEnd).size(8.dp).clip(CircleShape).background(p.blocker))
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MeetingsScreen(vm: AgendaViewModel) {
    val model: MeetingsModel = viewModel()
    val meetings by model.meetings.collectAsStateOnMain()
    val live by model.live.collectAsStateOnMain()
    val pairing by vm.pairing.collectAsStateOnMain()
    val mac = pairing?.mac ?: "your Mac"
    val p = Agenda.palette

    // While this is on screen: send what's waiting, and see what the Mac has transcribed.
    LaunchedEffect(Unit) {
        model.sendNow()
        while (true) {
            delay(20_000)
            model.refresh()
        }
    }

    Scaffold(
        containerColor = p.background,
        topBar = {
            TopAppBar(
                title = { Text("Meetings") },
                navigationIcon = { IconButton(onClick = { vm.back() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") } },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = p.background),
            )
        },
    ) { padding ->
        LazyColumn(
            modifier = Modifier.fillMaxSize().padding(padding).testTag("meetings"),
            contentPadding = PaddingValues(start = 16.dp, end = 16.dp, bottom = 32.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            item(key = "record") {
                val current = live
                if (current != null) {
                    LiveBanner(current, meetings.firstOrNull { it.id == current.meetingId }) {
                        vm.open(Screen.Meeting(current.meetingId))
                    }
                } else {
                    Button(
                        onClick = { vm.open(Screen.Meeting(null)) },
                        modifier = Modifier.fillMaxWidth().padding(top = 4.dp).testTag("new-meeting"),
                        colors = ButtonDefaults.buttonColors(containerColor = p.blocker, contentColor = Color.White),
                        shape = RoundedCornerShape(12.dp),
                        contentPadding = PaddingValues(vertical = 14.dp),
                    ) {
                        Icon(Icons.Filled.FiberManualRecord, contentDescription = null)
                        Text("  Record a meeting", fontWeight = FontWeight.SemiBold)
                    }
                }
            }
            if (meetings.isEmpty()) {
                item(key = "empty") {
                    Column(Modifier.fillMaxWidth().padding(top = 40.dp, start = 8.dp, end = 8.dp)) {
                        Text("No recordings yet", style = MaterialTheme.typography.titleMedium)
                        Gap(6)
                        Text(
                            "Record a meeting here and Agenda sends it to $mac, which transcribes it and files it " +
                                "with the project you choose. Ask the people in the room first.",
                            color = p.muted,
                            style = MaterialTheme.typography.bodyMedium,
                        )
                    }
                }
            }
            items(meetings, key = { it.id }) { m ->
                MeetingRow(m, live, mac) { vm.open(Screen.Meeting(m.id)) }
            }
            if (meetings.isNotEmpty()) {
                item(key = "foot") {
                    Text(
                        "Recordings stay on this phone until $mac has them. Agenda for Mac transcribes them " +
                            "with the same pipeline as its own recordings.",
                        style = MaterialTheme.typography.bodySmall,
                        color = p.muted,
                        modifier = Modifier.padding(top = 8.dp, start = 4.dp, end = 4.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun LiveBanner(live: Live, meeting: Meeting?, onOpen: () -> Unit) {
    val p = Agenda.palette
    Row(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(p.blockerBackground)
            .clickable(onClick = onOpen).padding(horizontal = 14.dp, vertical = 12.dp)
            .testTag("live-banner"),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Icon(Icons.Filled.FiberManualRecord, contentDescription = null, tint = p.blocker)
        Column(Modifier.weight(1f)) {
            Text(live.pausedBy?.label ?: "Recording", fontWeight = FontWeight.SemiBold, color = p.text)
            meeting?.let { Text(MeetingUploader.displayTitle(it), color = p.muted, style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.Ellipsis) }
        }
        Text(clock(live.elapsedMillis), style = MaterialTheme.typography.titleMedium, color = p.text)
    }
}

@Composable
private fun MeetingRow(m: Meeting, live: Live?, mac: String, onOpen: () -> Unit) {
    val p = Agenda.palette
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = p.elevated,
        modifier = Modifier.fillMaxWidth().border(1.dp, p.border, RoundedCornerShape(12.dp)).clickable(onClick = onOpen)
            .testTag("meeting-row"),
    ) {
        Column(Modifier.padding(horizontal = 14.dp, vertical = 12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    MeetingUploader.displayTitle(m),
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.weight(1f),
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                Gap(0)
                StageChip(m, live)
            }
            Text(
                listOfNotNull(
                    startedLabel(m.startedAtMillis),
                    (if (live?.meetingId == m.id) live.elapsedMillis else m.durationMillis).takeIf { it > 0 }?.let(::duration),
                    m.details.projectName,
                    if (m.details.sensitive) "Sensitive" else null,
                ).joinToString(" · "),
                style = MaterialTheme.typography.bodySmall,
                color = p.muted,
            )
            stageNote(m, mac)?.let {
                // Whole: cut at two lines it lost its end at large fonts ("…on Tai…").
                Text(it, style = MaterialTheme.typography.bodySmall, color = p.faint)
            }
        }
    }
}

/** Recording, Waiting for your Mac, Uploading 40%, Sent, Transcribed… */
fun stageLabel(m: Meeting, live: Live?): String = when (m.stage) {
    Stage.RECORDING -> if (live?.meetingId == m.id && live.pausedBy != null) "Paused" else "Recording"
    Stage.WAITING -> "Waiting for your Mac"
    Stage.UPLOADING -> if (m.audioBytes > 0) "Uploading ${(m.bytesSent * 100 / m.audioBytes).coerceIn(0, 99)}%" else "Uploading"
    Stage.SENT -> "Sent"
    Stage.TRANSCRIBED -> "Transcribed"
    Stage.REMOVED -> "Removed on your Mac"
    Stage.EMPTY -> "Nothing recorded"
}

fun stageColor(m: Meeting, p: AgendaPalette): Pair<Color, Color> = when (m.stage) {
    Stage.RECORDING -> p.blocker to p.blockerBackground
    Stage.WAITING -> p.flagged to p.flaggedBackground
    Stage.UPLOADING, Stage.SENT -> p.running to p.runningBackground
    Stage.TRANSCRIBED -> p.green to p.green.copy(alpha = 0.14f)
    Stage.REMOVED, Stage.EMPTY -> p.muted to p.softBorder
}

/** One line under a meeting: what's happening, in plain words. */
fun stageNote(m: Meeting, mac: String): String? = when (m.stage) {
    Stage.WAITING -> m.lastError?.takeIf { it != "Waiting for your Mac" }
        ?: if (m.attempts > 0) "Can’t reach $mac yet. It goes when $mac is awake and on Tailscale." else null
    Stage.UPLOADING -> null
    Stage.SENT -> "$mac has it and transcribes it next."
    Stage.TRANSCRIBED -> if (m.audioDeleted) "Audio removed from this phone." else null
    Stage.REMOVED -> "Deleted on $mac. Still on this phone."
    Stage.EMPTY -> m.endNote
    Stage.RECORDING -> null
}

@Composable
fun StageChip(m: Meeting, live: Live?) {
    val p = Agenda.palette
    val (fg, bg) = stageColor(m, p)
    Text(
        stageLabel(m, live),
        style = MaterialTheme.typography.labelMedium,
        color = fg,
        modifier = Modifier.clip(RoundedCornerShape(10.dp)).background(bg).padding(horizontal = 8.dp, vertical = 3.dp)
            .testTag("stage-${m.stage.name.lowercase(Locale.US)}"),
    )
}

fun clock(millis: Long): String {
    val s = millis / 1000
    return if (s >= 3600) "%d:%02d:%02d".format(s / 3600, s % 3600 / 60, s % 60) else "%d:%02d".format(s / 60, s % 60)
}

fun duration(millis: Long): String {
    val minutes = (millis + 30_000) / 60_000
    return when {
        millis < 60_000 -> "${millis / 1000} s"
        minutes < 60 -> "$minutes min"
        else -> "${minutes / 60} h ${minutes % 60} min"
    }
}

fun startedLabel(millis: Long): String = DateTimeFormatter.ofLocalizedDateTime(FormatStyle.MEDIUM, FormatStyle.SHORT)
    .withLocale(Locale.getDefault()).format(Instant.ofEpochMilli(millis).atZone(ZoneId.systemDefault()))
