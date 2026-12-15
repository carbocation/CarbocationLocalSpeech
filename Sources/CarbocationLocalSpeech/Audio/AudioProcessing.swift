import Accelerate
import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation
import OSLog

private let audioCaptureLog = Logger(
    subsystem: "com.carbocation.CarbocationLocalSpeech",
    category: "AudioCapture"
)

public enum AudioPreparationError: Error, LocalizedError, Sendable {
    case unreadableAudio(URL)
    case unsupportedFormat(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableAudio(let url):
            return "Could not read audio at \(url.lastPathComponent)."
        case .unsupportedFormat(let detail):
            return "Unsupported audio format: \(detail)"
        }
    }
}

internal enum AudioPCMUtilities {
    static func mixToMono(_ samples: [Float], channelCount: Int) -> [Float] {
        let channels = max(1, channelCount)
        guard channels > 1 else { return samples }
        let frameCount = samples.count / channels
        guard frameCount > 0 else { return [] }

        var mono = [Float](repeating: 0, count: frameCount)
        samples.withUnsafeBufferPointer { sourceBuffer in
            guard let sourceBase = sourceBuffer.baseAddress else { return }
            mono.withUnsafeMutableBufferPointer { destBuffer in
                guard let destBase = destBuffer.baseAddress else { return }
                let length = vDSP_Length(frameCount)
                let stride = vDSP_Stride(channels)
                // Copy channel 0 into dest, then accumulate remaining channels.
                var zero: Float = 0
                vDSP_vsadd(sourceBase, stride, &zero, destBase, 1, length)
                for channel in 1..<channels {
                    vDSP_vadd(
                        destBase,
                        1,
                        sourceBase.advanced(by: channel),
                        stride,
                        destBase,
                        1,
                        length
                    )
                }
                var scale = 1.0 / Float(channels)
                vDSP_vsmul(destBase, 1, &scale, destBase, 1, length)
            }
        }
        return mono
    }

    static func mixDeinterleavedToMono(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameLength: Int
    ) -> [Float] {
        let count = max(1, channelCount)
        guard frameLength > 0 else { return [] }
        if count == 1 {
            return Array(UnsafeBufferPointer(start: channels[0], count: frameLength))
        }

        var mono = Array(UnsafeBufferPointer(start: channels[0], count: frameLength))
        mono.withUnsafeMutableBufferPointer { destBuffer in
            guard let destBase = destBuffer.baseAddress else { return }
            let length = vDSP_Length(frameLength)
            for channel in 1..<count {
                vDSP_vadd(destBase, 1, channels[channel], 1, destBase, 1, length)
            }
            var scale = 1.0 / Float(count)
            vDSP_vsmul(destBase, 1, &scale, destBase, 1, length)
        }
        return mono
    }

    static func remixInterleaved(
        _ samples: [Float],
        fromChannelCount sourceChannels: Int,
        toChannelCount targetChannels: Int
    ) -> [Float] {
        let src = max(1, sourceChannels)
        let dst = max(1, targetChannels)
        guard src != dst else { return samples }
        if dst == 1 {
            return mixToMono(samples, channelCount: src)
        }
        let frameCount = samples.count / src
        guard frameCount > 0 else { return [] }

        if src == 1 {
            var output = [Float](repeating: 0, count: frameCount * dst)
            for frame in 0..<frameCount {
                let value = samples[frame]
                let base = frame * dst
                for channel in 0..<dst {
                    output[base + channel] = value
                }
            }
            return output
        }

        let mono = mixToMono(samples, channelCount: src)
        var output = [Float](repeating: 0, count: frameCount * dst)
        for frame in 0..<frameCount {
            let value = mono[frame]
            let base = frame * dst
            for channel in 0..<dst {
                output[base + channel] = value
            }
        }
        return output
    }

    static func makePlanarFloatFormat(
        sampleRate: Double,
        channelCount: Int
    ) throws -> AVAudioFormat {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw AudioPreparationError.unsupportedFormat("Sample rate must be positive.")
        }
        guard channelCount > 0, channelCount <= Int(UInt32.max) else {
            throw AudioPreparationError.unsupportedFormat("Channel count must be positive.")
        }
        if channelCount <= 2 {
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: AVAudioChannelCount(channelCount),
                interleaved: false
            ) else {
                throw AudioPreparationError.unsupportedFormat(
                    "Could not create Float32 audio format (\(sampleRate) Hz, \(channelCount) ch)."
                )
            }
            return format
        }

        let layoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channelCount)
        guard let layout = AVAudioChannelLayout(layoutTag: layoutTag) else {
            throw AudioPreparationError.unsupportedFormat(
                "Could not create discrete Float32 audio channel layout (\(sampleRate) Hz, \(channelCount) ch)."
            )
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: false,
            channelLayout: layout
        )
    }

    static func fillPlanarBuffer(
        fromInterleaved samples: [Float],
        channelCount: Int,
        format: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        let channels = max(1, channelCount)
        let frameCount = samples.count / channels
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(max(1, frameCount))
        ),
              let channelData = buffer.floatChannelData
        else {
            throw AudioPreparationError.unsupportedFormat("Could not allocate input PCM buffer.")
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        guard frameCount > 0 else { return buffer }

        if channels == 1 {
            samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                channelData[0].update(from: base, count: frameCount)
            }
        } else {
            samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                let length = vDSP_Length(frameCount)
                let stride = vDSP_Stride(channels)
                var zero: Float = 0
                for channel in 0..<channels {
                    vDSP_vsadd(
                        base.advanced(by: channel),
                        stride,
                        &zero,
                        channelData[channel],
                        1,
                        length
                    )
                }
            }
        }
        return buffer
    }

    static func appendInterleaved(
        fromPlanar buffer: AVAudioPCMBuffer,
        channelCount: Int,
        into output: inout [Float]
    ) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channelData = buffer.floatChannelData else { return }
        let channels = max(1, channelCount)
        if channels == 1 {
            output.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: frameCount))
        } else {
            output.reserveCapacity(output.count + frameCount * channels)
            for frame in 0..<frameCount {
                for channel in 0..<channels {
                    output.append(channelData[channel][frame])
                }
            }
        }
    }
}

public struct AVAssetAudioFileReader: Sendable {
    private static let audioFileReadChunkFrames: AVAudioFrameCount = 65_536

    public init() {}

    public func prepareFile(at url: URL) async throws -> PreparedAudio {
        try await prepareFile(at: url, targetSampleRate: nil)
    }

    public func prepareFile(at url: URL, targetSampleRate: Double?) async throws -> PreparedAudio {
        if let targetSampleRate {
            guard targetSampleRate.isFinite, targetSampleRate > 0 else {
                throw AudioPreparationError.unsupportedFormat("Sample rate must be positive.")
            }
        }
        do {
            return try await prepareWithAssetReader(at: url, targetSampleRate: targetSampleRate)
        } catch {
            return try prepareWithAudioFile(at: url, targetSampleRate: targetSampleRate)
        }
    }

    private func prepareWithAudioFile(at url: URL, targetSampleRate: Double?) throws -> PreparedAudio {
        let audioFile = try AVAudioFile(forReading: url)
        let processingFormat = audioFile.processingFormat
        let sourceSampleRate = processingFormat.sampleRate
        guard sourceSampleRate.isFinite, sourceSampleRate > 0 else {
            throw AudioPreparationError.unsupportedFormat("Missing audio sample rate.")
        }

        let needsResampling = targetSampleRate.map { abs(sourceSampleRate - $0) > 0.000_1 } ?? false
        let outputSampleRate = targetSampleRate ?? sourceSampleRate
        let resampler = needsResampling
            ? StreamingAudioResampler(targetSampleRate: outputSampleRate, targetChannelCount: 1)
            : nil

        let totalFrames = max(Int64(0), audioFile.length)
        let chunkCapacity = totalFrames > 0
            ? AVAudioFrameCount(min(Int64(Self.audioFileReadChunkFrames), totalFrames))
            : Self.audioFileReadChunkFrames

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: processingFormat,
            frameCapacity: max(1, chunkCapacity)
        ) else {
            throw AudioPreparationError.unreadableAudio(url)
        }

        var mono: [Float] = []
        if totalFrames > 0 {
            let estimatedFrames = Int((Double(totalFrames) * outputSampleRate / sourceSampleRate).rounded(.up))
            mono.reserveCapacity(max(0, estimatedFrames))
        }

        var consumedFrames: Int64 = 0
        while audioFile.framePosition < audioFile.length {
            buffer.frameLength = 0
            try audioFile.read(into: buffer)
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { break }
            guard let channels = buffer.floatChannelData else {
                throw AudioPreparationError.unsupportedFormat("Expected floating-point PCM.")
            }

            let chunkMono = AudioPCMUtilities.mixDeinterleavedToMono(
                channels: channels,
                channelCount: Int(buffer.format.channelCount),
                frameLength: frames
            )
            if let resampler {
                let sourceChunk = AudioChunk(
                    samples: chunkMono,
                    sampleRate: sourceSampleRate,
                    channelCount: 1,
                    startTime: Double(consumedFrames) / sourceSampleRate,
                    duration: Double(frames) / sourceSampleRate
                )
                let converted = try resampler.process(sourceChunk)
                mono.append(contentsOf: converted.samples)
            } else {
                mono.append(contentsOf: chunkMono)
            }
            consumedFrames += Int64(frames)
        }

        if let resampler, let tail = try resampler.flush() {
            mono.append(contentsOf: tail.samples)
        }

        return PreparedAudio(
            samples: mono,
            sampleRate: outputSampleRate,
            duration: Double(mono.count) / outputSampleRate
        )
    }

    private func prepareWithAssetReader(at url: URL, targetSampleRate: Double?) async throws -> PreparedAudio {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw AudioPreparationError.unsupportedFormat("No audio track.")
        }

        let reader = try AVAssetReader(asset: asset)
        let outputSettings = Self.assetReaderOutputSettings(targetSampleRate: targetSampleRate)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AudioPreparationError.unsupportedFormat("Could not create an audio track reader.")
        }
        reader.add(output)

        guard reader.startReading() else {
            throw reader.error ?? AudioPreparationError.unreadableAudio(url)
        }

        var mono: [Float] = []
        var sampleRate: Double?
        while let sampleBuffer = output.copyNextSampleBuffer() {
            try appendMonoSamples(from: sampleBuffer, to: &mono, sampleRate: &sampleRate)
        }

        if reader.status == .failed {
            throw reader.error ?? AudioPreparationError.unreadableAudio(url)
        }
        guard let sampleRate, sampleRate > 0 else {
            throw AudioPreparationError.unsupportedFormat("Missing audio sample rate.")
        }

        if let targetSampleRate, abs(sampleRate - targetSampleRate) > 0.000_1 {
            let chunk = AudioChunk(
                samples: mono,
                sampleRate: sampleRate,
                channelCount: 1,
                startTime: 0,
                duration: Double(mono.count) / sampleRate
            )
            let converted = try StreamingAudioResampler.convertOneShot(
                chunk,
                targetSampleRate: targetSampleRate,
                targetChannelCount: 1
            )
            return PreparedAudio(
                samples: converted.samples,
                sampleRate: converted.sampleRate,
                duration: converted.duration
            )
        }

        return PreparedAudio(
            samples: mono,
            sampleRate: sampleRate,
            duration: Double(mono.count) / sampleRate
        )
    }

    private func appendMonoSamples(
        from sampleBuffer: CMSampleBuffer,
        to mono: inout [Float],
        sampleRate: inout Double?
    ) throws {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let streamDescriptionPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)
        else {
            throw AudioPreparationError.unsupportedFormat("Missing audio stream description.")
        }

        let streamDescription = streamDescriptionPointer.pointee
        guard streamDescription.mFormatID == kAudioFormatLinearPCM,
              streamDescription.mBitsPerChannel == 32,
              streamDescription.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              streamDescription.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        else {
            throw AudioPreparationError.unsupportedFormat("Expected interleaved 32-bit float PCM.")
        }

        let channelCount = max(1, Int(streamDescription.mChannelsPerFrame))
        if sampleRate == nil {
            sampleRate = streamDescription.mSampleRate
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }

        let byteCount = CMBlockBufferGetDataLength(blockBuffer)
        guard byteCount > 0 else { return }

        var data = Data(count: byteCount)
        try data.withUnsafeMutableBytes { bytes in
            guard let destination = bytes.baseAddress else { return }
            let status = CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: byteCount,
                destination: destination
            )
            guard status == noErr else {
                throw AudioPreparationError.unsupportedFormat("Could not copy decoded audio sample buffer.")
            }
        }

        data.withUnsafeBytes { bytes in
            let floatSamples = bytes.bindMemory(to: Float.self)
            if channelCount == 1 {
                mono.append(contentsOf: floatSamples)
            } else {
                let interleaved = Array(floatSamples)
                mono.append(contentsOf: AudioPCMUtilities.mixToMono(interleaved, channelCount: channelCount))
            }
        }
    }

    private static func assetReaderOutputSettings(targetSampleRate: Double?) -> [String: Any] {
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        if let targetSampleRate {
            settings[AVSampleRateKey] = targetSampleRate
            settings[AVNumberOfChannelsKey] = 1
        }
        return settings
    }
}

public final class StreamingAudioResampler: @unchecked Sendable {
    public let targetSampleRate: Double
    public let targetChannelCount: Int

    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var outputFormat: AVAudioFormat?
    private var activeSourceSampleRate: Double?
    private var segmentAnchorTime: TimeInterval?
    private var emittedFramesInSegment: Int64 = 0
    private var expectedNextInputTime: TimeInterval?
    private var pendingRecoveryEvent: AudioCaptureRecoveryEvent?

    public init(targetSampleRate: Double = 16_000, targetChannelCount: Int = 1) {
        self.targetSampleRate = targetSampleRate
        self.targetChannelCount = max(1, targetChannelCount)
    }

    public func reset() {
        lock.lock()
        resetLocked()
        lock.unlock()
    }

    public func process(_ chunk: AudioChunk) throws -> AudioChunk {
        guard chunk.sampleRate.isFinite, chunk.sampleRate > 0,
              targetSampleRate.isFinite, targetSampleRate > 0
        else {
            throw AudioPreparationError.unsupportedFormat("Sample rate must be positive.")
        }

        lock.lock()
        defer { lock.unlock() }

        let sourceChannels = max(1, chunk.channelCount)
        let inputFrames = chunk.samples.count / sourceChannels
        if chunk.recoveryEvent != nil {
            resetConverterAndAnchorLocked(startTime: chunk.startTime)
            pendingRecoveryEvent = chunk.recoveryEvent
        } else if let expected = expectedNextInputTime {
            let tolerance = max(0.25, min(1.0, max(0.05, chunk.duration) * 2))
            if abs(chunk.startTime - expected) > tolerance {
                resetConverterAndAnchorLocked(startTime: chunk.startTime)
            }
        }

        if segmentAnchorTime == nil {
            segmentAnchorTime = chunk.startTime
        }
        expectedNextInputTime = chunk.startTime + chunk.duration

        guard inputFrames > 0 else {
            let recovery = pendingRecoveryEvent
            pendingRecoveryEvent = nil
            return AudioChunk(
                samples: [],
                sampleRate: targetSampleRate,
                channelCount: targetChannelCount,
                startTime: chunk.startTime,
                duration: 0,
                recoveryEvent: recovery
            )
        }

        let remixed = AudioPCMUtilities.remixInterleaved(
            chunk.samples,
            fromChannelCount: sourceChannels,
            toChannelCount: targetChannelCount
        )

        if abs(chunk.sampleRate - targetSampleRate) <= 0.000_1 {
            if converter != nil {
                converter = nil
                inputFormat = nil
                activeSourceSampleRate = nil
                segmentAnchorTime = chunk.startTime
                emittedFramesInSegment = 0
            }
            let outFrames = remixed.count / targetChannelCount
            let startTime = (segmentAnchorTime ?? chunk.startTime) + Double(emittedFramesInSegment) / targetSampleRate
            emittedFramesInSegment += Int64(outFrames)
            let recovery = pendingRecoveryEvent
            pendingRecoveryEvent = nil
            return AudioChunk(
                samples: remixed,
                sampleRate: targetSampleRate,
                channelCount: targetChannelCount,
                startTime: startTime,
                duration: Double(outFrames) / targetSampleRate,
                recoveryEvent: recovery
            )
        }

        let (activeConverter, activeInputFormat, activeOutputFormat) = try ensureConverterLocked(
            sourceSampleRate: chunk.sampleRate,
            chunkStartTime: chunk.startTime
        )
        let inputBuffer = try AudioPCMUtilities.fillPlanarBuffer(
            fromInterleaved: remixed,
            channelCount: targetChannelCount,
            format: activeInputFormat
        )
        let outputSamples = try Self.convertStreamingBuffer(
            inputBuffer,
            using: activeConverter,
            outputFormat: activeOutputFormat,
            targetChannelCount: targetChannelCount,
            sourceSampleRate: chunk.sampleRate,
            targetSampleRate: targetSampleRate
        )

        let outFrames = outputSamples.count / targetChannelCount
        let startTime = (segmentAnchorTime ?? chunk.startTime) + Double(emittedFramesInSegment) / targetSampleRate
        emittedFramesInSegment += Int64(outFrames)
        let recovery: AudioCaptureRecoveryEvent?
        if outFrames > 0 {
            recovery = pendingRecoveryEvent
            pendingRecoveryEvent = nil
        } else {
            recovery = nil
        }

        return AudioChunk(
            samples: outputSamples,
            sampleRate: targetSampleRate,
            channelCount: targetChannelCount,
            startTime: startTime,
            duration: Double(outFrames) / targetSampleRate,
            recoveryEvent: recovery
        )
    }

    public func flush() throws -> AudioChunk? {
        lock.lock()
        defer { lock.unlock() }

        guard let activeConverter = converter,
              let activeOutputFormat = outputFormat
        else {
            let recovery = pendingRecoveryEvent
            resetLocked()
            if let recovery {
                return AudioChunk(
                    samples: [],
                    sampleRate: targetSampleRate,
                    channelCount: targetChannelCount,
                    startTime: segmentAnchorTime ?? 0,
                    duration: 0,
                    recoveryEvent: recovery
                )
            }
            return nil
        }

        let tailSamples = try Self.flushConverter(
            activeConverter,
            outputFormat: activeOutputFormat,
            targetChannelCount: targetChannelCount
        )
        let startTime = (segmentAnchorTime ?? 0) + Double(emittedFramesInSegment) / targetSampleRate
        let recovery = pendingRecoveryEvent
        resetLocked()

        let outFrames = tailSamples.count / targetChannelCount
        guard outFrames > 0 || recovery != nil else { return nil }
        return AudioChunk(
            samples: tailSamples,
            sampleRate: targetSampleRate,
            channelCount: targetChannelCount,
            startTime: startTime,
            duration: Double(outFrames) / targetSampleRate,
            recoveryEvent: recovery
        )
    }

    public static func convertOneShot(
        _ chunk: AudioChunk,
        targetSampleRate: Double,
        targetChannelCount: Int = 1
    ) throws -> AudioChunk {
        guard chunk.sampleRate.isFinite, chunk.sampleRate > 0,
              targetSampleRate.isFinite, targetSampleRate > 0
        else {
            throw AudioPreparationError.unsupportedFormat("Sample rate must be positive.")
        }

        let targetChannels = max(1, targetChannelCount)
        let remixed = AudioPCMUtilities.remixInterleaved(
            chunk.samples,
            fromChannelCount: max(1, chunk.channelCount),
            toChannelCount: targetChannels
        )
        let inputFrames = remixed.count / targetChannels

        guard inputFrames > 0 else {
            return AudioChunk(
                samples: [],
                sampleRate: targetSampleRate,
                channelCount: targetChannels,
                startTime: chunk.startTime,
                duration: 0,
                recoveryEvent: chunk.recoveryEvent
            )
        }

        guard abs(chunk.sampleRate - targetSampleRate) > 0.000_1 else {
            return AudioChunk(
                samples: remixed,
                sampleRate: targetSampleRate,
                channelCount: targetChannels,
                startTime: chunk.startTime,
                duration: Double(inputFrames) / targetSampleRate,
                recoveryEvent: chunk.recoveryEvent
            )
        }

        let inputFormat = try AudioPCMUtilities.makePlanarFloatFormat(
            sampleRate: chunk.sampleRate,
            channelCount: targetChannels
        )
        let outputFormat = try AudioPCMUtilities.makePlanarFloatFormat(
            sampleRate: targetSampleRate,
            channelCount: targetChannels
        )
        let converter = try makeConverter(from: inputFormat, to: outputFormat)
        let inputBuffer = try AudioPCMUtilities.fillPlanarBuffer(
            fromInterleaved: remixed,
            channelCount: targetChannels,
            format: inputFormat
        )
        let outputSamples = try convertBufferEndOfStream(
            inputBuffer,
            using: converter,
            outputFormat: outputFormat,
            targetChannelCount: targetChannels,
            sourceSampleRate: chunk.sampleRate,
            targetSampleRate: targetSampleRate
        )

        let outFrames = outputSamples.count / targetChannels
        return AudioChunk(
            samples: outputSamples,
            sampleRate: targetSampleRate,
            channelCount: targetChannels,
            startTime: chunk.startTime,
            duration: Double(outFrames) / targetSampleRate,
            recoveryEvent: chunk.recoveryEvent
        )
    }

    private func ensureConverterLocked(
        sourceSampleRate: Double,
        chunkStartTime: TimeInterval
    ) throws -> (AVAudioConverter, AVAudioFormat, AVAudioFormat) {
        if let converter,
           let inputFormat,
           let outputFormat,
           let activeSourceSampleRate,
           abs(activeSourceSampleRate - sourceSampleRate) <= 0.000_1 {
            return (converter, inputFormat, outputFormat)
        }

        let newInputFormat = try AudioPCMUtilities.makePlanarFloatFormat(
            sampleRate: sourceSampleRate,
            channelCount: targetChannelCount
        )
        let newOutputFormat = try AudioPCMUtilities.makePlanarFloatFormat(
            sampleRate: targetSampleRate,
            channelCount: targetChannelCount
        )
        let newConverter = try Self.makeConverter(from: newInputFormat, to: newOutputFormat)

        if self.converter != nil {
            segmentAnchorTime = chunkStartTime
            emittedFramesInSegment = 0
        }
        self.converter = newConverter
        self.inputFormat = newInputFormat
        self.outputFormat = newOutputFormat
        self.activeSourceSampleRate = sourceSampleRate
        return (newConverter, newInputFormat, newOutputFormat)
    }

    private func resetConverterAndAnchorLocked(startTime: TimeInterval) {
        converter?.reset()
        segmentAnchorTime = startTime
        emittedFramesInSegment = 0
    }

    private func resetLocked() {
        converter?.reset()
        converter = nil
        inputFormat = nil
        outputFormat = nil
        activeSourceSampleRate = nil
        segmentAnchorTime = nil
        emittedFramesInSegment = 0
        expectedNextInputTime = nil
        pendingRecoveryEvent = nil
    }

    private static func makeConverter(
        from inputFormat: AVAudioFormat,
        to outputFormat: AVAudioFormat
    ) throws -> AVAudioConverter {
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw AudioPreparationError.unsupportedFormat(
                "Could not create audio resampler from \(inputFormat.sampleRate) Hz to \(outputFormat.sampleRate) Hz."
            )
        }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        return converter
    }

    private static func convertStreamingBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        outputFormat: AVAudioFormat,
        targetChannelCount: Int,
        sourceSampleRate: Double,
        targetSampleRate: Double
    ) throws -> [Float] {
        let estimatedFrames = ceil(Double(inputBuffer.frameLength) * targetSampleRate / sourceSampleRate)
        let outputCapacity = AVAudioFrameCount(max(256, min(Double(UInt32.max - 1_024), estimatedFrames + 1_024)))
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: outputCapacity
        ) else {
            throw AudioPreparationError.unsupportedFormat("Could not allocate resampler output buffer.")
        }

        var didProvideInput = false
        var output: [Float] = []
        output.reserveCapacity(Int(estimatedFrames) * targetChannelCount)

        while true {
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                if didProvideInput {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                didProvideInput = true
                outStatus.pointee = .haveData
                return inputBuffer
            }
            if let conversionError {
                throw conversionError
            }

            AudioPCMUtilities.appendInterleaved(
                fromPlanar: outputBuffer,
                channelCount: targetChannelCount,
                into: &output
            )

            switch status {
            case .haveData:
                if outputBuffer.frameLength == 0 {
                    return output
                }
                continue
            case .inputRanDry, .endOfStream:
                return output
            case .error:
                throw AudioPreparationError.unsupportedFormat("Audio sample-rate conversion failed.")
            @unknown default:
                throw AudioPreparationError.unsupportedFormat("Audio sample-rate conversion returned an unknown status.")
            }
        }
    }

    private static func flushConverter(
        _ converter: AVAudioConverter,
        outputFormat: AVAudioFormat,
        targetChannelCount: Int
    ) throws -> [Float] {
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: 4_096
        ) else {
            throw AudioPreparationError.unsupportedFormat("Could not allocate resampler flush buffer.")
        }

        var output: [Float] = []
        while true {
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if let conversionError {
                throw conversionError
            }

            AudioPCMUtilities.appendInterleaved(
                fromPlanar: outputBuffer,
                channelCount: targetChannelCount,
                into: &output
            )

            switch status {
            case .haveData:
                if outputBuffer.frameLength == 0 {
                    return output
                }
                continue
            case .endOfStream, .inputRanDry:
                return output
            case .error:
                throw AudioPreparationError.unsupportedFormat("Audio sample-rate flush failed.")
            @unknown default:
                throw AudioPreparationError.unsupportedFormat("Audio sample-rate flush returned an unknown status.")
            }
        }
    }

    private static func convertBufferEndOfStream(
        _ inputBuffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        outputFormat: AVAudioFormat,
        targetChannelCount: Int,
        sourceSampleRate: Double,
        targetSampleRate: Double
    ) throws -> [Float] {
        let estimatedFrames = ceil(Double(inputBuffer.frameLength) * targetSampleRate / sourceSampleRate)
        let outputCapacity = AVAudioFrameCount(max(256, min(Double(UInt32.max - 4_096), estimatedFrames + 4_096)))
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: outputCapacity
        ) else {
            throw AudioPreparationError.unsupportedFormat("Could not allocate resampler output buffer.")
        }

        var didProvideInput = false
        var output: [Float] = []
        output.reserveCapacity(Int(estimatedFrames) * targetChannelCount)

        while true {
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                if didProvideInput {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                didProvideInput = true
                outStatus.pointee = .haveData
                return inputBuffer
            }
            if let conversionError {
                throw conversionError
            }

            AudioPCMUtilities.appendInterleaved(
                fromPlanar: outputBuffer,
                channelCount: targetChannelCount,
                into: &output
            )

            switch status {
            case .haveData, .inputRanDry:
                if status == .haveData && outputBuffer.frameLength == 0 {
                    return output
                }
                continue
            case .endOfStream:
                return output
            case .error:
                throw AudioPreparationError.unsupportedFormat("Audio sample-rate conversion failed.")
            @unknown default:
                throw AudioPreparationError.unsupportedFormat("Audio sample-rate conversion returned an unknown status.")
            }
        }
    }
}

public struct AudioResampler16kMono: AudioPreparing {
    public var targetSampleRate: Double
    private let reader: AVAssetAudioFileReader

    public init(targetSampleRate: Double = 16_000, reader: AVAssetAudioFileReader = AVAssetAudioFileReader()) {
        self.targetSampleRate = targetSampleRate
        self.reader = reader
    }

    public func prepareFile(at url: URL) async throws -> PreparedAudio {
        try await reader.prepareFile(at: url, targetSampleRate: targetSampleRate)
    }

    public func prepareChunk(_ chunk: AudioChunk) throws -> AudioChunk {
        try StreamingAudioResampler.convertOneShot(
            chunk,
            targetSampleRate: targetSampleRate,
            targetChannelCount: 1
        )
    }
}

public enum AudioLevelMeter {
    public static func measure(samples: [Float], time: TimeInterval = 0) -> AudioLevel {
        guard !samples.isEmpty else {
            return AudioLevel(rms: 0, peak: 0, time: time)
        }
        var rms: Float = 0
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let count = vDSP_Length(buffer.count)
            vDSP_rmsqv(base, 1, &rms, count)
            vDSP_maxmgv(base, 1, &peak, count)
        }
        return AudioLevel(
            rms: rms,
            peak: peak,
            time: time
        )
    }
}

internal final class CaptureTiming: @unchecked Sendable {
    private let lock = NSLock()
    private var nextStartTime: TimeInterval = 0

    func advance(by duration: TimeInterval) {
        guard duration.isFinite, duration > 0 else { return }
        lock.lock()
        nextStartTime += duration
        lock.unlock()
    }

    func claim(duration: TimeInterval) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        let start = nextStartTime
        nextStartTime += duration
        return start
    }
}

internal struct CaptureMonotonicTimestamp: Hashable, Sendable {
    private var uptimeNanoseconds: UInt64

    static func now() -> Self {
        Self(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }

    func duration(to end: Self = .now()) -> TimeInterval {
        guard end.uptimeNanoseconds >= uptimeNanoseconds else { return 0 }
        return Double(end.uptimeNanoseconds - uptimeNanoseconds) / 1_000_000_000
    }
}

internal final class CaptureRecoveryMarker: @unchecked Sendable {
    struct Context: Sendable {
        var reason: AudioCaptureRecoveryReason
        var attemptCount: Int
        var startedAt: CaptureMonotonicTimestamp
        var message: String?
    }

    private let lock = NSLock()
    private let timing: CaptureTiming
    private var context: Context?

    init(context: Context?, timing: CaptureTiming) {
        self.context = context
        self.timing = timing
    }

    func take() -> AudioCaptureRecoveryEvent? {
        lock.lock()
        guard let context else {
            lock.unlock()
            return nil
        }
        self.context = nil
        lock.unlock()

        let unavailableDuration = context.startedAt.duration()
        timing.advance(by: unavailableDuration)
        return AudioCaptureRecoveryEvent(
            reason: context.reason,
            attemptCount: context.attemptCount,
            unavailableDuration: unavailableDuration,
            message: context.message
        )
    }
}

@_spi(Internal) public final class CaptureChunkBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let resumeQueue: DispatchQueue
    private let maximumBufferedDuration: TimeInterval

    private var chunks: [AudioChunk] = []
    private var bufferedDuration: TimeInterval = 0
    private var droppedChunkCount = 0
    private var isFinished = false
    private var finishError: Error?
    private var waitingContinuation: CheckedContinuation<AudioChunk?, Error>?

    public init(
        label: String = "CarbocationLocalSpeech.CaptureChunkBuffer.resume",
        maximumBufferedDuration: TimeInterval
    ) {
        self.resumeQueue = DispatchQueue(label: label, qos: .userInitiated)
        self.maximumBufferedDuration = max(0.1, maximumBufferedDuration)
    }

    public var totalDroppedChunks: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedChunkCount
    }

    public var currentBufferedDuration: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return bufferedDuration
    }

    public func enqueue(_ chunk: AudioChunk) {
        var droppedNow = 0

        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }

        if let waiter = waitingContinuation, chunks.isEmpty {
            waitingContinuation = nil
            lock.unlock()
            resumeQueue.async {
                waiter.resume(returning: chunk)
            }
            return
        }

        chunks.append(chunk)
        bufferedDuration += max(0, chunk.duration)
        while chunks.count > 1, bufferedDuration > maximumBufferedDuration + 1e-6 {
            let dropped = chunks.removeFirst()
            bufferedDuration = max(0, bufferedDuration - max(0, dropped.duration))
            droppedNow += 1
            droppedChunkCount += 1
        }
        lock.unlock()

        if droppedNow > 0 {
            audioCaptureLog.warning("Dropped \(droppedNow, privacy: .public) buffered audio chunks because downstream capture consumer fell behind")
        }
    }

    public func finish(throwing error: Error? = nil) {
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        isFinished = true
        finishError = error
        let waiter: CheckedContinuation<AudioChunk?, Error>?
        if chunks.isEmpty {
            waiter = waitingContinuation
            waitingContinuation = nil
        } else {
            waiter = nil
        }
        lock.unlock()

        if let waiter {
            resumeQueue.async {
                if let error {
                    waiter.resume(throwing: error)
                } else {
                    waiter.resume(returning: nil)
                }
            }
        }
    }

    public func cancel() {
        lock.lock()
        isFinished = true
        chunks.removeAll()
        bufferedDuration = 0
        let waiter = waitingContinuation
        waitingContinuation = nil
        lock.unlock()

        if let waiter {
            resumeQueue.async {
                waiter.resume(returning: nil)
            }
        }
    }

    public func next() async throws -> AudioChunk? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AudioChunk?, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !chunks.isEmpty {
                    let chunk = chunks.removeFirst()
                    bufferedDuration = max(0, bufferedDuration - max(0, chunk.duration))
                    lock.unlock()
                    continuation.resume(returning: chunk)
                    return
                }
                if isFinished {
                    let error = finishError
                    lock.unlock()
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: nil)
                    }
                    return
                }
                waitingContinuation = continuation
                lock.unlock()
            }
        } onCancel: { [weak self] in
            self?.cancelWaitingConsumer()
        }
    }

    public func makeStream(
        onTermination: @escaping @Sendable () -> Void
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        let lifecycle = CaptureStreamLifecycleToken { [weak self] in
            self?.cancel()
            onTermination()
        }
        return AsyncThrowingStream {
            do {
                let chunk = try await withTaskCancellationHandler {
                    try await self.next()
                } onCancel: {
                    lifecycle.end()
                }
                if chunk == nil {
                    lifecycle.end()
                }
                return chunk
            } catch {
                lifecycle.end()
                throw error
            }
        }
    }

    private func cancelWaitingConsumer() {
        lock.lock()
        let waiter = waitingContinuation
        waitingContinuation = nil
        lock.unlock()

        if let waiter {
            resumeQueue.async {
                waiter.resume(throwing: CancellationError())
            }
        }
    }
}

private final class CaptureStreamLifecycleToken: @unchecked Sendable {
    private let lock = NSLock()
    private var onEnd: (() -> Void)?

    init(_ onEnd: @escaping @Sendable () -> Void) {
        self.onEnd = onEnd
    }

    func end() {
        lock.lock()
        let action = onEnd
        onEnd = nil
        lock.unlock()
        action?()
    }

    deinit {
        end()
    }
}

@_spi(Internal) public struct AudioChunkAccumulator: Sendable {
    public let targetFrameDuration: TimeInterval

    private var samples: [Float] = []
    private var sampleRate: Double?
    private var channelCount: Int = 1
    private var chunkStartTime: TimeInterval?
    private var pendingRecoveryEvent: AudioCaptureRecoveryEvent?

    public init(targetFrameDuration: TimeInterval) {
        self.targetFrameDuration = max(0.01, targetFrameDuration)
    }

    public mutating func append(_ chunk: AudioChunk) -> [AudioChunk] {
        let channels = max(1, chunk.channelCount)
        let incomingFrames = chunk.samples.count / channels
        guard incomingFrames > 0,
              chunk.sampleRate.isFinite,
              chunk.sampleRate > 0
        else {
            if let recovery = chunk.recoveryEvent {
                pendingRecoveryEvent = recovery
            }
            return []
        }

        var emitted: [AudioChunk] = []
        let formatChanged = sampleRate.map { abs($0 - chunk.sampleRate) > 0.000_1 } ?? false
            || (sampleRate != nil && channelCount != channels)
        if chunk.recoveryEvent != nil || formatChanged {
            if let flushed = flush() {
                emitted.append(flushed)
            }
        }

        if sampleRate == nil {
            sampleRate = chunk.sampleRate
            channelCount = channels
            chunkStartTime = chunk.startTime
        }
        if let recovery = chunk.recoveryEvent {
            pendingRecoveryEvent = recovery
        }

        let validSampleCount = incomingFrames * channels
        samples.append(contentsOf: chunk.samples.prefix(validSampleCount))

        let activeSampleRate = sampleRate ?? chunk.sampleRate
        let targetFrames = max(256, Int((targetFrameDuration * activeSampleRate).rounded()))
        let targetSamples = targetFrames * channelCount

        while samples.count >= targetSamples {
            let chunkSamples = Array(samples.prefix(targetSamples))
            samples.removeFirst(targetSamples)
            let duration = Double(targetFrames) / activeSampleRate
            let start = chunkStartTime ?? chunk.startTime
            chunkStartTime = start + duration
            let recovery = pendingRecoveryEvent
            pendingRecoveryEvent = nil
            emitted.append(AudioChunk(
                samples: chunkSamples,
                sampleRate: activeSampleRate,
                channelCount: channelCount,
                startTime: start,
                duration: duration,
                recoveryEvent: recovery
            ))
        }

        return emitted
    }

    public mutating func flush() -> AudioChunk? {
        guard let activeSampleRate = sampleRate,
              !samples.isEmpty
        else {
            sampleRate = nil
            chunkStartTime = nil
            return nil
        }

        let frames = samples.count / channelCount
        let duration = Double(frames) / activeSampleRate
        let start = chunkStartTime ?? 0
        let recovery = pendingRecoveryEvent
        let emitted = AudioChunk(
            samples: samples,
            sampleRate: activeSampleRate,
            channelCount: channelCount,
            startTime: start,
            duration: duration,
            recoveryEvent: recovery
        )
        samples.removeAll(keepingCapacity: true)
        sampleRate = nil
        chunkStartTime = nil
        pendingRecoveryEvent = nil
        return emitted
    }
}

public final class AVAudioEngineCaptureSession: AudioCapturing, @unchecked Sendable {
    private enum CaptureLifecycleState {
        case idle
        case starting
        case running
        case interrupted
        case recovering
        case stopping
        case failed
    }

    private struct RecoveryAttempt {
        var configuration: AudioCaptureConfiguration
        var reason: AudioCaptureRecoveryReason
        var startedAt: CaptureMonotonicTimestamp
        var attemptCount: Int
    }

    private let lock = NSLock()
    private let stopQueue = DispatchQueue(
        label: "CarbocationLocalSpeech.AVAudioEngineCaptureSession.stop",
        qos: .userInitiated
    )

    private var state: CaptureLifecycleState = .idle
    private var sessionGeneration: UInt64 = 0
    private var engineGeneration: UInt64 = 0
    private var engine: AVAudioEngine?
    private var engineObserver: NSObjectProtocol?
    private var sessionObservers: [NSObjectProtocol] = []
    private var buffer: CaptureChunkBuffer?
    private var timing: CaptureTiming?
    private var activeConfiguration: AudioCaptureConfiguration?
    private var recoveryTask: Task<Void, Never>?
    private var pendingRecoveryReason: AudioCaptureRecoveryReason?
    private var recoveryStartedAt: CaptureMonotonicTimestamp?
    private var consecutiveRecoveryAttempts = 0
#if os(iOS)
    private var didConfigureApplicationAudioSession = false
#endif

    public init() {}

    public func start(configuration: AudioCaptureConfiguration = AudioCaptureConfiguration()) -> AsyncThrowingStream<AudioChunk, Error> {
        stop()
        let buffer = CaptureChunkBuffer(
            label: "CarbocationLocalSpeech.AVAudioEngineCaptureSession.drain",
            maximumBufferedDuration: configuration.resilience.retainedBufferDuration
        )
        let sessionGeneration = beginSession(
            configuration: configuration,
            buffer: buffer
        )
        installSessionObservers(makeSessionObservers(for: sessionGeneration), sessionGeneration: sessionGeneration)

        let startTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try await prepareToStart(configuration: configuration)
                try Task.checkCancellation()
                _ = try startEngine(
                    configuration: configuration,
                    sessionGeneration: sessionGeneration,
                    recoveryContext: nil
                )
            } catch {
                failSession(sessionGeneration: sessionGeneration, error: error)
            }
        }

        return buffer.makeStream { [weak self] in
            startTask.cancel()
            self?.stop(sessionGeneration: sessionGeneration)
        }
    }

    private func beginSession(
        configuration: AudioCaptureConfiguration,
        buffer: CaptureChunkBuffer
    ) -> UInt64 {
        lock.lock()
        sessionGeneration &+= 1
        engineGeneration &+= 1
        let generation = sessionGeneration
        state = .starting
        self.buffer = buffer
        self.timing = CaptureTiming()
        activeConfiguration = configuration
        pendingRecoveryReason = nil
        recoveryStartedAt = nil
        consecutiveRecoveryAttempts = 0
        lock.unlock()

        audioCaptureLog.info("Starting audio capture session generation=\(generation, privacy: .public)")
        return generation
    }

    private func startEngine(
        configuration: AudioCaptureConfiguration,
        sessionGeneration: UInt64,
        recoveryContext: CaptureRecoveryMarker.Context?
    ) throws -> Bool {
        guard let resources = reserveEngineStart(for: sessionGeneration) else {
            throw CancellationError()
        }

        let engineGeneration = resources.engineGeneration
        let buffer = resources.buffer
        let timing = resources.timing
        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        if configuration.enablesVoiceProcessing {
            do {
                try inputNode.setVoiceProcessingEnabled(true)
            } catch {
                audioCaptureLog.warning(
                    "Voice processing could not be enabled; falling back to standard input capture: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate.isFinite,
              format.sampleRate > 0,
              format.channelCount > 0
        else {
            throw AudioCaptureError.inputRouteUnavailable
        }

        let frames = max(256, AVAudioFrameCount(configuration.frameDuration * format.sampleRate))
        let targetChannelCount = max(1, configuration.preferredChannelCount)
        let recoveryMarker = CaptureRecoveryMarker(context: recoveryContext, timing: timing)

        inputNode.installTap(onBus: 0, bufferSize: frames, format: format) { [weak self] pcmBuffer, _ in
            guard let self,
                  self.isCurrentEngine(sessionGeneration: sessionGeneration, engineGeneration: engineGeneration),
                  let chunk = Self.makeChunk(
                    from: pcmBuffer,
                    targetChannelCount: targetChannelCount,
                    timing: timing,
                    recoveryMarker: recoveryMarker
                  )
            else { return }
            buffer.enqueue(chunk)
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw error
        }

        guard activateEngine(
            audioEngine,
            sessionGeneration: sessionGeneration,
            engineGeneration: engineGeneration
        ) else {
            stopEngine(audioEngine)
            return false
        }

        if let recoveryContext {
            audioCaptureLog.info(
                "Recovered audio capture reason=\(recoveryContext.reason.rawValue, privacy: .public) attempt=\(recoveryContext.attemptCount, privacy: .public)"
            )
        }
        return true
    }

    private static func makeChunk(
        from buffer: AVAudioPCMBuffer,
        targetChannelCount: Int,
        timing: CaptureTiming,
        recoveryMarker: CaptureRecoveryMarker
    ) -> AudioChunk? {
        guard let channels = buffer.floatChannelData else { return nil }
        let channelCount = Int(buffer.format.channelCount)
        let frameLength = Int(buffer.frameLength)
        guard channelCount > 0,
              frameLength > 0,
              buffer.format.sampleRate.isFinite,
              buffer.format.sampleRate > 0
        else { return nil }

        let samples: [Float]
        let emittedChannelCount: Int
        if targetChannelCount == 1 {
            emittedChannelCount = 1
            samples = AudioPCMUtilities.mixDeinterleavedToMono(
                channels: channels,
                channelCount: channelCount,
                frameLength: frameLength
            )
        } else {
            emittedChannelCount = channelCount
            var interleaved: [Float] = []
            interleaved.reserveCapacity(frameLength * channelCount)
            for frame in 0..<frameLength {
                for channel in 0..<channelCount {
                    interleaved.append(channels[channel][frame])
                }
            }
            samples = interleaved
        }

        let duration = Double(frameLength) / buffer.format.sampleRate
        let recoveryEvent = recoveryMarker.take()
        return AudioChunk(
            samples: samples,
            sampleRate: buffer.format.sampleRate,
            channelCount: emittedChannelCount,
            startTime: timing.claim(duration: duration),
            duration: duration,
            recoveryEvent: recoveryEvent
        )
    }

    private func prepareToStart(configuration: AudioCaptureConfiguration) async throws {
        try await requestMicrophoneAccessIfNeeded()
#if os(iOS)
        try configureApplicationAudioSessionIfNeeded(configuration: configuration)
#else
        _ = configuration
#endif
    }

    private func configureApplicationAudioSessionIfNeeded(configuration: AudioCaptureConfiguration) throws {
#if os(iOS)
        guard configuration.configuresApplicationAudioSession else { return }

        do {
            let audioSession = AVAudioSession.sharedInstance()
            var categoryOptions: AVAudioSession.CategoryOptions = []
            if configuration.allowsBluetoothInput {
                // Bit 0x4 maps to allowBluetooth (iOS < 26) and allowBluetoothHFP (iOS 26+).
                categoryOptions.insert(AVAudioSession.CategoryOptions(rawValue: 0x4))
            }
            let category: AVAudioSession.Category
            if configuration.allowsSimultaneousPlayback {
                category = .playAndRecord
                categoryOptions.insert(.defaultToSpeaker)
            } else {
                category = .record
            }
            try audioSession.setCategory(category, mode: .measurement, options: categoryOptions)
            try audioSession.setPreferredSampleRate(configuration.preferredSampleRate)
            try audioSession.setActive(true)
            markApplicationAudioSessionConfigured()
        } catch {
            throw AudioCaptureError.audioSessionConfigurationFailed(error.localizedDescription)
        }
#else
        _ = configuration
#endif
    }

    public func stop() {
        stop(sessionGeneration: nil)
    }

    private func stop(sessionGeneration expectedGeneration: UInt64?) {
        lock.lock()
        if let expectedGeneration, self.sessionGeneration != expectedGeneration {
            lock.unlock()
            return
        }
        sessionGeneration &+= 1
        engineGeneration &+= 1
        state = .stopping
        let audioEngine = engine
        engine = nil
        let engineObserver = engineObserver
        self.engineObserver = nil
        let sessionObservers = sessionObservers
        self.sessionObservers = []
        let buffer = buffer
        self.buffer = nil
        timing = nil
        activeConfiguration = nil
        pendingRecoveryReason = nil
        recoveryStartedAt = nil
        consecutiveRecoveryAttempts = 0
        let recoveryTask = recoveryTask
        self.recoveryTask = nil
#if os(iOS)
        let shouldDeactivateAudioSession = didConfigureApplicationAudioSession
        didConfigureApplicationAudioSession = false
#endif
        state = .idle
        lock.unlock()

        recoveryTask?.cancel()
        removeObserver(engineObserver)
        removeObservers(sessionObservers)
        buffer?.finish()

        if let audioEngine {
            stopEngine(audioEngine)
        }

#if os(iOS)
        if shouldDeactivateAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
#endif
    }

    private func reserveEngineStart(
        for sessionGeneration: UInt64
    ) -> (engineGeneration: UInt64, buffer: CaptureChunkBuffer, timing: CaptureTiming)? {
        lock.lock()
        defer { lock.unlock() }
        guard self.sessionGeneration == sessionGeneration,
              state != .stopping,
              state != .failed,
              let buffer,
              let timing
        else {
            return nil
        }
        engineGeneration &+= 1
        return (engineGeneration, buffer, timing)
    }

    private func activateEngine(
        _ audioEngine: AVAudioEngine,
        sessionGeneration: UInt64,
        engineGeneration: UInt64
    ) -> Bool {
        let newEngineObserver = makeEngineObserver(for: audioEngine, sessionGeneration: sessionGeneration)

        lock.lock()
        guard self.sessionGeneration == sessionGeneration,
              self.engineGeneration == engineGeneration,
              state != .stopping,
              state != .failed
        else {
            lock.unlock()
            removeObserver(newEngineObserver)
            return false
        }

        let oldEngine = engine
        let oldEngineObserver = engineObserver
        engine = audioEngine
        engineObserver = newEngineObserver
        state = .running
        pendingRecoveryReason = nil
        recoveryStartedAt = nil
        consecutiveRecoveryAttempts = 0
        lock.unlock()

        removeObserver(oldEngineObserver)
        if let oldEngine, oldEngine !== audioEngine {
            stopEngine(oldEngine)
        }
        return true
    }

    private func isCurrentEngine(sessionGeneration: UInt64, engineGeneration: UInt64) -> Bool {
        lock.lock()
        let isCurrent = self.sessionGeneration == sessionGeneration
            && self.engineGeneration == engineGeneration
            && state != .stopping
            && state != .failed
        lock.unlock()
        return isCurrent
    }

    private func makeEngineObserver(
        for audioEngine: AVAudioEngine,
        sessionGeneration: UInt64
    ) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            self?.handleRecoveryTrigger(
                reason: .engineConfigurationChanged,
                sessionGeneration: sessionGeneration,
                invalidatesEngine: false
            )
        }
    }

    private func makeSessionObservers(for sessionGeneration: UInt64) -> [NSObjectProtocol] {
#if os(iOS)
        let center = NotificationCenter.default
        let audioSession = AVAudioSession.sharedInstance()
        return [
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: audioSession,
                queue: nil
            ) { [weak self] notification in
                self?.handleInterruption(notification, sessionGeneration: sessionGeneration)
            },
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: audioSession,
                queue: nil
            ) { [weak self] _ in
                self?.handleRecoveryTrigger(
                    reason: .routeChanged,
                    sessionGeneration: sessionGeneration,
                    invalidatesEngine: false
                )
            },
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereLostNotification,
                object: audioSession,
                queue: nil
            ) { [weak self] _ in
                self?.handleRecoveryTrigger(
                    reason: .mediaServicesLost,
                    sessionGeneration: sessionGeneration,
                    invalidatesEngine: true
                )
            },
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: audioSession,
                queue: nil
            ) { [weak self] _ in
                self?.handleRecoveryTrigger(
                    reason: .mediaServicesReset,
                    sessionGeneration: sessionGeneration,
                    invalidatesEngine: true
                )
            }
        ]
#else
        _ = sessionGeneration
        return []
#endif
    }

    private func installSessionObservers(
        _ observers: [NSObjectProtocol],
        sessionGeneration: UInt64
    ) {
        guard !observers.isEmpty else { return }

        lock.lock()
        guard self.sessionGeneration == sessionGeneration,
              state != .stopping,
              state != .failed
        else {
            lock.unlock()
            removeObservers(observers)
            return
        }
        sessionObservers = observers
        lock.unlock()
    }

    private func handleRecoveryTrigger(
        reason: AudioCaptureRecoveryReason,
        sessionGeneration: UInt64,
        invalidatesEngine: Bool
    ) {
        let shouldSchedule = detachEngineForRecovery(
            reason: reason,
            sessionGeneration: sessionGeneration,
            invalidatesEngine: invalidatesEngine
        )
        guard shouldSchedule else { return }

        audioCaptureLog.info("Scheduling audio capture recovery reason=\(reason.rawValue, privacy: .public)")
        scheduleRecovery(sessionGeneration: sessionGeneration)
    }

    private func detachEngineForRecovery(
        reason: AudioCaptureRecoveryReason,
        sessionGeneration: UInt64,
        invalidatesEngine: Bool
    ) -> Bool {
        lock.lock()
        guard self.sessionGeneration == sessionGeneration,
              state != .idle,
              state != .stopping,
              state != .failed,
              let configuration = activeConfiguration
        else {
            lock.unlock()
            return false
        }

        guard configuration.resilience.isEnabled else {
            lock.unlock()
            failSession(
                sessionGeneration: sessionGeneration,
                error: AudioCaptureError.recoveryAttemptsExhausted("Recovery is disabled.")
            )
            return false
        }

        state = .recovering
        engineGeneration &+= 1
        pendingRecoveryReason = reason
        if recoveryStartedAt == nil {
            recoveryStartedAt = .now()
        }
        let oldEngine = engine
        engine = nil
        let oldEngineObserver = engineObserver
        engineObserver = nil
        lock.unlock()

        removeObserver(oldEngineObserver)
        if let oldEngine, !invalidatesEngine {
            stopEngine(oldEngine)
        }
        return true
    }

    private func pauseForInterruption(sessionGeneration: UInt64) {
        lock.lock()
        guard self.sessionGeneration == sessionGeneration,
              state != .idle,
              state != .stopping,
              state != .failed
        else {
            lock.unlock()
            return
        }

        state = .interrupted
        engineGeneration &+= 1
        pendingRecoveryReason = .interruptionEnded
        if recoveryStartedAt == nil {
            recoveryStartedAt = .now()
        }
        let oldEngine = engine
        engine = nil
        let oldEngineObserver = engineObserver
        engineObserver = nil
        lock.unlock()

        removeObserver(oldEngineObserver)
        if let oldEngine {
            stopEngine(oldEngine)
        }
        audioCaptureLog.info("Paused audio capture for interruption")
    }

    private func scheduleRecovery(sessionGeneration: UInt64) {
        lock.lock()
        guard self.sessionGeneration == sessionGeneration,
              let configuration = activeConfiguration,
              state != .stopping,
              state != .failed
        else {
            lock.unlock()
            return
        }
        recoveryTask?.cancel()
        let debounce = configuration.resilience.recoveryDebounceDuration
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.runRecovery(sessionGeneration: sessionGeneration, debounce: debounce)
        }
        recoveryTask = task
        lock.unlock()
    }

    private func runRecovery(sessionGeneration: UInt64, debounce: TimeInterval) async {
        do {
            try await sleep(seconds: debounce)

            while !Task.isCancelled {
                guard let attempt = nextRecoveryAttempt(sessionGeneration: sessionGeneration) else {
                    return
                }

                do {
                    try configureApplicationAudioSessionIfNeeded(configuration: attempt.configuration)
                    let started = try startEngine(
                        configuration: attempt.configuration,
                        sessionGeneration: sessionGeneration,
                        recoveryContext: CaptureRecoveryMarker.Context(
                            reason: attempt.reason,
                            attemptCount: attempt.attemptCount,
                            startedAt: attempt.startedAt,
                            message: "recovered"
                        )
                    )
                    if started {
                        return
                    }
                    return
                } catch is CancellationError {
                    return
                } catch {
                    audioCaptureLog.error(
                        "Audio capture recovery attempt \(attempt.attemptCount, privacy: .public) failed: \(error.localizedDescription, privacy: .public)"
                    )
                    if attempt.attemptCount >= attempt.configuration.resilience.maximumConsecutiveRecoveryAttempts {
                        failSession(
                            sessionGeneration: sessionGeneration,
                            error: AudioCaptureError.recoveryAttemptsExhausted(error.localizedDescription)
                        )
                        return
                    }
                    try await sleep(seconds: attempt.configuration.resilience.retryDelay(afterFailedAttempt: attempt.attemptCount))
                }
            }
        } catch is CancellationError {
            return
        } catch {
            failSession(sessionGeneration: sessionGeneration, error: error)
        }
    }

    private func nextRecoveryAttempt(sessionGeneration: UInt64) -> RecoveryAttempt? {
        lock.lock()
        defer { lock.unlock() }
        guard self.sessionGeneration == sessionGeneration,
              state != .stopping,
              state != .failed,
              let configuration = activeConfiguration,
              timing != nil
        else {
            return nil
        }

        state = .recovering
        consecutiveRecoveryAttempts += 1
        let startedAt = recoveryStartedAt ?? .now()
        recoveryStartedAt = startedAt
        return RecoveryAttempt(
            configuration: configuration,
            reason: pendingRecoveryReason ?? .engineConfigurationChanged,
            startedAt: startedAt,
            attemptCount: consecutiveRecoveryAttempts
        )
    }

    private func failSession(sessionGeneration: UInt64, error: Error) {
        lock.lock()
        guard self.sessionGeneration == sessionGeneration,
              state != .idle,
              state != .stopping,
              state != .failed
        else {
            lock.unlock()
            return
        }

        state = .failed
        engineGeneration &+= 1
        let audioEngine = engine
        engine = nil
        let engineObserver = engineObserver
        self.engineObserver = nil
        let sessionObservers = sessionObservers
        self.sessionObservers = []
        let buffer = buffer
        self.buffer = nil
        timing = nil
        activeConfiguration = nil
        pendingRecoveryReason = nil
        recoveryStartedAt = nil
        consecutiveRecoveryAttempts = 0
        let recoveryTask = recoveryTask
        self.recoveryTask = nil
#if os(iOS)
        let shouldDeactivateAudioSession = didConfigureApplicationAudioSession
        didConfigureApplicationAudioSession = false
#endif
        state = .idle
        lock.unlock()

        recoveryTask?.cancel()
        removeObserver(engineObserver)
        removeObservers(sessionObservers)
        buffer?.finish(throwing: error)
        if let audioEngine {
            stopEngine(audioEngine)
        }
#if os(iOS)
        if shouldDeactivateAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
#endif
    }

    private func stopEngine(_ audioEngine: AVAudioEngine) {
        stopQueue.async {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
    }

    private func removeObserver(_ observer: NSObjectProtocol?) {
        guard let observer else { return }
        NotificationCenter.default.removeObserver(observer)
    }

    private func removeObservers(_ observers: [NSObjectProtocol]) {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func sleep(seconds: TimeInterval) async throws {
        let nanoseconds = UInt64(max(0, seconds) * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanoseconds)
    }

#if os(iOS)
    private func handleInterruption(_ notification: Notification, sessionGeneration: UInt64) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType)
        else { return }

        switch type {
        case .began:
            pauseForInterruption(sessionGeneration: sessionGeneration)
        case .ended:
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            if options.contains(.shouldResume) {
                handleRecoveryTrigger(
                    reason: .interruptionEnded,
                    sessionGeneration: sessionGeneration,
                    invalidatesEngine: false
                )
            } else {
                failSession(
                    sessionGeneration: sessionGeneration,
                    error: AudioCaptureError.unrecoverableInterruption("System did not grant shouldResume.")
                )
            }
        @unknown default:
            failSession(
                sessionGeneration: sessionGeneration,
                error: AudioCaptureError.unrecoverableInterruption("Unknown interruption type.")
            )
        }
    }

    private func markApplicationAudioSessionConfigured() {
        lock.lock()
        didConfigureApplicationAudioSession = true
        lock.unlock()
    }
#endif

    private func requestMicrophoneAccessIfNeeded() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            let granted = await MicrophonePermissionHelper.requestAccess()
            guard granted else {
                throw AudioCaptureError.microphonePermissionDenied
            }
        case .denied:
            throw AudioCaptureError.microphonePermissionDenied
        case .restricted:
            throw AudioCaptureError.microphonePermissionRestricted
        @unknown default:
            throw AudioCaptureError.microphonePermissionDenied
        }
    }
}

public enum MicrophonePermissionHelper {
    public static func authorizationStatus() -> MicrophonePermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            return .notDetermined
        case .restricted:
            return .restricted
        case .denied:
            return .denied
        case .authorized:
            return .authorized
        @unknown default:
            return .unknown
        }
    }

    public static func requestAccess() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}
