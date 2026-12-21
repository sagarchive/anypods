import Foundation

/// Which physical unit or side of a headset a button or touch surface belongs to.
public enum ControlSide: String, Codable, Hashable, Sendable, CaseIterable {
    case left
    case right
    case both
    case caseUnit
    case headset

    public var title: String {
        switch self {
        case .left: "Left"
        case .right: "Right"
        case .both: "Both"
        case .caseUnit: "Case"
        case .headset: "Headset"
        }
    }
}

/// Physical input surface or actuator on the headset.
public enum ControlInput: String, Codable, Hashable, Sendable, CaseIterable {
    case touchSurface
    case button
    case dial
    case slider
    case pinchStem

    public var title: String {
        switch self {
        case .touchSurface: "Touch Surface"
        case .button: "Button"
        case .dial: "Smart Dial"
        case .slider: "Slider"
        case .pinchStem: "Pinch Stem"
        }
    }
}

/// Gesture or press pattern supported by an input surface.
public enum ControlGesture: String, Codable, Hashable, Sendable, CaseIterable {
    case singleTap
    case doubleTap
    case tripleTap
    case repeatTap
    case hold
    case doubleTapHold
    case swipeForward
    case swipeBackward
    case swipeUp
    case swipeDown
    case rotate
    case shortPress
    case longPress
    case doublePress
    case triplePress

    public var title: String {
        switch self {
        case .singleTap: "Single tap"
        case .doubleTap: "Double tap"
        case .tripleTap: "Triple tap"
        case .repeatTap: "Repeat tap"
        case .hold: "Press & hold"
        case .doubleTapHold: "Double tap & hold"
        case .swipeForward: "Swipe forward"
        case .swipeBackward: "Swipe backward"
        case .swipeUp: "Swipe up"
        case .swipeDown: "Swipe down"
        case .rotate: "Rotate"
        case .shortPress: "Short press"
        case .longPress: "Long press"
        case .doublePress: "Double press"
        case .triplePress: "Triple press"
        }
    }
}

extension ControlGesture {
    /// The word for what your finger does on this surface: stems are pinched, physical buttons are pressed, touch
    /// surfaces are tapped. (A Nothing Ear has "Pinch 1x/2x/3x/Hold"; a Jabra or Bose bud has "Press".)
    public func title(on input: ControlInput) -> String {
        switch (input, self) {
        case (.pinchStem, .singleTap): "Single pinch"
        case (.pinchStem, .doubleTap): "Double pinch"
        case (.pinchStem, .tripleTap): "Triple pinch"
        case (.pinchStem, .repeatTap): "Repeat pinch"
        case (.pinchStem, .hold): "Pinch & hold"
        case (.pinchStem, .doubleTapHold): "Double pinch & hold"
        case (.button, .singleTap): "Single press"
        case (.button, .doubleTap): "Double press"
        case (.button, .tripleTap): "Triple press"
        case (.button, .repeatTap): "Repeat press"
        case (.button, .doubleTapHold): "Double press & hold"
        case (.touchSurface, .hold): "Touch & hold"
        default: title
        }
    }
}

/// Normalized action assignable to a headset button or touch gesture.
public enum ButtonAction: Codable, Hashable, Sendable, Identifiable {
    case none
    case playbackControl
    case playPause
    case nextTrack
    case previousTrack
    case volumeControl
    case volumeUp
    case volumeDown
    case noiseControlCycle
    case ambientSoundControl
    case voiceAssistant
    case quickAccess
    case lowLatencyToggle
    case muteMicrophone
    case custom(id: String, title: String)

    public var id: String {
        switch self {
        case .none: "none"
        case .playbackControl: "playbackControl"
        case .playPause: "playPause"
        case .nextTrack: "nextTrack"
        case .previousTrack: "previousTrack"
        case .volumeControl: "volumeControl"
        case .volumeUp: "volumeUp"
        case .volumeDown: "volumeDown"
        case .noiseControlCycle: "noiseControlCycle"
        case .ambientSoundControl: "ambientSoundControl"
        case .voiceAssistant: "voiceAssistant"
        case .quickAccess: "quickAccess"
        case .lowLatencyToggle: "lowLatencyToggle"
        case .muteMicrophone: "muteMicrophone"
        case .custom(let id, _): "custom:\(id)"
        }
    }

    public var title: String {
        switch self {
        case .none: "No action"
        case .playbackControl: "Playback control"
        case .playPause: "Play / Pause"
        case .nextTrack: "Next track"
        case .previousTrack: "Previous track"
        case .volumeControl: "Volume control"
        case .volumeUp: "Volume up"
        case .volumeDown: "Volume down"
        case .noiseControlCycle: "Cycle noise control"
        case .ambientSoundControl: "Ambient sound control"
        case .voiceAssistant: "Voice assistant"
        case .quickAccess: "Quick access"
        case .lowLatencyToggle: "Low latency mode"
        case .muteMicrophone: "Mute microphone"
        case .custom(_, let title): title
        }
    }
}

/// Current assignment for one `(side, input, gesture)` tuple on a headset.
public struct ButtonBinding: Codable, Hashable, Sendable, Identifiable {
    public let side: ControlSide
    public let input: ControlInput
    public let gesture: ControlGesture
    public let action: ButtonAction

    public var id: String { "\(side.rawValue).\(input.rawValue).\(gesture.rawValue)" }

    public init(side: ControlSide, input: ControlInput, gesture: ControlGesture, action: ButtonAction) {
        self.side = side
        self.input = input
        self.gesture = gesture
        self.action = action
    }
}

/// Per-gesture customizability rule inside a custom button preset (e.g., Sony `CUSTOM1`/`CUSTOM2`).
public struct ButtonGestureConstraint: Codable, Hashable, Sendable, Identifiable {
    public let gesture: ControlGesture
    public let defaultAction: ButtonAction
    public let allowedActions: [ButtonAction]

    public var id: String { gesture.rawValue }

    public init(gesture: ControlGesture, defaultAction: ButtonAction, allowedActions: [ButtonAction]) {
        self.gesture = gesture
        self.defaultAction = defaultAction
        self.allowedActions = allowedActions
    }

    public func allows(_ action: ButtonAction) -> Bool {
        allowedActions.contains(action)
    }
}

/// One selectable preset for a preset-per-key headset (e.g., Sony `F1 03` assignable settings).
public struct ButtonPresetOption: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let fixedBindings: [ControlGesture: ButtonAction]
    public let customizableGestures: [ButtonGestureConstraint]

    public var isCustom: Bool { !customizableGestures.isEmpty }

    public init(
        id: String,
        title: String,
        fixedBindings: [ControlGesture: ButtonAction] = [:],
        customizableGestures: [ButtonGestureConstraint] = []
    ) {
        self.id = id
        self.title = title
        self.fixedBindings = fixedBindings
        self.customizableGestures = customizableGestures
    }
}

/// Capabilities reported for one physical input surface: which gestures exist and which actions are allowed.
/// Allowed actions come from the headset at runtime when supported (e.g. Sony `F1 03`, Bose `01 09`)
/// and from the bundled model profile otherwise.
///
/// For preset-per-key headsets (Sony), `presets` is non-nil and carries each selectable preset along with
/// its read-only fixed gesture map and any customizable gesture constraints (`CUSTOM1`/`CUSTOM2`).
public struct ButtonCapability: Codable, Hashable, Sendable, Identifiable {
    public let keyID: String?
    public let side: ControlSide
    public let input: ControlInput
    public let gestures: [ControlGesture]
    public let allowedActions: [ButtonAction]
    public let defaultActions: [ControlGesture: ButtonAction]
    public let presets: [ButtonPresetOption]?
    public let defaultPresetID: String?
    public let isFromDevice: Bool

    public var id: String { keyID ?? "\(side.rawValue).\(input.rawValue)" }

    public init(
        keyID: String? = nil,
        side: ControlSide,
        input: ControlInput,
        gestures: [ControlGesture],
        allowedActions: [ButtonAction],
        defaultActions: [ControlGesture: ButtonAction] = [:],
        presets: [ButtonPresetOption]? = nil,
        defaultPresetID: String? = nil,
        isFromDevice: Bool = false
    ) {
        self.keyID = keyID
        self.side = side
        self.input = input
        self.gestures = gestures
        self.allowedActions = allowedActions
        self.defaultActions = defaultActions
        self.presets = presets
        self.defaultPresetID = defaultPresetID
        self.isFromDevice = isFromDevice
    }

    public func allows(_ action: ButtonAction) -> Bool {
        if allowedActions.contains(action) { return true }
        if let presets {
            return presets.contains { preset in
                preset.customizableGestures.contains { $0.allows(action) }
            }
        }
        return false
    }

    public func allowsPreset(_ presetID: String) -> Bool {
        presets?.contains { $0.id == presetID } ?? false
    }

    public func defaultAction(for gesture: ControlGesture) -> ButtonAction? {
        defaultActions[gesture]
    }
}

/// Inline status for a hardware write that requires read-back confirmation.
public enum ControlWriteState: Hashable, Sendable {
    case idle
    case applying
    case confirmed
    case rejected(String)

    public var label: String? {
        switch self {
        case .idle: nil
        case .applying: "Applying…"
        case .confirmed: "Confirmed"
        case .rejected: "Rejected"
        }
    }
}
