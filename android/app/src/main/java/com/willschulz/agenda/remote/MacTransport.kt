package com.willschulz.agenda.remote

import com.willschulz.agenda.contract.MutationCodec
import com.willschulz.agenda.contract.MutationResult
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.IOException
import java.util.concurrent.TimeUnit

/**
 * How the phone reaches the board's authority. v1: the user's own Mac over
 * Tailscale ([HttpMacTransport]). A later relay transport implements the same
 * calls, and nothing above this interface changes.
 */
interface MacTransport {
    suspend fun hello(): MacHello
    suspend fun canonical(): String
    suspend fun boardOrder(): String
    /** Posts one sealed mutation body and returns the Mac's durable result. */
    suspend fun postMutation(body: String): MutationResult
}

/** Why a call to the Mac didn't give an answer. */
sealed class MacException(message: String, cause: Throwable? = null) : IOException(message, cause) {
    /** Nothing answered (Mac asleep, Tailscale off, no network). Retry later. */
    class Unreachable(cause: Throwable) : MacException("Can't reach your Mac", cause)

    /**
     * The Mac answered and refused this phone (unpaired, revoked, switch off).
     * 429 counts too: the Mac sends it only after too many wrong tokens, so this
     * phone's token is the problem and retrying sooner than its Retry-After won't help.
     */
    class Refused(val code: Int, val detail: String?) : MacException("Your Mac refused this phone ($code)")

    /** The Mac couldn't read a mutation (HTTP 400). Retrying the same bytes won't help. */
    class Rejected(val detail: String?) : MacException("Your Mac couldn't read this change")

    /** Anything else (5xx, a reply that isn't JSON). Retry later. */
    class Failed(val code: Int, val detail: String?) : MacException("Your Mac had a problem ($code)")
}

/**
 * Plain HTTPS with the device token. OkHttp sends no Origin header, which the
 * Mac requires of remote requests (it would treat one as a browser).
 */
class HttpMacTransport(
    private val baseUrl: String,
    private val token: String,
    client: OkHttpClient = defaultClient(),
) : MacTransport {
    private val client = client
    private val root = baseUrl.trimEnd('/')

    override suspend fun hello(): MacHello = WireFormat.parseHello(get("/api/remote/hello"))
    override suspend fun canonical(): String = get("/api/sync/canonical-v2")
    override suspend fun boardOrder(): String = get("/api/sync/board-order")

    override suspend fun postMutation(body: String): MutationResult {
        val request = Request.Builder()
            .url("$root/api/sync/mutations")
            .header("Authorization", "Bearer $token")
            .post(body.toRequestBody(JSON))
            .build()
        return MutationCodec.decodeResult(execute(request))
    }

    private suspend fun get(path: String): String = execute(
        Request.Builder().url(root + path).header("Authorization", "Bearer $token").get().build(),
    )

    private suspend fun execute(request: Request): String = withContext(Dispatchers.IO) {
        val response = try {
            client.newCall(request).execute()
        } catch (error: IOException) {
            throw MacException.Unreachable(error)
        }
        response.use {
            val text = it.body?.string() ?: ""
            when {
                it.isSuccessful -> text
                it.code == 401 || it.code == 403 || it.code == 429 -> throw MacException.Refused(it.code, WireFormat.detail(text))
                it.code == 400 || it.code == 422 -> throw MacException.Rejected(WireFormat.detail(text))
                else -> throw MacException.Failed(it.code, WireFormat.detail(text))
            }
        }
    }

    companion object {
        private val JSON = "application/json".toMediaType()

        fun defaultClient(): OkHttpClient = OkHttpClient.Builder()
            .connectTimeout(8, TimeUnit.SECONDS)
            .readTimeout(20, TimeUnit.SECONDS)
            .writeTimeout(20, TimeUnit.SECONDS)
            .retryOnConnectionFailure(true)
            .build()
    }
}
