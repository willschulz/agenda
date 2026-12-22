package com.willschulz.agenda.ui.meetings

import android.Manifest
import android.os.Build
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.filled.FiberManualRecord
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.MicOff
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.AssistChip
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.InputChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import androidx.lifecycle.viewmodel.compose.viewModel
import com.willschulz.agenda.meetings.Live
import com.willschulz.agenda.meetings.Meeting
import com.willschulz.agenda.meetings.MeetingDetails
import com.willschulz.agenda.meetings.MeetingMode
import com.willschulz.agenda.meetings.MeetingUploader
import com.willschulz.agenda.meetings.Stage
import com.willschulz.agenda.ui.AgendaViewModel
import com.willschulz.agenda.ui.Screen
import com.willschulz.agenda.ui.components.Gap
import com.willschulz.agenda.ui.components.SectionLabel
import com.willschulz.agenda.ui.components.collectAsStateOnMain
import com.willschulz.agenda.ui.theme.Agenda
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * One meeting. New (meetingId null): its details, then Record. While
 * recording: the timer, the level meter, Pause and Stop, with the details
 * still editable below. Afterwards: where it is on its way to the Mac, and
 * the details, which go to the Mac when changed.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MeetingScreen(vm: AgendaViewModel, meetingId: String?) {
    val model: MeetingsModel = viewModel()
    val meetings by model.meetings.collectAsStateOnMain()
    val live by model.live.collectAsStateOnMain()
    val keepScreenOn by model.keepScreenOn.collectAsStateOnMain()
    val draft by model.draft.collectAsStateOnMain()
    val pairing by vm.pairing.collectAsStateOnMain()
    val mac = pairing?.mac ?: "your Mac"
    val p = Agenda.palette
    val meeting = meetingId?.let { id -> meetings.firstOrNull { it.id == id } }
    val recordingThis = live != null && live?.meetingId == meetingId
    var confirmDelete by remember { mutableStateOf(false) }

    // Keep the screen on while the recorder is shown, if the person chose that in Settings.
    val view = LocalView.current
    DisposableEffect(recordingThis, keepScreenOn) {
        view.keepScreenOn = recordingThis && keepScreenOn
        onDispose { view.keepScreenOn = false }
    }

    Scaffold(
        containerColor = p.background,
        topBar = {
            TopAppBar(
                title = {
                    Text(
                        when {
                            meetingId == null -> "New meeting"
                            meeting == null -> "Meeting"
                            else -> MeetingUploader.displayTitle(meeting)
                        },
                        maxLines = 1,
                    )
                },
                navigationIcon = { IconButton(onClick = { vm.back() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") } },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = p.background),
            )
        },
    ) { padding ->
        Column(
            Modifier.fillMaxSize().padding(padding).imePadding().verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp).testTag("meeting"),
        ) {
            when {
                meetingId == null -> {
                    DetailsForm(draft, vm, model) { model.draft.value = it }
                    Gap(20)
                    RecordButton(model) { id ->
                        vm.back()
                        vm.open(Screen.Meeting(id))
                    }
                    Gap(10)
                    Text(
                        "Ask the people in the room first. The recording goes to $mac, which transcribes it. " +
                            "You can lock the phone while it records.",
                        style = MaterialTheme.typography.bodySmall,
                        color = p.muted,
                    )
                }
                meeting == null -> Text("This recording is no longer on this phone.", color = p.muted, modifier = Modifier.padding(top = 24.dp))
                else -> {
                    if (recordingThis) {
                        Recorder(live!!, model)
                        Gap(20)
                    } else {
                        StatusCard(meeting, live, mac, model)
                        Gap(20)
                    }
                    DetailsForm(meeting.details, vm, model) { model.updateDetails(meeting.id, it) }
                    if (meeting.isFinished) {
                        Gap(24)
                        AboutRecording(meeting)
                        Gap(16)
                        TextButton(
                            onClick = { confirmDelete = true },
                            contentPadding = PaddingValues(horizontal = 0.dp),
                            modifier = Modifier.testTag("delete-meeting"),
                        ) {
                            Text("Delete from this phone", color = p.blocker)
                        }
                    }
                }
            }
            Gap(32)
        }
    }

    if (confirmDelete && meeting != null) {
        val unsent = !meeting.onMac && meeting.stage != Stage.EMPTY
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            title = { Text("Delete this recording from the phone?") },
            text = {
                Text(
                    if (unsent) "It hasn’t reached $mac yet. Deleting it here loses it for good."
                    else "$mac keeps its copy. This only frees the space on this phone.",
                    color = if (unsent) p.blocker else p.text,
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    confirmDelete = false
                    model.delete(meeting.id)
                    vm.back()
                }) { Text("Delete", color = p.blocker) }
            },
            dismissButton = { TextButton(onClick = { confirmDelete = false }) { Text("Cancel") } },
        )
    }
}

/** Record, with the microphone (and notification) permission asked for first. */
@Composable
private fun RecordButton(model: MeetingsModel, onStarted: (String) -> Unit) {
    val context = LocalContext.current
    val p = Agenda.palette
    var problem by rememberSaveable { mutableStateOf<String?>(null) }
    var denied by rememberSaveable { mutableStateOf(false) }
    val activity = context as? android.app.Activity

    fun start() {
        model.record().fold(
            onSuccess = { problem = null; onStarted(it) },
            onFailure = { problem = it.message },
        )
    }

    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { results ->
        if (results[Manifest.permission.RECORD_AUDIO] == true) {
            denied = false
            start()
        } else {
            denied = true
        }
    }

    Button(
        onClick = {
            val mic = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
            // Notifications need asking only from Android 13; before that they're allowed.
            val asksNotes = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
            val note = !asksNotes ||
                ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
            if (mic && note) start()
            else if (asksNotes) ask.launch(arrayOf(Manifest.permission.RECORD_AUDIO, Manifest.permission.POST_NOTIFICATIONS))
            else ask.launch(arrayOf(Manifest.permission.RECORD_AUDIO))
        },
        modifier = Modifier.fillMaxWidth().testTag("record"),
        colors = ButtonDefaults.buttonColors(containerColor = p.blocker, contentColor = Color.White),
        shape = RoundedCornerShape(12.dp),
        contentPadding = PaddingValues(vertical = 14.dp),
    ) {
        Icon(Icons.Filled.FiberManualRecord, contentDescription = null)
        Text("  Record", fontWeight = FontWeight.SemiBold)
    }
    if (denied) {
        Gap(12)
        val canAskAgain = activity?.shouldShowRequestPermissionRationale(Manifest.permission.RECORD_AUDIO) == true
        Row(
            Modifier.fillMaxWidth().clip12().background(p.flaggedBackground).padding(12.dp).testTag("mic-denied"),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Icon(Icons.Outlined.MicOff, contentDescription = null, tint = p.flagged)
            Column(Modifier.weight(1f)) {
                Text("Agenda needs the microphone to record a meeting.", style = MaterialTheme.typography.bodyMedium)
                Text(
                    if (canAskAgain) "It’s used only while you record, and the audio goes only to your Mac."
                    else "Android won’t ask again. Allow the microphone for Agenda in the phone’s settings.",
                    style = MaterialTheme.typography.bodySmall,
                    color = p.muted,
                )
                if (!canAskAgain) {
                    TextButton(onClick = {
                        context.startActivity(
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)),
                        )
                    }) { Text("Open settings", color = p.accent) }
                }
            }
        }
    }
    problem?.let {
        Gap(10)
        Text(it, color = p.blocker, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.testTag("record-problem"))
    }
}

@Composable
private fun Recorder(live: Live, model: MeetingsModel) {
    val p = Agenda.palette
    val paused = live.pausedBy != null
    Column(
        Modifier.fillMaxWidth().padding(top = 8.dp).clip12().background(p.elevated).border(1.dp, p.border, RoundedCornerShape(12.dp))
            .padding(18.dp).testTag("recorder"),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Filled.FiberManualRecord, contentDescription = null, tint = if (paused) p.faint else p.blocker, modifier = Modifier.size(14.dp))
            Text("  " + (live.pausedBy?.label ?: "Recording"), color = if (paused) p.flagged else p.text, style = MaterialTheme.typography.labelLarge)
        }
        Gap(6)
        Text(clock(live.elapsedMillis), fontSize = 44.sp, fontWeight = FontWeight.Light, color = p.text,
            modifier = Modifier.testTag("elapsed"))
        Gap(10)
        LevelMeter(live.levels, if (paused) p.faint else p.blocker, p.softBorder)
        Gap(16)
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            OutlinedButton(
                onClick = { if (paused) model.resume() else model.pause() },
                enabled = !live.stopping,
                modifier = Modifier.testTag(if (paused) "resume" else "pause"),
            ) {
                Icon(if (paused) Icons.Filled.PlayArrow else Icons.Filled.Pause, contentDescription = null, tint = p.text)
                Text(if (paused) "  Resume" else "  Pause", color = p.text)
            }
            Button(
                onClick = model::stop,
                enabled = !live.stopping,
                colors = ButtonDefaults.buttonColors(containerColor = p.blocker, contentColor = Color.White),
                modifier = Modifier.testTag("stop"),
            ) {
                Icon(Icons.Filled.Stop, contentDescription = null)
                Text("  Stop")
            }
        }
        if (live.pausedBy != null && live.pausedBy != com.willschulz.agenda.meetings.PauseReason.USER) {
            Gap(10)
            Text("It goes on by itself when that’s over. The pause is marked in the meeting’s notes.",
                style = MaterialTheme.typography.bodySmall, color = p.muted)
        }
    }
}

/** The last few seconds of loudness as bars, newest on the right. */
@Composable
private fun LevelMeter(levels: List<Float>, color: Color, track: Color) {
    val bars = com.willschulz.agenda.meetings.LiveRecording.LEVELS
    val current = levels.lastOrNull() ?: 0f
    Canvas(
        Modifier.fillMaxWidth().height(44.dp).semantics { contentDescription = "Sound level ${(current * 100).toInt()} percent" }
            .testTag("level-meter"),
    ) {
        val gap = 3.dp.toPx()
        val w = (size.width - gap * (bars - 1)) / bars
        val padded = List(bars - levels.size.coerceAtMost(bars)) { 0f } + levels.takeLast(bars)
        padded.forEachIndexed { i, level ->
            val h = (size.height * (0.06f + 0.94f * level)).coerceAtMost(size.height)
            drawRoundRect(
                color = if (level <= 0.01f) track else color,
                topLeft = Offset(i * (w + gap), (size.height - h) / 2),
                size = Size(w, h),
                cornerRadius = CornerRadius(w / 2, w / 2),
            )
        }
    }
}

@Composable
private fun StatusCard(m: Meeting, live: Live?, mac: String, model: MeetingsModel) {
    val p = Agenda.palette
    val (fg, bg) = stageColor(m, p)
    Column(
        Modifier.fillMaxWidth().padding(top = 8.dp).clip12().background(bg).padding(14.dp).testTag("status-card"),
    ) {
        Text(stageLabel(m, live), color = fg, fontWeight = FontWeight.SemiBold, style = MaterialTheme.typography.titleSmall)
        Gap(4)
        val text = when (m.stage) {
            Stage.RECORDING -> "Recording."
            Stage.WAITING -> (m.lastError?.takeIf { it != "Waiting for your Mac" }?.let { "$it " } ?: "") +
                "It’s on this phone and goes to $mac by itself when $mac is awake and on Tailscale."
            Stage.UPLOADING -> "Sending to $mac. If the connection drops, it goes on from where it stopped."
            Stage.SENT -> "Filed on $mac" + (m.macFolder?.let { " in $it" } ?: "") +
                ". Agenda for Mac transcribes it next, a few minutes after it arrives while Agenda is open there."
            Stage.TRANSCRIBED -> "Transcribed on $mac and filed with its project." +
                if (m.audioDeleted) " The audio was removed from this phone." else " The audio is still on this phone."
            Stage.REMOVED -> "Deleted on $mac. The recording is still here: send it again, or delete it here too."
            Stage.EMPTY -> m.endNote ?: "Nothing was recorded."
        }
        Text(text, style = MaterialTheme.typography.bodyMedium, color = p.text, modifier = Modifier.testTag("status-text"))
        m.endNote?.takeIf { m.stage != Stage.EMPTY }?.let {
            Gap(4)
            Text(it, style = MaterialTheme.typography.bodySmall, color = p.muted)
        }
        when (m.stage) {
            Stage.WAITING -> TextButton(onClick = model::sendNow, contentPadding = PaddingValues(0.dp), modifier = Modifier.testTag("send-now")) {
                Text("Send now", color = p.accent)
            }
            Stage.REMOVED -> if (!m.audioDeleted) TextButton(onClick = { model.sendAgain(m.id) }, contentPadding = PaddingValues(0.dp)) {
                Text("Send again", color = p.accent)
            }
            else -> Unit
        }
    }
}

@Composable
private fun AboutRecording(m: Meeting) {
    val p = Agenda.palette
    SectionLabel("Recording")
    Gap(6)
    val lines = buildList {
        add("Started ${startedLabel(m.startedAtMillis)}")
        if (m.durationMillis > 0) add("Length ${clock(m.durationMillis)}")
        if (m.audioDeleted) add("Audio removed from this phone")
        else if (m.audioBytes > 0) add("Audio on this phone: " + sizeLabel(m.audioBytes))
        m.pauses.forEach { add("At ${clock(it.atMillis)}: ${it.reason.label.lowercase()}" + if (it.gapMillis >= 1000) " (${duration(it.gapMillis)})" else "") }
    }
    lines.forEach { Text(it, style = MaterialTheme.typography.bodySmall, color = p.muted) }
}

/** Title, project, who's there and Sensitive: the iPhone's meeting details. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun DetailsForm(details: MeetingDetails, vm: AgendaViewModel, model: MeetingsModel, onChange: (MeetingDetails) -> Unit) {
    val p = Agenda.palette
    val board by vm.board.collectAsStateOnMain()
    var pickingProject by remember { mutableStateOf(false) }
    var title by remember(details.title) { mutableStateOf(details.title) }
    var name by rememberSaveable { mutableStateOf("") }
    val latest = rememberUpdatedState(details)
    val scope = rememberCoroutineScope()

    // Typing changes the title after a short pause, so the Mac isn't sent every letter.
    LaunchedEffect(title) {
        if (title == latest.value.title) return@LaunchedEffect
        delay(700)
        onChange(latest.value.copy(title = title))
    }

    SectionLabel("Details")
    Gap(8)
    OutlinedTextField(
        value = title,
        onValueChange = { title = it },
        placeholder = { Text("Title (optional)") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth().testTag("meeting-title"),
        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences, imeAction = ImeAction.Done),
        keyboardActions = KeyboardActions(onDone = { scope.launch { onChange(latest.value.copy(title = title)) } }),
    )
    Gap(4)
    Row(
        Modifier.fillMaxWidth().clickable { pickingProject = true }.padding(vertical = 14.dp).testTag("meeting-project"),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text("Project", style = MaterialTheme.typography.bodyLarge, modifier = Modifier.weight(1f))
        Text(details.projectName ?: "None", color = p.muted, style = MaterialTheme.typography.bodyMedium)
        Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, contentDescription = null, tint = p.faint)
    }
    HorizontalDivider(color = p.softBorder)
    Gap(14)
    Text("Who’s there", style = MaterialTheme.typography.bodyLarge)
    Gap(8)
    // Large fonts: "One-on-one" and the check mark don't fit a third of a phone's width
    // (it showed as "One-on-o" at 1.5×). Drop the check mark there (the fill still marks
    // the choice) and the side padding, and let a label take a second line if it must.
    val roomy = LocalDensity.current.fontScale <= 1.15f
    SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().testTag("meeting-mode")) {
        MeetingMode.entries.forEachIndexed { index, mode ->
            val selected = details.mode == mode
            SegmentedButton(
                selected = selected,
                onClick = { onChange(details.copy(title = title).select(mode)) },
                shape = SegmentedButtonDefaults.itemShape(index, MeetingMode.entries.size),
                icon = { if (roomy) SegmentedButtonDefaults.Icon(selected) },
                contentPadding = if (roomy) SegmentedButtonDefaults.ContentPadding else PaddingValues(horizontal = 4.dp, vertical = 6.dp),
            ) { Text(mode.label, maxLines = 2, textAlign = TextAlign.Center) }
        }
    }
    if (details.mode != MeetingMode.JUST_ME) {
        Gap(10)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            details.attendees.forEach { person ->
                InputChip(
                    selected = false,
                    onClick = { onChange(details.copy(title = title).remove(person)) },
                    label = { Text(person) },
                    trailingIcon = { Icon(Icons.Outlined.Close, "Remove $person", Modifier.size(16.dp)) },
                )
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            OutlinedTextField(
                value = name,
                onValueChange = { name = it },
                placeholder = { Text("Add a person") },
                singleLine = true,
                modifier = Modifier.weight(1f).testTag("meeting-person"),
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Words, imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = {
                    if (name.isNotBlank()) { onChange(details.copy(title = title).add(name)); name = "" }
                }),
            )
            TextButton(
                onClick = { onChange(details.copy(title = title).add(name)); name = "" },
                enabled = name.isNotBlank(),
                modifier = Modifier.testTag("meeting-add-person"),
            ) { Text("Add", color = if (name.isNotBlank()) p.accent else p.faint) }
        }
        val recent = model.recentPeople(details.attendees)
        if (recent.isNotEmpty()) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                recent.forEach { person ->
                    AssistChip(onClick = { onChange(details.copy(title = title).add(person)) }, label = { Text("+ $person", color = p.muted) })
                }
            }
        }
    }
    Gap(14)
    HorizontalDivider(color = p.softBorder)
    Row(Modifier.fillMaxWidth().padding(vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text("Sensitive", style = MaterialTheme.typography.bodyLarge)
            Text(
                "Your Mac marks the meeting sensitive, so an agent reviewing it keeps the review on your own board.",
                style = MaterialTheme.typography.bodySmall,
                color = p.muted,
            )
        }
        Switch(
            checked = details.sensitive,
            onCheckedChange = { onChange(details.copy(title = title, sensitive = it)) },
            colors = SwitchDefaults.colors(checkedTrackColor = p.accent),
            modifier = Modifier.testTag("meeting-sensitive"),
        )
    }

    if (pickingProject) {
        val projects = board.content.projects.values.filter { !it.archived }.sortedBy { it.name.lowercase() }
        AlertDialog(
            onDismissRequest = { pickingProject = false },
            title = { Text("Project") },
            text = {
                LazyColumn(Modifier.heightIn(max = 420.dp).testTag("project-picker")) {
                    item {
                        ProjectChoice("None", details.projectId == null) {
                            onChange(details.copy(title = title, projectId = null, projectName = null)); pickingProject = false
                        }
                    }
                    items(projects, key = { it.id }) { project ->
                        ProjectChoice(project.name, details.projectId == project.id) {
                            onChange(details.copy(title = title, projectId = project.id, projectName = project.name)); pickingProject = false
                        }
                    }
                    if (projects.isEmpty()) {
                        item { Text("No projects yet: your board hasn’t arrived from your Mac.", color = p.muted) }
                    }
                }
            },
            confirmButton = { TextButton(onClick = { pickingProject = false }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun ProjectChoice(name: String, selected: Boolean, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().clickable(onClick = onClick).padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        RadioButton(selected = selected, onClick = onClick)
        Text(name, style = MaterialTheme.typography.bodyLarge)
    }
}

private fun Modifier.clip12() = this.then(Modifier.clip(RoundedCornerShape(12.dp)))

/** "48 KB", "0.6 MB", "21 MB": short and never "0.0 MB". */
internal fun sizeLabel(bytes: Long): String = when {
    bytes < 1_048_576 -> "${maxOf(1, (bytes + 1023) / 1024)} KB"
    bytes < 10 * 1_048_576 -> String.format(java.util.Locale.US, "%.1f MB", bytes / 1_048_576.0)
    else -> "${bytes / 1_048_576} MB"
}
