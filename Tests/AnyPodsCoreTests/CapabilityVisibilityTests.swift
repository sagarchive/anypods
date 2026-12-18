import Testing
@testable import AnyPodsCore

struct CapabilityVisibilityTests {
    @Test func experimentalFeaturesAreHiddenFromNormalControls() {
        let capabilities = HeadphoneCapabilities(features: [
            FeatureSupport(.noiseControl, confidence: .hardwareVerified),
            FeatureSupport(.transparency, confidence: .protocolKnown),
            FeatureSupport(.gestureConfiguration, confidence: .experimental),
            FeatureSupport(.firmwareUpdate, confidence: .unsupported)
        ])
        #expect(Set(capabilities.userVisibleFeatures) == [.noiseControl, .transparency])
    }

    @Test func batteryValuesAreClampedToPercentageRange() {
        let battery = BatterySnapshot(left: -4, right: 140, caseLevel: 55)
        #expect(battery.left == 0)
        #expect(battery.right == 100)
        #expect(battery.caseLevel == 55)
    }
}
