package com.willschulz.agenda.meetings

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** The recording running now in this process (null when none), for the screens and the notification. */
data class Live(
    val meetingId: String,
    val elapsedMillis: Long = 0,
    val level: Float = 0f,
    /** Recent levels, oldest first, for the moving meter. */
    val levels: List<Float> = emptyList(),
    val pausedBy: PauseReason? = null,
    val stopping: Boolean = false,
)

object LiveRecording {
    private val _state = MutableStateFlow<Live?>(null)
    val state: StateFlow<Live?> = _state.asStateFlow()
    const val LEVELS = 48

    fun begin(id: String) { _state.value = Live(id) }
    fun end() { _state.value = null }
    fun update(change: (Live) -> Live) {
        _state.value?.let { _state.value = change(it) }
    }
}

object MeetingRecovery {
    /**
     * Recordings that were still "recording" when the app's process ended
     * (a crash, the system killing it, the phone switching off): keeps every
     * whole frame on disk, cuts a half-written last one, and makes it ready
     * to send, with a note saying it stopped unexpectedly. Run at app start,
     * when no recording can be running.
     */
    fun recover(store: MeetingStore, now: Long = System.currentTimeMillis()): List<String> {
        val recovered = mutableListOf<String>()
        for (m in store.meetings.value.filter { it.stage == Stage.RECORDING }) {
            val audio = store.audioFile(m.id)
            val scan = Adts.repair(audio)
            val ended = if (audio.exists()) audio.lastModified() else now
            store.update(m.id) {
                if (scan.frames == 0L) {
                    it.copy(stage = Stage.EMPTY, endedAtMillis = ended, durationMillis = 0,
                        endNote = "Nothing was recorded before the app stopped.")
                } else {
                    it.copy(
                        stage = Stage.WAITING,
                        endedAtMillis = ended,
                        durationMillis = scan.durationMillis,
                        audioBytes = 0,
                        audioSha256 = null,
                        pauses = it.pauses + Pause(scan.durationMillis, 0, PauseReason.INTERRUPTED),
                        endNote = "The recording stopped unexpectedly. Everything up to then is kept.",
                    )
                }
            }
            recovered += m.id
        }
        return recovered
    }
}
