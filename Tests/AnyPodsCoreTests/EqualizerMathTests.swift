import Foundation
import Testing
@testable import AnyPodsCore

@Suite struct EqualizerMathTests {
    @Test func aBellReachesItsGainAtTheCentreAndNothingFarAway() {
        let band = EqualizerMath.Band(frequencyHz: 1000, gainDb: 6, q: 1.0)
        #expect(abs(EqualizerMath.responseDb(of: band, at: 1000) - 6) < 0.01)
        #expect(abs(EqualizerMath.responseDb(of: band, at: 20)) < 0.2)
        #expect(abs(EqualizerMath.responseDb(of: band, at: 20_000)) < 0.2)
        let cut = EqualizerMath.Band(frequencyHz: 250, gainDb: -4, q: 2)
        #expect(abs(EqualizerMath.responseDb(of: cut, at: 250) + 4) < 0.01)
    }

    @Test func aBellIsSymmetricOnALogAxisAndNarrowerWithHigherQ() {
        let wide = EqualizerMath.Band(frequencyHz: 1000, gainDb: 6, q: 0.7)
        let narrow = EqualizerMath.Band(frequencyHz: 1000, gainDb: 6, q: 4)
        #expect(abs(EqualizerMath.responseDb(of: wide, at: 500) - EqualizerMath.responseDb(of: wide, at: 2000)) < 0.05)
        #expect(EqualizerMath.responseDb(of: narrow, at: 2000) < EqualizerMath.responseDb(of: wide, at: 2000))
    }

    @Test func shelvesReachTheirGainOnTheirOwnSideOnly() {
        let low = EqualizerMath.Band(frequencyHz: 200, gainDb: 5, q: 0.7, type: .lowShelf)
        #expect(abs(EqualizerMath.responseDb(of: low, at: 20) - 5) < 0.2)
        #expect(abs(EqualizerMath.responseDb(of: low, at: 20_000)) < 0.2)
        let high = EqualizerMath.Band(frequencyHz: 8000, gainDb: -3, q: 0.7, type: .highShelf)
        #expect(abs(EqualizerMath.responseDb(of: high, at: 20_000) + 3) < 0.2)
        #expect(abs(EqualizerMath.responseDb(of: high, at: 20)) < 0.2)
    }

    @Test func flatBandsGiveAFlatCurveAndNoBoost() {
        let bands = [62.0, 250, 1000, 4000].map { EqualizerMath.Band(frequencyHz: $0, gainDb: 0, q: 1) }
        #expect(EqualizerMath.curve(bands: bands).allSatisfy { $0.db == 0 })
        #expect(EqualizerMath.peakBoostDb(bands: bands) == 0)
        #expect(EqualizerMath.peakBoostDb(bands: [.init(frequencyHz: 1000, gainDb: -6, q: 1)]) == 0)   // cuts are not a clipping risk
        #expect(EqualizerMath.peakBoostDb(bands: [.init(frequencyHz: 1000, gainDb: 6, q: 1)]) > 5.9)
    }

    @Test func logAxisRoundTripsAndLabelsParse() {
        #expect(abs(EqualizerMath.frequency(atFraction: EqualizerMath.fraction(forFrequency: 1000)) - 1000) < 0.001)
        #expect(EqualizerMath.fraction(forFrequency: 20) == 0 && EqualizerMath.fraction(forFrequency: 20_000) == 1)
        #expect(EqualizerMath.frequency(fromLabel: "62 Hz") == 62)
        #expect(EqualizerMath.frequency(fromLabel: "1.5 kHz") == 1500)
        #expect(EqualizerMath.frequency(fromLabel: "16 kHz") == 16000)
        #expect(EqualizerMath.frequency(fromLabel: "Clear Bass") == nil)
    }

    @Test func estimatedQMatchesBandSpacing() {
        // Two-octave spacing (62...16k in 6 bands is about 1.6 octaves) gives a wide bell; tighter spacing gives a higher Q.
        let wide = EqualizerMath.estimatedQ(forFrequencies: [62, 250, 1000, 4000, 8000, 16000])
        let tight = EqualizerMath.estimatedQ(forFrequencies: [100, 141, 200, 282, 400])
        #expect(wide > 0.5 && wide < 1.2)
        #expect(tight > wide)
    }
}

@Suite struct EqualizerCurveThroughTests {
    @Test func theCurvePassesThroughEveryBandAndNeverOvershoots() {
        let pts: [(hz: Double, db: Double)] = [(62, 5), (250, 3), (1000, 0), (4000, -2), (8000, 1), (16000, 4)]
        let curve = EqualizerMath.curve(through: pts, points: 400)
        for p in pts {
            let near = curve.min { abs(log2($0.hz / p.hz)) < abs(log2($1.hz / p.hz)) }!
            #expect(abs(near.db - p.db) < 0.3)                           // through the dot, not near it
        }
        #expect(curve.allSatisfy { $0.db <= 5.001 && $0.db >= -2.001 })  // monotone: no bump past the highest or lowest band
        #expect(curve.first!.db == 5 && curve.last!.db == 4)            // flat beyond the end bands
    }
}
