import Foundation

/// The same named sound on every headphone and earphone. Each profile is a smooth target curve (cookbook shelves and bells,
/// see `EqualizerMath`); a device gets that curve read at its own band frequencies, so "Vocal" means the same thing on a
/// 6-band realme, a 10-band JBL or a 5-band Sony. If the curve would pass the device's limits, the whole curve is scaled
/// down so its shape survives instead of clipping one band.
///
/// ponytail: reading the curve at band centres ignores how much neighbouring bands overlap, so the device's real curve can
/// run slightly stronger than the target. Fit band gains by least squares if that ever matters by ear.
public struct SoundProfile: Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let help: String
    let shape: [EqualizerMath.Band]

    public static let all: [SoundProfile] = [
        SoundProfile(id: "flat", title: "Flat", help: "No change: the headphone's own tuning", shape: []),
        SoundProfile(id: "bass", title: "Bass", help: "More low end below 100 Hz, mids untouched", shape: [
            .init(frequencyHz: 105, gainDb: 6, q: 0.7, type: .lowShelf),
        ]),
        SoundProfile(id: "warm", title: "Warm", help: "Fuller lows, softer highs: easy for long sessions", shape: [
            .init(frequencyHz: 200, gainDb: 3, q: 0.7, type: .lowShelf),
            .init(frequencyHz: 6000, gainDb: -2, q: 0.7, type: .highShelf),
        ]),
        SoundProfile(id: "vocal", title: "Vocal", help: "Voices forward: podcasts, calls, singers", shape: [
            .init(frequencyHz: 150, gainDb: -2, q: 0.7, type: .lowShelf),
            .init(frequencyHz: 2500, gainDb: 3, q: 0.9, type: .peaking),
        ]),
        SoundProfile(id: "bright", title: "Bright", help: "More air and detail above 5 kHz", shape: [
            .init(frequencyHz: 5000, gainDb: 4, q: 0.7, type: .highShelf),
        ]),
    ]

    /// Gains for bands at `frequencies`, scaled to fit `range` as a whole, rounded to `step`.
    public func gains(at frequencies: [Double], range: ClosedRange<Double>, step: Double) -> [Double] {
        let raw = frequencies.map { EqualizerMath.responseDb(at: $0, bands: shape) }
        let fit = raw.reduce(1.0) { factor, g in
            let limit = g > 0 ? range.upperBound : -range.lowerBound
            return g == 0 || limit <= 0 ? factor : min(factor, limit / abs(g))
        }
        let s = step > 0 ? step : 1
        return raw.map { min(max(($0 * fit / s).rounded() * s, range.lowerBound), range.upperBound) }
    }

    /// The profile these gains came from, if any (so its chip shows as selected).
    public static func matching(_ gains: [Double], at frequencies: [Double], range: ClosedRange<Double>, step: Double) -> SoundProfile? {
        all.first { profile in
            let target = profile.gains(at: frequencies, range: range, step: step)
            return target.count == gains.count && zip(target, gains).allSatisfy { abs($0 - $1) < max(step, 0.1) / 2 }
        }
    }
}
