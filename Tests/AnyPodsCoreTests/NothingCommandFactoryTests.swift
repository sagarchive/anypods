import Testing
import Foundation
@testable import AnyPodsCore

struct NothingCommandFactoryTests {
    @Test func transparencyCommandUsesDocumentedSetCommandAndPayload() {
        let frame = NothingCommandFactory.setNoiseControl(.transparency)
        #expect(frame.command == 0xF00F)
        #expect([UInt8](frame.payload) == [0x01, 0x07, 0x00])
    }

    @Test func ancStrengthValuesAreDistinctAndDocumented() {
        #expect(NothingCommandFactory.setNoiseControl(.noiseCancellation(.high)).payload == Data([0x01, 0x01, 0x00]))
        #expect(NothingCommandFactory.setNoiseControl(.noiseCancellation(.mid)).payload == Data([0x01, 0x02, 0x00]))
        #expect(NothingCommandFactory.setNoiseControl(.noiseCancellation(.low)).payload == Data([0x01, 0x03, 0x00]))
        #expect(NothingCommandFactory.setNoiseControl(.noiseCancellation(.adaptive)).payload == Data([0x01, 0x04, 0x00]))
        #expect(NothingCommandFactory.setNoiseControl(.off).payload == Data([0x01, 0x05, 0x00]))
    }

    @Test func modelProfilesDoNotAssumeOneChannelForAllNothingDevices() {
        #expect(NothingModelProfile.resolve(reportedName: "CMF Headphone Pro").rfcommChannelCandidates == [28])
        #expect(NothingModelProfile.resolve(reportedName: "Nothing Ear (a)").rfcommChannelCandidates == [15])
        #expect(NothingModelProfile.resolve(reportedName: "CMF Buds 2").rfcommChannelCandidates == [16])
        #expect(NothingModelProfile.resolve(reportedName: "Unknown Nothing Device").rfcommChannelCandidates == [15, 28])
    }
}
