package com.willschulz.agenda

import android.app.Application
import android.content.Context
import com.willschulz.agenda.data.BoardRepository
import com.willschulz.agenda.data.MacBoardRepository
import com.willschulz.agenda.data.room.AgendaDatabase
import com.willschulz.agenda.data.room.RoomBoardStore
import com.willschulz.agenda.feedback.FeedbackOutbox
import com.willschulz.agenda.feedback.HttpFeedbackSender
import com.willschulz.agenda.pairing.KeystorePairingStore
import com.willschulz.agenda.pairing.Pairing
import com.willschulz.agenda.pairing.PairingCode
import com.willschulz.agenda.pairing.PairingStore
import com.willschulz.agenda.remote.HttpMacTransport
import com.willschulz.agenda.remote.MacException
import com.willschulz.agenda.remote.MacHello
import com.willschulz.agenda.remote.MacTransport
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

enum class Appearance { AUTO, LIGHT, DARK }

/** The app's few long-lived objects, made once (no DI framework). */
class AppContainer(
    context: Context,
    private val pairingStore: PairingStore = KeystorePairingStore(context),
    transportFactory: ((Pairing) -> MacTransport)? = null,
) {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val makeTransport = transportFactory ?: { p -> HttpMacTransport(p.url, p.token) }
    private val prefs = context.getSharedPreferences("ui", Context.MODE_PRIVATE)

    private val _pairing = MutableStateFlow(pairingStore.load())
    val pairing: StateFlow<Pairing?> = _pairing.asStateFlow()

    private var transport: Pair<Pairing, MacTransport>? = null

    private fun currentTransport(): MacTransport? {
        val p = _pairing.value ?: return null
        transport?.takeIf { it.first == p }?.let { return it.second }
        return makeTransport(p).also { transport = p to it }
    }

    val repository: BoardRepository = MacBoardRepository(
        store = RoomBoardStore(AgendaDatabase.open(context)),
        transport = ::currentTransport,
        scope = scope,
    )

    /** Tester feedback waiting for the paired Mac (Settings › Send feedback). */
    val feedback = FeedbackOutbox(
        dir = java.io.File(context.filesDir, "feedback"),
        sender = { _pairing.value?.let { HttpFeedbackSender(it.url, it.token) } },
    )

    private val _appearance = MutableStateFlow(
        runCatching { Appearance.valueOf(prefs.getString("appearance", null) ?: "AUTO") }.getOrDefault(Appearance.AUTO),
    )
    val appearance: StateFlow<Appearance> = _appearance.asStateFlow()

    fun setAppearance(value: Appearance) {
        prefs.edit().putString("appearance", value.name).apply()
        _appearance.value = value
    }

    /** Checks the code with the Mac (`GET /api/remote/hello`) and keeps it if the Mac says hello. */
    suspend fun pair(code: PairingCode): MacHello {
        val candidate = Pairing(code.url, code.token, code.mac, System.currentTimeMillis())
        val hello = makeTransport(candidate).hello()
        if (!hello.ok) throw MacException.Refused(403, "not ok")
        pairWith(candidate.copy(mac = hello.mac.ifBlank { code.mac }))
        repository.sync()
        return hello
    }

    /** Stores a pairing without asking the Mac (tests). */
    fun pairWith(pairing: Pairing) {
        pairingStore.save(pairing)
        _pairing.value = pairing
    }

    suspend fun unpair() {
        pairingStore.clear()
        _pairing.value = null
        transport = null
        repository.forget()
        feedback.clear()
    }
}

class AgendaApplication : Application() {
    lateinit var container: AppContainer
        private set

    override fun onCreate() {
        super.onCreate()
        container = AppContainer(this)
    }
}

val Context.container: AppContainer get() = (applicationContext as AgendaApplication).container
