package com.willschulz.agenda.feedback

import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import com.willschulz.agenda.BuildConfig
import com.willschulz.agenda.ui.components.Gap
import com.willschulz.agenda.ui.components.SectionLabel
import com.willschulz.agenda.ui.components.collectAsStateOnMain
import com.willschulz.agenda.ui.theme.Agenda

/** Writing feedback: a note, this screen's screenshot (optional), and what's sent with it. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun FeedbackScreen(draft: FeedbackDraft, mac: String, onCancel: () -> Unit, onSend: (note: String, includeScreenshot: Boolean) -> Unit) {
    val p = Agenda.palette
    var note by rememberSaveable { mutableStateOf("") }
    var include by rememberSaveable { mutableStateOf(draft.screenshot != null) }
    BackHandler(onBack = onCancel)

    Scaffold(
        containerColor = p.background,
        topBar = {
            TopAppBar(
                title = { Text("Send feedback") },
                navigationIcon = { IconButton(onClick = onCancel) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Cancel") } },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = p.background),
            )
        },
    ) { padding ->
        Column(
            Modifier.fillMaxSize().padding(padding).imePadding().verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp).testTag("feedback"),
        ) {
            Text(
                "What worked, what didn’t, what you expected. It goes to $mac and nowhere else; " +
                    "if your Mac can’t be reached, it waits on this phone.",
                style = MaterialTheme.typography.bodyMedium,
                color = p.muted,
            )
            Gap(12)
            OutlinedTextField(
                value = note,
                onValueChange = { note = it.take(FeedbackOutbox.MAX_NOTE) },
                modifier = Modifier.fillMaxWidth().testTag("feedback-note"),
                label = { Text("Your note") },
                minLines = 4,
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences),
            )
            Gap(16)
            val shot = draft.screenshot
            if (shot != null) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text("Include a screenshot", style = MaterialTheme.typography.bodyLarge)
                        Text("Of the screen below, as it was", style = MaterialTheme.typography.bodySmall, color = p.muted)
                    }
                    Switch(checked = include, onCheckedChange = { include = it }, modifier = Modifier.testTag("feedback-include"))
                }
                if (include) {
                    Gap(8)
                    val image = remember(shot) { shot.asImageBitmap() }
                    Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                        Image(
                            image,
                            contentDescription = "Screenshot of ${draft.screen}",
                            contentScale = ContentScale.Fit,
                            modifier = Modifier.heightIn(max = 320.dp)
                                .border(1.dp, p.border, RoundedCornerShape(8.dp))
                                .padding(2.dp),
                        )
                    }
                }
                Gap(16)
            }
            SectionLabel("Sent with it")
            Gap(4)
            Text(
                "Agenda ${BuildConfig.VERSION_NAME} · ${draft.screen} · ${Build.MODEL}, Android ${Build.VERSION.RELEASE}",
                style = MaterialTheme.typography.bodySmall,
                color = p.muted,
            )
            Gap(20)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                Row(Modifier.weight(1f)) {}
                TextButton(onClick = onCancel) { Text("Cancel") }
                Button(
                    onClick = { onSend(note, include && shot != null) },
                    enabled = note.isNotBlank() || (include && shot != null),
                    modifier = Modifier.testTag("feedback-send"),
                ) { Text("Send") }
            }
            Gap(24)
        }
    }
}

/**
 * "Send this screen to your Mac as feedback?", for a few seconds after a
 * screenshot. At the top: the system's own screenshot preview takes the bottom.
 */
@Composable
fun FeedbackOfferBar(mac: String, onSend: () -> Unit, onDismiss: () -> Unit, modifier: Modifier = Modifier) {
    val p = Agenda.palette
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = p.elevated,
        shadowElevation = 6.dp,
        modifier = modifier.fillMaxWidth().statusBarsPadding().padding(16.dp)
            .border(1.dp, p.border, RoundedCornerShape(12.dp)).testTag("feedback-offer"),
    ) {
        Row(
            Modifier.background(p.elevated).padding(start = 16.dp, end = 8.dp, top = 6.dp, bottom = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text("Send this screen to $mac as feedback?", style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
            TextButton(onClick = onDismiss) { Text("Not now") }
            TextButton(onClick = onSend, modifier = Modifier.testTag("feedback-offer-send")) { Text("Send…") }
        }
    }
}

/** Settings › Feedback: send some, and whether to offer it after a screenshot. */
@Composable
fun FeedbackSettingsSection(feedback: FeedbackViewModel, mac: String) {
    val p = Agenda.palette
    val pending by feedback.pending.collectAsStateOnMain()
    val offer by feedback.offerAfterScreenshot.collectAsStateOnMain()
    val last by feedback.lastResult.collectAsStateOnMain()
    SectionLabel("Feedback")
    Gap(4)
    Row(
        Modifier.fillMaxWidth().clickable(onClickLabel = "Send feedback") { feedback.startFromSettings() }
            .padding(vertical = 12.dp).testTag("send-feedback"),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text("Send feedback", style = MaterialTheme.typography.bodyLarge)
            Text(
                when (pending) {
                    0 -> if (last == "sent") "Sent to $mac. Thank you!" else "A note and a screenshot of the screen you came from, to $mac only"
                    1 -> "1 waiting to reach $mac"
                    else -> "$pending waiting to reach $mac"
                },
                style = MaterialTheme.typography.bodySmall,
                color = p.muted,
            )
        }
        Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, contentDescription = null, tint = p.faint)
    }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        Row(Modifier.fillMaxWidth().padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("Offer it after a screenshot", style = MaterialTheme.typography.bodyLarge)
                Text(
                    "Take a screenshot as usual (power and volume down) and Agenda offers to send that screen.",
                    style = MaterialTheme.typography.bodySmall,
                    color = p.muted,
                )
            }
            Switch(checked = offer, onCheckedChange = feedback::setOfferAfterScreenshot, modifier = Modifier.testTag("feedback-offer-switch"))
        }
    }
}
