import Foundation

/// What kind of card a popup is. The app maps its own reasons onto these so the rules below stay testable.
public enum PopupKind: Sendable, Equatable {
    case nearby, caseOpened, connected, modeChanged, ultChanged, sceneApplied, lowBattery, manual
}

public enum PopupAdmission: Sendable, Equatable { case show, morph, drop }

/// One card per device, like AirPods. A card that is already on screen becomes the next step (case opened, then
/// connected) instead of a second card stacking up, and the reads that follow a connect never get a card of their own.
public enum PopupPolicy {
    public static func admit(visible: PopupKind?, visibleDevice: String?,
                             incoming: PopupKind, incomingDevice: String?,
                             userInitiated: Bool) -> PopupAdmission {
        guard let visible else { return .show }
        let same = sameDevice(visibleDevice, incomingDevice)
        switch (visible, incoming) {
        case (.caseOpened, .connected) where same, (.nearby, .connected) where same: return .morph
        case (.connected, .connected) where same, (.connected, .caseOpened) where same, (.caseOpened, .caseOpened) where same: return .drop
        case (.caseOpened, .modeChanged), (.caseOpened, .ultChanged),
             (.nearby, .modeChanged), (.nearby, .ultChanged),
             (.connected, .modeChanged), (.connected, .ultChanged):
            return userInitiated ? .show : .drop   // the live card already shows the current mode
        default: return .show
        }
    }

    public static func sameDevice(_ a: String?, _ b: String?) -> Bool {
        guard let a = a?.lowercased(), let b = b?.lowercased(), !a.isEmpty else { return false }
        return a == b
    }
}
