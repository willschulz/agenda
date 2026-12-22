package com.willschulz.agenda.ui

import android.net.ConnectivityManager
import android.net.Network
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.SnackbarHostState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.willschulz.agenda.Appearance
import com.willschulz.agenda.container
import com.willschulz.agenda.ui.board.BoardScreen
import com.willschulz.agenda.ui.issues.IssuesScreen
import com.willschulz.agenda.ui.meetings.MeetingScreen
import com.willschulz.agenda.ui.meetings.MeetingsScreen
import com.willschulz.agenda.ui.pairing.PairingScreen
import com.willschulz.agenda.ui.project.ProjectScreen
import com.willschulz.agenda.ui.search.SearchScreen
import com.willschulz.agenda.ui.settings.SettingsScreen
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import com.willschulz.agenda.ui.theme.AgendaTheme
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** How often the board is fetched while the app is on screen. */
private const val FOREGROUND_REFRESH_MILLIS = 30_000L

class MainActivity : ComponentActivity() {
    companion object {
        const val EXTRA_OPEN_MEETING = "open_meeting"
    }

    private val vm: AgendaViewModel by viewModels()

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            vm.syncQuietly()
            container.meetingUploads.kick()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) openMeetingFrom(intent)
        setContent {
            val appearance by vm.appearance.collectAsState()
            val dark = when (appearance) {
                Appearance.AUTO -> isSystemInDarkTheme()
                Appearance.LIGHT -> false
                Appearance.DARK -> true
            }
            LaunchedEffect(dark) {
                val style = if (dark) SystemBarStyle.dark(android.graphics.Color.TRANSPARENT)
                else SystemBarStyle.light(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT)
                enableEdgeToEdge(statusBarStyle = style, navigationBarStyle = style)
            }
            AgendaTheme(dark = dark) {
                // A Surface gives every screen the theme's text colour (the
                // pairing screen has no Scaffold of its own).
                Surface(color = MaterialTheme.colorScheme.background) { AgendaRoot(vm) }
            }
        }
        // Fresh on open, and every so often while on screen (Agenda never syncs in the background).
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                while (true) {
                    if (vm.pairing.value != null) vm.syncQuietly()
                    delay(FOREGROUND_REFRESH_MILLIS)
                }
            }
        }
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        openMeetingFrom(intent)
    }

    /** The recording notification opens its meeting. */
    private fun openMeetingFrom(intent: android.content.Intent?) {
        val id = intent?.getStringExtra(EXTRA_OPEN_MEETING) ?: return
        intent.removeExtra(EXTRA_OPEN_MEETING)
        vm.home()
        vm.open(Screen.Meetings)
        vm.open(Screen.Meeting(id))
    }

    override fun onStart() {
        super.onStart()
        container.meetingUploads.kick()
        getSystemService(ConnectivityManager::class.java)?.registerDefaultNetworkCallback(networkCallback)
    }

    override fun onStop() {
        runCatching { getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(networkCallback) }
        super.onStop()
    }
}

@Composable
fun AgendaRoot(vm: AgendaViewModel) {
    val pairing by vm.pairing.collectAsState()
    val stack by vm.stack.collectAsState()
    val snackbar = remember { SnackbarHostState() }
    LaunchedEffect(vm) { vm.notices.collect { snackbar.showSnackbar(it) } }

    if (pairing == null) {
        PairingScreen(vm)
        return
    }
    BackHandler(enabled = stack.size > 1) { vm.back() }
    when (val screen = stack.last()) {
        Screen.Board -> BoardScreen(vm, snackbar)
        is Screen.Project -> ProjectScreen(vm, screen.projectId, snackbar)
        Screen.Search -> SearchScreen(vm)
        Screen.Settings -> SettingsScreen(vm)
        Screen.Issues -> IssuesScreen(vm)
        Screen.Meetings -> MeetingsScreen(vm)
        is Screen.Meeting -> MeetingScreen(vm, screen.meetingId)
    }
}
