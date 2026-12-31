import AudioToolbox
import CPhaslitAtomics
import CoreAudio
import Foundation
import PhaslitCoreAudioHAL
import PhaslitDSP
import PhaslitLocalization

/// Errors thrown while constructing or configuring `RealtimePitchShiftStage`.
package enum RealtimePitchShiftError: Error, LocalizedError, Equatable, Sendable {
    case invalidSampleRate(Double)
    case invalidMaxFrames(Int)
    case audioUnitComponentNotFound
    case audioUnitFailure(operation: String, status: OSStatus)

    package var errorDescription: String? {
        switch self {
        case .invalidSampleRate(let sampleRate):
            return PhaslitL10n.format("error.pitchShift.invalidSampleRate", String(sampleRate))
        case .invalidMaxFrames(let maxFrames):
            return PhaslitL10n.format("error.pitchShift.invalidMaxFrames", maxFrames)
        case .audioUnitComponentNotFound:
            return PhaslitL10n.string("error.pitchShift.audioUnitComponentNotFound")
        case .audioUnitFailure(let operation, let status):
            return PhaslitL10n.format(
                "error.pitchShift.audioUnitFailure",
                operation,
                AudioCaptureError.formatStatus(status)
            )
        }
    }

    package var recoverySuggestion: String? {
        switch self {
        case .invalidSampleRate, .invalidMaxFrames:
            return PhaslitL10n.string("error.pitchShift.recovery.deviceConfig")
        case .audioUnitComponentNotFound, .audioUnitFailure:
            return PhaslitL10n.string("error.pitchShift.recovery.outputDevice")
        }
    }
}

internal struct PitchShiftPullContext {
    var inputLeft: UnsafePointer<Float>?
    var inputRight: UnsafePointer<Float>?
    var availableFrames: UInt32 = 0
    var consumedFrames: UInt32 = 0
}

internal let pitchShiftRenderInputCallback: AURenderCallback = {
    inRefCon, _, _, _, inNumberFrames, ioData in
    let context = inRefCon.assumingMemoryBound(to: PitchShiftPullContext.self)
    guard let ioData else {
        return kAudio_ParamError
    }
    let buffers = UnsafeMutableAudioBufferListPointer(ioData)
    guard buffers.count >= 2, let dstLeft = buffers[0].mData, let dstRight = buffers[1].mData else {
        return kAudio_ParamError
    }

    let requested = Int(inNumberFrames)
    let remaining = max(0, Int(context.pointee.availableFrames) - Int(context.pointee.consumedFrames))
    let copyFrames = min(requested, remaining)
    let floatSize = MemoryLayout<Float>.size
    let copyBytes = copyFrames * floatSize
    let zeroBytes = (requested - copyFrames) * floatSize
    let offset = Int(context.pointee.consumedFrames)

    if copyFrames > 0, let srcLeft = context.pointee.inputLeft, let srcRight = context.pointee.inputRight {
        memcpy(dstLeft, srcLeft.advanced(by: offset), copyBytes)
        memcpy(dstRight, srcRight.advanced(by: offset), copyBytes)
    }
    if zeroBytes > 0 {
        memset(dstLeft.advanced(by: copyBytes), 0, zeroBytes)
        memset(dstRight.advanced(by: copyBytes), 0, zeroBytes)
    }
    buffers[0].mDataByteSize = UInt32(requested * floatSize)
    buffers[1].mDataByteSize = UInt32(requested * floatSize)
    context.pointee.consumedFrames &+= UInt32(copyFrames)
    return noErr
}

/// Real-time safe stereo pitch-shifting stage backed by Apple's `kAudioUnitSubType_NewTimePitch`
/// (`kNewTimePitchParam_Rate = 1.0`) operating synchronously 1:1 on pre-allocated planar buffers.
///
/// All Audio Unit initialization, work buffer allocation, and crossfade lookup table setup occur
/// during `init` on a non-real-time thread. Calling `process(...)` from Core Audio's IOProc runs
/// with zero heap allocations, zero locks, and zero Swift ARC traffic, and bypasses the AU
/// completely when disabled (`isBypassed == true`) with a ~5 ms raised-cosine dry/wet crossfade
/// for click-free transitions. While enabled (`isBypassed == false`), passing through `0` semitones
/// updates only `kNewTimePitchParam_Pitch` without resetting or bypassing the AU.
package final class RealtimePitchShiftStage: @unchecked Sendable {
    package static let defaultMaxFrames: Int = 4096
    private static let crossfadeDurationSeconds: Double = 0.005
    private static let minimumCrossfadeFrames: Int = 64

    package let sampleRate: Double
    package let maxFrames: Int
    package let crossfadeFrameCount: Int
    package let configuredLatencySeconds: TimeInterval

    private let unit: AudioUnit
    private let pullContext: UnsafeMutablePointer<PitchShiftPullContext>
    private let wetLeft: UnsafeMutablePointer<Float>
    private let wetRight: UnsafeMutablePointer<Float>
    private let outputListRaw: UnsafeMutableRawPointer
    private let outputListPointer: UnsafeMutablePointer<AudioBufferList>
    private let fadeInTable: UnsafeMutablePointer<Float>
    private let fadeOutTable: UnsafeMutablePointer<Float>

    private var sampleTime: Double = 0
    private var appliedTranspose: PitchTranspose
    private var targetActive: Bool
    private var appliedResetGeneration: UInt64
    private var fadeIndex: Int

    package init(
        sampleRate: Double,
        maxFrames: Int = RealtimePitchShiftStage.defaultMaxFrames,
        initialControl: PitchShiftControlSnapshot = PitchShiftControlSnapshot()
    ) throws {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw RealtimePitchShiftError.invalidSampleRate(sampleRate)
        }
        guard maxFrames > 0 else {
            throw RealtimePitchShiftError.invalidMaxFrames(maxFrames)
        }

        let fadeCount = max(
            Self.minimumCrossfadeFrames,
            Int((sampleRate * Self.crossfadeDurationSeconds).rounded())
        )

        var componentDescription = AudioComponentDescription(
            componentType: kAudioUnitType_FormatConverter,
            componentSubType: kAudioUnitSubType_NewTimePitch,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &componentDescription) else {
            throw RealtimePitchShiftError.audioUnitComponentNotFound
        }

        var instance: AudioUnit?
        let createStatus = AudioComponentInstanceNew(component, &instance)
        guard createStatus == noErr, let createdUnit = instance else {
            throw RealtimePitchShiftError.audioUnitFailure(
                operation: "AudioComponentInstanceNew",
                status: createStatus
            )
        }

        let allocatedPullContext = UnsafeMutablePointer<PitchShiftPullContext>.allocate(capacity: 1)
        allocatedPullContext.initialize(to: PitchShiftPullContext())

        let allocatedWetLeft = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
        allocatedWetLeft.initialize(repeating: 0, count: maxFrames)
        let allocatedWetRight = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
        allocatedWetRight.initialize(repeating: 0, count: maxFrames)

        let listByteSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride
        let allocatedOutputListRaw = UnsafeMutableRawPointer.allocate(
            byteCount: listByteSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        let allocatedOutputListPointer = allocatedOutputListRaw.assumingMemoryBound(to: AudioBufferList.self)
        allocatedOutputListPointer.pointee.mNumberBuffers = 2

        let allocatedFadeIn = UnsafeMutablePointer<Float>.allocate(capacity: fadeCount)
        let allocatedFadeOut = UnsafeMutablePointer<Float>.allocate(capacity: fadeCount)
        for index in 0..<fadeCount {
            let progress = (Float(index) + 0.5) / Float(fadeCount)
            allocatedFadeOut[index] = 0.5 * (1.0 + cos(Float.pi * progress))
            allocatedFadeIn[index] = 0.5 * (1.0 - cos(Float.pi * progress))
        }

        var didInitializeUnit = false
        func rollback() {
            if didInitializeUnit {
                AudioUnitUninitialize(createdUnit)
            }
            AudioComponentInstanceDispose(createdUnit)
            allocatedPullContext.deinitialize(count: 1)
            allocatedPullContext.deallocate()
            allocatedWetLeft.deallocate()
            allocatedWetRight.deallocate()
            allocatedOutputListRaw.deallocate()
            allocatedFadeIn.deallocate()
            allocatedFadeOut.deallocate()
        }

        do {
            var streamFormat = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 2,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

            var status = AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                0,
                &streamFormat,
                asbdSize
            )
            guard status == noErr else {
                throw RealtimePitchShiftError.audioUnitFailure(
                    operation: "SetInputStreamFormat",
                    status: status
                )
            }

            status = AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Output,
                0,
                &streamFormat,
                asbdSize
            )
            guard status == noErr else {
                throw RealtimePitchShiftError.audioUnitFailure(
                    operation: "SetOutputStreamFormat",
                    status: status
                )
            }

            var maxSlice = UInt32(clamping: maxFrames)
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &maxSlice,
                UInt32(MemoryLayout<UInt32>.size)
            )
            guard status == noErr else {
                throw RealtimePitchShiftError.audioUnitFailure(
                    operation: "SetMaximumFramesPerSlice",
                    status: status
                )
            }

            var renderCallback = AURenderCallbackStruct(
                inputProc: pitchShiftRenderInputCallback,
                inputProcRefCon: UnsafeMutableRawPointer(allocatedPullContext)
            )
            status = AudioUnitSetProperty(
                createdUnit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input,
                0,
                &renderCallback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            )
            guard status == noErr else {
                throw RealtimePitchShiftError.audioUnitFailure(
                    operation: "SetRenderCallback",
                    status: status
                )
            }

            status = AudioUnitInitialize(createdUnit)
            guard status == noErr else {
                throw RealtimePitchShiftError.audioUnitFailure(
                    operation: "AudioUnitInitialize",
                    status: status
                )
            }
            didInitializeUnit = true

            status = AudioUnitSetParameter(
                createdUnit,
                kNewTimePitchParam_Rate,
                kAudioUnitScope_Global,
                0,
                1.0,
                0
            )
            guard status == noErr else {
                throw RealtimePitchShiftError.audioUnitFailure(
                    operation: "SetRate",
                    status: status
                )
            }

            status = AudioUnitSetParameter(
                createdUnit,
                kNewTimePitchParam_Pitch,
                kAudioUnitScope_Global,
                0,
                initialControl.transpose.cents,
                0
            )
            guard status == noErr else {
                throw RealtimePitchShiftError.audioUnitFailure(
                    operation: "SetPitch",
                    status: status
                )
            }

            var latencySeconds: Float64 = 0
            var latencySize = UInt32(MemoryLayout<Float64>.size)
            let latencyStatus = AudioUnitGetProperty(
                createdUnit,
                kAudioUnitProperty_Latency,
                kAudioUnitScope_Global,
                0,
                &latencySeconds,
                &latencySize
            )
            let resolvedLatency: TimeInterval
            if latencyStatus == noErr, latencySeconds.isFinite, latencySeconds > 0 {
                resolvedLatency = latencySeconds
            } else {
                resolvedLatency = 0
            }

            self.sampleRate = sampleRate
            self.maxFrames = maxFrames
            self.crossfadeFrameCount = fadeCount
            self.configuredLatencySeconds = resolvedLatency
            self.unit = createdUnit
            self.pullContext = allocatedPullContext
            self.wetLeft = allocatedWetLeft
            self.wetRight = allocatedWetRight
            self.outputListRaw = allocatedOutputListRaw
            self.outputListPointer = allocatedOutputListPointer
            self.fadeInTable = allocatedFadeIn
            self.fadeOutTable = allocatedFadeOut
            self.appliedTranspose = initialControl.transpose
            self.targetActive = !initialControl.isBypassed
            self.appliedResetGeneration = initialControl.resetGeneration
            self.fadeIndex = fadeCount
        } catch {
            rollback()
            throw error
        }
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        pullContext.deinitialize(count: 1)
        pullContext.deallocate()
        wetLeft.deallocate()
        wetRight.deallocate()
        outputListRaw.deallocate()
        fadeInTable.deallocate()
        fadeOutTable.deallocate()
    }

    /// Processes stereo planar audio on the real-time audio thread using lock-free control updates.
    ///
    /// Supports both out-of-place and in-place (`outputLeft == inputLeft`) invocation with zero
    /// heap allocations, zero locks, and zero Swift ARC traffic.
    package func process(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int,
        controlPointer: UnsafePointer<PhaslitAtomicPitchShiftControl>
    ) {
        if let latest = PitchShiftControlStore.tryLoadRealtime(from: controlPointer) {
            applyControlTransition(latest)
        }

        guard frameCount > 0 else {
            return
        }

        let floatSize = MemoryLayout<Float>.size
        let isFullyBypassed = !targetActive && fadeIndex >= crossfadeFrameCount
        if isFullyBypassed {
            if UnsafeRawPointer(outputLeft) != UnsafeRawPointer(inputLeft) {
                memcpy(outputLeft, inputLeft, frameCount * floatSize)
            }
            if UnsafeRawPointer(outputRight) != UnsafeRawPointer(inputRight) {
                memcpy(outputRight, inputRight, frameCount * floatSize)
            }
            return
        }

        var offset = 0
        while offset < frameCount {
            let chunk = min(frameCount - offset, maxFrames)
            let inL = inputLeft.advanced(by: offset)
            let inR = inputRight.advanced(by: offset)
            let outL = outputLeft.advanced(by: offset)
            let outR = outputRight.advanced(by: offset)

            let status = renderChunk(inputLeft: inL, inputRight: inR, frameCount: chunk)
            guard status == noErr else {
                if UnsafeRawPointer(outL) != UnsafeRawPointer(inL) {
                    memcpy(outL, inL, chunk * floatSize)
                }
                if UnsafeRawPointer(outR) != UnsafeRawPointer(inR) {
                    memcpy(outR, inR, chunk * floatSize)
                }
                fadeIndex = crossfadeFrameCount
                offset += chunk
                continue
            }

            if fadeIndex < crossfadeFrameCount {
                let fadeRemaining = crossfadeFrameCount - fadeIndex
                let fadeFrames = min(chunk, fadeRemaining)
                if targetActive {
                    var index = 0
                    while index < fadeFrames {
                        let dryGain = fadeOutTable[fadeIndex + index]
                        let wetGain = fadeInTable[fadeIndex + index]
                        outL[index] = inL[index] * dryGain + wetLeft[index] * wetGain
                        outR[index] = inR[index] * dryGain + wetRight[index] * wetGain
                        index &+= 1
                    }
                    if fadeFrames < chunk {
                        let tailCount = chunk - fadeFrames
                        memcpy(
                            outL.advanced(by: fadeFrames),
                            wetLeft.advanced(by: fadeFrames),
                            tailCount * floatSize
                        )
                        memcpy(
                            outR.advanced(by: fadeFrames),
                            wetRight.advanced(by: fadeFrames),
                            tailCount * floatSize
                        )
                    }
                } else {
                    var index = 0
                    while index < fadeFrames {
                        let wetGain = fadeOutTable[fadeIndex + index]
                        let dryGain = fadeInTable[fadeIndex + index]
                        outL[index] = wetLeft[index] * wetGain + inL[index] * dryGain
                        outR[index] = wetRight[index] * wetGain + inR[index] * dryGain
                        index &+= 1
                    }
                    if fadeFrames < chunk {
                        let tailCount = chunk - fadeFrames
                        if UnsafeRawPointer(outL) != UnsafeRawPointer(inL) {
                            memcpy(
                                outL.advanced(by: fadeFrames),
                                inL.advanced(by: fadeFrames),
                                tailCount * floatSize
                            )
                        }
                        if UnsafeRawPointer(outR) != UnsafeRawPointer(inR) {
                            memcpy(
                                outR.advanced(by: fadeFrames),
                                inR.advanced(by: fadeFrames),
                                tailCount * floatSize
                            )
                        }
                    }
                }
                fadeIndex += fadeFrames
            } else if targetActive {
                memcpy(outL, wetLeft, chunk * floatSize)
                memcpy(outR, wetRight, chunk * floatSize)
            } else {
                if UnsafeRawPointer(outL) != UnsafeRawPointer(inL) {
                    memcpy(outL, inL, chunk * floatSize)
                }
                if UnsafeRawPointer(outR) != UnsafeRawPointer(inR) {
                    memcpy(outR, inR, chunk * floatSize)
                }
            }

            offset += chunk
        }
    }

    private func applyControlTransition(_ latest: PitchShiftControlSnapshot) {
        let nextActive = !latest.isBypassed
        let resetChanged = latest.resetGeneration != appliedResetGeneration

        if resetChanged {
            appliedResetGeneration = latest.resetGeneration
            appliedTranspose = latest.transpose
            AudioUnitReset(unit, kAudioUnitScope_Global, 0)
            sampleTime = 0
            AudioUnitSetParameter(
                unit,
                kNewTimePitchParam_Pitch,
                kAudioUnitScope_Global,
                0,
                latest.transpose.cents,
                0
            )
            targetActive = nextActive
            fadeIndex = nextActive ? 0 : crossfadeFrameCount
            return
        }

        if nextActive != targetActive {
            let wasFullyBypassed = !targetActive && fadeIndex >= crossfadeFrameCount
            if nextActive {
                if wasFullyBypassed {
                    AudioUnitReset(unit, kAudioUnitScope_Global, 0)
                    sampleTime = 0
                    fadeIndex = 0
                } else {
                    fadeIndex = max(0, min(crossfadeFrameCount, crossfadeFrameCount - fadeIndex))
                }
                appliedTranspose = latest.transpose
                AudioUnitSetParameter(
                    unit,
                    kNewTimePitchParam_Pitch,
                    kAudioUnitScope_Global,
                    0,
                    latest.transpose.cents,
                    0
                )
                targetActive = true
            } else {
                // Keep AU pitch parameter at its prior setting until the wet->dry fadeout completes.
                if fadeIndex >= crossfadeFrameCount {
                    fadeIndex = 0
                } else {
                    fadeIndex = max(0, min(crossfadeFrameCount, crossfadeFrameCount - fadeIndex))
                }
                targetActive = false
            }
            return
        }

        if nextActive, latest.transpose != appliedTranspose {
            appliedTranspose = latest.transpose
            AudioUnitSetParameter(
                unit,
                kNewTimePitchParam_Pitch,
                kAudioUnitScope_Global,
                0,
                latest.transpose.cents,
                0
            )
        } else if !nextActive, fadeIndex >= crossfadeFrameCount {
            appliedTranspose = latest.transpose
        }
    }

    private func renderChunk(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>,
        frameCount: Int
    ) -> OSStatus {
        pullContext.pointee.inputLeft = inputLeft
        pullContext.pointee.inputRight = inputRight
        pullContext.pointee.availableFrames = UInt32(frameCount)
        pullContext.pointee.consumedFrames = 0

        let byteSize = UInt32(frameCount * MemoryLayout<Float>.size)
        outputListPointer.pointee.mNumberBuffers = 2
        let buffers = UnsafeMutableAudioBufferListPointer(outputListPointer)
        buffers[0] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSize,
            mData: UnsafeMutableRawPointer(wetLeft)
        )
        buffers[1] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: byteSize,
            mData: UnsafeMutableRawPointer(wetRight)
        )

        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        timestamp.mSampleTime = sampleTime

        let status = AudioUnitRender(
            unit,
            &flags,
            &timestamp,
            0,
            UInt32(frameCount),
            outputListPointer
        )
        sampleTime += Double(frameCount)
        return status
    }
}
