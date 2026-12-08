import Foundation
import Testing

@testable import PhaslitDSP

@Suite("PitchTranspose Tests")
struct PitchTransposeTests {
    @Test("Initializes with default zero and clamps values to ±12 semitones")
    func clampingAndDefaults() {
        #expect(PitchTranspose.minSemitones == -12)
        #expect(PitchTranspose.maxSemitones == 12)
        #expect(PitchTranspose.defaultSemitones == 0)
        #expect(PitchTranspose.stepSemitones == 1)
        #expect(PitchTranspose.semitoneRange == -12...12)
        #expect(PitchTranspose.centsPerSemitone == 100.0)

        let zero = PitchTranspose()
        #expect(zero == .zero)
        #expect(zero.semitones == 0)
        #expect(zero.isDefault)
        #expect(zero.cents == 0.0)
        #expect(abs(zero.frequencyRatio - 1.0) < 1e-12)
        #expect(zero.canDecrease)
        #expect(zero.canIncrease)

        #expect(PitchTranspose(semitones: -13).semitones == -12)
        #expect(PitchTranspose(semitones: -100).semitones == -12)
        #expect(PitchTranspose(semitones: Int.min).semitones == -12)
        #expect(PitchTranspose(semitones: 13).semitones == 12)
        #expect(PitchTranspose(semitones: 999).semitones == 12)
        #expect(PitchTranspose(semitones: Int.max).semitones == 12)

        let lowerBound = PitchTranspose(semitones: -12)
        #expect(!lowerBound.isDefault)
        #expect(!lowerBound.canDecrease)
        #expect(lowerBound.canIncrease)
        #expect(lowerBound.cents == -1_200.0)
        #expect(abs(lowerBound.frequencyRatio - 0.5) < 1e-12)

        let upperBound = PitchTranspose(semitones: 12)
        #expect(!upperBound.isDefault)
        #expect(upperBound.canDecrease)
        #expect(!upperBound.canIncrease)
        #expect(upperBound.cents == 1_200.0)
        #expect(abs(upperBound.frequencyRatio - 2.0) < 1e-12)
    }

    @Test("Converts semitones to cents and equal-temperament frequency ratios accurately")
    func centsAndFrequencyRatios() {
        for semitones in PitchTranspose.semitoneRange {
            let value = PitchTranspose(semitones: semitones)
            #expect(value.semitones == semitones)
            #expect(value.cents == Float(semitones) * 100.0)
            #expect(PitchTranspose.cents(forSemitones: semitones) == value.cents)
            #expect(PitchTranspose.isDefault(semitones) == (semitones == 0))

            let expectedRatio = pow(2.0, Double(semitones) / 12.0)
            #expect(abs(value.frequencyRatio - expectedRatio) < 1e-12)
            #expect(abs(PitchTranspose.frequencyRatio(forSemitones: semitones) - expectedRatio) < 1e-12)
        }

        // Static helpers clamp out-of-range inputs before converting.
        #expect(PitchTranspose.clamped(-20) == -12)
        #expect(PitchTranspose.clamped(20) == 12)
        #expect(PitchTranspose.cents(forSemitones: -24) == -1_200.0)
        #expect(PitchTranspose.cents(forSemitones: 24) == 1_200.0)
        #expect(abs(PitchTranspose.frequencyRatio(forSemitones: -24) - 0.5) < 1e-12)
        #expect(abs(PitchTranspose.frequencyRatio(forSemitones: 24) - 2.0) < 1e-12)
    }

    @Test("Steps by positive, negative, and extreme deltas without overflow")
    func steppingAndComparable() {
        #expect(PitchTranspose.zero.stepped(by: 1) == PitchTranspose(semitones: 1))
        #expect(PitchTranspose.zero.stepped(by: -1) == PitchTranspose(semitones: -1))
        #expect(PitchTranspose(semitones: 11).stepped(by: 1) == PitchTranspose(semitones: 12))
        #expect(PitchTranspose(semitones: 12).stepped(by: 1) == PitchTranspose(semitones: 12))
        #expect(PitchTranspose(semitones: -11).stepped(by: -1) == PitchTranspose(semitones: -12))
        #expect(PitchTranspose(semitones: -12).stepped(by: -1) == PitchTranspose(semitones: -12))

        // Overflow protection for Int.max / Int.min deltas.
        #expect(PitchTranspose(semitones: 5).stepped(by: Int.max) == PitchTranspose(semitones: 12))
        #expect(PitchTranspose(semitones: -5).stepped(by: Int.min) == PitchTranspose(semitones: -12))
        #expect(PitchTranspose.stepped(10, by: Int.max) == 12)
        #expect(PitchTranspose.stepped(-10, by: Int.min) == -12)

        // Comparable ordering.
        #expect(PitchTranspose(semitones: -2) < PitchTranspose(semitones: -1))
        #expect(PitchTranspose(semitones: -1) < PitchTranspose.zero)
        #expect(PitchTranspose.zero < PitchTranspose(semitones: 1))
    }
}
