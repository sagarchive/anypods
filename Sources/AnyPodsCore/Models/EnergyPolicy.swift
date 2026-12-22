/// When the app is allowed to spend power. Kept as pure functions so the rules are tested, not remembered.
public enum EnergyPolicy {
    /// Listen for headphone adverts (case-open and pairing cards) only when a card could actually be shown: pop-ups are
    /// on, no headphone or earbud is already connected, and the Mac is awake, lit and not in Low Power Mode.
    public static func shouldListenForAdverts(popupsOn: Bool, headphonesConnected: Bool, asleep: Bool, screenAsleep: Bool, lowPower: Bool) -> Bool {
        popupsOn && !headphonesConnected && !asleep && !screenAsleep && !lowPower
    }

    /// Longest wait between control-channel retries. After it the app stops retrying until something happens
    /// (a connect, wake, or the user opening the panel): a headset whose channel is held elsewhere stays held.
    public static let longestRetry: Double = 60

    /// Seconds before the next retry, or `nil` to stop. 3, 6, 12, 24, 48, then nothing.
    public static func retryWait(_ delay: Double) -> Double? { delay <= longestRetry ? delay : nil }

    /// Automatic searches for a headset in pairing mode (a Bluetooth inquiry is the costliest thing the radio does).
    /// The gap doubles each time one stays around, up to 10 minutes, and starts over after 20 quiet minutes.
    public static func inquiryGap(current: Double, sinceLast: Double) -> (mayStart: Bool, nextGap: Double) {
        let gap = sinceLast > 1200 ? 25 : current
        guard sinceLast > gap else { return (false, gap) }
        return (true, min(gap * 2, 600))
    }
}
