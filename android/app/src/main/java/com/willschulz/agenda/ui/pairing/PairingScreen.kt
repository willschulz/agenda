package com.willschulz.agenda.ui.pairing

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.activity.compose.BackHandler
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ContentPaste
import androidx.compose.material.icons.outlined.QrCodeScanner
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import com.willschulz.agenda.ui.AgendaViewModel
import com.willschulz.agenda.ui.PairingState
import com.willschulz.agenda.ui.components.Gap
import com.willschulz.agenda.ui.components.collectAsStateOnMain
import com.willschulz.agenda.ui.theme.Agenda

private enum class Mode { CHOOSE, SCAN, PASTE }

/** First run: pair with the Mac by scanning its QR code or pasting its code. */
@Composable
fun PairingScreen(vm: AgendaViewModel) {
    val state by vm.pairingState.collectAsStateOnMain()
    val p = Agenda.palette
    val context = LocalContext.current
    val clipboard = LocalClipboardManager.current
    var mode by rememberSaveable { mutableStateOf(Mode.CHOOSE) }
    var code by rememberSaveable { mutableStateOf("") }
    var cameraDenied by rememberSaveable { mutableStateOf(false) }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) mode = Mode.SCAN else cameraDenied = true
    }

    BackHandler(enabled = mode != Mode.CHOOSE) { mode = Mode.CHOOSE }

    fun startScan() {
        vm.resetPairing()
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            mode = Mode.SCAN
        } else {
            permission.launch(Manifest.permission.CAMERA)
        }
    }

    Column(
        Modifier
            .fillMaxSize()
            .background(p.background)
            .safeDrawingPadding()
            .imePadding()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 24.dp, vertical = 16.dp),
    ) {
        Gap(24)
        Text("Agenda", style = MaterialTheme.typography.displaySmall, fontWeight = FontWeight.SemiBold)
        Text("for Android · early test version", style = MaterialTheme.typography.bodyMedium, color = p.muted)
        Gap(24)
        Text(
            "Your board stays on your Mac. This phone connects to it over Tailscale, your own private network, " +
                "to show the board and send it your changes.",
            style = MaterialTheme.typography.bodyLarge,
        )
        Gap(20)
        Step(1, "Install Tailscale on this phone and on your Mac, signed in to the same account.")
        Step(2, "On your Mac, open Agenda › Settings, find “Other devices” and click Set up…. Follow its steps, then add this phone.")
        Step(3, "Scan the QR code it shows, or copy its code and paste it here.")
        Gap(20)

        when (val s = state) {
            is PairingState.Connecting -> {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    CircularProgressIndicator(Modifier.size(24.dp))
                    Text("Connecting to ${s.mac}…")
                }
                return@Column
            }
            is PairingState.Failed -> {
                Text(
                    s.message,
                    color = p.blocker,
                    style = MaterialTheme.typography.bodyMedium,
                    modifier = Modifier.fillMaxWidth().border(1.dp, p.blocker.copy(alpha = 0.4f), RoundedCornerShape(10.dp))
                        .padding(12.dp).testTag("pairing-error"),
                )
                Gap(16)
            }
            PairingState.Idle -> Unit
        }

        when (mode) {
            Mode.SCAN -> {
                // Cancel above the preview, so it's on screen without scrolling.
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        "Point the camera at the QR code on your Mac.",
                        color = p.muted,
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.weight(1f),
                    )
                    TextButton(onClick = { mode = Mode.CHOOSE }) { Text("Cancel") }
                }
                Gap(8)
                Box(
                    Modifier.fillMaxWidth().aspectRatio(1f).clip(RoundedCornerShape(16.dp)).background(p.hover),
                ) {
                    QrScanner(onCode = { scanned ->
                        mode = Mode.CHOOSE
                        vm.pair(scanned)
                    }, modifier = Modifier.fillMaxSize())
                }
            }
            Mode.PASTE -> {
                OutlinedTextField(
                    value = code,
                    onValueChange = { code = it },
                    modifier = Modifier.fillMaxWidth().testTag("pairing-code"),
                    label = { Text("Pairing code") },
                    minLines = 3,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.None,
                        autoCorrectEnabled = false,
                        imeAction = ImeAction.Done,
                    ),
                )
                Gap(8)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(onClick = { vm.pair(code) }, enabled = code.isNotBlank(), modifier = Modifier.testTag("pairing-connect")) {
                        Text("Connect")
                    }
                    OutlinedButton(colors = ButtonDefaults.outlinedButtonColors(contentColor = Agenda.palette.accent), onClick = { clipboard.getText()?.text?.let { code = it } }) {
                        Icon(Icons.Outlined.ContentPaste, contentDescription = null, modifier = Modifier.size(18.dp))
                        Text("  Paste")
                    }
                    TextButton(onClick = { mode = Mode.CHOOSE }) { Text("Cancel") }
                }
            }
            Mode.CHOOSE -> {
                Button(onClick = ::startScan, modifier = Modifier.fillMaxWidth()) {
                    Icon(Icons.Outlined.QrCodeScanner, contentDescription = null, modifier = Modifier.size(20.dp))
                    Text("  Scan the QR code")
                }
                if (cameraDenied) {
                    Text(
                        "Agenda needs the camera only to read the code. You can paste the code instead.",
                        color = p.muted,
                        style = MaterialTheme.typography.bodySmall,
                        modifier = Modifier.padding(top = 6.dp),
                    )
                }
                Gap(8)
                OutlinedButton(
                    colors = ButtonDefaults.outlinedButtonColors(contentColor = Agenda.palette.accent),
                    onClick = { vm.resetPairing(); mode = Mode.PASTE },
                    modifier = Modifier.fillMaxWidth().testTag("pairing-paste"),
                ) {
                    Icon(Icons.Outlined.ContentPaste, contentDescription = null, modifier = Modifier.size(20.dp))
                    Text("  Paste a code")
                }
            }
        }
        Gap(24)
    }
}

@Composable
private fun Step(number: Int, text: String) {
    val p = Agenda.palette
    Row(Modifier.padding(vertical = 6.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Box(
            Modifier.size(26.dp).background(p.accentSoft, CircleShape),
            contentAlignment = Alignment.Center,
        ) { Text("$number", color = p.accent, style = MaterialTheme.typography.labelLarge) }
        Text(text, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f).padding(top = 3.dp))
    }
}
