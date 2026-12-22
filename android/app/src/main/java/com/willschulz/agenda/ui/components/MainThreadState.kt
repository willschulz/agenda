package com.willschulz.agenda.ui.components

import androidx.compose.runtime.Composable
import androidx.compose.runtime.State
import androidx.compose.runtime.collectAsState
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.StateFlow

/**
 * [collectAsState] with the collector pinned to the main thread. Use it for
 * every flow the UI reads, instead of plain collectAsState().
 *
 * The repository, the meeting store and the uploaders set their flows from
 * background threads. In the app that's harmless: the composition's own
 * dispatcher is the main thread, so a plain collector hops there. Under a
 * Compose UI test, though, compositions run on an unconfined test dispatcher,
 * so a plain collector resumes on whichever thread set the flow and writes
 * Compose state there, and measure/layout can follow it onto that thread:
 * "Detected multithreaded access to SnapshotStateObserver" (seen in CI's
 * walkthrough after adding a todo). On the main thread already, as in the
 * app, Main.immediate costs nothing.
 */
@Composable
fun <T> StateFlow<T>.collectAsStateOnMain(): State<T> = collectAsState(Dispatchers.Main.immediate)
