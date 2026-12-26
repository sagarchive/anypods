package dev.anypods.tv

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import dev.anypods.core.AdvertTracker
import dev.anypods.core.AutoPause
import dev.anypods.core.BatterySnapshot
import dev.anypods.core.ByteTransport
import dev.anypods.core.DeviceIdentity
import dev.anypods.core.DriverRegistration
import dev.anypods.core.DriverRegistry
import dev.anypods.core.FormFactor
import dev.anypods.core.HeadphoneCapabilities
import dev.anypods.core.HeadphoneCommand
import dev.anypods.core.HeadphoneSnapshot
import dev.anypods.core.LowBatteryWatch
import dev.anypods.core.ModelNames
import dev.anypods.core.NoiseControlMode
import dev.anypods.core.PairingFlow
import dev.anypods.core.PendingChanges
import dev.anypods.core.PopupKind
import dev.anypods.core.standard
import org.json.JSONObject
import java.util.UUID

/** Headphones the TV is connected to. */
class ConnectedHeadset(val address: String, val name: String) {
    internal var session: HeadsetSession? = null
    internal var real: HeadphoneSnapshot? = null
    internal var systemBattery: Int? = null
    internal val changes = PendingChanges()
    internal val lowBattery = LowBatteryWatch()
    internal val autoPause = AutoPause()
    var capabilities: HeadphoneCapabilities? = null; internal set
    /** The last thing that went wrong, in words for the screen. */
    var problem: String? = null; internal set
    val hasControls get() = session != null
    /** Connected for sound, but the control link was refused again and again. Usually a phone app is holding it. */
    var isSilent = false; internal set
    val state: HeadphoneSnapshot? get() = real?.let(changes::shown)
    val battery: BatterySnapshot? get() = real?.battery ?: systemBattery?.let { BatterySnapshot(device = it) }
    val formFactor get() = FormFactor.infer(name)
}

/**
 * Everything the app does, whether or not its screen is open: listens for headphones, pairs them, talks to the connected
 * ones and shows cards. One per process, main thread only.
 */
@SuppressLint("MissingPermission")
class Engine(private val context: Context) : PairingRadio.Events, AudioLinks.Events, HeadsetSession.Events {
    val settings = TvSettings(context)
    private val main = Handler(Looper.getMainLooper())
    private val adapter: BluetoothAdapter? = context.bluetooth
    private val cards = CardWindow(context, settings)
    private val audio = AudioLinks(context, adapter, this)
    private val pairingRadio = PairingRadio(context, adapter, main, this)
    internal val radio = AdvertRadio(adapter, main, ::advertCard)
    private val pairing = PairingFlow(loadNames()) { model -> audio.paired().any { ModelNames.isSameModel(model, it.name) } }
    private val headsets = LinkedHashMap<String, ConnectedHeadset>()
    private val listeners = LinkedHashSet<() -> Unit>()
    private val flush = Runnable(::sendChanges)
    private var connecting: String? = null
    private var started = false

    /** The headphones the screen shows: the ones connected last. */
    val headset: ConnectedHeadset? get() = headsets.values.lastOrNull()
    val paired: List<BluetoothDevice> get() = audio.paired()
    val pairingStatus get() = pairing.status
    val found get() = pairing.found
    fun isConnected(device: BluetoothDevice) = device.address in headsets

    fun observe(listener: () -> Unit) { listeners += listener }
    fun forget(listener: () -> Unit) { listeners -= listener }
    private fun changed() = listeners.toList().forEach { it() }

    /** Called whenever something may have become possible: app opened, permission given, TV started. Safe to repeat. */
    fun start() {
        if (!started) {
            started = true
            context.onBroadcast(Intent.ACTION_SCREEN_ON, Intent.ACTION_SCREEN_OFF, BluetoothAdapter.ACTION_STATE_CHANGED, BluetoothDevice.ACTION_UUID) { intent ->
                when (intent.action) {
                    BluetoothAdapter.ACTION_STATE_CHANGED -> if (adapter?.isEnabled != true) bluetoothWentOff()
                    BluetoothDevice.ACTION_UUID -> intent.device?.let(::servicesKnown)
                }
                start()
            }
        }
        if (!Need.canWatch(context)) return
        if (adapter?.isEnabled == true) audio.open()
        listenIfUseful()
        changed()
    }

    /** The app was opened. */
    fun wake() = headsets.values.forEach { it.isSilent = false; it.session?.wake() }

    fun settingsChanged() {
        if (!settings.cards) cards.dismiss()
        listenIfUseful()
        changed()
    }

    private fun listenIfUseful() {
        val screenOn = (context.getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive
        radio.listen(settings.cards && screenOn && headsets.isEmpty() && adapter?.isEnabled == true && Need.canWatch(context))
    }

    private fun bluetoothWentOff() {
        radio.reset()
        headsets.values.toList().forEach { it.session?.stop() }
        headsets.clear()
    }

    private fun loadNames(): ModelNames {
        val names = HashMap<String, String>()
        for (file in context.assets.list("").orEmpty().filter { it.endsWith(".json") }) {
            val models = JSONObject(context.assets.open(file).use { it.readBytes().decodeToString() }).optJSONArray("models") ?: continue
            for (i in 0 until models.length()) {
                val model = models.getJSONObject(i)
                val ids = model.optJSONArray("fastPairIDs") ?: continue
                for (n in 0 until ids.length()) names[ids.getString(n).uppercase()] = model.getString("name")
            }
        }
        return ModelNames(names)
    }

    // Adverts and pairing

    private fun advertCard(card: AdvertTracker.Card, name: String?) {
        if (!settings.cards || headsets.isNotEmpty()) return
        when (card) {
            is AdvertTracker.Card.Pairing -> if (settings.pairingCard) apply(pairing.advert(card.modelID, name))
            is AdvertTracker.Card.CaseOpen -> showCase(name, card.battery)
        }
    }

    fun search() = apply(pairing.search())
    fun pair(headset: PairingFlow.Headset) = apply(pairing.pair(headset))

    private fun apply(effects: List<PairingFlow.Effect>) {
        for (effect in effects) when (effect) {
            is PairingFlow.Effect.ShowCard -> if (settings.cards) showNearby(effect.headset)
            PairingFlow.Effect.WithdrawCard -> if (cards.kind == PopupKind.nearby) cards.dismiss()
            PairingFlow.Effect.StartSearch -> pairingRadio.search()
            PairingFlow.Effect.StopSearch -> pairingRadio.stopSearch()
            is PairingFlow.Effect.Pair -> pairingRadio.bond(effect.address)
        }
        if (effects.none { it is PairingFlow.Effect.ShowCard }) updateNearby()
        changed()
    }

    override fun found(device: BluetoothDevice) = apply(pairing.saw(PairingFlow.Found(device.address, device.name), device.bondState == BluetoothDevice.BOND_BONDED))
    override fun searchEnded() = apply(pairing.searchEnded())
    override fun bondFailed(why: String) { pairing.pairingFailed(why); updateNearby(); changed() }

    override fun bonded(device: BluetoothDevice) {
        pairing.bonded(device.address)
        updateNearby()
        nearby = null   // from here on the card is about connecting
        connect(device)
    }

    private var nearby: PairingFlow.Headset? = null

    private fun showNearby(headset: PairingFlow.Headset) {
        nearby = headset
        cards.show(nearbyCard(headset))
    }

    private fun updateNearby() {
        val shown = nearby ?: return
        if (cards.kind == PopupKind.nearby) cards.update(nearbyCard(pairing.latest(shown)))
    }

    private fun nearbyCard(headset: PairingFlow.Headset): Card {
        val pair = CardAction("Pair") { pair(headset) }
        val (detail, action) = when (val status = pairing.status) {
            PairingFlow.Status.Pairing -> "Pairing…" to null
            is PairingFlow.Status.Paired -> "Paired. Connecting…" to null
            is PairingFlow.Status.Failed -> status.why to pair.copy(title = "Try again")
            else -> "Ready to pair with this TV" to pair
        }
        return Card(PopupKind.nearby, headset.id, FormFactor.infer(headset.name), headset.name, detail, actions = listOfNotNull(action), seconds = 14.0)
    }

    /** The advert does not say whose earbuds these are. A name decides; without one, only the button names the paired pair. */
    private fun showCase(name: String?, battery: BatterySnapshot) {
        val own = audio.paired()
        val named = name?.let { own.firstOrNull { device -> ModelNames.isSameModel(it, device.name) } }
        val target = named ?: own.filter { FormFactor.infer(it.name.orEmpty()) == FormFactor.earbuds }.singleOrNull().takeIf { name == null }
        val title = named?.name ?: name ?: "Earbuds nearby"
        fun card(actions: List<CardAction>) = Card(PopupKind.caseOpened, target?.address ?: title, FormFactor.earbuds, title, null, battery, actions, seconds = 8.5)
        cards.show(card(emptyList()))
        if (target == null) return
        // Paired earbuds usually connect by themselves about a second later. Offer it only when that has not happened.
        main.postDelayed({
            if (headsets.isEmpty() && cards.kind == PopupKind.caseOpened) cards.update(card(listOf(CardAction(if (named != null) "Connect" else "Connect ${target.name}") { connect(target) })))
        }, 2600)
    }

    // Connected headphones

    fun connect(device: BluetoothDevice) {
        connecting = device.address
        changed()
        audio.connect(device)   // tried again in servicesKnown; when it is refused, headphones often still connect by themselves
        main.postDelayed({
            if (connecting != device.address) return@postDelayed
            connecting = null
            if (!isConnected(device)) {
                val name = device.name ?: "Your headphones"
                cards.show(Card(PopupKind.nearby, device.address, FormFactor.infer(name), name, "Connect them in the TV's Bluetooth settings, or put them in the case and take them out",
                    actions = listOf(CardAction("Open settings") { AudioLinks.openSettings(context) }), seconds = 14.0))
            }
            changed()
        }, 8000)
    }

    fun disconnect(device: BluetoothDevice) { if (!audio.disconnect(device)) AudioLinks.openSettings(context) }
    fun isConnecting(device: BluetoothDevice) = connecting == device.address

    override fun connected(device: BluetoothDevice, now: Boolean) {
        if (!device.isHeadphones() || device.address in headsets) return
        Trace.add("connected: ${device.label}")
        fun probe(at: String) {
            val fresh = adapter?.getRemoteDevice(device.address)
            Trace.add("PROBE $at from intent ${device.uuids?.size}, fresh ${fresh?.uuids?.size}, bonded ${adapter?.bondedDevices?.firstOrNull { it == device }?.uuids?.size}")
        }
        probe("now")
        main.postDelayed({ probe("1s"); Trace.add("PROBE fetch intent=${device.fetchUuidsWithSdp()} fresh=${adapter?.getRemoteDevice(device.address)?.fetchUuidsWithSdp()}") }, 1000)
        main.postDelayed({ probe("9s") }, 9000)
        val headset = ConnectedHeadset(device.address, device.name ?: "Headphones")
        headset.systemBattery = audio.systemBattery(device)
        attach(headset, announce = now)
        openSession(headset, device)
        if (headset.session != null) return
        Trace.add("${device.label} has ${device.uuids.orEmpty().size} services Android knows; asking again")
        device.fetchUuidsWithSdp()   // servicesKnown follows, if Android gets an answer
        main.postDelayed({ guessControls(headset, device) }, 3000)
    }

    /**
     * Android asks a headset for its services once, while pairing, and can end up with an empty list for good (seen with
     * Android 12). Opening a service by its number works all the same, because that looks it up again.
     */
    private fun guessControls(headset: ConnectedHeadset, device: BluetoothDevice) {
        if (headsets[headset.address] !== headset || headset.session != null || !device.uuids.isNullOrEmpty()) return
        val guesses = DriverRegistry.standard.guess(DeviceIdentity(headset.name).brand).ifEmpty { return }
        Trace.add("trying the ${guesses.first().registration.id} controls without the list")
        var attempt = 0
        openSession(headset, guesses.first().registration) { RfcommTransport(device, UUID.fromString(guesses[attempt++ % guesses.size].serviceUUID)) }
    }

    private fun servicesKnown(device: BluetoothDevice) {
        val headset = headsets[device.address]
        if (headset != null) { if (headset.session == null) openSession(headset, device) }
        // Right after pairing Android refuses to connect the sound, because it does not know yet that these are headphones.
        else if (connecting == device.address) audio.connect(device)
    }

    private fun openSession(headset: ConnectedHeadset, device: BluetoothDevice) {
        val identity = DeviceIdentity(headset.name, headset.address)
        val match = DriverRegistry.standard.resolve(device.uuids.orEmpty().map { it.uuid.toString() }, identity.brand) ?: return
        Trace.add("controls: ${match.registration.id}")
        openSession(headset, match.registration) { RfcommTransport(device, UUID.fromString(match.serviceUUID)) }
    }

    internal fun openSession(headset: ConnectedHeadset, type: DriverRegistration, open: () -> ByteTransport) {
        headset.session = HeadsetSession(DeviceIdentity(headset.name, headset.address), type, open, this).also { it.start() }
        changed()
    }

    internal fun attach(headset: ConnectedHeadset, announce: Boolean) {
        connecting = null
        headsets[headset.address] = headset
        if (announce && settings.cards) cards.show(connectedCard(headset))
        listenIfUseful()
        changed()
    }

    private fun connectedCard(headset: ConnectedHeadset) =
        Card(PopupKind.connected, headset.address, headset.formFactor, headset.name, "Connected", headset.battery, seconds = 3.6)

    override fun disconnected(device: BluetoothDevice) = detach(device.address)

    internal fun detach(address: String) {
        val headset = headsets.remove(address) ?: return
        Trace.add("disconnected: ${headset.name}")
        headset.session?.stop()
        if (cards.device == address) cards.dismiss()
        listenIfUseful()
        changed()
    }

    override fun battery(device: BluetoothDevice, level: Int) {
        val headset = headsets[device.address] ?: return
        headset.systemBattery = level
        batteryChanged(headset)
        changed()
    }

    private fun batteryChanged(headset: ConnectedHeadset) {
        if (cards.kind == PopupKind.connected && cards.device == headset.address) cards.update(connectedCard(headset))
        val level = headset.lowBattery.shouldWarn(headset.battery) ?: return
        if (settings.cards && settings.lowBattery) {
            cards.show(Card(PopupKind.lowBattery, headset.address, headset.formFactor, headset.name, "Battery low: $level%", headset.battery, seconds = 5.5))
        }
    }

    private fun of(session: HeadsetSession) = headsets.values.firstOrNull { it.session === session }

    override fun state(session: HeadsetSession, capabilities: HeadphoneCapabilities, snapshot: HeadphoneSnapshot) {
        val headset = of(session) ?: return
        val before = headset.state
        headset.isSilent = false
        headset.capabilities = capabilities
        headset.real = snapshot
        batteryChanged(headset)
        val mode = headset.state?.noiseMode
        if (before?.noiseMode != null && mode != null && mode != before.noiseMode && settings.cards && settings.changeCards) cards.show(modeCard(headset, mode))
        when (snapshot.wearStatus?.let { headset.autoPause.handle(it, settings.autoPause) }) {
            AutoPause.Action.pause -> audio.playback(false)
            AutoPause.Action.resume -> audio.playback(true)
            else -> {}
        }
        changed()
    }

    private fun modeCard(headset: ConnectedHeadset, mode: NoiseControlMode) =
        Card(PopupKind.modeChanged, headset.address, headset.formFactor, if (mode == NoiseControlMode.off) "Noise control off" else mode.title, headset.name, seconds = 2.4)

    override fun lost(session: HeadsetSession, givenUp: Boolean) {
        val headset = of(session) ?: return
        headset.isSilent = givenUp
        headset.changes.clear()
        headset.capabilities = null
        headset.real = null
        changed()
    }

    override fun finished(session: HeadsetSession, command: HeadphoneCommand, error: String?) {
        val headset = of(session) ?: return
        headset.changes.done(command)
        headset.problem = error
        changed()
    }

    /** Shows the change at once and sends it. [settling] waits a moment first, for keys that are pressed several times in a row. */
    fun change(command: HeadphoneCommand, settling: Boolean = false) {
        val headset = headset ?: return
        headset.problem = null
        headset.changes.add(command)
        main.removeCallbacks(flush)
        if (settling) main.postDelayed(flush, SETTLE_MS) else sendChanges()
        changed()
    }

    private fun sendChanges() {
        for (headset in headsets.values) headset.changes.take().forEach { headset.session?.perform(it) ?: headset.changes.done(it) }
    }

    private companion object { const val SETTLE_MS = 350L }
}
