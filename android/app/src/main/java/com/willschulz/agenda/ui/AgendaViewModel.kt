package com.willschulz.agenda.ui

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.willschulz.agenda.Appearance
import com.willschulz.agenda.BuildConfig
import com.willschulz.agenda.container
import com.willschulz.agenda.data.BoardData
import com.willschulz.agenda.data.SyncStatus
import com.willschulz.agenda.model.DropIntent
import com.willschulz.agenda.pairing.Pairing
import com.willschulz.agenda.pairing.PairingCode
import com.willschulz.agenda.remote.MacException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive

/** Where the person is in the app. A small back stack, kept across rotations by the ViewModel. */
sealed class Screen {
    object Board : Screen()
    data class Project(val projectId: String) : Screen()
    object Search : Screen()
    object Settings : Screen()
    object Issues : Screen()
    /** Recordings on this phone, and Record. */
    object Meetings : Screen()
    /** One meeting: details, recorder while recording, where it is on the way to the Mac. null: a new one. */
    data class Meeting(val meetingId: String?) : Screen()
}

sealed class PairingState {
    object Idle : PairingState()
    data class Connecting(val mac: String) : PairingState()
    data class Failed(val message: String) : PairingState()
}

class AgendaViewModel(application: Application) : AndroidViewModel(application) {
    private val app = application.container
    private val repo = app.repository

    val board: StateFlow<BoardData> = repo.board
    val status: StateFlow<SyncStatus> = repo.status
    val pairing: StateFlow<Pairing?> = app.pairing
    val appearance: StateFlow<Appearance> = app.appearance

    private val _stack = MutableStateFlow<List<Screen>>(listOf(Screen.Board))
    val stack: StateFlow<List<Screen>> = _stack.asStateFlow()

    private val _pairingState = MutableStateFlow<PairingState>(PairingState.Idle)
    val pairingState: StateFlow<PairingState> = _pairingState.asStateFlow()

    private val _refreshing = MutableStateFlow(false)
    val refreshing: StateFlow<Boolean> = _refreshing.asStateFlow()

    /** Short messages for a snackbar. */
    private val _notices = Channel<String>(Channel.BUFFERED)
    val notices = _notices.receiveAsFlow()

    /** Called just before a screen opens (feedback captures the screen Settings is opened from). */
    var onOpen: ((Screen) -> Unit)? = null

    fun open(screen: Screen) {
        onOpen?.invoke(screen)
        _stack.value = _stack.value + screen
    }
    fun back(): Boolean {
        if (_stack.value.size <= 1) return false
        _stack.value = _stack.value.dropLast(1)
        return true
    }
    fun home() { _stack.value = listOf(Screen.Board) }

    fun notice(message: String) { _notices.trySend(message) }

    // ---- Pairing -------------------------------------------------------------------------

    fun pair(raw: String) {
        val code = try {
            PairingCode.parse(raw, allowLocalHttp = BuildConfig.ALLOW_LOCAL_HTTP)
        } catch (error: PairingCode.Invalid) {
            _pairingState.value = PairingState.Failed(error.problem.message)
            return
        }
        _pairingState.value = PairingState.Connecting(code.mac)
        viewModelScope.launch {
            _pairingState.value = try {
                app.pair(code)
                home()
                PairingState.Idle
            } catch (error: MacException.Refused) {
                PairingState.Failed(
                    "${code.mac} didn’t accept this code. It may have been used or revoked: " +
                        "make a new one in Agenda’s Settings on your Mac.",
                )
            } catch (error: MacException.Unreachable) {
                PairingState.Failed(
                    "Couldn’t reach ${code.mac}. Check that Tailscale is on, on this phone and on your Mac, " +
                        "and that Agenda is open there.",
                )
            } catch (error: MacException) {
                PairingState.Failed("${code.mac} answered, but not as expected (${error.message}). Is Agenda up to date there?")
            } catch (error: Exception) {
                PairingState.Failed("That didn’t work: ${error.message}")
            }
        }
    }

    fun resetPairing() { _pairingState.value = PairingState.Idle }

    fun unpair() {
        viewModelScope.launch {
            app.unpair()
            home()
        }
    }

    fun setAppearance(value: Appearance) = app.setAppearance(value)

    // ---- Board ---------------------------------------------------------------------------

    fun refresh() {
        viewModelScope.launch {
            _refreshing.value = true
            try { repo.sync() } finally { _refreshing.value = false }
        }
    }

    fun syncQuietly() = repo.requestSync()

    fun createTodo(projectId: String, text: String) = act { repo.createTodo(projectId, text); null }

    fun update(todoId: String, fields: Map<String, JsonElement>) = act { repo.updateTodo(todoId, fields) }

    fun set(todoId: String, vararg fields: Pair<String, Any?>) = update(todoId, fields.associate { (k, v) -> k to json(v) })

    fun move(projectId: String, todoId: String, intent: DropIntent) = act { repo.moveTodo(projectId, todoId, intent) }

    fun delete(todoId: String) = act { repo.deleteTodo(todoId) }

    fun keepMac(issueId: String) = act { repo.keepMac(issueId); null }

    fun retryMine(issueId: String) = act { repo.retryMine(issueId) }

    private fun act(block: suspend () -> String?) {
        viewModelScope.launch { block()?.let(::notice) }
    }

    companion object {
        fun json(value: Any?): JsonElement = when (value) {
            null -> kotlinx.serialization.json.JsonNull
            is Boolean -> JsonPrimitive(value)
            is Number -> JsonPrimitive(value)
            is String -> JsonPrimitive(value)
            is JsonElement -> value
            else -> JsonPrimitive(value.toString())
        }
    }
}
