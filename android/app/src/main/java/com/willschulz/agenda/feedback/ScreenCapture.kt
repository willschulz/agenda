package com.willschulz.agenda.feedback

import android.app.Activity
import android.graphics.Bitmap
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import kotlinx.coroutines.suspendCancellableCoroutine
import java.io.ByteArrayOutputStream
import kotlin.coroutines.resume

/** The app's own window as it is on screen now (dialogs and sheets have windows of their own and aren't in it). */
suspend fun captureWindow(activity: Activity): Bitmap? {
    val window = activity.window ?: return null
    val view = window.decorView
    if (view.width <= 0 || view.height <= 0) return null
    val bitmap = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
    return suspendCancellableCoroutine { cont ->
        try {
            PixelCopy.request(window, bitmap, { result ->
                cont.resume(if (result == PixelCopy.SUCCESS) bitmap else null)
            }, Handler(Looper.getMainLooper()))
        } catch (error: IllegalArgumentException) {
            cont.resume(null)
        }
    }
}

/** Raw screenshot bytes allowed in one piece of feedback; the Mac's cap (6 MB, after base64) is above this. */
const val MAX_SCREENSHOT_BYTES = 3_500_000

/** PNG when it fits (sharp text), else smaller PNGs, else JPEG. */
fun encodeScreenshot(bitmap: Bitmap, limit: Int = MAX_SCREENSHOT_BYTES): Screenshot {
    var current = bitmap
    repeat(3) {
        val png = ByteArrayOutputStream().also { current.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        if (png.size <= limit) return Screenshot(png, "png")
        current = Bitmap.createScaledBitmap(current, current.width * 3 / 4, current.height * 3 / 4, true)
    }
    var quality = 85
    while (true) {
        val jpeg = ByteArrayOutputStream().also { current.compress(Bitmap.CompressFormat.JPEG, quality, it) }.toByteArray()
        if (jpeg.size <= limit || quality <= 40) return Screenshot(jpeg, "jpg")
        quality -= 15
    }
}
