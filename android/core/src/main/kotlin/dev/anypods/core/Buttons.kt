package dev.anypods.core

enum class ControlSide(val title: String) { left("Left"), right("Right"), both("Both"), caseUnit("Case"), headset("Headset") }

enum class ControlInput(val title: String) {
    touchSurface("Touch surface"), button("Button"), dial("Smart Dial"), slider("Slider"), pinchStem("Pinch stem")
}

enum class ControlGesture(val title: String) {
    singleTap("Single tap"), doubleTap("Double tap"), tripleTap("Triple tap"), repeatTap("Repeat tap"), hold("Press & hold"),
    doubleTapHold("Double tap & hold"), swipeForward("Swipe forward"), swipeBackward("Swipe backward"), swipeUp("Swipe up"),
    swipeDown("Swipe down"), rotate("Rotate"), shortPress("Short press"), longPress("Long press"), doublePress("Double press"),
    triplePress("Triple press");

    /** Wording that fits what the finger does on this kind of control. */
    fun title(on: ControlInput): String = when (on) {
        ControlInput.pinchStem -> title.replace("tap", "pinch").replace("Press & hold", "Pinch & hold")
        ControlInput.button -> title.replace("tap", "press")
        ControlInput.touchSurface -> if (this == hold) "Touch & hold" else title
        else -> title
    }
}

data class ButtonAction(val id: String, val title: String) {
    companion object {
        val none = ButtonAction("none", "No action")
        val playbackControl = ButtonAction("playbackControl", "Playback control")
        val playPause = ButtonAction("playPause", "Play / Pause")
        val nextTrack = ButtonAction("nextTrack", "Next track")
        val previousTrack = ButtonAction("previousTrack", "Previous track")
        val volumeControl = ButtonAction("volumeControl", "Volume control")
        val volumeUp = ButtonAction("volumeUp", "Volume up")
        val volumeDown = ButtonAction("volumeDown", "Volume down")
        val noiseControlCycle = ButtonAction("noiseControlCycle", "Cycle noise control")
        val ambientSoundControl = ButtonAction("ambientSoundControl", "Ambient sound control")
        val voiceAssistant = ButtonAction("voiceAssistant", "Voice assistant")
        val quickAccess = ButtonAction("quickAccess", "Quick access")
        val lowLatencyToggle = ButtonAction("lowLatencyToggle", "Low latency mode")
        val muteMicrophone = ButtonAction("muteMicrophone", "Mute microphone")
        fun custom(id: String, title: String) = ButtonAction("custom:$id", title)
    }

    /** The vendor id inside a `custom` action. */
    val customID: String? get() = if (id.startsWith("custom:")) id.removePrefix("custom:") else null
}

data class ButtonBinding(val side: ControlSide, val input: ControlInput, val gesture: ControlGesture, val action: ButtonAction) {
    val id get() = "$side.$input.$gesture"
}

data class ButtonGestureConstraint(val gesture: ControlGesture, val defaultAction: ButtonAction, val allowedActions: List<ButtonAction>)

data class ButtonPresetOption(
    val id: String,
    val title: String,
    val fixedBindings: Map<ControlGesture, ButtonAction> = emptyMap(),
    val customizableGestures: List<ButtonGestureConstraint> = emptyList(),
)

data class ButtonCapability(
    val side: ControlSide,
    val input: ControlInput,
    val gestures: List<ControlGesture>,
    val allowedActions: List<ButtonAction>,
    val keyID: String? = null,
    val defaultActions: Map<ControlGesture, ButtonAction> = emptyMap(),
    val presets: List<ButtonPresetOption>? = null,
    val defaultPresetID: String? = null,
) {
    val id get() = keyID ?: "$side.$input"
}
