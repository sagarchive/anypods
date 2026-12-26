package dev.anypods.core

// Mirrors Sources/AnyPodsCore/Models. Enum names match the Swift raw values: the conformance files compare them.

enum class HeadphoneBrand(val title: String) {
    sony("Sony"), nothing("Nothing"), cmf("CMF"), bose("Bose"), bowersWilkins("Bowers & Wilkins"), apple("Apple"), jbl("JBL"),
    sennheiser("Sennheiser"), jabra("Jabra"), soundcore("Soundcore"), beats("Beats"), shokz("Shokz"), realme("realme"),
    samsung("Samsung"), other("Audio"), unknown("Bluetooth");

    companion object {
        private val hints = listOf(
            sony to listOf("ult wear", "wh-", "wf-", "sony", "linkbuds"),
            apple to listOf("airpods"),
            beats to listOf("beats", "powerbeats", "studio pro", "solo"),
            cmf to listOf("cmf"),
            nothing to listOf("nothing", "ear (", "headphone (1)", "headphone (a)"),
            bose to listOf("bose", "quietcomfort", "qc35", "qc45", "nc 700"),
            bowersWilkins to listOf("px7", "px8", "bowers", "b&w"),
            jbl to listOf("jbl"),
            sennheiser to listOf("sennheiser", "momentum"),
            jabra to listOf("jabra", "elite "),
            soundcore to listOf("soundcore", "space one", "liberty"),
            shokz to listOf("shokz", "openrun", "openfit"),
            realme to listOf("realme"),
            samsung to listOf("galaxy buds", "gear iconx", "samsung"),
        )

        fun infer(name: String): HeadphoneBrand {
            val n = name.lowercase()
            return hints.firstOrNull { (_, words) -> words.any(n::contains) }?.first ?: unknown
        }
    }
}

enum class FormFactor {
    overEar, earbuds, speaker, headset;

    companion object {
        private val speakers = listOf("speaker", "sound outdoor", "soundbar", "homepod", "boom", "flip", "charge ", "obage", "5.1")
        private val buds = listOf("airpods", "buds", "wf-", "ear (", "earbuds", "pods", "freebuds", "tws", "powerbeats", "beats fit")

        fun infer(name: String): FormFactor {
            val n = name.lowercase()
            return when {
                speakers.any(n::contains) -> speaker
                n.contains("airpods max") -> overEar
                buds.any(n::contains) -> earbuds
                else -> overEar
            }
        }
    }
}

data class DeviceIdentity(
    val displayName: String,
    val address: String? = null,
    val brand: HeadphoneBrand = HeadphoneBrand.infer(displayName),
    val model: String? = null,
    val firmwareVersion: String? = null,
) {
    val formFactor: FormFactor get() = FormFactor.infer(displayName)
}

/** Levels are 0 to 100; `null` means the headset does not report that part. */
class BatterySnapshot(
    left: Int? = null, right: Int? = null, caseLevel: Int? = null, device: Int? = null,
    val isCharging: Boolean? = null, val isLeftCharging: Boolean? = null,
    val isRightCharging: Boolean? = null, val isCaseCharging: Boolean? = null,
) {
    val left = left?.coerceIn(0, 100)
    val right = right?.coerceIn(0, 100)
    val caseLevel = caseLevel?.coerceIn(0, 100)
    val device = device?.coerceIn(0, 100)

    val hasPerEarbudLevels get() = left != null || right != null
    val isEmpty get() = device == null && left == null && right == null && caseLevel == null

    /** The number that matters most: the headset, else the lower bud, else the case. */
    val primaryLevel: Int? get() = device ?: listOfNotNull(left, right).minOrNull() ?: caseLevel

    fun merged(over: BatterySnapshot?): BatterySnapshot = if (over == null) this else BatterySnapshot(
        left ?: over.left, right ?: over.right, caseLevel ?: over.caseLevel, device ?: over.device,
        isCharging ?: over.isCharging, isLeftCharging ?: over.isLeftCharging,
        isRightCharging ?: over.isRightCharging, isCaseCharging ?: over.isCaseCharging,
    )

    private val parts get() = listOf(left, right, caseLevel, device, isCharging, isLeftCharging, isRightCharging, isCaseCharging)
    override fun equals(other: Any?) = other is BatterySnapshot && parts == other.parts
    override fun hashCode() = parts.hashCode()
    override fun toString() = "L=$left/$isLeftCharging R=$right/$isRightCharging C=$caseLevel/$isCaseCharging D=$device/$isCharging"
}

enum class NoiseControlMode(val title: String) {
    off("Off"), noiseCancellation("Noise cancelling"), transparency("Transparency"), adaptive("Adaptive"), windReduction("Wind reduction")
}

sealed interface NoiseControlState {
    data object Off : NoiseControlState
    data class Anc(val level: Int? = null, val adaptive: Boolean? = null, val windReduction: Boolean? = null) : NoiseControlState
    data class Transparency(val level: Int? = null, val voiceFocus: Boolean? = null) : NoiseControlState

    val primaryMode: NoiseControlMode get() = when (this) {
        Off -> NoiseControlMode.off
        is Anc -> if (adaptive == true) NoiseControlMode.adaptive else if (windReduction == true) NoiseControlMode.windReduction else NoiseControlMode.noiseCancellation
        is Transparency -> NoiseControlMode.transparency
    }

    companion object {
        fun from(mode: NoiseControlMode, ambientLevel: Int? = null, voiceFocus: Boolean? = null): NoiseControlState = when (mode) {
            NoiseControlMode.off -> Off
            NoiseControlMode.noiseCancellation -> Anc(null, false, false)
            NoiseControlMode.adaptive -> Anc(null, true, false)
            NoiseControlMode.windReduction -> Anc(null, false, true)
            NoiseControlMode.transparency -> Transparency(ambientLevel, voiceFocus)
        }
    }
}

enum class HeadphoneFeature {
    battery, perEarbudBattery, caseBattery, noiseControl, transparency, ambientLevel, ambientVoiceFocus, equalizerPresets,
    customEqualizer, spatialAudio, multipoint, wearDetection, gestureConfiguration, findEarbuds, speakToChat, automaticPowerOff,
    firmwareInformation, lowLatencyMode, ultMode, buttonSoundEffects, autoPause, touchLock, touchSensitivity, voicePromptLanguage,
    safeListening, codecPriority, upscaling, sidetone, bassBoost, deviceName, parametricEqualizer
}

data class EqualizerPreset(val id: String, val title: String)
data class EqualizerState(val preset: String, val bands: List<Int>)

enum class UltMode(val title: String) { off("Off"), ult1("ULT 1"), ult2("ULT 2") }
data class SoundEffectSlot(val id: String, val title: String, val enabled: Boolean)

enum class WearStatus {
    unknown, worn, notWorn, inCase, leftOnly, rightOnly;
    val isWorn get() = this == worn || this == leftOnly || this == rightOnly
}

enum class SpatialAudioMode(val title: String) { off("Off"), fixed("Fixed"), headTracking("Head tracking") }
data class CodecInfo(val codecName: String, val prioritizeQuality: Boolean? = null)
data class SafeListeningState(val limitEnabled: Boolean, val limitDb: Int? = null)

data class MultipointDevice(val id: String, val name: String, val connected: Boolean, val isCurrentSource: Boolean)
data class MultipointState(val enabled: Boolean, val maxConnected: Int? = null, val devices: List<MultipointDevice> = emptyList())
enum class MultipointAction { connect, disconnect, forget, switchSource }
enum class EarbudSide { left, right, both }

/** Everything the headset has told us. `null` fields are controls it does not have or has not answered for. */
data class HeadphoneSnapshot(
    val identity: DeviceIdentity,
    val connected: Boolean,
    val battery: BatterySnapshot? = null,
    val noiseMode: NoiseControlMode? = null,
    val noiseState: NoiseControlState? = null,
    val lowLatency: Boolean? = null,
    val equalizer: EqualizerState? = null,
    val ultMode: UltMode? = null,
    val ultButton: List<SoundEffectSlot>? = null,
    val buttonBindings: List<ButtonBinding>? = null,
    val buttonPresets: Map<String, String>? = null,
    val multipoint: MultipointState? = null,
    val wearStatus: WearStatus? = null,
    val autoPause: Boolean? = null,
    val touchLocked: Boolean? = null,
    val touchSensitivity: Int? = null,
    val autoPowerOffMinutes: Int? = null,
    val voicePromptLanguage: String? = null,
    val speakToChat: Boolean? = null,
    val safeListening: SafeListeningState? = null,
    val codecInfo: CodecInfo? = null,
    val upscalingEnabled: Boolean? = null,
    val sidetoneLevel: Int? = null,
    val spatialAudio: SpatialAudioMode? = null,
    val bassBoostLevel: Int? = null,
    val deviceName: String? = null,
    val firmwareVersion: String? = null,
)

data class HeadphoneCapabilities(
    val features: Set<HeadphoneFeature> = emptySet(),
    val noiseModes: List<NoiseControlMode> = emptyList(),
    val ambientLevelRange: IntRange? = null,
    val ancLevelRange: IntRange? = null,
    val supportsWindReduction: Boolean = false,
    val equalizerPresets: List<EqualizerPreset> = emptyList(),
    val equalizerBandLabels: List<String> = emptyList(),
    val equalizerRange: IntRange? = null,
    val buttonCapabilities: List<ButtonCapability> = emptyList(),
    val supportsMultipointList: Boolean = false,
    val bassBoostRange: IntRange? = null,
    val sidetoneLevels: List<String> = emptyList(),
    val autoPowerOffOptions: List<Int> = emptyList(),
    val voicePromptLanguages: List<String> = emptyList(),
    val spatialAudioModes: List<SpatialAudioMode> = listOf(SpatialAudioMode.off, SpatialAudioMode.fixed),
) {
    fun has(feature: HeadphoneFeature) = feature in features
}
