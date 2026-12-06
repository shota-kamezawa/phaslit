import Foundation
import Testing

@testable import PhaslitApp

@Suite("PlaybackSeekBarGeometry Tests")
struct PlaybackSeekBarGeometryTests {
    @Test("PlaybackSeekBarGeometry maps times, x coordinates, and A-B highlight segments accurately")
    func seekBarGeometryMapping() throws {
        #expect(PlaybackSeekBarGeometry.fraction(for: 30, duration: 120) == 0.25)
        #expect(PlaybackSeekBarGeometry.fraction(for: -5, duration: 120) == 0)
        #expect(PlaybackSeekBarGeometry.fraction(for: 200, duration: 120) == 1)
        #expect(PlaybackSeekBarGeometry.fraction(for: 10, duration: 0) == 0)
        #expect(PlaybackSeekBarGeometry.fraction(for: .nan, duration: 120) == 0)

        #expect(PlaybackSeekBarGeometry.time(forX: 50, width: 200, duration: 100) == 25)
        #expect(PlaybackSeekBarGeometry.time(forX: -20, width: 200, duration: 100) == 0)
        #expect(PlaybackSeekBarGeometry.time(forX: 250, width: 200, duration: 100) == 100)
        #expect(PlaybackSeekBarGeometry.time(forX: 50, width: 0, duration: 100) == 0)

        #expect(PlaybackSeekBarGeometry.xPosition(for: 25, width: 200, duration: 100) == 50)

        // Missing or inverted endpoints produce no segment.
        #expect(PlaybackSeekBarGeometry.loopSegment(pointA: nil, pointB: 20, width: 200, duration: 100) == nil)
        #expect(PlaybackSeekBarGeometry.loopSegment(pointA: 20, pointB: nil, width: 200, duration: 100) == nil)
        #expect(PlaybackSeekBarGeometry.loopSegment(pointA: 40, pointB: 40, width: 200, duration: 100) == nil)
        #expect(PlaybackSeekBarGeometry.loopSegment(pointA: 50, pointB: 30, width: 200, duration: 100) == nil)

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
