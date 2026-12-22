package com.willschulz.agenda.feedback

import android.app.Application
import android.graphics.Bitmap
import android.os.Build
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.willschulz.agenda.BuildConfig
import com.willschulz.agenda.container
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Feedback being written: the screen it's about and, if there is one, its screenshot. */
data class FeedbackDraft(val screen: String, val screenshot: Bitmap?)

/** The offer shown for a few seconds after the tester takes a screenshot. */
data class FeedbackOffer(val screen: String, val screenshot: Bitmap?)

/**
 * Send feedback (Settings, or the offer after a screenshot): a note, a
 * screenshot of the screen it's about, the app's version and the screen's
 * name, kept in [FeedbackOutbox] and sent to the paired Mac only.
 */
class FeedbackViewModel(application: Application) : AndroidViewModel(application) {
    private val outbox = application.container.feedback
    private val prefs = application.getSharedPreferences("ui", android.content.Context.MODE_PRIVATE)

    val pending: StateFlow<Int> = outbox.pending

    /** "sent" or "waiting" after the last Send, for Settings to say so; null before. */
    private val _lastResult = MutableStateFlow<String?>(null)
    val lastResult: StateFlow<String?> = _lastResult.asStateFlow()

    private val _draft = MutableStateFlow<FeedbackDraft?>(null)
    val draft: StateFlow<FeedbackDraft?> = _draft.asStateFlow()

    private val _offer = MutableStateFlow<FeedbackOffer?>(null)
    val offer: StateFlow<FeedbackOffer?> = _offer.asStateFlow()
    private var offerTimer: Job? = null

    /** The screen Settings was opened from, captured as it was left (Settings › Send feedback attaches it). */
    private var beforeSettings: FeedbackOffer? = null

    private val _offerAfterScreenshot = MutableStateFlow(prefs.getBoolean(OFFER_KEY, true))
    val offerAfterScreenshot: StateFlow<Boolean> = _offerAfterScreenshot.asStateFlow()

    fun setOfferAfterScreenshot(on: Boolean) {
        prefs.edit().putBoolean(OFFER_KEY, on).apply()
        _offerAfterScreenshot.value = on
        if (!on) dismissOffer()
    }

    fun rememberScreenBeforeSettings(screen: String, shot: Bitmap?) { beforeSettings = FeedbackOffer(screen, shot) }

    /** Settings › Send feedback: about the screen Settings was opened from. */
    fun startFromSettings() {
        val before = beforeSettings
        _draft.value = FeedbackDraft(before?.screen ?: "Settings", before?.screenshot)
    }

    /** The tester took a screenshot: offer to send this screen. */
    fun offer(screen: String, shot: Bitmap?) {
        if (!_offerAfterScreenshot.value || _draft.value != null) return
        _offer.value = FeedbackOffer(screen, shot)
        offerTimer?.cancel()
        offerTimer = viewModelScope.launch {
            delay(OFFER_MILLIS)
            _offer.value = null
        }
    }

    fun acceptOffer() {
        val offer = _offer.value ?: return
        dismissOffer()
        _draft.value = FeedbackDraft(offer.screen, offer.screenshot)
    }

    fun dismissOffer() {
        offerTimer?.cancel()
        _offer.value = null
    }

    fun cancel() { _draft.value = null }

    /** Keeps it on the phone, then tries the Mac. */
    fun send(note: String, includeScreenshot: Boolean, onSaved: (String) -> Unit) {
        val draft = _draft.value ?: run {
            android.util.Log.w("AgendaFeedback", "Send with no feedback open: nothing kept")
            return
        }
        _draft.value = null
        viewModelScope.launch {
            val shot = if (includeScreenshot) draft.screenshot?.let {
                withContext(Dispatchers.Default) { encodeScreenshot(it) }
            } else null
            outbox.add(
                note = note,
                screen = draft.screen,
                appVersion = BuildConfig.VERSION_NAME,
                deviceModel = "${Build.MANUFACTURER} ${Build.MODEL}".trim(),
                androidVersion = Build.VERSION.RELEASE ?: "",
                screenshot = shot,
            )
            android.util.Log.i("AgendaFeedback", "kept feedback about ${draft.screen} (screenshot: ${shot?.bytes?.size ?: 0} bytes)")
            val sent = outbox.flush()
            val result = if (sent > 0 && outbox.pending.value == 0) "sent" else "waiting"
            _lastResult.value = result
            onSaved(result)
        }
    }

    fun flush() { viewModelScope.launch { outbox.flush() } }

    companion object {
        private const val OFFER_KEY = "feedback_offer_after_screenshot"
        private const val OFFER_MILLIS = 8_000L
    }
}
