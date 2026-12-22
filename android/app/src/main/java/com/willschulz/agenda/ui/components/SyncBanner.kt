package com.willschulz.agenda.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.CloudOff
import androidx.compose.material.icons.outlined.CloudUpload
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.willschulz.agenda.data.Connection
import com.willschulz.agenda.data.SyncStatus
import com.willschulz.agenda.ui.theme.Agenda
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/** "3:41 PM", or "Dec 20, 3:41 PM" on another day. */
fun checkedTime(millis: Long): String {
    val at = Instant.ofEpochMilli(millis).atZone(ZoneId.systemDefault())
    val time = at.format(DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withLocale(Locale.getDefault()))
    return if (at.toLocalDate() == LocalDate.now()) time
    else at.format(DateTimeFormatter.ofPattern("MMM d", Locale.getDefault())) + ", " + time
}

/** What the phone has to say about the Mac, or null when all is well (status only when it matters). */
fun bannerText(status: SyncStatus, mac: String): Triple<ImageVector, String, String?>? {
    val pending = status.pendingCount
    val waiting = when (pending) {
        0 -> null
        1 -> "1 change waiting for your Mac"
        else -> "$pending changes waiting for your Mac"
    }
    val seen = if (status.lastFetchMillis > 0) "Showing what $mac had at ${checkedTime(status.lastFetchMillis)}." else null
    return when {
        status.connection == Connection.REFUSED -> Triple(
            Icons.Outlined.Lock,
            "$mac didn’t accept this phone",
            "It may have been removed in Agenda’s Settings on your Mac, or “Use Agenda on your other devices” is off. " +
                "Pair again from Settings here.",
        )
        status.newerMac -> Triple(
            Icons.Outlined.ErrorOutline,
            "Your Mac runs a newer Agenda",
            "Some of its board can’t be shown until this app is updated.",
        )
        status.connection == Connection.UNREACHABLE -> Triple(
            Icons.Outlined.CloudOff,
            waiting ?: "Can’t reach $mac",
            listOfNotNull(
                if (waiting != null) "Can’t reach $mac right now; your changes are saved on this phone." else null,
                seen,
                "Check that Tailscale is on and your Mac is awake.",
            ).joinToString(" "),
        )
        waiting != null -> Triple(Icons.Outlined.CloudUpload, waiting, null)
        else -> null
    }
}

@Composable
fun SyncBanner(status: SyncStatus, mac: String, modifier: Modifier = Modifier, onClick: (() -> Unit)? = null) {
    val (icon, title, detail) = bannerText(status, mac) ?: return
    val p = Agenda.palette
    Row(
        modifier = modifier
            .fillMaxWidth()
            .background(p.hover, RoundedCornerShape(10.dp))
            .then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier)
            .padding(horizontal = 14.dp, vertical = 10.dp)
            .testTag("sync-banner"),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Icon(icon, contentDescription = null, tint = p.muted, modifier = Modifier.size(20.dp).padding(top = 1.dp))
        Column {
            Text(title, style = MaterialTheme.typography.bodyMedium, color = p.text)
            detail?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = p.muted) }
        }
    }
}
