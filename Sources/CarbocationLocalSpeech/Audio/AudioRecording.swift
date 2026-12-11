import Accelerate
import AVFoundation
import Foundation

public enum AudioRecordingFileFormat: Hashable, Sendable {
    case cafFloat32
    case wavPCM16
    case m4aAAC(bitRate: Int = 64_000)

    public var preferredFileExtension: String {
        switch self {
        case .cafFloat32:
            return "caf"
        case .wavPCM16:
            return "wav"
        case .m4aAAC:
            return "m4a"
        }
    }
}

public enum AudioRecordingFormatChangePolicy: String, Codable, Hashable, Sendable {
    case resampleToInitialFormat
    case fail
}

public struct AudioRecordingConfiguration: Hashable, Sendable {
    public var fileURL: URL
    public var format: AudioRecordingFileFormat
    public var overwriteExistingFile: Bool
    public var createParentDirectories: Bool
    public var formatChangePolicy: AudioRecordingFormatChangePolicy

    public init(
        fileURL: URL,
        format: AudioRecordingFileFormat = .cafFloat32,
        overwriteExistingFile: Bool = false,
        createParentDirectories: Bool = true,
        formatChangePolicy: AudioRecordingFormatChangePolicy = .resampleToInitialFormat
    ) {
        self.fileURL = fileURL
        self.format = format
        self.overwriteExistingFile = overwriteExistingFile
        self.createParentDirectories = createParentDirectories
        self.formatChangePolicy = formatChangePolicy
    }
}

public struct AudioRecordingSummary: Hashable, Sendable {
    public var fileURL: URL
    public var duration: TimeInterval
    public var sampleRate: Double
    public var channelCount: Int
    public var frameCount: Int64

    public init(
        fileURL: URL,
        duration: TimeInterval,
        sampleRate: Double,
        channelCount: Int,
        frameCount: Int64
    ) {
        self.fileURL = fileURL
        self.duration = duration
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.frameCount = frameCount
    }
}

public enum AudioRecordingError: Error, LocalizedError, Sendable {
    case fileAlreadyExists(URL)
    case invalidSampleRate(Double)
    case invalidFrameCount(sampleCount: Int, channelCount: Int)
    case formatChanged(
        expectedSampleRate: Double,
        actualSampleRate: Double,
        expectedChannelCount: Int,
        actualChannelCount: Int
    )
    case recordingFinished

    public var errorDescription: String? {
        switch self {
        case .fileAlreadyExists(let url):
            return "Audio recording file already exists: \(url.path)"
        case .invalidSampleRate(let sampleRate):
            return "Audio recording sample rate must be positive and finite: \(sampleRate)"
        case .invalidFrameCount(let sampleCount, let channelCount):
            return "Audio recording samples must contain complete frames. samples=\(sampleCount) channels=\(channelCount)"
        case .formatChanged(
            let expectedSampleRate,
            let actualSampleRate,
            let expectedChannelCount,
            let actualChannelCount
        ):
            return "Audio recording format changed from \(expectedSampleRate) Hz/\(expectedChannelCount) channels to \(actualSampleRate) Hz/\(actualChannelCount) channels."
        case .recordingFinished:
            return "Audio recording has already finished."
        }
    }
}

public actor AudioChunkFileRecorder {
    private let configuration: AudioRecordingConfiguration
    private let fileManager: FileManager
    private var audioFile: AVAudioFile?
    private var audioFormat: AVAudioFormat?
    private var sampleRate: Double?
    private var channelCount: Int?
    private var formatResampler: StreamingAudioResampler?
    private var frameCount: Int64 = 0
    private var isFinished = false
    private var cachedSummary: AudioRecordingSummary?

    public init(configuration: AudioRecordingConfiguration) {
        self.configuration = configuration
        self.fileManager = .default
    }

    public func record(_ chunk: AudioChunk) throws {
        guard !isFinished else {
            throw AudioRecordingError.recordingFinished
        }
        guard !chunk.samples.isEmpty else {
            return
        }

        try validateStructure(chunk)

        if audioFile == nil {
            try openFile(for: chunk)
        }

        guard let audioFile,
              let audioFormat,
              let targetSampleRate = sampleRate,
              let targetChannelCount = channelCount
        else {
            return
        }

        let matchesInitialFormat = abs(targetSampleRate - chunk.sampleRate) <= 0.000_001
            && targetChannelCount == chunk.channelCount

        if matchesInitialFormat {
            if let formatResampler {
                if let tail = try formatResampler.flush(), !tail.samples.isEmpty {
                    try write(chunk: tail, to: audioFile, audioFormat: audioFormat)
                }
                self.formatResampler = nil
            }
            try write(chunk: chunk, to: audioFile, audioFormat: audioFormat)
            return
        }

        switch configuration.formatChangePolicy {
        case .fail:
            throw AudioRecordingError.formatChanged(
                expectedSampleRate: targetSampleRate,
                actualSampleRate: chunk.sampleRate,
                expectedChannelCount: targetChannelCount,
                actualChannelCount: chunk.channelCount
            )
        case .resampleToInitialFormat:
            let resampler = formatResampler ?? StreamingAudioResampler(
                targetSampleRate: targetSampleRate,
                targetChannelCount: targetChannelCount
            )
            formatResampler = resampler
            let converted = try resampler.process(chunk)
            if !converted.samples.isEmpty {
                try write(chunk: converted, to: audioFile, audioFormat: audioFormat)
            }
        }
    }

    public func finish() throws -> AudioRecordingSummary? {
        if let cachedSummary {
            isFinished = true
            audioFile = nil
            audioFormat = nil
            formatResampler = nil
            return cachedSummary
        }

        if let audioFile,
           let audioFormat,
           let formatResampler,
           let tail = try formatResampler.flush(),
           !tail.samples.isEmpty {
            try write(chunk: tail, to: audioFile, audioFormat: audioFormat)
        }

        isFinished = true
        audioFile = nil
        audioFormat = nil
        formatResampler = nil

        guard let sampleRate, let channelCount, frameCount > 0 else {
            return nil
        }

        let summary = AudioRecordingSummary(
            fileURL: configuration.fileURL,
            duration: Double(frameCount) / sampleRate,
            sampleRate: sampleRate,
            channelCount: channelCount,
            frameCount: frameCount
        )
        cachedSummary = summary
        return summary
    }

    private func write(
        chunk: AudioChunk,
        to audioFile: AVAudioFile,
        audioFormat: AVAudioFormat
    ) throws {
        let buffer = try Self.makeBuffer(
            from: chunk,
            format: configuration.format,
            audioFormat: audioFormat
        )
        try audioFile.write(from: buffer)
        frameCount += Int64(buffer.frameLength)
    }

    private func validateStructure(_ chunk: AudioChunk) throws {
        guard chunk.sampleRate.isFinite, chunk.sampleRate > 0 else {
            throw AudioRecordingError.invalidSampleRate(chunk.sampleRate)
        }
        guard chunk.channelCount > 0,
              chunk.samples.count % chunk.channelCount == 0,
              chunk.samples.count / chunk.channelCount <= Int(UInt32.max)
        else {
            throw AudioRecordingError.invalidFrameCount(
                sampleCount: chunk.samples.count,
                channelCount: chunk.channelCount
            )
        }
    }

    private func openFile(for chunk: AudioChunk) throws {
        if fileManager.fileExists(atPath: configuration.fileURL.path) {
            guard configuration.overwriteExistingFile else {
                throw AudioRecordingError.fileAlreadyExists(configuration.fileURL)
            }
            try fileManager.removeItem(at: configuration.fileURL)
        }

        if configuration.createParentDirectories {
            let parent = configuration.fileURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        }

        let format = try Self.makeAudioFormat(
            recordingFormat: configuration.format,
            sampleRate: chunk.sampleRate,
            channelCount: chunk.channelCount
        )
        audioFile = try AVAudioFile(
            forWriting: configuration.fileURL,
            settings: Self.fileSettings(
                for: configuration.format,
                sampleRate: chunk.sampleRate,
                channelCount: chunk.channelCount
            ),
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
        audioFormat = format
        sampleRate = chunk.sampleRate
        channelCount = chunk.channelCount
    }

    private static func makeAudioFormat(
        recordingFormat: AudioRecordingFileFormat,
        sampleRate: Double,
        channelCount: Int
    ) throws -> AVAudioFormat {
        let commonFormat: AVAudioCommonFormat
        switch recordingFormat {
        case .cafFloat32, .m4aAAC:
            commonFormat = .pcmFormatFloat32
        case .wavPCM16:
            commonFormat = .pcmFormatInt16
        }

        guard let format = AVAudioFormat(
            commonFormat: commonFormat,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channelCount),
            interleaved: false
        ) else {
            throw AudioRecordingError.invalidFrameCount(
                sampleCount: 0,
                channelCount: channelCount
            )
        }
        return format
    }

    private static func fileSettings(
        for format: AudioRecordingFileFormat,
        sampleRate: Double,
        channelCount: Int
    ) -> [String: Any] {
        switch format {
        case .cafFloat32:
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channelCount,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        case .wavPCM16:
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channelCount,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        case .m4aAAC(let requestedBitRate):
            let clampedChannels = max(1, channelCount)
            let maxBitRateForSampleRate: Int
            if sampleRate <= 16_000 {
                maxBitRateForSampleRate = 32_000 * clampedChannels
            } else if sampleRate <= 24_000 {
                maxBitRateForSampleRate = 48_000 * clampedChannels
            } else {
                maxBitRateForSampleRate = 64_000 * clampedChannels
            }
            let effectiveBitRate = min(
                max(16_000 * clampedChannels, requestedBitRate),
                maxBitRateForSampleRate
            )
            return [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: clampedChannels,
                AVEncoderBitRateKey: effectiveBitRate
            ]
        }
    }

    private static func makeBuffer(
        from chunk: AudioChunk,
        format recordingFormat: AudioRecordingFileFormat,
        audioFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        let frameCount = chunk.samples.count / chunk.channelCount
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: audioFormat,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else {
            throw AudioRecordingError.invalidFrameCount(
                sampleCount: chunk.samples.count,
                channelCount: chunk.channelCount
            )
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        guard frameCount > 0 else {
            return buffer
        }

        let channelCount = chunk.channelCount
        switch recordingFormat {
        case .cafFloat32, .m4aAAC:
            guard let channels = buffer.floatChannelData else {
                throw AudioRecordingError.invalidFrameCount(
                    sampleCount: chunk.samples.count,
                    channelCount: channelCount
                )
            }
            chunk.samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                if channelCount == 1 {
                    memcpy(channels[0], base, frameCount * MemoryLayout<Float>.stride)
                } else if channelCount == 2 {
                    var split = DSPSplitComplex(realp: channels[0], imagp: channels[1])
                    base.withMemoryRebound(to: DSPComplex.self, capacity: frameCount) { complexPtr in
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(frameCount))
                    }
                } else {
                    var zero: Float = 0
                    for channel in 0..<channelCount {
                        vDSP_vsadd(
                            base.advanced(by: channel),
                            vDSP_Stride(channelCount),
                            &zero,
                            channels[channel],
                            1,
                            vDSP_Length(frameCount)
                        )
                    }
                }
            }
        case .wavPCM16:
            guard let channels = buffer.int16ChannelData else {
                throw AudioRecordingError.invalidFrameCount(
                    sampleCount: chunk.samples.count,
                    channelCount: channelCount
                )
            }
            var low: Float = -1.0
            var high: Float = 1.0
            var scale = Float(Int16.max)
            var scratch = [Float](repeating: 0, count: frameCount)
            chunk.samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                scratch.withUnsafeMutableBufferPointer { scratchBuffer in
                    guard let scratchPtr = scratchBuffer.baseAddress else { return }
                    let count = vDSP_Length(frameCount)
                    var zero: Float = 0
                    for channel in 0..<channelCount {
                        let sourcePtr: UnsafePointer<Float>
                        if channelCount == 1 {
                            sourcePtr = base
                        } else {
                            vDSP_vsadd(
                                base.advanced(by: channel),
                                vDSP_Stride(channelCount),
                                &zero,
                                scratchPtr,
                                1,
                                count
                            )
                            sourcePtr = UnsafePointer(scratchPtr)
                        }
                        vDSP_vclip(sourcePtr, 1, &low, &high, scratchPtr, 1, count)
                        vDSP_vsmul(scratchPtr, 1, &scale, scratchPtr, 1, count)
                        vDSP_vfix16(scratchPtr, 1, channels[channel], 1, count)
                    }
                }
            }
        }

        return buffer
    }
}

public enum AudioChunkStreams {
    public static func resampling(
        _ source: AsyncThrowingStream<AudioChunk, Error>,
        toSampleRate targetSampleRate: Double = 16_000,
        channelCount targetChannelCount: Int = 1,
        bufferingPolicy: AsyncThrowingStream<AudioChunk, Error>.Continuation.BufferingPolicy = .unbounded
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        AsyncThrowingStream(bufferingPolicy: bufferingPolicy) { continuation in
            let task = Task {
                let resampler = StreamingAudioResampler(
                    targetSampleRate: targetSampleRate,
                    targetChannelCount: targetChannelCount
                )
                do {
                    for try await chunk in source {
                        try Task.checkCancellation()
                        let converted = try resampler.process(chunk)
                        if !converted.samples.isEmpty || converted.recoveryEvent != nil {
                            continuation.yield(converted)
                        }
                    }
                    if let tail = try resampler.flush(),
                       !tail.samples.isEmpty || tail.recoveryEvent != nil {
                        continuation.yield(tail)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public static func tap(
        _ source: AsyncThrowingStream<AudioChunk, Error>,
        bufferingPolicy: AsyncThrowingStream<AudioChunk, Error>.Continuation.BufferingPolicy = .unbounded,
        onChunk: @escaping @Sendable (AudioChunk) async throws -> Void
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        AsyncThrowingStream(bufferingPolicy: bufferingPolicy) { continuation in
            let task = Task {
                do {
                    for try await chunk in source {
                        try Task.checkCancellation()
                        try await onChunk(chunk)
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public static func recording(
        _ source: AsyncThrowingStream<AudioChunk, Error>,
        recorder: AudioChunkFileRecorder,
        bufferingPolicy: AsyncThrowingStream<AudioChunk, Error>.Continuation.BufferingPolicy = .unbounded
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        AsyncThrowingStream(bufferingPolicy: bufferingPolicy) { continuation in
            let task = Task {
                do {
                    for try await chunk in source {
                        try Task.checkCancellation()
                        try await recorder.record(chunk)
                        continuation.yield(chunk)
                    }
                    _ = try? await recorder.finish()
                    continuation.finish()
                } catch {
                    _ = try? await recorder.finish()
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
                Task {
                    _ = try? await recorder.finish()
                }
            }
        }
    }
}
