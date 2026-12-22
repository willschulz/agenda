package com.willschulz.agenda.meetings

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.AudioRecordingConfiguration
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import com.willschulz.agenda.R
import com.willschulz.agenda.container
import com.willschulz.agenda.ui.MainActivity

/**
 * Records a meeting in the foreground, with a microphone-type notification,
 * so it carries on with the screen off or another app open.
 *
 * Phone calls, another app taking the microphone, and a passing loss of audio
 * focus pause the recording and mark the pause (the Mac writes it into the
 * meeting's notes); it resumes by itself when they end. The audio is flushed
 * to disk every two seconds, so a crash keeps what was recorded
 * (MeetingRecovery picks it up on the next start).
 */
class RecorderService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private var engine: RecordingEngine? = null
    private var meetingId: String? = null
    private var source: PcmSource? = null
    private var userPaused = false
    private val autoReasons = linkedSetOf<PauseReason>()
    private var pauseStartedAt: Long? = null
    private var pauseAtMillis = 0L
    private var pauseReason = PauseReason.USER
    private var lastCheckpoint = 0L
    private var focus: AudioFocusRequest? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private val audio by lazy { getSystemService(AudioManager::class.java) }
    private val store get() = container.meetingStore

    private val modeListener = AudioManager.OnModeChangedListener { mode -> main.post { onMode(mode) } }

    private val recordingCallback = object : AudioManager.AudioRecordingCallback() {
        override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) {
            val session = source?.sessionId ?: return
            val mine = configs.firstOrNull { it.clientAudioSessionId == session } ?: return
            setAuto(PauseReason.SILENCED, mine.isClientSilenced)
        }
    }

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        main.post {
            when (change) {
                AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> setAuto(PauseReason.FOCUS, true)
                AudioManager.AUDIOFOCUS_GAIN -> setAuto(PauseReason.FOCUS, false)
                // Lost for good (music started in another app): nothing gives it
                // back, and the microphone still works, so keep recording.
                AudioManager.AUDIOFOCUS_LOSS -> setAuto(PauseReason.FOCUS, false)
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> intent.getStringExtra(EXTRA_ID)?.let(::begin)
            ACTION_PAUSE -> { userPaused = true; applyPause() }
            ACTION_RESUME -> { userPaused = false; applyPause() }
            ACTION_STOP -> finish(null)
        }
        if (engine == null && intent?.action != ACTION_START) stopSelf()
        // Not restarted by the system: a recording that was cut off is recovered from disk instead.
        return START_NOT_STICKY
    }

    private fun begin(id: String) {
        if (engine != null) return
        val meeting = store.get(id) ?: return stopSelf()
        meetingId = id
        LiveRecording.begin(id)
        ensureChannel(this)
        startForeground(NOTIFICATION_ID, notification(meeting), ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
        val src = try {
            DebugAudio.source(this) ?: MicSource()
        } catch (error: Exception) {
            return fail(error.message ?: "The microphone isn’t available.")
        }
        source = src
        val e = RecordingEngine(
            audio = store.audioFile(id),
            source = src,
            onProgress = { elapsed, level -> onProgress(elapsed, level) },
            onSync = { elapsed -> main.post { checkpoint(elapsed) } },
            onError = { message -> main.post { finish(null, note = message) } },
        )
        try {
            e.start()
        } catch (error: Exception) {
            runCatching { src.release() }
            return fail(error.message ?: "Couldn’t start recording.")
        }
        engine = e
        wakeLock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Agenda:meeting").apply { acquire(12 * 3600_000L) }
        audio.addOnModeChangedListener(mainExecutor, modeListener)
        audio.registerAudioRecordingCallback(recordingCallback, main)
        focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(
                AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build(),
            )
            .setOnAudioFocusChangeListener(focusListener, main)
            .build()
            .also { audio.requestAudioFocus(it) }
        onMode(audio.mode)
    }

    private fun fail(message: String) {
        meetingId?.let { id ->
            store.update(id) { it.copy(stage = Stage.EMPTY, endedAtMillis = System.currentTimeMillis(), endNote = message) }
        }
        LiveRecording.end()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun onMode(mode: Int) {
        val inCall = mode == AudioManager.MODE_IN_CALL || mode == AudioManager.MODE_IN_COMMUNICATION ||
            mode == AudioManager.MODE_RINGTONE || mode == AudioManager.MODE_CALL_SCREENING
        setAuto(PauseReason.CALL, inCall)
    }

    private fun setAuto(reason: PauseReason, on: Boolean) {
        val changed = if (on) autoReasons.add(reason) else autoReasons.remove(reason)
        if (changed) applyPause()
    }

    private fun applyPause() {
        val e = engine ?: return
        val id = meetingId ?: return
        val shouldPause = userPaused || autoReasons.isNotEmpty()
        val now = System.currentTimeMillis()
        val reason = when {
            PauseReason.CALL in autoReasons -> PauseReason.CALL
            PauseReason.SILENCED in autoReasons -> PauseReason.SILENCED
            PauseReason.FOCUS in autoReasons -> PauseReason.FOCUS
            else -> PauseReason.USER
        }
        if (shouldPause && pauseStartedAt == null) {
            e.paused = true
            pauseStartedAt = now
            pauseAtMillis = e.elapsedMillis
            pauseReason = reason
        } else if (!shouldPause && pauseStartedAt != null) {
            val started = pauseStartedAt!!
            store.update(id) { it.copy(pauses = it.pauses + Pause(pauseAtMillis, now - started, pauseReason)) }
            pauseStartedAt = null
            e.paused = false
        } else if (shouldPause && rank(reason) > rank(pauseReason)) {
            // A pause keeps the weightiest reason it had: a call that ends
            // before audio focus comes back is still noted as a call.
            pauseReason = reason
        }
        LiveRecording.update { it.copy(pausedBy = if (shouldPause) pauseReason else null) }
        store.get(id)?.let { notify(it) }
    }

    private fun rank(r: PauseReason) = when (r) {
        PauseReason.CALL -> 3
        PauseReason.SILENCED -> 2
        PauseReason.FOCUS -> 1
        else -> 0
    }

    private fun onProgress(elapsed: Long, level: Float) {
        LiveRecording.update {
            it.copy(elapsedMillis = elapsed, level = level, levels = (it.levels + level).takeLast(LiveRecording.LEVELS))
        }
    }

    private fun checkpoint(elapsed: Long) {
        val id = meetingId ?: return
        val now = System.currentTimeMillis()
        if (now - lastCheckpoint >= CHECKPOINT_MILLIS) {
            lastCheckpoint = now
            store.update(id) { it.copy(durationMillis = elapsed) }
        }
        if (store.usableSpace() < STOP_BELOW_BYTES) {
            finish(PauseReason.STORAGE, note = "Stopped because the phone is almost out of storage. Everything up to then is kept.")
        }
    }

    /** Stops and keeps everything; [reason] marks why when it wasn't the Stop button. */
    private fun finish(reason: PauseReason?, note: String? = null) {
        val e = engine ?: return stopSelf()
        val id = meetingId ?: return stopSelf()
        engine = null
        LiveRecording.update { it.copy(stopping = true) }
        e.stop()
        val now = System.currentTimeMillis()
        val elapsed = e.elapsedMillis
        store.update(id) { m ->
            var pauses = m.pauses
            pauseStartedAt?.let { pauses = pauses + Pause(pauseAtMillis, now - it, pauseReason) }
            if (reason != null) pauses = pauses + Pause(elapsed, 0, reason)
            m.copy(
                stage = if (elapsed > 0) Stage.WAITING else Stage.EMPTY,
                durationMillis = elapsed,
                endedAtMillis = now,
                pauses = pauses,
                endNote = note ?: if (elapsed > 0) m.endNote else "Nothing was recorded.",
                nextAttemptAtMillis = 0,
            )
        }
        runCatching { audio.removeOnModeChangedListener(modeListener) }
        runCatching { audio.unregisterAudioRecordingCallback(recordingCallback) }
        focus?.let { runCatching { audio.abandonAudioFocusRequest(it) } }
        runCatching { wakeLock?.takeIf { it.isHeld }?.release() }
        LiveRecording.end()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
        container.meetingUploads.kick()
    }

    override fun onDestroy() {
        // The system or the person ended the service while recording: keep what's there.
        if (engine != null) finish(PauseReason.INTERRUPTED, note = "Recording was stopped by the system. Everything up to then is kept.")
        super.onDestroy()
    }

    private fun notification(m: Meeting): Notification {
        val live = LiveRecording.state.value
        val paused = live?.pausedBy
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).putExtra(MainActivity.EXTRA_OPEN_MEETING, m.id)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val toggle = if (paused != null) action(ACTION_RESUME, "Resume", 2) else action(ACTION_PAUSE, "Pause", 2)
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_recording)
            .setContentTitle(if (paused != null) paused.label else "Recording a meeting")
            .setContentText(MeetingUploader.displayTitle(m))
            .setUsesChronometer(paused == null)
            .setShowWhen(paused == null)
            .setWhen(System.currentTimeMillis() - (live?.elapsedMillis ?: engine?.elapsedMillis ?: 0))
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(open)
            .addAction(toggle)
            .addAction(action(ACTION_STOP, "Stop", 3))
            .build()
    }

    private fun action(name: String, label: String, code: Int): Notification.Action {
        val pending = PendingIntent.getService(
            this, code, Intent(this, RecorderService::class.java).setAction(name),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return Notification.Action.Builder(null, label, pending).build()
    }

    private fun notify(m: Meeting) {
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification(m))
    }

    companion object {
        const val ACTION_START = "com.willschulz.agenda.meetings.START"
        const val ACTION_PAUSE = "com.willschulz.agenda.meetings.PAUSE"
        const val ACTION_RESUME = "com.willschulz.agenda.meetings.RESUME"
        const val ACTION_STOP = "com.willschulz.agenda.meetings.STOP"
        const val EXTRA_ID = "meeting_id"
        const val CHANNEL = "recording"
        const val NOTIFICATION_ID = 41
        const val CHECKPOINT_MILLIS = 5_000L
        /** Below this, recording doesn't start ([START_BELOW_BYTES]) or stops. */
        const val STOP_BELOW_BYTES = 30L shl 20
        const val START_BELOW_BYTES = 100L shl 20

        fun start(context: Context, id: String) {
            context.startForegroundService(Intent(context, RecorderService::class.java).setAction(ACTION_START).putExtra(EXTRA_ID, id))
        }

        fun send(context: Context, action: String) {
            context.startService(Intent(context, RecorderService::class.java).setAction(action))
        }

        fun ensureChannel(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java)
            if (manager.getNotificationChannel(CHANNEL) == null) {
                manager.createNotificationChannel(
                    NotificationChannel(CHANNEL, "Recording meetings", NotificationManager.IMPORTANCE_LOW).apply {
                        description = "Shown while Agenda records a meeting"
                        setShowBadge(false)
                    },
                )
            }
        }
    }
}
