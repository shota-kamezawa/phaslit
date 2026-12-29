import Foundation
import PhaslitDSP

/// Named DSP parameter preset / mode condition evaluated by `OfflineDSPAnalyzer`.
struct AnalysisScenario: Equatable, Sendable {
    let name: String
    let parameters: SpatialParameters
    let activeBandHz: ClosedRange<Double>

    /// Default benchmark scenarios covering pure hard-L/R isolation and built-in app presets.
    static let defaultScenarios: [AnalysisScenario] = [
        AnalysisScenario(
            name: "Hard L Isolate",
            parameters: SpatialParameters(
                pan: -1.0,
                width: SpatialParameters.defaultWidth,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: false,
                hpfFrequencyHz: SpatialParameters.defaultHPFFrequencyHz,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Hard R Isolate",
            parameters: SpatialParameters(
                pan: 1.0,
                width: SpatialParameters.defaultWidth,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: false,
                hpfFrequencyHz: SpatialParameters.defaultHPFFrequencyHz,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Left Guitar",
            parameters: SpatialParameters(
                pan: -0.90,
                width: 0.60,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 100.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Right Guitar",
            parameters: SpatialParameters(
                pan: 0.90,
                width: 0.60,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 100.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Vocal Isolate",
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.30,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 150.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Vocal Cut",
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .cut,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 150.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Bass Focus",
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.45,
                mode: .isolate,
                depth: 1.0,
                monoMonitor: true,
                bypass: false,
                hpfEnabled: false,
                hpfFrequencyHz: SpatialParameters.defaultHPFFrequencyHz,
                lpfEnabled: true,
                lpfFrequencyHz: 250.0
            ),
            activeBandHz: 40.0...250.0
        ),
    ]

    /// Default benchmark scenarios evaluated along the Motion axis (`-1.0` steady backing to `+1.0` moving lead).
    static let defaultMotionScenarios: [AnalysisScenario] = [
        AnalysisScenario(
            name: "Steady Isolate",
            parameters: SpatialParameters(
                pan: -1.0,
                width: SpatialParameters.defaultWidth,
                mode: .isolate,
                axis: .motion,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: false,
                hpfFrequencyHz: SpatialParameters.defaultHPFFrequencyHz,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Lead Isolate",
            parameters: SpatialParameters(
                pan: 1.0,
                width: SpatialParameters.defaultWidth,
                mode: .isolate,
                axis: .motion,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: false,
                hpfFrequencyHz: SpatialParameters.defaultHPFFrequencyHz,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Backing Focus",
            parameters: SpatialParameters(
                pan: -0.75,
                width: 0.60,
                mode: .isolate,
                axis: .motion,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 100.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Riff Focus",
            parameters: SpatialParameters(
                pan: 0.75,
                width: 0.60,
                mode: .isolate,
                axis: .motion,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 100.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Neutral Isolate",
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.35,
                mode: .isolate,
                axis: .motion,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 150.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Lead Cut",
            parameters: SpatialParameters(
                pan: 0.75,
                width: 0.50,
                mode: .cut,
                axis: .motion,
                depth: 1.0,
                monoMonitor: false,
                bypass: false,
                hpfEnabled: true,
                hpfFrequencyHz: 150.0,
                lpfEnabled: false,
                lpfFrequencyHz: SpatialParameters.defaultLPFFrequencyHz
            ),
            activeBandHz: 200.0...4_500.0
        ),
        AnalysisScenario(
            name: "Bass Focus",
            parameters: SpatialParameters(
                pan: 0.0,
                width: 0.45,
                mode: .isolate,
                axis: .motion,
                depth: 1.0,
                monoMonitor: true,
                bypass: false,
                hpfEnabled: false,
                hpfFrequencyHz: SpatialParameters.defaultHPFFrequencyHz,
                lpfEnabled: true,
                lpfFrequencyHz: 250.0
            ),
            activeBandHz: 40.0...250.0
        ),
    ]

    /// Returns the default benchmark scenarios for the given separation `axis`.
    static func defaultScenarios(for axis: SpatialSlitAxis) -> [AnalysisScenario] {
        switch axis {
        case .space:
            return defaultScenarios
        case .motion:
            return defaultMotionScenarios
        }
    }
}

/// Summary statistics of the unprocessed input stereo signal.
struct InputSignalMetrics: Equatable, Sendable {
    let leftRMSDB: Double
    let rightRMSDB: Double
    let totalRMSDB: Double
    let midRMSDB: Double
    let sideRMSDB: Double
    let midSideRatioDB: Double?
    let lrCorrelation: Double
}

/// Quantitative isolation and stability metrics for a single `AnalysisScenario`.
struct ScenarioMetrics: Equatable, Sendable {
    let scenario: AnalysisScenario
    let deltaLeftDB: Double?
    let deltaRightDB: Double?
    let outputMidSideRatioDB: Double?
    let meanGainL: Double
    let meanGainR: Double
    let meanAbsGainDeltaL: Double
    let meanAbsGainDeltaR: Double
    let relativeGainDeltaL: Double
    let relativeGainDeltaR: Double
    let activeSamplesL: Int
    let activeSamplesR: Int
}

/// Aggregated pan-column intensity distribution from `SpatialSpectrumAnalyzer`.
struct SpectrumDistributionMetrics: Equatable, Sendable {
    let gridConfiguration: SpatialSpectrumGridConfiguration
    let analyzedHopCount: Int
    let midBandRangeHz: ClosedRange<Float>
    let panPositions: [Float]
    let fullBandColumnMeans: [Double]
    let midBandColumnMeans: [Double]
}

/// Complete offline quantitative analysis report.
struct AnalysisReport: Equatable, Sendable {
    let filePath: String
    let fileName: String
    let formatLabel: String
    let sampleRate: Double
    let sourceChannelCount: Int
    let totalDurationSeconds: Double
    let sectionStartSeconds: Double
    let sectionEndSeconds: Double
    let analyzedFrameCount: Int
    let dspConfiguration: DSPConfiguration
    let axis: SpatialSlitAxis
    let inputMetrics: InputSignalMetrics
    let scenarioResults: [ScenarioMetrics]
    let spectrumDistribution: SpectrumDistributionMetrics
}

/// Runs `SpatialIsolationProcessor` and `SpatialSpectrumAnalyzer` offline and computes metrics.
enum OfflineDSPAnalyzer {
    private static let powerEpsilon: Double = 1e-20
    private static let maxWarmupHops: Int = 20
    private static let midBandRangeHz: ClosedRange<Float> = 200.0...4_000.0

    private struct StereoPowerStats {
        let powerL: Double
        let powerR: Double
        let powerM: Double
        let powerS: Double
        let correlation: Double
    }

    static func analyze(
        audio: LoadedStereoAudio,
        configuration: DSPConfiguration = DSPConfiguration(),
        axis: SpatialSlitAxis = .space,
        scenarios: [AnalysisScenario]? = nil
    ) throws -> AnalysisReport {
        let frameCount = audio.frameCount
        guard frameCount > 0 else {
            throw AudioLoadError.emptyAudio(audio.filePath)
        }

        let inputStats = computeStereoPowerStats(
            left: audio.left,
            right: audio.right,
            range: 0..<frameCount
        )
        let inputMetrics = InputSignalMetrics(
            leftRMSDB: powerToDB(inputStats.powerL),
            rightRMSDB: powerToDB(inputStats.powerR),
            totalRMSDB: powerToDB(0.5 * (inputStats.powerL + inputStats.powerR)),
            midRMSDB: powerToDB(inputStats.powerM),
            sideRMSDB: powerToDB(inputStats.powerS),
            midSideRatioDB: computeMidSideRatioDB(powerM: inputStats.powerM, powerS: inputStats.powerS),
            lrCorrelation: inputStats.correlation
        )

        let estimatedHops = frameCount / max(1, configuration.hopSize)
        let warmupHops = min(maxWarmupHops, max(0, estimatedHops / 5))

        let resolvedScenarios = (scenarios ?? AnalysisScenario.defaultScenarios(for: axis)).map { scenario in
            var params = scenario.parameters
            params.axis = axis
            return AnalysisScenario(
                name: scenario.name,
                parameters: params,
                activeBandHz: scenario.activeBandHz
            )
        }

        var scenarioResults: [ScenarioMetrics] = []
        scenarioResults.reserveCapacity(resolvedScenarios.count)
        for scenario in resolvedScenarios {
            let result = try analyzeScenario(
                scenario,
                audio: audio,
                configuration: configuration,
                inputStats: inputStats,
                warmupHops: warmupHops
            )
            scenarioResults.append(result)
        }

        let spectrumDistribution = try analyzeSpectrumDistribution(
            audio: audio,
            configuration: configuration,
            axis: axis,
            warmupHops: warmupHops
        )

        return AnalysisReport(
            filePath: audio.filePath,
            fileName: audio.fileName,
            formatLabel: audio.formatLabel,
            sampleRate: audio.sampleRate,
            sourceChannelCount: audio.sourceChannelCount,
            totalDurationSeconds: audio.totalDurationSeconds,
            sectionStartSeconds: audio.sectionStartSeconds,
            sectionEndSeconds: audio.sectionEndSeconds,
            analyzedFrameCount: frameCount,
            dspConfiguration: configuration,
            axis: axis,
            inputMetrics: inputMetrics,
            scenarioResults: scenarioResults,
            spectrumDistribution: spectrumDistribution
        )
    }

    // MARK: - Private Analysis Passes

    private static func analyzeScenario(
        _ scenario: AnalysisScenario,
        audio: LoadedStereoAudio,
        configuration: DSPConfiguration,
        inputStats: StereoPowerStats,
        warmupHops: Int
    ) throws -> ScenarioMetrics {
        let frameCount = audio.frameCount
        let processor = SpatialIsolationProcessor(
            parameters: scenario.parameters,
            smoothingFactor: 1.0,
            fftSize: configuration.fftSize
        )
        let pipeline = try StereoSTFTPipeline(
            configuration: configuration,
            sampleRate: audio.sampleRate
        )

        let latency = pipeline.latencySamples
        let paddedCount = frameCount + latency
        var outLeft = [Float](repeating: 0.0, count: paddedCount)
        var outRight = [Float](repeating: 0.0, count: paddedCount)
        let zeroFlush = [Float](repeating: 0.0, count: latency)

        let binCount = configuration.binCount
        let binStepHz = audio.sampleRate / Double(configuration.fftSize)
        let minBin = max(1, Int((scenario.activeBandHz.lowerBound / binStepHz).rounded()))
        let maxBin = min(binCount - 1, Int((scenario.activeBandHz.upperBound / binStepHz).rounded()))
        let hasValidBand = minBin <= maxBin

        // Scale magnitude threshold with FFT size so active-bin detection stays consistent across FFT sizes.
        let magThreshold = Double(configuration.fftSize) * 1e-5

        var preMagL = [Double](repeating: 0.0, count: binCount)
        var preMagR = [Double](repeating: 0.0, count: binCount)
        var prevGainL = [Double](repeating: 0.0, count: binCount)
        var prevGainR = [Double](repeating: 0.0, count: binCount)
        var hasPrevL = [Bool](repeating: false, count: binCount)
        var hasPrevR = [Bool](repeating: false, count: binCount)

        var hopIndex = 0
        var gainLSum = 0.0
        var gainRSum = 0.0
        var activeSamplesL = 0
        var activeSamplesR = 0
        var deltaLSum = 0.0
        var deltaRSum = 0.0
        var deltaCountL = 0
        var deltaCountR = 0

        audio.left.withUnsafeBufferPointer { inLPtr in
            audio.right.withUnsafeBufferPointer { inRPtr in
                outLeft.withUnsafeMutableBufferPointer { outLPtr in
                    outRight.withUnsafeMutableBufferPointer { outRPtr in
                        zeroFlush.withUnsafeBufferPointer { zeroPtr in
                            guard let inLBase = inLPtr.baseAddress,
                                let inRBase = inRPtr.baseAddress,
                                let outLBase = outLPtr.baseAddress,
                                let outRBase = outRPtr.baseAddress,
                                let zeroBase = zeroPtr.baseAddress
                            else {
                                return
                            }

                            pipeline.process(
                                inputLeft: inLBase,
                                inputRight: inRBase,
                                outputLeft: outLBase,
                                outputRight: outRBase,
                                frameCount: frameCount
                            ) { spectrum in
                                let shouldMeasure = hasValidBand && hopIndex >= warmupHops
                                if shouldMeasure {
                                    for bin in minBin...maxBin {
                                        let lRe = Double(spectrum.leftReal[bin])
                                        let lIm = Double(spectrum.leftImag[bin])
                                        let rRe = Double(spectrum.rightReal[bin])
                                        let rIm = Double(spectrum.rightImag[bin])
                                        preMagL[bin] = sqrt(lRe * lRe + lIm * lIm)
                                        preMagR[bin] = sqrt(rRe * rRe + rIm * rIm)
                                    }
                                }

                                processor.processSpectrum(spectrum)

                                if shouldMeasure {
                                    for bin in minBin...maxBin {
                                        let inML = preMagL[bin]
                                        if inML > magThreshold {
                                            let outLRe = Double(spectrum.leftReal[bin])
                                            let outLIm = Double(spectrum.leftImag[bin])
                                            let outML = sqrt(outLRe * outLRe + outLIm * outLIm)
                                            let gL = outML / inML
                                            gainLSum += gL
                                            activeSamplesL += 1
                                            if hasPrevL[bin] {
                                                deltaLSum += abs(gL - prevGainL[bin])
                                                deltaCountL += 1
                                            }
                                            prevGainL[bin] = gL
                                            hasPrevL[bin] = true
                                        } else {
                                            hasPrevL[bin] = false
                                        }

                                        let inMR = preMagR[bin]
                                        if inMR > magThreshold {
                                            let outRRe = Double(spectrum.rightReal[bin])
                                            let outRIm = Double(spectrum.rightImag[bin])
                                            let outMR = sqrt(outRRe * outRRe + outRIm * outRIm)
                                            let gR = outMR / inMR
                                            gainRSum += gR
                                            activeSamplesR += 1
                                            if hasPrevR[bin] {
                                                deltaRSum += abs(gR - prevGainR[bin])
                                                deltaCountR += 1
                                            }
                                            prevGainR[bin] = gR
                                            hasPrevR[bin] = true
                                        } else {
                                            hasPrevR[bin] = false
                                        }
                                    }
                                }
                                hopIndex += 1
                            }

                            // Flush pipeline latency without contaminating active-hop gain metrics.
                            pipeline.process(
                                inputLeft: zeroBase,
                                inputRight: zeroBase,
                                outputLeft: outLBase.advanced(by: frameCount),
                                outputRight: outRBase.advanced(by: frameCount),
                                frameCount: latency
                            ) { spectrum in
                                processor.processSpectrum(spectrum)
                            }
                        }
                    }
                }
            }
        }

        let alignedRange = latency..<(latency + frameCount)
        let outputStats = computeStereoPowerStats(left: outLeft, right: outRight, range: alignedRange)

        let deltaLeftDB = computeDeltaDB(outputPower: outputStats.powerL, inputPower: inputStats.powerL)
        let deltaRightDB = computeDeltaDB(outputPower: outputStats.powerR, inputPower: inputStats.powerR)
        let outputMidSideRatioDB = computeMidSideRatioDB(powerM: outputStats.powerM, powerS: outputStats.powerS)

        let meanGainL = activeSamplesL > 0 ? gainLSum / Double(activeSamplesL) : 0.0
        let meanGainR = activeSamplesR > 0 ? gainRSum / Double(activeSamplesR) : 0.0
        let meanAbsDeltaL = deltaCountL > 0 ? deltaLSum / Double(deltaCountL) : 0.0
        let meanAbsDeltaR = deltaCountR > 0 ? deltaRSum / Double(deltaCountR) : 0.0
        let relativeDeltaL = meanGainL > 1e-6 ? meanAbsDeltaL / meanGainL : 0.0
        let relativeDeltaR = meanGainR > 1e-6 ? meanAbsDeltaR / meanGainR : 0.0

        return ScenarioMetrics(
            scenario: scenario,
            deltaLeftDB: deltaLeftDB,
            deltaRightDB: deltaRightDB,
            outputMidSideRatioDB: outputMidSideRatioDB,
            meanGainL: meanGainL,
            meanGainR: meanGainR,
            meanAbsGainDeltaL: meanAbsDeltaL,
            meanAbsGainDeltaR: meanAbsDeltaR,
            relativeGainDeltaL: relativeDeltaL,
            relativeGainDeltaR: relativeDeltaR,
            activeSamplesL: activeSamplesL,
            activeSamplesR: activeSamplesR
        )
    }

    private static func analyzeSpectrumDistribution(
        audio: LoadedStereoAudio,
        configuration: DSPConfiguration,
        axis: SpatialSlitAxis,
        warmupHops: Int
    ) throws -> SpectrumDistributionMetrics {
        let gridConfig = SpatialSpectrumGridConfiguration()
        let buffer = SpatialSpectrumBuffer(configuration: gridConfig)
        buffer.setConsumerActive(true)

        let analyzer = SpatialSpectrumAnalyzer(
            fftSize: configuration.fftSize,
            sampleRate: audio.sampleRate,
            buffer: buffer
        )
        let processor = SpatialIsolationProcessor(
            parameters: SpatialParameters(axis: axis, bypass: true),
            smoothingFactor: 1.0,
            spectrumAnalyzer: analyzer,
            fftSize: configuration.fftSize
        )
        let pipeline = try StereoSTFTPipeline(
            configuration: configuration,
            sampleRate: audio.sampleRate
        )

        let frameCount = audio.frameCount
        var scratchLeft = [Float](repeating: 0.0, count: frameCount)
        var scratchRight = [Float](repeating: 0.0, count: frameCount)
        var snapshot = SpatialSpectrumSnapshot.silent(configuration: gridConfig)

        let panColumns = gridConfig.panColumns
        let frequencyBands = gridConfig.frequencyBands
        let midBandIndices = (0..<frequencyBands).filter { band in
            let centerHz = gridConfig.bandFrequencyBounds(for: band).centerHz
            return midBandRangeHz.contains(centerHz)
        }

        var fullBandSums = [Double](repeating: 0.0, count: panColumns)
        var midBandSums = [Double](repeating: 0.0, count: panColumns)
        var hopIndex = 0
        var measuredHops = 0

        audio.left.withUnsafeBufferPointer { inLPtr in
            audio.right.withUnsafeBufferPointer { inRPtr in
                scratchLeft.withUnsafeMutableBufferPointer { outLPtr in
                    scratchRight.withUnsafeMutableBufferPointer { outRPtr in
                        guard let inLBase = inLPtr.baseAddress,
                            let inRBase = inRPtr.baseAddress,
                            let outLBase = outLPtr.baseAddress,
                            let outRBase = outRPtr.baseAddress
                        else {
                            return
                        }

                        pipeline.process(
                            inputLeft: inLBase,
                            inputRight: inRBase,
                            outputLeft: outLBase,
                            outputRight: outRBase,
                            frameCount: frameCount
                        ) { spectrum in
                            processor.processSpectrum(spectrum)
                            if buffer.readLatest(into: &snapshot), hopIndex >= warmupHops {
                                for col in 0..<panColumns {
                                    var fullSum = 0.0
                                    for band in 0..<frequencyBands {
                                        fullSum += Double(snapshot.cells[band * panColumns + col])
                                    }
                                    fullBandSums[col] += fullSum / Double(frequencyBands)

                                    if !midBandIndices.isEmpty {
                                        var midSum = 0.0
                                        for band in midBandIndices {
                                            midSum += Double(snapshot.cells[band * panColumns + col])
                                        }
                                        midBandSums[col] += midSum / Double(midBandIndices.count)
                                    }
                                }
                                measuredHops += 1
                            }
                            hopIndex += 1
                        }
                    }
                }
            }
        }

        let panPositions = (0..<panColumns).map { gridConfig.pan(forColumn: $0) }
        let fullBandMeans: [Double]
        let midBandMeans: [Double]
        if measuredHops > 0 {
            let divisor = Double(measuredHops)
            fullBandMeans = fullBandSums.map { $0 / divisor }
            midBandMeans = midBandSums.map { $0 / divisor }
        } else {
            fullBandMeans = [Double](repeating: 0.0, count: panColumns)
            midBandMeans = [Double](repeating: 0.0, count: panColumns)
        }

        return SpectrumDistributionMetrics(
            gridConfiguration: gridConfig,
            analyzedHopCount: measuredHops,
            midBandRangeHz: midBandRangeHz,
            panPositions: panPositions,
            fullBandColumnMeans: fullBandMeans,
            midBandColumnMeans: midBandMeans
        )
    }

    // MARK: - Math Helpers

    private static func computeStereoPowerStats(
        left: [Float],
        right: [Float],
        range: Range<Int>
    ) -> StereoPowerStats {
        guard !range.isEmpty else {
            return StereoPowerStats(powerL: 0.0, powerR: 0.0, powerM: 0.0, powerS: 0.0, correlation: 0.0)
        }

        var sumLL = 0.0
        var sumRR = 0.0
        var sumLR = 0.0
        var sumMM = 0.0
        var sumSS = 0.0
        let invSqrt2 = sqrt(0.5)

        for index in range {
            let l = Double(left[index])
            let r = Double(right[index])
            let m = (l + r) * invSqrt2
            let s = (l - r) * invSqrt2
            sumLL += l * l
            sumRR += r * r
            sumLR += l * r
            sumMM += m * m
            sumSS += s * s
        }

        let count = Double(range.count)
        let denom = sqrt(sumLL * sumRR)
        let correlation = denom > powerEpsilon ? min(max(sumLR / denom, -1.0), 1.0) : 0.0

        return StereoPowerStats(
            powerL: sumLL / count,
            powerR: sumRR / count,
            powerM: sumMM / count,
            powerS: sumSS / count,
            correlation: correlation
        )
    }

    private static func powerToDB(_ power: Double) -> Double {
        guard power > powerEpsilon else {
            return -.infinity
        }
        return 10.0 * log10(power)
    }

    private static func computeDeltaDB(outputPower: Double, inputPower: Double) -> Double? {
        guard inputPower > powerEpsilon else {
            return nil
        }
        guard outputPower > powerEpsilon else {
            return -.infinity
        }
        return 10.0 * log10(outputPower / inputPower)
    }

    private static func computeMidSideRatioDB(powerM: Double, powerS: Double) -> Double? {
        let hasM = powerM > powerEpsilon
        let hasS = powerS > powerEpsilon
        if !hasM && !hasS {
            return nil
        }
        if !hasS {
            return .infinity
        }
        if !hasM {
            return -.infinity
        }
        return 10.0 * log10(powerM / powerS)
    }
}
