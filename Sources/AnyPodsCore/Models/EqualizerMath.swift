import Foundation

/// Frequency-response maths for the equalizer graph. Pure functions, no UI.
/// Filters are the analogue prototypes behind the well-known "audio EQ cookbook" shapes (bell, low shelf, high shelf).
/// Low-pass and high-pass bands are not drawn (they contribute 0 dB here).
public enum EqualizerMath {
    public struct Band: Sendable, Equatable {
        public var frequencyHz: Double
        public var gainDb: Double
        public var q: Double
        public var type: PEQFilterType

        public init(frequencyHz: Double, gainDb: Double, q: Double, type: PEQFilterType = .peaking) {
            self.frequencyHz = frequencyHz
            self.gainDb = gainDb
            self.q = q
            self.type = type
        }
    }

    /// |a s^2 + b s + c|^2 at s = jw.
    private static func mag2(_ a: Double, _ b: Double, _ c: Double, _ w: Double) -> Double {
        let re = c - a * w * w, im = b * w
        return re * re + im * im
    }

    /// Response in dB of one band at `hz`.
    public static func responseDb(of band: Band, at hz: Double) -> Double {
        guard band.frequencyHz > 0, band.q > 0, hz > 0, band.gainDb != 0 else { return 0 }
        let a = pow(10, band.gainDb / 40), w = hz / band.frequencyHz, q = band.q
        switch band.type {
        case .peaking:
            return 10 * log10(mag2(1, a / q, 1, w) / mag2(1, 1 / (a * q), 1, w))
        case .lowShelf:
            let s = sqrt(a) / q
            return 10 * log10(a * a * mag2(1, s, a, w) / mag2(a, s, 1, w))
        case .highShelf:
            let s = sqrt(a) / q
            return 10 * log10(a * a * mag2(a, s, 1, w) / mag2(1, s, a, w))
        case .lowPass, .highPass:
            return 0
        }
    }

    public static func responseDb(at hz: Double, bands: [Band]) -> Double {
        bands.reduce(0) { $0 + responseDb(of: $1, at: hz) }
    }

    /// Log-spaced samples of the combined response from `minHz` to `maxHz`.
    public static func curve(bands: [Band], minHz: Double = 20, maxHz: Double = 20_000, points: Int = 160) -> [(hz: Double, db: Double)] {
        guard points > 1 else { return [] }
        return (0..<points).map { i in
            let hz = frequency(atFraction: Double(i) / Double(points - 1), minHz: minHz, maxHz: maxHz)
            return (hz, responseDb(at: hz, bands: bands))
        }
    }

    /// A smooth curve through fixed-band points (monotone cubic in log frequency, Fritsch-Carlson), flat beyond the end bands.
    /// For fixed-band devices the real filter widths are unknown, so the curve goes exactly through each band's gain instead
    /// of summing guessed bells that miss their own dots; monotone means no overshoot between bands.
    public static func curve(through points: [(hz: Double, db: Double)], minHz: Double = 20, maxHz: Double = 20_000,
                             points count: Int = 160) -> [(hz: Double, db: Double)] {
        let p = points.filter { $0.hz > 0 }.sorted { $0.hz < $1.hz }
        guard count > 1, let first = p.first, let last = p.last else { return [] }
        let x = p.map { log2($0.hz) }, y = p.map(\.db), n = p.count
        var m = [Double](repeating: 0, count: n)
        if n > 1 {
            // In steps on purpose: as one expression, Swift 6.1 gives up on type-checking it and CI fails to build.
            let d: [Double] = (0..<(n - 1)).map { i in
                let rise = y[i + 1] - y[i], run = x[i + 1] - x[i]
                return rise / max(run, 1e-9)
            }
            m[0] = d[0]; m[n - 1] = d[n - 2]
            for k in 1..<(n - 1) { m[k] = d[k - 1] * d[k] <= 0 ? 0 : (d[k - 1] + d[k]) / 2 }
            for k in 0..<(n - 1) {
                if d[k] == 0 { m[k] = 0; m[k + 1] = 0; continue }
                let a = m[k] / d[k], b = m[k + 1] / d[k], s = a * a + b * b
                if s > 9 { let t = 3 / s.squareRoot(); m[k] = t * a * d[k]; m[k + 1] = t * b * d[k] }
            }
        }
        func value(_ hz: Double) -> Double {
            let lx = log2(hz)
            if lx <= x[0] { return first.db }
            if lx >= x[n - 1] { return last.db }
            let k = (0..<(n - 1)).first { lx <= x[$0 + 1] } ?? n - 2
            let h = x[k + 1] - x[k], t = (lx - x[k]) / h, t2 = t * t, t3 = t2 * t
            return (2 * t3 - 3 * t2 + 1) * y[k] + (t3 - 2 * t2 + t) * h * m[k] + (-2 * t3 + 3 * t2) * y[k + 1] + (t3 - t2) * h * m[k + 1]
        }
        return (0..<count).map { i in
            let hz = frequency(atFraction: Double(i) / Double(count - 1), minHz: minHz, maxHz: maxHz)
            return (hz, value(hz))
        }
    }

    /// Largest boost of the combined response (never below 0). Boosts above 0 dB can clip loud tracks.
    public static func peakBoostDb(bands: [Band]) -> Double {
        max(0, curve(bands: bands, points: 240).map(\.db).max() ?? 0)
    }

    /// Position on a log axis: 0 at `minHz`, 1 at `maxHz`.
    public static func fraction(forFrequency hz: Double, minHz: Double = 20, maxHz: Double = 20_000) -> Double {
        guard hz > 0, minHz > 0, maxHz > minHz else { return 0 }
        return min(max(log(hz / minHz) / log(maxHz / minHz), 0), 1)
    }

    public static func frequency(atFraction x: Double, minHz: Double = 20, maxHz: Double = 20_000) -> Double {
        minHz * pow(maxHz / minHz, min(max(x, 0), 1))
    }

    /// Centre frequency from a band label such as "62 Hz" or "1.5 kHz". Labels without a number ("Clear Bass") give `nil`.
    public static func frequency(fromLabel label: String) -> Double? {
        let lower = label.lowercased()
        let digits = lower.filter { $0.isNumber || $0 == "." }
        guard !digits.isEmpty, let value = Double(digits) else { return nil }
        if lower.contains("khz") { return value * 1000 }
        if lower.contains("hz") { return value }
        return nil
    }

    /// Bell Q that makes neighbouring fixed bands just meet, from their spacing in octaves. Used only to draw an estimate for
    /// graphic equalizers whose real filter width is unknown.
    public static func estimatedQ(forFrequencies freqs: [Double]) -> Double {
        let sorted = freqs.filter { $0 > 0 }.sorted()
        guard sorted.count >= 2 else { return 1.0 }
        let octaves = (0..<sorted.count - 1).map { log2(sorted[$0 + 1] / sorted[$0]) }
        let bandwidth = max(octaves.reduce(0, +) / Double(octaves.count), 0.25)
        return min(max(pow(2, bandwidth / 2) / (pow(2, bandwidth) - 1), 0.3), 8)
    }
}
