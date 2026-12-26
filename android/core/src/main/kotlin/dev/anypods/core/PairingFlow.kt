package dev.anypods.core

/**
 * The pairing card's logic, without Android in it: events go in, [Effect]s come out. Mirrors NearbyPairing.swift.
 *
 * The advert names the model but not the headset's classic Bluetooth address, so a search runs behind the card. Pressing
 * Pair before the search is done is fine: pairing starts when the headset is found.
 */
class PairingFlow(private val names: ModelNames, private val isPairedHere: (String) -> Boolean) {
    data class Found(val address: String, val name: String?)

    /** A headset on a card or in the list. [address] is null until the search has found it. */
    data class Headset(val id: String, val name: String, val modelName: String?, val address: String?) {
        val isPairable get() = address != null || modelName != null
    }

    sealed interface Status {
        data object Idle : Status
        data object Searching : Status
        data object Pairing : Status
        data class Paired(val address: String) : Status
        data class Failed(val why: String) : Status
    }

    sealed interface Effect {
        data class ShowCard(val headset: Headset) : Effect
        data object WithdrawCard : Effect
        data object StartSearch : Effect
        data object StopSearch : Effect
        data class Pair(val address: String) : Effect
    }

    var status: Status = Status.Idle; private set
    var found: List<Headset> = emptyList(); private set
    var card: Headset? = null; private set
    private var searching = false
    private var pairWhenFound = false
    private var pairing: String? = null
    private val announced = HashSet<String>()

    fun advert(modelID: Int, advertisedName: String?): List<Effect> {
        if (status == Status.Pairing) return emptyList()
        val model = names.name(modelID) ?: advertisedName
        // Paired with this TV already, so it is in pairing mode for some other device.
        if (model != null && isPairedHere(model)) return emptyList()
        // A running search may have found (and shown) this headset already.
        if (searching && found.any { model == null || ModelNames.isSameModel(model, it.name) }) return emptyList()
        val headset = Headset("model:" + ModelNames.hexID(modelID), model ?: "New headphones", model, null)
        card = headset
        status = if (searching) Status.Searching else Status.Idle
        return listOf(Effect.ShowCard(headset)) + if (searching) emptyList() else begin()
    }

    fun search(): List<Effect> {
        if (searching || status == Status.Pairing) return emptyList()
        card = null
        return begin()
    }

    private fun begin(): List<Effect> {
        searching = true
        found = emptyList()
        announced.clear()
        if (status != Status.Pairing) status = Status.Searching
        return listOf(Effect.StartSearch)
    }

    /** The search saw an audio device. Called again when its name arrives. */
    fun saw(device: Found, isPaired: Boolean): List<Effect> {
        if (!searching) return emptyList()
        val shown = card
        if (isPaired) {
            if (shown == null || shown.modelName != null || shown.address != null) return emptyList()
            card = null   // the unnamed headset on the card is one this TV already knows
            return listOf(Effect.WithdrawCard)
        }
        val headset = Headset(device.address, device.name ?: "Bluetooth headphones", null, device.address)
        found = found.filter { it.id != headset.id } + headset
        if (shown != null && shown.address == null) {
            // Without a name yet, wait: it either arrives, or `searchEnded` decides.
            val name = device.name ?: return emptyList()
            if (shown.modelName != null && !ModelNames.isSameModel(shown.modelName, name)) return emptyList()
            card = shown.copy(name = name, address = device.address)
            searching = false
            val stop = listOf(Effect.StopSearch)
            if (!pairWhenFound) { status = Status.Idle; return stop }
            return stop + start(device.address)
        }
        return if (shown == null && announced.add(headset.id)) listOf(Effect.ShowCard(headset)) else emptyList()
    }

    /** The search ran out. One headset found is most likely the one on the card, under another name: say so, but ask again. */
    fun searchEnded(): List<Effect> {
        if (!searching) return emptyList()
        searching = false
        val shown = card
        val wanted = pairWhenFound
        pairWhenFound = false
        if (status == Status.Searching) status = Status.Idle
        if (shown == null || shown.address != null) return emptyList()
        val only = found.singleOrNull()
        if (only != null) card = shown.copy(name = only.name, address = only.address)
        if (wanted) status = Status.Failed(if (only != null) "Check the name, then press Pair" else "Couldn't find it. Keep it in pairing mode and try again")
        return emptyList()
    }

    /** What is known now about a headset that was shown earlier. */
    fun latest(headset: Headset): Headset = card?.takeIf { it.id == headset.id } ?: found.firstOrNull { it.id == headset.id } ?: headset

    fun pair(chosen: Headset): List<Effect> {
        val headset = latest(chosen)
        if (status == Status.Pairing || !headset.isPairable) return emptyList()
        val address = headset.address
        if (address != null) {
            val stop = if (searching) listOf(Effect.StopSearch) else emptyList()   // a searching radio is slow to connect
            searching = false
            return stop + start(address)
        }
        card = headset
        pairWhenFound = true
        status = Status.Pairing
        return if (searching) emptyList() else begin()
    }

    private fun start(address: String): List<Effect> {
        pairWhenFound = false
        pairing = address
        status = Status.Pairing
        return listOf(Effect.Pair(address))
    }

    fun bonded(address: String) {
        if (pairing != address) return
        pairing = null
        status = Status.Paired(address)
        found = found.filter { it.address != address }
    }

    fun pairingFailed(why: String) {
        if (status != Status.Pairing) return
        pairing = null
        pairWhenFound = false
        status = Status.Failed(why)
    }
}
