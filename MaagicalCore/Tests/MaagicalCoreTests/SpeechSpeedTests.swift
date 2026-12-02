import Foundation
import Testing
@testable import MaagicalCore

@Suite("SpeechSpeed")
struct SpeechSpeedTests {
    @Test func clampsBoundsAndSnapsWithoutFloatDrift() {
        #expect(SpeechSpeed.clamp(0.1) == 0.7)
        #expect(SpeechSpeed.clamp(3.0) == 2.0)
        #expect(SpeechSpeed.clamp(0.84) == 0.85)
        #expect(SpeechSpeed.clamp(1.14) == 1.15)
        #expect(SpeechSpeed.clamp(1.36) == 1.35)
        #expect(SpeechSpeed.clamp(1.97) == 1.95)
        #expect(SpeechSpeed.clamp(1.0) == 1.0)
    }

    @Test func steppedMovesWithinRange() {
        #expect(SpeechSpeed.stepped(1.0, by: SpeechSpeed.buttonStep) == 1.1)
        #expect(SpeechSpeed.stepped(1.0, by: -SpeechSpeed.buttonStep) == 0.9)
        #expect(SpeechSpeed.stepped(1.0, by: SpeechSpeed.step) == 1.05)
        #expect(SpeechSpeed.stepped(0.7, by: -SpeechSpeed.buttonStep) == 0.7)
        #expect(SpeechSpeed.stepped(2.0, by: SpeechSpeed.buttonStep) == 2.0)
    }

    @Test func boundaryHelpersAndFormatting() {
        #expect(SpeechSpeed.isDefault(1.0))
        #expect(!SpeechSpeed.isDefault(1.05))
        #expect(!SpeechSpeed.canDecrease(0.7))
        #expect(SpeechSpeed.canDecrease(0.75))
        #expect(!SpeechSpeed.canIncrease(2.0))
        #expect(SpeechSpeed.canIncrease(1.95))
        #expect(SpeechSpeed.format(1.0) == "1.00×")
        #expect(SpeechSpeed.format(1.25) == "1.25×")
        #expect(SpeechSpeed.format(0.7) == "0.70×")
        #expect(SpeechSpeed.format(2.4) == "2.00×")
    }
}
