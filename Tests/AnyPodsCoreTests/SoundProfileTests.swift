import Testing
@testable import AnyPodsCore

@Suite struct SoundProfileTests {
    private let realme = [62.0, 250, 1000, 4000, 8000, 16000]   // Buds Air 5 Pro fixed bands, ±6 dB, 1 dB steps

    private func profile(_ id: String) throws -> SoundProfile { try #require(SoundProfile.all.first { $0.id == id }) }

    @Test func eachProfileKeepsItsShapeOnAFixedBandEarbud() throws {
        #expect(try profile("flat").gains(at: realme, range: -6...6, step: 1) == [0, 0, 0, 0, 0, 0])
        let bass = try profile("bass").gains(at: realme, range: -6...6, step: 1)
        #expect(bass[0] >= 4 && bass[2] == 0 && bass[5] == 0)                 // lows up, mids and highs untouched
        let bright = try profile("bright").gains(at: realme, range: -6...6, step: 1)
        #expect(bright[0] == 0 && bright[4] >= 2 && bright[5] >= bright[3])   // only the top rises
        let vocal = try profile("vocal").gains(at: realme, range: -6...6, step: 1)
        #expect(vocal[3] > 0 && vocal[0] < 0)                                  // presence up, rumble down
    }

    @Test func aCurveTooBigForTheDeviceIsScaledNotClipped() throws {
        let full = try profile("bass").gains(at: realme, range: -6...6, step: 0.1)
        let narrow = try profile("bass").gains(at: realme, range: -2...2, step: 0.1)
        #expect(narrow.allSatisfy { (-2...2).contains($0) })
        #expect(narrow[0] == 2)                                               // the biggest band lands on the limit
        #expect(narrow[1] > 0 && narrow[1] < 2)                               // the rest shrinks with it, shape kept
        #expect(abs(narrow[1] / narrow[0] - full[1] / full[0]) < 0.1)
    }

    @Test func gainsMapBackToTheirProfile() throws {
        let warm = try profile("warm").gains(at: realme, range: -6...6, step: 1)
        #expect(SoundProfile.matching(warm, at: realme, range: -6...6, step: 1)?.id == "warm")
        #expect(SoundProfile.matching([1, 0, 0, 0, 0, 3], at: realme, range: -6...6, step: 1) == nil)
    }
}
