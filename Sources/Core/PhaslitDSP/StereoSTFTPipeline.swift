import Accelerate
import Foundation

/// Errors thrown while initializing `StereoSTFTPipeline`.
public enum STFTPipelineError: Error, Equatable, Sendable, LocalizedError {
    case invalidConfiguration(fftSize: Int, hopSize: Int)
    case invalidSampleRate(sampleRate: Double)
    case fftSetupCreationFailed(fftSize: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let fftSize, let hopSize):
            return "Invalid STFT configuration (fftSize: \(fftSize), hopSize: \(hopSize)). "
                + "fftSize must be a power of 2 >= 4, and hopSize must be a divisor <= fftSize / 2."
        case .invalidSampleRate(let sampleRate):
            return "Invalid sample rate (sampleRate: \(sampleRate)). Must be a positive finite value."
        case .fftSetupCreationFailed(let fftSize):
            return "Failed to initialize vDSP FFT setup (fftSize: \(fftSize))."
        }
    }
}

/// Real-time safe, perfect-reconstruction stereo STFT / ISTFT processing pipeline backed by `vDSP`.
///
/// Uses periodic Hann analysis and COLA-normalized Hann synthesis windows (default: 2048-point FFT,
/// 512-sample hop, 75% overlap). All buffers and FFT plans are pre-allocated at initialization so
/// `process(...)` executes with zero heap allocations and zero locks on Core Audio IO threads.
///
/// Streaming latency is strictly constant at `latencySamples == configuration.fftSize` regardless
/// of the caller's audio block size. A zero-latency stereo-linked peak limiter (`StereoClipProtector`)
/// guards the synthesized time-domain output against peaks exceeding 0 dBFS while remaining
/// bit-exact transparent for signals at or below 0 dBFS.
public final class StereoSTFTPipeline: @unchecked Sendable {
    public static let defaultSampleRate: Double = 48_000.0

    public let configuration: DSPConfiguration
    public let sampleRate: Double

    private let fftSize: Int
    private let halfFFTSize: Int
    private let hopSize: Int
    private let binCount: Int
    private let log2n: vDSP_Length
    private let fftSetup: FFTSetup
    private let spectralProcessor: (any StereoSpectralProcessor)?

    private let inputRing: StereoRingBuffer
    private let outputRing: StereoRingBuffer
    private var clipProtector: StereoClipProtector

    private let analysisWindow: UnsafeMutablePointer<Float>
    private let synthesisWindow: UnsafeMutablePointer<Float>

    private let timeLeft: UnsafeMutablePointer<Float>
    private let timeRight: UnsafeMutablePointer<Float>

    private let freqLeftReal: UnsafeMutablePointer<Float>
    private let freqLeftImag: UnsafeMutablePointer<Float>
    private let freqRightReal: UnsafeMutablePointer<Float>
    private let freqRightImag: UnsafeMutablePointer<Float>

    private let fftTempReal: UnsafeMutablePointer<Float>
    private let fftTempImag: UnsafeMutablePointer<Float>

    private let olaLeft: UnsafeMutablePointer<Float>
    private let olaRight: UnsafeMutablePointer<Float>

    /// Creates a new stereo STFT / ISTFT pipeline.
    ///
    /// - Parameters:
    ///   - configuration: FFT and hop sizes (defaults to 2048 / 512).
    ///   - sampleRate: Audio sample rate in Hz (defaults to `48_000.0`).
    ///   - spectralProcessor: Optional frequency-domain processor invoked once per STFT hop.
    public init(
        configuration: DSPConfiguration = DSPConfiguration(),
        sampleRate: Double = StereoSTFTPipeline.defaultSampleRate,
        spectralProcessor: (any StereoSpectralProcessor)? = nil
    ) throws {
        guard configuration.supportsPerfectReconstruction else {
            throw STFTPipelineError.invalidConfiguration(
                fftSize: configuration.fftSize,
                hopSize: configuration.hopSize
            )
        }
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw STFTPipelineError.invalidSampleRate(sampleRate: sampleRate)
        }

        let fftSize = configuration.fftSize
        let hopSize = configuration.hopSize
        let halfFFTSize = fftSize / 2
        let binCount = configuration.binCount
        let log2n = vDSP_Length(fftSize.trailingZeroBitCount)

        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            throw STFTPipelineError.fftSetupCreationFailed(fftSize: fftSize)
        }

        self.configuration = configuration
        self.sampleRate = sampleRate
        self.fftSize = fftSize
        self.halfFFTSize = halfFFTSize
        self.hopSize = hopSize
        self.binCount = binCount
        self.log2n = log2n
        self.fftSetup = setup
        self.spectralProcessor = spectralProcessor

        self.inputRing = StereoRingBuffer(capacity: fftSize * 2)
        self.outputRing = StereoRingBuffer(capacity: fftSize * 2)
        self.clipProtector = StereoClipProtector(sampleRate: sampleRate)

        self.analysisWindow = UnsafeMutablePointer<Float>.allocate(capacity: fftSize)
        self.synthesisWindow = UnsafeMutablePointer<Float>.allocate(capacity: fftSize)

        self.timeLeft = UnsafeMutablePointer<Float>.allocate(capacity: fftSize)
        self.timeRight = UnsafeMutablePointer<Float>.allocate(capacity: fftSize)

        self.freqLeftReal = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        self.freqLeftImag = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        self.freqRightReal = UnsafeMutablePointer<Float>.allocate(capacity: binCount)
        self.freqRightImag = UnsafeMutablePointer<Float>.allocate(capacity: binCount)

        self.fftTempReal = UnsafeMutablePointer<Float>.allocate(capacity: halfFFTSize)
        self.fftTempImag = UnsafeMutablePointer<Float>.allocate(capacity: halfFFTSize)

        self.olaLeft = UnsafeMutablePointer<Float>.allocate(capacity: fftSize)
        self.olaRight = UnsafeMutablePointer<Float>.allocate(capacity: fftSize)

        self.timeLeft.initialize(repeating: 0, count: fftSize)
        self.timeRight.initialize(repeating: 0, count: fftSize)
        self.freqLeftReal.initialize(repeating: 0, count: binCount)
        self.freqLeftImag.initialize(repeating: 0, count: binCount)
        self.freqRightReal.initialize(repeating: 0, count: binCount)
        self.freqRightImag.initialize(repeating: 0, count: binCount)
        self.fftTempReal.initialize(repeating: 0, count: halfFFTSize)
        self.fftTempImag.initialize(repeating: 0, count: halfFFTSize)
        self.olaLeft.initialize(repeating: 0, count: fftSize)
        self.olaRight.initialize(repeating: 0, count: fftSize)

        Self.buildWindows(
            fftSize: fftSize,
            hopSize: hopSize,
            analysisWindow: self.analysisWindow,
            synthesisWindow: self.synthesisWindow
        )

        reset()
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
        analysisWindow.deallocate()
        synthesisWindow.deallocate()
        timeLeft.deallocate()
        timeRight.deallocate()
        freqLeftReal.deallocate()
        freqLeftImag.deallocate()
        freqRightReal.deallocate()
        freqRightImag.deallocate()
        fftTempReal.deallocate()
        fftTempImag.deallocate()
        olaLeft.deallocate()
        olaRight.deallocate()
    }

    /// Constant algorithmic delay introduced by the STFT / ISTFT pipeline, in frames per channel.
    public var latencySamples: Int {
        fftSize
    }

    /// Resets all internal ring buffers, overlap-add accumulators, and clip protector state.
    ///
    /// Safe to call between playback sessions or on discontinuity without allocating memory.
    public func reset() {
        inputRing.reset()
        outputRing.reset()
        clipProtector.reset()
        spectralProcessor?.reset()

        let byteCount = fftSize * MemoryLayout<Float>.size
        memset(olaLeft, 0, byteCount)
        memset(olaRight, 0, byteCount)

        // Pre-fill (fftSize - hopSize) silent input samples so even sample index 0 receives a full
        // overlap-add window sum, and pre-fill hopSize silent output samples so arbitrary block
        // sizes never underrun the output ring buffer. Total algorithmic delay equals fftSize.
        inputRing.writeSilence(frameCount: fftSize - hopSize)
        outputRing.writeSilence(frameCount: hopSize)
    }

    /// Processes `frameCount` planar stereo frames using the configured `StereoSpectralProcessor`
    /// (or unity passthrough when none was provided).
    ///
    /// Input and output buffers may safely alias (in-place processing is supported).
    public func process(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        if let processor = spectralProcessor {
            process(
                inputLeft: inputLeft,
                inputRight: inputRight,
                outputLeft: outputLeft,
                outputRight: outputRight,
                frameCount: frameCount
            ) { spectrum in
                processor.processSpectrum(spectrum)
            }
        } else {
            process(
                inputLeft: inputLeft,
                inputRight: inputRight,
                outputLeft: outputLeft,
                outputRight: outputRight,
                frameCount: frameCount
            ) { _ in }
        }
    }

    /// Processes `frameCount` planar stereo frames while invoking a non-escaping frequency-domain
    /// hook on each STFT hop.
    ///
    /// Input and output buffers may safely alias (in-place processing is supported).
    public func process(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int,
        spectrumProcessor: (StereoSpectrumBuffers) -> Void
    ) {
        guard frameCount > 0 else {
            return
        }

        var offset = 0
        while offset < frameCount {
            let chunk = min(frameCount - offset, hopSize)
            inputRing.write(
                left: inputLeft.advanced(by: offset),
                right: inputRight.advanced(by: offset),
                frameCount: chunk
            )

            while inputRing.availableToRead >= fftSize {
                processSingleFrame(spectrumProcessor: spectrumProcessor)
            }

            let outL = outputLeft.advanced(by: offset)
            let outR = outputRight.advanced(by: offset)
            outputRing.read(
                left: outL,
                right: outR,
                frameCount: chunk
            )
            clipProtector.process(left: outL, right: outR, frameCount: chunk)
            offset += chunk
        }
    }

    // MARK: - Private Real-Time Helpers

    private func processSingleFrame(spectrumProcessor: (StereoSpectrumBuffers) -> Void) {
        inputRing.peek(left: timeLeft, right: timeRight, frameCount: fftSize)
        inputRing.discard(frameCount: hopSize)

        let fftLength = vDSP_Length(fftSize)
        let halfLength = vDSP_Length(halfFFTSize)

        // Apply pre-scaled periodic Hann analysis window (includes 0.5 factor for vDSP forward FFT).
        vDSP_vmul(timeLeft, 1, analysisWindow, 1, timeLeft, 1, fftLength)
        vDSP_vmul(timeRight, 1, analysisWindow, 1, timeRight, 1, fftLength)

        var leftSplit = DSPSplitComplex(realp: freqLeftReal, imagp: freqLeftImag)
        var rightSplit = DSPSplitComplex(realp: freqRightReal, imagp: freqRightImag)
        var tempSplit = DSPSplitComplex(realp: fftTempReal, imagp: fftTempImag)

        timeLeft.withMemoryRebound(to: DSPComplex.self, capacity: halfFFTSize) { complexPtr in
            vDSP_ctoz(complexPtr, 2, &leftSplit, 1, halfLength)
        }
        timeRight.withMemoryRebound(to: DSPComplex.self, capacity: halfFFTSize) { complexPtr in
            vDSP_ctoz(complexPtr, 2, &rightSplit, 1, halfLength)
        }

        vDSP_fft_zript(fftSetup, &leftSplit, 1, &tempSplit, log2n, FFTDirection(kFFTDirection_Forward))
        vDSP_fft_zript(fftSetup, &rightSplit, 1, &tempSplit, log2n, FFTDirection(kFFTDirection_Forward))

        // Unpack Nyquist from imag[0] into real[halfFFTSize] so all bins [0...halfFFTSize] are uniform.
        freqLeftReal[halfFFTSize] = freqLeftImag[0]
        freqLeftImag[halfFFTSize] = 0
        freqLeftImag[0] = 0

        freqRightReal[halfFFTSize] = freqRightImag[0]
        freqRightImag[halfFFTSize] = 0
        freqRightImag[0] = 0

        let spectrum = StereoSpectrumBuffers(
            binCount: binCount,
            fftSize: fftSize,
            hopSize: hopSize,
            sampleRate: sampleRate,
            leftReal: freqLeftReal,
            leftImag: freqLeftImag,
            rightReal: freqRightReal,
            rightImag: freqRightImag
        )
        spectrumProcessor(spectrum)

        // Repack Nyquist into imag[0] for vDSP inverse real FFT.
        freqLeftImag[0] = freqLeftReal[halfFFTSize]
        freqRightImag[0] = freqRightReal[halfFFTSize]

        vDSP_fft_zript(fftSetup, &leftSplit, 1, &tempSplit, log2n, FFTDirection(kFFTDirection_Inverse))
        vDSP_fft_zript(fftSetup, &rightSplit, 1, &tempSplit, log2n, FFTDirection(kFFTDirection_Inverse))

        timeLeft.withMemoryRebound(to: DSPComplex.self, capacity: halfFFTSize) { complexPtr in
            vDSP_ztoc(&leftSplit, 1, complexPtr, 2, halfLength)
        }
        timeRight.withMemoryRebound(to: DSPComplex.self, capacity: halfFFTSize) { complexPtr in
            vDSP_ztoc(&rightSplit, 1, complexPtr, 2, halfLength)
        }

        // Apply COLA-normalized synthesis window (includes 1/N inverse FFT scaling).
        vDSP_vmul(timeLeft, 1, synthesisWindow, 1, timeLeft, 1, fftLength)
        vDSP_vmul(timeRight, 1, synthesisWindow, 1, timeRight, 1, fftLength)

        // Overlap-add into accumulator and commit the completed hop to the output ring buffer.
        vDSP_vadd(olaLeft, 1, timeLeft, 1, olaLeft, 1, fftLength)
        vDSP_vadd(olaRight, 1, timeRight, 1, olaRight, 1, fftLength)

        outputRing.write(left: olaLeft, right: olaRight, frameCount: hopSize)

        let overlapCount = fftSize - hopSize
        let floatSize = MemoryLayout<Float>.size
        memmove(olaLeft, olaLeft.advanced(by: hopSize), overlapCount * floatSize)
        memmove(olaRight, olaRight.advanced(by: hopSize), overlapCount * floatSize)
        memset(olaLeft.advanced(by: overlapCount), 0, hopSize * floatSize)
        memset(olaRight.advanced(by: overlapCount), 0, hopSize * floatSize)
    }

    private static func buildWindows(
        fftSize: Int,
        hopSize: Int,
        analysisWindow: UnsafeMutablePointer<Float>,
        synthesisWindow: UnsafeMutablePointer<Float>
    ) {
        let twoPiOverN = (2.0 * Double.pi) / Double(fftSize)
        var periodicHann = [Double](repeating: 0.0, count: fftSize)
        for index in 0..<fftSize {
            periodicHann[index] = 0.5 * (1.0 - cos(twoPiOverN * Double(index)))
        }

        // Compute the periodic overlap-add denominator D[r] = sum_k w[r + k * hopSize]^2.
        // For >= 75% overlap (e.g. 2048 / 512), D[r] is an exact constant (1.5).
        // Dividing synthesisWindow by D[n % hopSize] also preserves perfect reconstruction at 50% overlap.
        let overlapFrames = fftSize / hopSize
        var colaDenominator = [Double](repeating: 0.0, count: hopSize)
        for remainder in 0..<hopSize {
            var sum = 0.0
            for frame in 0..<overlapFrames {
                let sample = periodicHann[remainder + frame * hopSize]
                sum += sample * sample
            }
            colaDenominator[remainder] = sum
        }

        let inverseFFTScale = 1.0 / Double(fftSize)
        for index in 0..<fftSize {
            let weight = periodicHann[index]
            // Factor of 0.5 cancels vDSP_fft_zrip's 2x forward scale so spectrum hooks observe true DFT values.
            analysisWindow[index] = Float(0.5 * weight)
            synthesisWindow[index] = Float((weight / colaDenominator[index % hopSize]) * inverseFFTScale)
        }
    }
}
