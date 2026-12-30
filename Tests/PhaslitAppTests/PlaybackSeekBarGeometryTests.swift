import Foundation
import Testing

@testable import PhaslitApp

@Suite("PlaybackSeekBarGeometry Tests")
struct PlaybackSeekBarGeometryTests {
    struct FractionCase: Sendable, CustomTestStringConvertible {
        let label: String
        let time: TimeInterval
        let duration: TimeInterval
        let expected: Double

        var testDescription: String { label }
    }

    @Test(
        "Maps playback time to normalized fraction with clamping and guards",
        arguments: [
            FractionCase(label: "normal 30/120 -> 0.25", time: 30, duration: 120, expected: 0.25),
            FractionCase(label: "negative time clamps to 0", time: -5, duration: 120, expected: 0),
            FractionCase(label: "overflow time clamps to 1", time: 200, duration: 120, expected: 1),
            FractionCase(label: "zero duration -> 0", time: 10, duration: 0, expected: 0),
            FractionCase(label: "NaN time -> 0", time: .nan, duration: 120, expected: 0),
        ]
    )
    func mapsTimeToFraction(testCase: FractionCase) {
        // When
        let actual = PlaybackSeekBarGeometry.fraction(for: testCase.time, duration: testCase.duration)

        // Then
        #expect(actual == testCase.expected)
    }

    struct TimeForXCase: Sendable, CustomTestStringConvertible {
        let label: String
        let x: Double
        let width: Double
        let duration: TimeInterval
        let expected: TimeInterval

        var testDescription: String { label }
    }

    @Test(
        "Maps horizontal x coordinate to playback time with clamping and guards",
        arguments: [
            TimeForXCase(label: "normal x=50/200 -> 25s", x: 50, width: 200, duration: 100, expected: 25),
            TimeForXCase(label: "negative x clamps to 0", x: -20, width: 200, duration: 100, expected: 0),
            TimeForXCase(label: "overflow x clamps to duration", x: 250, width: 200, duration: 100, expected: 100),
            TimeForXCase(label: "zero width -> 0", x: 50, width: 0, duration: 100, expected: 0),
        ]
    )
    func mapsXToTime(testCase: TimeForXCase) {
        // When
        let actual = PlaybackSeekBarGeometry.time(forX: testCase.x, width: testCase.width, duration: testCase.duration)

        // Then
        #expect(actual == testCase.expected)
    }

    @Test("Maps playback time to proportional x position")
    func mapsTimeToXPosition() {
        let x = PlaybackSeekBarGeometry.xPosition(for: 25, width: 200, duration: 100)
        #expect(x == 50)
    }

    struct InvalidLoopSegmentCase: Sendable, CustomTestStringConvertible {
        let label: String
        let pointA: TimeInterval?
        let pointB: TimeInterval?

        var testDescription: String { label }
    }

    @Test(
        "Returns nil loop segment for missing, zero-width, or inverted endpoints",
        arguments: [
            InvalidLoopSegmentCase(label: "missing pointA", pointA: nil, pointB: 20),
            InvalidLoopSegmentCase(label: "missing pointB", pointA: 20, pointB: nil),
            InvalidLoopSegmentCase(label: "equal endpoints", pointA: 40, pointB: 40),
            InvalidLoopSegmentCase(label: "inverted endpoints", pointA: 50, pointB: 30),
        ]
    )
    func rejectsInvalidLoopSegments(testCase: InvalidLoopSegmentCase) {
        // When
        let segment = PlaybackSeekBarGeometry.loopSegment(
            pointA: testCase.pointA,
            pointB: testCase.pointB,
            width: 200,
            duration: 100
        )

        // Then
        #expect(segment == nil)
    }

    @Test("Maps valid A-B loop ranges to proportional segments with minimum 2 pt visibility")
    func mapsValidLoopSegments() throws {
        // Valid A-B range maps directly to proportional x and width.
        let segment = try #require(
            PlaybackSeekBarGeometry.loopSegment(pointA: 25, pointB: 75, width: 200, duration: 100)
        )
        #expect(segment.x == 50)
        #expect(segment.width == 100)

        // Very narrow valid range stays visible with minimum width of 2 pt.
        let narrow = try #require(
            PlaybackSeekBarGeometry.loopSegment(pointA: 10, pointB: 10.05, width: 200, duration: 1_000)
        )
        #expect(narrow.width >= 2)
    }
}
