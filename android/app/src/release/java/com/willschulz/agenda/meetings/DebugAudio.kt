package com.willschulz.agenda.meetings

import android.content.Context

/** Release builds always record from the microphone (see the debug build's DebugAudio). */
object DebugAudio {
    @Suppress("UNUSED_PARAMETER")
    fun source(context: Context): PcmSource? = null
}
