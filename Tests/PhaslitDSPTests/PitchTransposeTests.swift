import Foundation
import Testing

@testable import PhaslitDSP

@Suite("PitchTranspose Tests")
struct PitchTransposeTests {
    @Test("Exposes constants, default zero, and ±12 boundary properties")
    func constantsDefaultsAndBoundaries() {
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

    struct ClampingCase: Sendable, CustomTestStringConvertible {
        let label: String
        let input: Int
        let expected: Int

        var testDescription: String { label }
    }

    @Test(
        "Clamps out-of-range semitone inputs to ±12",
        arguments: [
            ClampingCase(label: "-13 -> -12", input: -13, expected: -12),
            ClampingCase(label: "-100 -> -12", input: -100, expected: -12),
            ClampingCase(label: "Int.min -> -12", input: Int.min, expected: -12),
            ClampingCase(label: "13 -> 12", input: 13, expected: 12),
            ClampingCase(label: "999 -> 12", input: 999, expected: 12),
            ClampingCase(label: "Int.max -> 12", input: Int.max, expected: 12),
        ]
    )
    func clampsSemitoneInputs(testCase: ClampingCase) {
        // When
        let transpose = PitchTranspose(semitones: testCase.input)

        // Then
        #expect(transpose.semitones == testCase.expected)
        #expect(PitchTranspose.clamped(testCase.input) == testCase.expected)
    }

    @Test(
        "Converts in-range semitones to cents and equal-temperament frequency ratios accurately",
        arguments: Array(PitchTranspose.semitoneRange)
    )
    func centsAndFrequencyRatios(semitones: Int) {
        // When
        let value = PitchTranspose(semitones: semitones)
        let expectedRatio = pow(2.0, Double(semitones) / 12.0)

        // Then
        #expect(value.semitones == semitones)
        #expect(value.cents == Float(semitones) * 100.0)
        #expect(PitchTranspose.cents(forSemitones: semitones) == value.cents)
        #expect(PitchTranspose.isDefault(semitones) == (semitones == 0))
        #expect(abs(value.frequencyRatio - expectedRatio) < 1e-12)
        #expect(abs(PitchTranspose.frequencyRatio(forSemitones: semitones) - expectedRatio) < 1e-12)
    }

    @Test(
        "Static conversion helpers clamp out-of-range inputs before converting",
        arguments: [
            (-24, -12, Float(-1_200.0), 0.5),
            (24, 12, Float(1_200.0), 2.0),
        ]
    )
    func staticHelpersClampOutOfRangeInputs(
        input: Int,
        expectedClamped: Int,
        expectedCents: Float,
        expectedRatio: Double
    ) {
        #expect(PitchTranspose.clamped(input) == expectedClamped)
        #expect(PitchTranspose.cents(forSemitones: input) == expectedCents)
        #expect(abs(PitchTranspose.frequencyRatio(forSemitones: input) - expectedRatio) < 1e-12)
    }

    struct SteppingCase: Sendable, CustomTestStringConvertible {
        let label: String
        let start: Int
        let delta: Int
        let expected: Int

        var testDescription: String { label }
    }

    @Test(
        "Steps by positive, negative, and extreme deltas without overflow",
        arguments: [
            SteppingCase(label: "0 + 1 -> 1", start: 0, delta: 1, expected: 1),
            SteppingCase(label: "0 - 1 -> -1", start: 0, delta: -1, expected: -1),
            SteppingCase(label: "11 + 1 -> 12", start: 11, delta: 1, expected: 12),
            SteppingCase(label: "12 + 1 -> 12 (clamped)", start: 12, delta: 1, expected: 12),
            SteppingCase(label: "-11 - 1 -> -12", start: -11, delta: -1, expected: -12),
            SteppingCase(label: "-12 - 1 -> -12 (clamped)", start: -12, delta: -1, expected: -12),
            SteppingCase(label: "5 + Int.max -> 12 (overflow guard)", start: 5, delta: Int.max, expected: 12),
            SteppingCase(label: "-5 + Int.min -> -12 (overflow guard)", start: -5, delta: Int.min, expected: -12),
            SteppingCase(label: "10 + Int.max -> 12", start: 10, delta: Int.max, expected: 12),
            SteppingCase(label: "-10 + Int.min -> -12", start: -10, delta: Int.min, expected: -12),
        ]
    )
    func steppingHandlesBoundsAndOverflow(testCase: SteppingCase) {
        // Given
        let start = PitchTranspose(semitones: testCase.start)

        // When
        let stepped = start.stepped(by: testCase.delta)
        let staticStepped = PitchTranspose.stepped(testCase.start, by: testCase.delta)

        // Then
        #expect(stepped == PitchTranspose(semitones: testCase.expected))
        #expect(staticStepped == testCase.expected)
    }

    @Test("Orders PitchTranspose values monotonically via Comparable")
    func comparableOrdering() {
        #expect(PitchTranspose(semitones: -2) < PitchTranspose(semitones: -1))
        #expect(PitchTranspose(semitones: -1) < PitchTranspose.zero)
        #expect(PitchTranspose.zero < PitchTranspose(semitones: 1))
    }
}
