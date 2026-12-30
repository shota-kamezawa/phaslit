import CoreGraphics
import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitApp

@Suite("SpatialMapCoordinateMapper Tests")
struct SpatialMapCoordinateMapperTests {
    private static let defaultPlotRect = CGRect(x: 30, y: 8, width: 360, height: 160)
    private static let bandPlotRect = CGRect(x: 20, y: 10, width: 200, height: 150)

    @Test(
        "Round-trips pan and x coordinates accurately",
        arguments: [-1.0 as Float, -0.45, 0.0, 0.35, 1.0]
    )
    func panRoundTrip(pan: Float) {
        // Given
        let mapper = SpatialMapCoordinateMapper()
        let plotRect = Self.defaultPlotRect

        // When
        let x = mapper.x(forPan: pan, in: plotRect)
        let roundTripped = mapper.pan(forX: x, in: plotRect)

        // Then
        #expect(abs(roundTripped - pan) < 1e-4)
    }

    struct PanGuardCase: Sendable, CustomTestStringConvertible {
        let label: String
        let x: CGFloat
        let expectedPan: Float

        var testDescription: String { label }
    }

    @Test(
        "Clamps out-of-bounds and non-finite x coordinates to valid pan values",
        arguments: [
            PanGuardCase(label: "left of plot -> -1.0", x: -20, expectedPan: -1.0),
            PanGuardCase(label: "right of plot -> +1.0", x: 440, expectedPan: 1.0),
            PanGuardCase(label: "NaN -> 0.0", x: .nan, expectedPan: 0.0),
        ]
    )
    func panClampingAndGuards(testCase: PanGuardCase) {
        // Given
        let mapper = SpatialMapCoordinateMapper()

        // When
        let actual = mapper.pan(forX: testCase.x, in: Self.defaultPlotRect)

        // Then
        #expect(actual == testCase.expectedPan)
    }

    @Test(
        "Round-trips logarithmic frequency and point coordinates accurately",
        arguments: [20.0 as Float, 80.0, 500.0, 2_000.0, 12_000.0, 20_000.0]
    )
    func frequencyAndPointRoundTrip(frequencyHz: Float) {
        // Given
        let mapper = SpatialMapCoordinateMapper()
        let plotRect = Self.defaultPlotRect

        // When
        let pt = mapper.point(pan: 0.2, frequencyHz: frequencyHz, in: plotRect)

        // Then
        #expect(abs(mapper.frequencyHz(forY: pt.y, in: plotRect) - frequencyHz) / frequencyHz < 1e-4)
        #expect(abs(mapper.pan(forX: pt.x, in: plotRect) - 0.2) < 1e-4)
    }

    struct FrequencyGuardCase: Sendable, CustomTestStringConvertible {
        let label: String
        let y: CGFloat
        let expectedFrequencyHz: Float

        var testDescription: String { label }
    }

    @Test(
        "Clamps out-of-bounds and non-finite y coordinates to valid frequencies",
        arguments: [
            FrequencyGuardCase(label: "NaN -> 20 Hz", y: .nan, expectedFrequencyHz: 20.0),
            FrequencyGuardCase(label: "above top -> 20 kHz", y: -32, expectedFrequencyHz: 20_000.0),
            FrequencyGuardCase(label: "below bottom -> 20 Hz", y: 208, expectedFrequencyHz: 20.0),
        ]
    )
    func frequencyClampingAndGuards(testCase: FrequencyGuardCase) {
        // Given
        let mapper = SpatialMapCoordinateMapper()

        // When
        let actual = mapper.frequencyHz(forY: testCase.y, in: Self.defaultPlotRect)

        // Then
        #expect(actual == testCase.expectedFrequencyHz)
    }

    @Test("Maps pan and logarithmic decade anchor coordinates accurately")
    func anchorCoordinates() {
        let mapper = SpatialMapCoordinateMapper()
        let plotRect = Self.defaultPlotRect

        #expect(abs(mapper.x(forPan: -1.0, in: plotRect) - plotRect.minX) < 1e-4)
        #expect(abs(mapper.x(forPan: 0.0, in: plotRect) - plotRect.midX) < 1e-4)
        #expect(abs(mapper.x(forPan: 1.0, in: plotRect) - plotRect.maxX) < 1e-4)

        #expect(abs(mapper.y(forFrequencyHz: 20.0, in: plotRect) - plotRect.maxY) < 1e-4)
        #expect(abs(mapper.y(forFrequencyHz: 20_000.0, in: plotRect) - plotRect.minY) < 1e-4)
        #expect(abs(mapper.y(forFrequencyHz: 200.0, in: plotRect) - (plotRect.maxY - plotRect.height / 3.0)) < 1e-3)
        let twoKExpectedY = plotRect.maxY - plotRect.height * 2.0 / 3.0
        #expect(abs(mapper.y(forFrequencyHz: 2_000.0, in: plotRect) - twoKExpectedY) < 1e-3)
    }

    struct TargetBandRectCase: Sendable, CustomTestStringConvertible {
        let label: String
        let parameters: SpatialParameters
        let expectedMinYHz: Float?
        let expectedMaxYHz: Float?
        let expectedMinPan: Float
        let expectedMaxPan: Float

        var testDescription: String { label }
    }

    @Test(
        "targetBandRect maps full-band, HPF-only, LPF-only, and bandpass configurations accurately",
        arguments: [
            TargetBandRectCase(
                label: "full band (both filters off)",
                parameters: SpatialParameters(pan: 0.0, width: 0.5, hpfEnabled: false, lpfEnabled: false),
                expectedMinYHz: nil,
                expectedMaxYHz: nil,
                expectedMinPan: -0.25,
                expectedMaxPan: 0.25
            ),
            TargetBandRectCase(
                label: "HPF only at 200 Hz",
                parameters: SpatialParameters(
                    pan: 0.0,
                    width: 0.4,
                    hpfEnabled: true,
                    hpfFrequencyHz: 200.0,
                    lpfEnabled: false
                ),
                expectedMinYHz: nil,
                expectedMaxYHz: 200.0,
                expectedMinPan: -0.2,
                expectedMaxPan: 0.2
            ),
            TargetBandRectCase(
                label: "LPF only at 2 kHz",
                parameters: SpatialParameters(
                    pan: 0.0,
                    width: 0.4,
                    hpfEnabled: false,
                    lpfEnabled: true,
                    lpfFrequencyHz: 2_000.0
                ),
                expectedMinYHz: 2_000.0,
                expectedMaxYHz: nil,
                expectedMinPan: -0.2,
                expectedMaxPan: 0.2
            ),
            TargetBandRectCase(
                label: "bandpass 200 Hz - 2 kHz",
                parameters: SpatialParameters(
                    pan: 0.0,
                    width: 0.4,
                    hpfEnabled: true,
                    hpfFrequencyHz: 200.0,
                    lpfEnabled: true,
                    lpfFrequencyHz: 2_000.0
                ),
                expectedMinYHz: 2_000.0,
                expectedMaxYHz: 200.0,
                expectedMinPan: -0.2,
                expectedMaxPan: 0.2
            ),
        ]
    )
    func targetBandRectCases(testCase: TargetBandRectCase) {
        // Given
        let mapper = SpatialMapCoordinateMapper()
        let plotRect = Self.bandPlotRect

        // When
        let rect = mapper.targetBandRect(for: testCase.parameters, in: plotRect)

        // Then
        let expectedMinY =
            testCase.expectedMinYHz.map { mapper.y(forFrequencyHz: $0, in: plotRect) } ?? plotRect.minY
        let expectedMaxY =
            testCase.expectedMaxYHz.map { mapper.y(forFrequencyHz: $0, in: plotRect) } ?? plotRect.maxY
        #expect(abs(rect.minY - expectedMinY) < 1e-4)
        #expect(abs(rect.maxY - expectedMaxY) < 1e-4)
        #expect(abs(rect.minX - mapper.x(forPan: testCase.expectedMinPan, in: plotRect)) < 1e-4)
        #expect(abs(rect.maxX - mapper.x(forPan: testCase.expectedMaxPan, in: plotRect)) < 1e-4)
    }

    @Test("targetBandRect collapses height to 0 when HPF exceeds LPF")
    func targetBandRectCollapsesHeightWhenFiltersCross() {
        // Given
        let mapper = SpatialMapCoordinateMapper()
        let plotRect = Self.bandPlotRect
        let parameters = SpatialParameters(
            pan: 0.0,
            width: 0.4,
            hpfEnabled: true,
            hpfFrequencyHz: 5_000.0,
            lpfEnabled: true,
            lpfFrequencyHz: 500.0
        )

        // When
        let rect = mapper.targetBandRect(for: parameters, in: plotRect)

        // Then
        #expect(rect.height == 0.0)
        #expect(rect.minX >= plotRect.minX - 1e-4)
        #expect(rect.maxX <= plotRect.maxX + 1e-4)
    }

    @Test("targetBandRect clamps horizontally within plotRect for edge pan and wide width")
    func targetBandRectClampsHorizontallyAtPlotEdges() {
        // Given
        let mapper = SpatialMapCoordinateMapper()
        let plotRect = Self.bandPlotRect
        let parameters = SpatialParameters(pan: -0.9, width: 1.5)

        // When
        let rect = mapper.targetBandRect(for: parameters, in: plotRect)

        // Then
        #expect(rect.minX >= plotRect.minX - 1e-4)
        #expect(rect.maxX <= plotRect.maxX + 1e-4)
        #expect(abs(rect.minY - plotRect.minY) < 1e-4)
        #expect(abs(rect.maxY - plotRect.maxY) < 1e-4)
    }

    struct EffectiveMaskGainCase: Sendable, CustomTestStringConvertible {
        let label: String
        let parameters: SpatialParameters
        let pan: Float
        let frequencyHz: Float
        let expectedRange: ClosedRange<Double>

        var testDescription: String { label }
    }

    private static let isolateBandpassParams = SpatialParameters(
        pan: 0.0,
        width: 0.4,
        mode: .isolate,
        depth: 1.0,
        hpfEnabled: true,
        hpfFrequencyHz: 200.0,
        lpfEnabled: true,
        lpfFrequencyHz: 5_000.0
    )

    private static let cutBandpassParams = SpatialParameters(
        pan: 0.0,
        width: 0.4,
        mode: .cut,
        depth: 0.8,
        hpfEnabled: true,
        hpfFrequencyHz: 200.0,
        lpfEnabled: true,
        lpfFrequencyHz: 5_000.0
    )

    private static let bypassedParams: SpatialParameters = {
        var params = isolateBandpassParams
        params.bypass = true
        return params
    }()

    @Test(
        "effectiveMaskGain reflects isolate, cut, depth, bypass, and HPF/LPF filters",
        arguments: [
            EffectiveMaskGainCase(
                label: "isolate inside passband & target pan -> high gain",
                parameters: isolateBandpassParams,
                pan: 0.0,
                frequencyHz: 1_000.0,
                expectedRange: 0.99...1.0
            ),
            EffectiveMaskGainCase(
                label: "isolate outside spatial target -> attenuated",
                parameters: isolateBandpassParams,
                pan: 1.0,
                frequencyHz: 1_000.0,
                expectedRange: 0.0...0.01
            ),
            EffectiveMaskGainCase(
                label: "isolate below HPF -> attenuated",
                parameters: isolateBandpassParams,
                pan: 0.0,
                frequencyHz: 40.0,
                expectedRange: 0.0...0.01
            ),
            EffectiveMaskGainCase(
                label: "isolate above LPF -> attenuated",
                parameters: isolateBandpassParams,
                pan: 0.0,
                frequencyHz: 15_000.0,
                expectedRange: 0.0...0.02
            ),
            EffectiveMaskGainCase(
                label: "cut inside target band -> ~0.2 gain",
                parameters: cutBandpassParams,
                pan: 0.0,
                frequencyHz: 1_000.0,
                expectedRange: 0.19...0.21
            ),
            EffectiveMaskGainCase(
                label: "cut outside spatial target -> unity",
                parameters: cutBandpassParams,
                pan: 1.0,
                frequencyHz: 1_000.0,
                expectedRange: 0.99...1.0
            ),
            EffectiveMaskGainCase(
                label: "cut below HPF -> unity",
                parameters: cutBandpassParams,
                pan: 0.0,
                frequencyHz: 40.0,
                expectedRange: 0.99...1.0
            ),
            EffectiveMaskGainCase(
                label: "cut above LPF -> unity",
                parameters: cutBandpassParams,
                pan: 0.0,
                frequencyHz: 15_000.0,
                expectedRange: 0.98...1.0
            ),
            EffectiveMaskGainCase(
                label: "bypass -> exact unity everywhere",
                parameters: bypassedParams,
                pan: 1.0,
                frequencyHz: 40.0,
                expectedRange: 1.0...1.0
            ),
        ]
    )
    func effectiveMaskGainBehavior(testCase: EffectiveMaskGainCase) {
        // Given
        let mapper = SpatialMapCoordinateMapper()

        // When
        let gain = mapper.effectiveMaskGain(
            pan: testCase.pan,
            frequencyHz: testCase.frequencyHz,
            parameters: testCase.parameters
        )

        // Then
        #expect(testCase.expectedRange.contains(gain))
    }

    @Test(
        "heatColorComponents keeps silent and non-finite intensities transparent",
        arguments: [-0.2 as Float, 0.0, 0.01, .nan]
    )
    func heatColorSilenceIsTransparent(intensity: Float) {
        // Given
        let mapper = SpatialMapCoordinateMapper()

        // When
        let components = mapper.heatColorComponents(for: intensity)

        // Then
        #expect(components.alpha == 0.0)
    }

    @Test("heatColorComponents increases alpha and luminance monotonically and clamps overflow")
    func heatColorMapping() {
        let mapper = SpatialMapCoordinateMapper()

        let low = mapper.heatColorComponents(for: 0.15)
        let mid = mapper.heatColorComponents(for: 0.55)
        let high = mapper.heatColorComponents(for: 1.0)
        let clampedOver = mapper.heatColorComponents(for: 2.5)

        #expect(low.alpha > 0.0)
        #expect(mid.alpha > low.alpha)
        #expect(high.alpha >= mid.alpha)
        #expect(abs(high.alpha - 1.0) < 1e-6)
        #expect(clampedOver.red == high.red && clampedOver.green == high.green && clampedOver.blue == high.blue)

        let lumLow = 0.2126 * low.red + 0.7152 * low.green + 0.0722 * low.blue
        let lumMid = 0.2126 * mid.red + 0.7152 * mid.green + 0.0722 * mid.blue
        let lumHigh = 0.2126 * high.red + 0.7152 * high.green + 0.0722 * high.blue
        #expect(lumLow < lumMid)
        #expect(lumMid < lumHigh)
    }

    struct MaskCurveCase: Sendable, CustomTestStringConvertible {
        let label: String
        let parameters: SpatialParameters
        let pan: Double
        let expectedRange: ClosedRange<Double>

        var testDescription: String { label }
    }

    @Test(
        "SpatialFieldMeterView mask curve reflects isolate, cut, and depth accurately",
        arguments: [
            MaskCurveCase(
                label: "isolate at center -> 1.0",
                parameters: SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0),
                pan: 0.0,
                expectedRange: (1.0 - 1e-6)...(1.0 + 1e-6)
            ),
            MaskCurveCase(
                label: "isolate at half-width -> 0.5",
                parameters: SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0),
                pan: 0.2,
                expectedRange: (0.5 - 1e-6)...(0.5 + 1e-6)
            ),
            MaskCurveCase(
                label: "isolate at far edge -> < 0.01",
                parameters: SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0),
                pan: 1.0,
                expectedRange: 0.0...0.01
            ),
            MaskCurveCase(
                label: "cut at target -> 0.2",
                parameters: SpatialParameters(pan: -0.5, width: 0.4, mode: .cut, depth: 0.8),
                pan: -0.5,
                expectedRange: (0.2 - 1e-6)...(0.2 + 1e-6)
            ),
            MaskCurveCase(
                label: "cut at far edge -> > 0.99",
                parameters: SpatialParameters(pan: -0.5, width: 0.4, mode: .cut, depth: 0.8),
                pan: 1.0,
                expectedRange: 0.99...1.0
            ),
            MaskCurveCase(
                label: "dry depth=0 at edge -> 1.0",
                parameters: SpatialParameters(pan: 0.25, width: 0.2, mode: .isolate, depth: 0.0),
                pan: -1.0,
                expectedRange: (1.0 - 1e-6)...(1.0 + 1e-6)
            ),
            MaskCurveCase(
                label: "dry depth=0 at target -> 1.0",
                parameters: SpatialParameters(pan: 0.25, width: 0.2, mode: .isolate, depth: 0.0),
                pan: 0.25,
                expectedRange: (1.0 - 1e-6)...(1.0 + 1e-6)
            ),
        ]
    )
    func spatialFieldMeterMaskCurve(testCase: MaskCurveCase) {
        // When
        let gain = SpatialFieldMeterView.maskGain(at: testCase.pan, parameters: testCase.parameters)

        // Then
        #expect(testCase.expectedRange.contains(gain))
    }
}
