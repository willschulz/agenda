package com.willschulz.agenda.pairing

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import java.net.URI
import java.util.Base64

/**
 * What the Mac's pairing QR code (or its copyable code) carries:
 * `{"v":1,"url":"https://<Mac’s Tailscale name, ending in ts.net>","token":"…","mac":"<Mac name>"}`.
 * The QR holds that JSON; the copyable code is the same JSON as base64url
 * without padding (remote_devices.pairing_code), so either can be pasted.
 */
data class PairingCode(val url: String, val token: String, val mac: String) {
    override fun toString() = "PairingCode(url=$url, mac=$mac, token=…)"

    sealed class Problem(val message: String) {
        object NotACode : Problem("That isn’t an Agenda pairing code. Copy it again from Settings on your Mac.")
        object NewerVersion : Problem("This code is from a newer Agenda. Update this app, then try again.")
        object NotHttps : Problem("The code points to an address that isn’t secure (https). Check the Tailscale name in Settings on your Mac.")
    }

    class Invalid(val problem: Problem) : Exception(problem.message)

    companion object {
        private val json = Json { ignoreUnknownKeys = true }

        /**
         * Reads a scanned or pasted code. [allowLocalHttp] lets debug builds
         * pair with a dev server reached through `adb reverse` (this device's own
         * loopback address).
         */
        fun parse(raw: String, allowLocalHttp: Boolean = false): PairingCode {
            val text = raw.trim().removePrefix("agenda:").trim()
            val obj = decodeJson(text) ?: decodeJson(base64(text)) ?: throw Invalid(Problem.NotACode)
            val version = (obj["v"] as? JsonPrimitive)?.intOrNull ?: throw Invalid(Problem.NotACode)
            if (version > 1) throw Invalid(Problem.NewerVersion)
            val url = (obj["url"] as? JsonPrimitive)?.contentOrNull?.trim()?.trimEnd('/')
            val token = (obj["token"] as? JsonPrimitive)?.contentOrNull?.trim()
            val mac = (obj["mac"] as? JsonPrimitive)?.contentOrNull?.trim().orEmpty().ifEmpty { "your Mac" }
            if (url.isNullOrEmpty() || token.isNullOrEmpty() || token.length < 16) throw Invalid(Problem.NotACode)
            val uri = runCatching { URI(url) }.getOrNull() ?: throw Invalid(Problem.NotACode)
            val host = uri.host ?: throw Invalid(Problem.NotACode)
            when (uri.scheme) {
                "https" -> Unit
                "http" -> if (!allowLocalHttp || host !in LOCAL_HOSTS) throw Invalid(Problem.NotHttps)
                else -> throw Invalid(Problem.NotACode)
            }
            return PairingCode(url, token, mac)
        }

        private val LOCAL_HOSTS = setOf("127.0.0.1", "localhost")

        private fun decodeJson(text: String?): JsonObject? = text?.takeIf { it.startsWith("{") }?.let {
            runCatching { json.parseToJsonElement(it).jsonObject }.getOrNull()
        }

        private fun base64(text: String): String? = runCatching {
            String(Base64.getUrlDecoder().decode(text.filterNot(Char::isWhitespace).trimEnd('=')), Charsets.UTF_8)
        }.getOrNull()
    }
}
