import Testing
@testable import AnyPodsCore

@Suite struct ButtonControlWordingTests {
    @Test func gesturesUseTheVerbOfTheSurface() {
        #expect(ControlGesture.doubleTap.title(on: .pinchStem) == "Double pinch")
        #expect(ControlGesture.hold.title(on: .pinchStem) == "Pinch & hold")
        #expect(ControlGesture.tripleTap.title(on: .button) == "Triple press")
        #expect(ControlGesture.hold.title(on: .button) == "Press & hold")
        #expect(ControlGesture.hold.title(on: .touchSurface) == "Touch & hold")
        #expect(ControlGesture.doubleTap.title(on: .touchSurface) == "Double tap")
        #expect(ControlGesture.swipeUp.title(on: .pinchStem) == "Swipe up")
    }
}
