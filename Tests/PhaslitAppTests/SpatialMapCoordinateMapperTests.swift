import CoreGraphics
import Foundation
import PhaslitDSP
import Testing

@testable import PhaslitApp

@Suite("SpatialMapCoordinateMapper Tests")
struct SpatialMapCoordinateMapperTests {
    @Test("Maps pan and logarithmic frequency coordinates accurately with clamping and non-finite guards")
    func coordinateRoundTripsAndGuards() {
        let mapper = SpatialMapCoordinateMapper()
        let plotRect = CGRect(x: 30, y: 8, width: 360, height: 160)

        // Pan <-> X round-trip.
        #expect(abs(mapper.x(forPan: -1.0, in: plotRect) - plotRect.minX) < 1e-4)
        #expect(abs(mapper.x(forPan: 0.0, in: plotRect) - plotRect.midX) < 1e-4)
        #expect(abs(mapper.x(forPan: 1.0, in: plotRect) - plotRect.maxX) < 1e-4)
        for pan: Float in [-1.0, -0.45, 0.0, 0.35, 1.0] {
            let x = mapper.x(forPan: pan, in: plotRect)
            #expect(abs(mapper.pan(forX: x, in: plotRect) - pan) < 1e-4)
        }
        #expect(mapper.pan(forX: plotRect.minX - 50, in: plotRect) == -1.0)
        #expect(mapper.pan(forX: plotRect.maxX + 50, in: plotRect) == 1.0)
        #expect(mapper.pan(forX: .nan, in: plotRect) == 0.0)

        // Logarithmic frequency <-> Y round-trip (higher frequency maps toward smaller Y / top).
        #expect(abs(mapper.y(forFrequencyHz: 20.0, in: plotRect) - plotRect.maxY) < 1e-4)
        #expect(abs(mapper.y(forFrequencyHz: 20_000.0, in: plotRect) - plotRect.minY) < 1e-4)
        #expect(abs(mapper.y(forFrequencyHz: 200.0, in: plotRect) - (plotRect.maxY - plotRect.height / 3.0)) < 1e-3)
        let twoKExpectedY = plotRect.maxY - plotRect.height * 2.0 / 3.0
        #expect(abs(mapper.y(forFrequencyHz: 2_000.0, in: plotRect) - twoKExpectedY) < 1e-3)

        for freq: Float in [20.0, 80.0, 500.0, 2_000.0, 12_000.0, 20_000.0] {
            let pt = mapper.point(pan: 0.2, frequencyHz: freq, in: plotRect)
            #expect(abs(mapper.frequencyHz(forY: pt.y, in: plotRect) - freq) / freq < 1e-4)
            #expect(abs(mapper.pan(forX: pt.x, in: plotRect) - 0.2) < 1e-4)
        }
        #expect(mapper.frequencyHz(forY: .nan, in: plotRect) == 20.0)
        #expect(mapper.frequencyHz(forY: plotRect.minY - 40, in: plotRect) == 20_000.0)
        #expect(mapper.frequencyHz(forY: plotRect.maxY + 40, in: plotRect) == 20.0)
    }

    @Test("targetBandRect handles full-band, HPF-only, LPF-only, bandpass, crossed, and edge-clamped cases")
    func targetBandRectCases() {
        let mapper = SpatialMapCoordinateMapper()
        let plotRect = CGRect(x: 20, y: 10, width: 200, height: 150)

        // Both filters off -> full vertical span.
        let fullBand = SpatialParameters(pan: 0.0, width: 0.5, hpfEnabled: false, lpfEnabled: false)
        let fullRect = mapper.targetBandRect(for: fullBand, in: plotRect)
        #expect(abs(fullRect.minY - plotRect.minY) < 1e-4)
        #expect(abs(fullRect.maxY - plotRect.maxY) < 1e-4)
        #expect(abs(fullRect.minX - mapper.x(forPan: -0.25, in: plotRect)) < 1e-4)
        #expect(abs(fullRect.maxX - mapper.x(forPan: 0.25, in: plotRect)) < 1e-4)

        // HPF only -> bottom rises to HPF cutoff, top stays at maxFrequency.
        let hpfOnly = SpatialParameters(
            pan: 0.0,
            width: 0.4,
            hpfEnabled: true,
            hpfFrequencyHz: 200.0,
            lpfEnabled: false
        )
        let hpfRect = mapper.targetBandRect(for: hpfOnly, in: plotRect)
        #expect(abs(hpfRect.minY - plotRect.minY) < 1e-4)
        #expect(abs(hpfRect.maxY - mapper.y(forFrequencyHz: 200.0, in: plotRect)) < 1e-4)

        // LPF only -> top drops to LPF cutoff, bottom stays at minFrequency.
        let lpfOnly = SpatialParameters(
            pan: 0.0,
            width: 0.4,
            hpfEnabled: false,
            lpfEnabled: true,
            lpfFrequencyHz: 2_000.0
        )
        let lpfRect = mapper.targetBandRect(for: lpfOnly, in: plotRect)
        #expect(abs(lpfRect.minY - mapper.y(forFrequencyHz: 2_000.0, in: plotRect)) < 1e-4)
        #expect(abs(lpfRect.maxY - plotRect.maxY) < 1e-4)

        // Bandpass (HPF < LPF) -> bounded top and bottom.
        let bandpass = SpatialParameters(
            pan: 0.0,
            width: 0.4,
            hpfEnabled: true,
            hpfFrequencyHz: 200.0,
            lpfEnabled: true,
            lpfFrequencyHz: 2_000.0
        )
        let bandRect = mapper.targetBandRect(for: bandpass, in: plotRect)
        #expect(abs(bandRect.minY - mapper.y(forFrequencyHz: 2_000.0, in: plotRect)) < 1e-4)
        #expect(abs(bandRect.maxY - mapper.y(forFrequencyHz: 200.0, in: plotRect)) < 1e-4)

        // Crossed filters (HPF > LPF) -> safely collapses height to 0.
        let crossed = SpatialParameters(
            pan: 0.0,
            width: 0.4,
            hpfEnabled: true,
            hpfFrequencyHz: 5_000.0,
            lpfEnabled: true,
            lpfFrequencyHz: 500.0
        )
        let crossedRect = mapper.targetBandRect(for: crossed, in: plotRect)
        #expect(crossedRect.height == 0.0)

        // Edge pan + wide width clamps horizontally inside plotRect.
        let edgeClamped = SpatialParameters(pan: -0.9, width: 1.5)
        let clampedRect = mapper.targetBandRect(for: edgeClamped, in: plotRect)
        #expect(clampedRect.minX >= plotRect.minX - 1e-4)
        #expect(clampedRect.maxX <= plotRect.maxX + 1e-4)
    }

    @Test("effectiveMaskGain reflects isolate, cut, depth, bypass, and HPF/LPF filters")
    func effectiveMaskGainBehavior() {
        let mapper = SpatialMapCoordinateMapper()

        let isolateParams = SpatialParameters(
            pan: 0.0,
            width: 0.4,
            mode: .isolate,
            depth: 1.0,
            hpfEnabled: true,
            hpfFrequencyHz: 200.0,
            lpfEnabled: true,
            lpfFrequencyHz: 5_000.0
        )
        // Inside passband & target pan -> high gain.
        #expect(mapper.effectiveMaskGain(pan: 0.0, frequencyHz: 1_000.0, parameters: isolateParams) > 0.99)
        // Outside spatial target -> attenuated.
        #expect(mapper.effectiveMaskGain(pan: 1.0, frequencyHz: 1_000.0, parameters: isolateParams) < 0.01)
        // Inside target pan but below HPF -> attenuated.
        #expect(mapper.effectiveMaskGain(pan: 0.0, frequencyHz: 40.0, parameters: isolateParams) < 0.01)
        // Inside target pan but above LPF -> attenuated (~ -38 dB at 3x cutoff for 4th-order Butterworth).
        #expect(mapper.effectiveMaskGain(pan: 0.0, frequencyHz: 15_000.0, parameters: isolateParams) < 0.02)

        // Cut mode attenuates target band and retains outside components.
        let cutParams = SpatialParameters(
            pan: 0.0,
            width: 0.4,
            mode: .cut,
            depth: 0.8,
            hpfEnabled: true,
            hpfFrequencyHz: 200.0,
            lpfEnabled: true,
            lpfFrequencyHz: 5_000.0
        )
        #expect(abs(mapper.effectiveMaskGain(pan: 0.0, frequencyHz: 1_000.0, parameters: cutParams) - 0.2) < 0.01)
        #expect(mapper.effectiveMaskGain(pan: 1.0, frequencyHz: 1_000.0, parameters: cutParams) > 0.99)
        #expect(mapper.effectiveMaskGain(pan: 0.0, frequencyHz: 40.0, parameters: cutParams) > 0.99)
        #expect(mapper.effectiveMaskGain(pan: 0.0, frequencyHz: 15_000.0, parameters: cutParams) > 0.98)

        // Bypass passes all coordinates at unity gain.
        var bypassed = isolateParams
        bypassed.bypass = true
        #expect(mapper.effectiveMaskGain(pan: 1.0, frequencyHz: 40.0, parameters: bypassed) == 1.0)
    }

    @Test("heatColorComponents keeps silence transparent and increases luminance monotonically")
    func heatColorMapping() {
        let mapper = SpatialMapCoordinateMapper()

        #expect(mapper.heatColorComponents(for: -0.2).alpha == 0.0)
        #expect(mapper.heatColorComponents(for: 0.0).alpha == 0.0)
        #expect(mapper.heatColorComponents(for: 0.01).alpha == 0.0)
        #expect(mapper.heatColorComponents(for: .nan).alpha == 0.0)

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

    @Test("SpatialFieldMeterView mask curve reflects isolate, cut, and depth accurately")
    func spatialFieldMeterMaskCurve() {
        let isolateParams = SpatialParameters(pan: 0.0, width: 0.4, mode: .isolate, depth: 1.0)
        let isolateCenter = SpatialFieldMeterView.maskGain(at: 0.0, parameters: isolateParams)
        let isolateHalfWidth = SpatialFieldMeterView.maskGain(at: 0.2, parameters: isolateParams)
        let isolateEdge = SpatialFieldMeterView.maskGain(at: 1.0, parameters: isolateParams)
        #expect(abs(isolateCenter - 1.0) < 1e-6)
        #expect(abs(isolateHalfWidth - 0.5) < 1e-6)
        #expect(isolateEdge < 0.01)

        let cutParams = SpatialParameters(pan: -0.5, width: 0.4, mode: .cut, depth: 0.8)
        let cutTarget = SpatialFieldMeterView.maskGain(at: -0.5, parameters: cutParams)
        let cutFar = SpatialFieldMeterView.maskGain(at: 1.0, parameters: cutParams)
        #expect(abs(cutTarget - 0.2) < 1e-6)
        #expect(cutFar > 0.99)

        let dryParams = SpatialParameters(pan: 0.25, width: 0.2, mode: .isolate, depth: 0.0)
        #expect(abs(SpatialFieldMeterView.maskGain(at: -1.0, parameters: dryParams) - 1.0) < 1e-6)
        #expect(abs(SpatialFieldMeterView.maskGain(at: 0.25, parameters: dryParams) - 1.0) < 1e-6)
    }
}
