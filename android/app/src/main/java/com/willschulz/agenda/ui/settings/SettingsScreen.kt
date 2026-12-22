package com.willschulz.agenda.ui.settings

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.willschulz.agenda.Appearance
import com.willschulz.agenda.BuildConfig
import com.willschulz.agenda.container
import com.willschulz.agenda.data.Connection
import com.willschulz.agenda.ui.AgendaViewModel
import com.willschulz.agenda.ui.Screen
import com.willschulz.agenda.ui.components.Gap
import com.willschulz.agenda.ui.components.SectionLabel
import com.willschulz.agenda.ui.components.checkedTime
import com.willschulz.agenda.ui.components.collectAsStateOnMain
import com.willschulz.agenda.ui.theme.Agenda

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(vm: AgendaViewModel, feedback: com.willschulz.agenda.feedback.FeedbackViewModel? = null) {
    val pairing by vm.pairing.collectAsStateOnMain()
    val status by vm.status.collectAsStateOnMain()
    val board by vm.board.collectAsStateOnMain()
    val appearance by vm.appearance.collectAsStateOnMain()
    val refreshing by vm.refreshing.collectAsStateOnMain()
    val p = Agenda.palette
    var confirmUnpair by remember { mutableStateOf(false) }
    val mac = pairing?.mac ?: "your Mac"

    Scaffold(
        containerColor = p.background,
        topBar = {
            TopAppBar(
                title = { Text("Settings") },
                navigationIcon = { IconButton(onClick = { vm.back() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") } },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = p.background),
            )
        },
    ) { padding ->
        Column(
            Modifier.fillMaxSize().padding(padding).verticalScroll(rememberScrollState()).padding(horizontal = 20.dp),
        ) {
            SectionLabel("Your Mac")
            Gap(8)
            Text(mac, style = MaterialTheme.typography.titleMedium)
            pairing?.url?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = p.muted) }
            Gap(4)
            Text(
                when {
                    status.syncing || refreshing -> "Checking…"
                    status.connection == Connection.REFUSED -> "Didn’t accept this phone. Pair again below."
                    status.connection == Connection.UNREACHABLE -> "Can’t reach it right now" +
                        if (status.lastFetchMillis > 0) " · last checked ${checkedTime(status.lastFetchMillis)}" else ""
                    status.lastFetchMillis > 0 -> "Checked ${checkedTime(status.lastFetchMillis)}"
                    else -> "Not checked yet"
                } + when (status.pendingCount) {
                    0 -> ""
                    1 -> " · 1 change waiting"
                    else -> " · ${status.pendingCount} changes waiting"
                },
                style = MaterialTheme.typography.bodyMedium,
                color = p.muted,
            )
            Gap(10)
            OutlinedButton(colors = ButtonDefaults.outlinedButtonColors(contentColor = Agenda.palette.accent), onClick = vm::refresh, enabled = !refreshing) { Text("Check now") }
            Gap(12)
            Row(
                Modifier.fillMaxWidth().clickable { vm.open(Screen.Issues) }.padding(vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f)) {
                    Text("Needs a decision", style = MaterialTheme.typography.bodyLarge)
                    Text(
                        if (board.issues.isEmpty()) "Nothing" else "${board.issues.size} change(s) your Mac didn’t take",
                        style = MaterialTheme.typography.bodySmall,
                        color = p.muted,
                    )
                }
                Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, contentDescription = null, tint = p.faint)
            }
            HorizontalDivider(color = p.softBorder)
            Gap(16)
            SectionLabel("Appearance")
            Gap(8)
            SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                val options = listOf(Appearance.AUTO to "Auto", Appearance.LIGHT to "Light", Appearance.DARK to "Dark")
                options.forEachIndexed { index, (value, label) ->
                    SegmentedButton(
                        selected = appearance == value,
                        onClick = { vm.setAppearance(value) },
                        shape = SegmentedButtonDefaults.itemShape(index, options.size),
                    ) { Text(label) }
                }
            }
            Text(
                "Auto follows the phone’s light or dark setting.",
                style = MaterialTheme.typography.bodySmall,
                color = p.muted,
                modifier = Modifier.padding(top = 6.dp),
            )
            if (feedback != null) {
                Gap(24)
                com.willschulz.agenda.feedback.FeedbackSettingsSection(feedback, mac)
            }
            Gap(24)
            MeetingSettings()
            Gap(24)
            SectionLabel("About")
            Gap(8)
            Text("Agenda for Android ${BuildConfig.VERSION_NAME}, an early test version.", style = MaterialTheme.typography.bodyMedium)
            Gap(4)
            Text(
                "Your board lives on your Mac. This phone keeps a copy to show it, and sends your changes to your Mac " +
                    "over your own Tailscale network, nowhere else. Changes made while your Mac is asleep wait here " +
                    "and go when it’s back.",
                style = MaterialTheme.typography.bodySmall,
                color = p.muted,
            )
            Gap(24)
            TextButton(onClick = { confirmUnpair = true }, modifier = Modifier.testTag("unpair")) {
                Text("Unpair this phone", color = p.blocker)
            }
            Text(
                "To stop this phone reaching your Mac completely, also remove it in Agenda’s Settings on your Mac.",
                style = MaterialTheme.typography.bodySmall,
                color = p.muted,
            )
            Gap(32)
        }
    }

    if (confirmUnpair) {
        AlertDialog(
            onDismissRequest = { confirmUnpair = false },
            title = { Text("Unpair this phone?") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("This phone forgets $mac and its copy of the board. Your board on the Mac isn’t touched.")
                    if (status.pendingCount > 0) {
                        Text(
                            "${status.pendingCount} change(s) haven’t reached your Mac yet and will be lost.",
                            color = p.blocker,
                        )
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { confirmUnpair = false; vm.unpair() }) { Text("Unpair", color = p.blocker) }
            },
            dismissButton = { TextButton(onClick = { confirmUnpair = false }) { Text("Cancel") } },
        )
    }
}

/** Meetings: what happens to a recording's audio, and the screen while recording. */
@Composable
private fun MeetingSettings() {
    val app = androidx.compose.ui.platform.LocalContext.current.container
    val keepAudio by app.keepMeetingAudio.collectAsStateOnMain()
    val keepScreenOn by app.keepScreenOn.collectAsStateOnMain()
    val p = Agenda.palette
    SectionLabel("Meetings")
    Gap(4)
    SettingSwitch(
        "Keep audio after it’s transcribed",
        if (keepAudio) "Recordings stay on this phone until you delete them."
        else "A recording stays on this phone until your Mac has transcribed it, then its audio is deleted here. Your Mac keeps its copy.",
        keepAudio,
        "keep-meeting-audio",
        app::setKeepMeetingAudio,
    )
    SettingSwitch(
        "Keep the screen on while recording",
        "Only while the recorder is on screen. Recording carries on with the screen off either way.",
        keepScreenOn,
        "keep-screen-on",
        app::setKeepScreenOn,
    )
}

@Composable
private fun SettingSwitch(title: String, detail: String, checked: Boolean, tag: String, onChange: (Boolean) -> Unit) {
    val p = Agenda.palette
    Row(Modifier.fillMaxWidth().padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(end = 12.dp)) {
            Text(title, style = MaterialTheme.typography.bodyLarge)
            Text(detail, style = MaterialTheme.typography.bodySmall, color = p.muted)
        }
        androidx.compose.material3.Switch(
            checked = checked,
            onCheckedChange = onChange,
            colors = androidx.compose.material3.SwitchDefaults.colors(checkedTrackColor = p.accent),
            modifier = Modifier.testTag(tag),
        )
    }
}
