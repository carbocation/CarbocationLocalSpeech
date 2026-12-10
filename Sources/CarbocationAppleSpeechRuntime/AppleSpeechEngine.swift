import AVFoundation
@_spi(Internal) import CarbocationLocalSpeech
import CoreMedia
import Foundation

#if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
import Speech
#endif

public enum SystemProviderUnavailableBehavior: String, Codable, Hashable, Sendable {
    case fail
}

public enum AppleSpeechUnsupportedFeature: String, Codable, Hashable, Sendable {
    case translation
    case wordTimestamps
    case diarization
}

public struct AppleSpeechEngineConfiguration: Hashable, Sendable {
    public var providerUnavailableBehavior: SystemProviderUnavailableBehavior

    public init(providerUnavailableBehavior: SystemProviderUnavailableBehavior = .fail) {
        self.providerUnavailableBehavior = providerUnavailableBehavior
    }
}

public enum AppleSpeechEngineError: Error, LocalizedError, Sendable {
    case unavailable(SpeechProviderAvailability)
    case unsupportedFeatures(Set<AppleSpeechUnsupportedFeature>)
    case notPrepared
    case audioEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .unavailable(let availability):
            return availability.displayMessage
        case .unsupportedFeatures(let features):
            let labels = features.map(\.rawValue).sorted().joined(separator: ", ")
            return "Apple Speech does not support these transcription options: \(labels)."
        case .notPrepared:
            return "Apple Speech has not been prepared for a locale."
        case .audioEncodingFailed:
            return "Could not encode audio for Apple Speech."
        }
    }
}

struct AppleAnalyzerInputClock {
    private var nextStartTime: TimeInterval?

    mutating func claimStartTime(
        sourceStartTime: TimeInterval,
        frameCount: Int,
        sampleRate: Double
    ) -> TimeInterval {
        let startTime = max(sourceStartTime, nextStartTime ?? sourceStartTime)
        if sampleRate > 0 {
            nextStartTime = startTime + Double(frameCount) / sampleRate
        } else {
            nextStartTime = startTime
        }
        return startTime
    }
}

public actor AppleSpeechEngine: CarbocationLocalSpeech.SpeechTranscriber {
    public static let shared = AppleSpeechEngine()
    public static let systemModelID = SpeechSystemModelID.appleSpeech
    public static let displayName = "Apple Speech"

    private let configuration: AppleSpeechEngineConfiguration
    private var preparedLocale: Locale?

    public init(configuration: AppleSpeechEngineConfiguration = AppleSpeechEngineConfiguration()) {
        self.configuration = configuration
    }

    public nonisolated static var isBuiltWithModernSpeechSDK: Bool {
        #if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
        true
        #else
        false
        #endif
    }

    nonisolated static var modernSpeechTranscriberIsAvailable: Bool {
        #if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
        if #available(macOS 26.0, iOS 26.0, *) {
            return Speech.SpeechTranscriber.isAvailable
        }
        #endif
        return false
    }

    public nonisolated static func availability(locale: Locale) async -> SpeechProviderAvailability {
        #if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
        guard #available(macOS 26.0, iOS 26.0, *) else {
            return .unavailable(.operatingSystemUnavailable)
        }
        return await modernAvailability(locale: locale)
        #else
        _ = locale
        return .unavailable(.sdkUnavailable)
        #endif
    }

    public nonisolated static func systemModelOption(locale: Locale) async -> SpeechSystemModelOption? {
        let availability = await availability(locale: locale)
        guard availability.shouldDisplayModelOption else { return nil }
        let subtitle: String
        if availability.isAvailable {
            subtitle = "Built-in on-device speech recognition"
        } else {
            subtitle = availability.displayMessage
        }
        return SpeechSystemModelOption(
            selection: .system(systemModelID),
            displayName: displayName,
            subtitle: subtitle,
            systemImageName: "waveform.and.mic",
            capabilities: .appleSpeechDefault,
            availability: availability,
            storageState: .builtIn
        )
    }

    public func prepare(locale: Locale, installAssetsIfNeeded: Bool) async throws {
        #if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
        if #available(macOS 26.0, iOS 26.0, *) {
            try await Self.requestSpeechRecognitionAuthorizationIfNeeded()
        }
        #endif

        let availability = await Self.availability(locale: locale)
        if availability.isAvailable {
            preparedLocale = locale
            return
        }

        if availability == .unavailable(.assetDownloadRequired), installAssetsIfNeeded {
            #if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
            guard #available(macOS 26.0, iOS 26.0, *) else {
                throw AppleSpeechEngineError.unavailable(.unavailable(.operatingSystemUnavailable))
            }
            try await Self.installAssets(locale: locale)
            let postInstallAvailability = await Self.availability(locale: locale)
            guard postInstallAvailability.isAvailable else {
                throw AppleSpeechEngineError.unavailable(postInstallAvailability)
            }
            preparedLocale = locale
            return
            #else
            throw AppleSpeechEngineError.unavailable(.unavailable(.sdkUnavailable))
            #endif
        }

        throw AppleSpeechEngineError.unavailable(availability)
    }

    public func transcribe(file url: URL, options: TranscriptionOptions) async throws -> Transcript {
        let unsupported = Self.unsupportedFeatures(for: options)
        guard unsupported.isEmpty else {
            throw AppleSpeechEngineError.unsupportedFeatures(unsupported)
        }

        let locale = preparedLocale ?? Locale(identifier: options.language ?? Locale.current.identifier)
        if preparedLocale == nil {
            try await prepare(locale: locale, installAssetsIfNeeded: false)
        }

        #if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
        guard #available(macOS 26.0, iOS 26.0, *) else {
            throw AppleSpeechEngineError.unavailable(.unavailable(.operatingSystemUnavailable))
        }
        return try await Self.transcribeWithModernSpeech(file: url, locale: locale, options: options)
        #else
        throw AppleSpeechEngineError.unavailable(.unavailable(.sdkUnavailable))
        #endif
    }

    public func transcribe(audio: PreparedAudio, options: TranscriptionOptions) async throws -> Transcript {
        let url = try Self.writeTemporaryAudioFile(audio)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await transcribe(file: url, options: options)
    }

    public nonisolated func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingTranscriptionOptions
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let providerStream = await self.makeStream(audio: audio, options: options)
                do {
                    for try await event in providerStream {
                        continuation.yield(event)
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

    private func makeStream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingTranscriptionOptions
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        let backend = SpeechBackendDescriptor(
            kind: .appleSpeech,
            displayName: Self.displayName,
            selection: .system(Self.systemModelID)
        )

        if options.implementation != .emulated {
            let locale = preparedLocale ?? Locale(identifier: options.transcription.language ?? Locale.current.identifier)
            #if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
            if #available(macOS 26.0, iOS 26.0, *) {
                return Self.streamWithModernSpeech(
                    audio: audio,
                    locale: locale,
                    backend: backend,
                    options: options
                )
            }
            #endif

            if options.implementation == .native {
                #if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
                let availability: SpeechProviderAvailability = .unavailable(.operatingSystemUnavailable)
                #else
                let availability: SpeechProviderAvailability = .unavailable(.sdkUnavailable)
                #endif
                return AsyncThrowingStream { continuation in
                    continuation.finish(throwing: AppleSpeechEngineError.unavailable(availability))
                }
            }
        }

        let engine = self
        return SpeechChunkStreamingPipeline.stream(
            audio: audio,
            backend: backend,
            options: options
        ) { audio, transcriptionOptions in
            try await engine.transcribe(audio: audio, options: transcriptionOptions)
        }
    }

    public nonisolated static func unsupportedFeatures(
        for options: TranscriptionOptions
    ) -> Set<AppleSpeechUnsupportedFeature> {
        var unsupported = Set<AppleSpeechUnsupportedFeature>()
        if options.task == .translate {
            unsupported.insert(.translation)
        }
        return unsupported
    }

    nonisolated static func writeTemporaryAudioFile(_ audio: PreparedAudio) throws -> URL {
        let buffer = try pcm16MonoBuffer(samples: audio.samples, sampleRate: audio.sampleRate)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cls-apple-speech-\(UUID().uuidString).caf")

        var settings = buffer.format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: buffer.format.commonFormat,
            interleaved: buffer.format.isInterleaved
        )
        try file.write(from: buffer)
        return url
    }

    nonisolated static func prepareAnalysisAudioFile(
        from url: URL,
        targetSampleRate: Double = 16_000
    ) async throws -> (file: AVAudioFile, temporaryURL: URL?) {
        if let directFile = try? AVAudioFile(forReading: url) {
            let fileFormat = directFile.fileFormat
            let asbd = fileFormat.streamDescription.pointee
            let isLinearPCM16 = asbd.mFormatID == kAudioFormatLinearPCM
                && asbd.mBitsPerChannel == 16
                && (asbd.mFormatFlags & kAudioFormatFlagIsFloat) == 0
            if isLinearPCM16,
               fileFormat.channelCount == 1,
               abs(fileFormat.sampleRate - targetSampleRate) <= 0.01 {
                return (directFile, nil)
            }
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cls-apple-speech-\(UUID().uuidString).caf")
        do {
            try await streamTranscodeToPCM16MonoCAF(
                from: url,
                to: tempURL,
                targetSampleRate: targetSampleRate
            )
            let file = try AVAudioFile(forReading: tempURL)
            return (file, tempURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            let prepared = try await AudioResampler16kMono(targetSampleRate: targetSampleRate).prepareFile(at: url)
            let fallbackURL = try writeTemporaryAudioFile(prepared)
            do {
                let file = try AVAudioFile(forReading: fallbackURL)
                return (file, fallbackURL)
            } catch {
                try? FileManager.default.removeItem(at: fallbackURL)
                throw error
            }
        }
    }

    private nonisolated static func streamTranscodeToPCM16MonoCAF(
        from sourceURL: URL,
        to destinationURL: URL,
        targetSampleRate: Double
    ) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw AppleSpeechEngineError.audioEncodingFailed
        }

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AppleSpeechEngineError.audioEncodingFailed
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? AppleSpeechEngineError.audioEncodingFailed
        }

        guard let bufferFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AppleSpeechEngineError.audioEncodingFailed
        }

        var fileSettings = bufferFormat.settings
        fileSettings[AVLinearPCMIsNonInterleaved] = false
        let destinationFile = try AVAudioFile(
            forWriting: destinationURL,
            settings: fileSettings,
            commonFormat: bufferFormat.commonFormat,
            interleaved: bufferFormat.isInterleaved
        )

        var wroteFrames = false
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let byteCount = CMBlockBufferGetDataLength(blockBuffer)
            let frameCount = byteCount / MemoryLayout<Int16>.size
            guard frameCount > 0 else { continue }

            guard let pcmBuffer = AVAudioPCMBuffer(
                pcmFormat: bufferFormat,
                frameCapacity: AVAudioFrameCount(frameCount)
            ),
                  let channel = pcmBuffer.int16ChannelData?[0]
            else {
                throw AppleSpeechEngineError.audioEncodingFailed
            }
            pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
            let status = CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: frameCount * MemoryLayout<Int16>.size,
                destination: channel
            )
            guard status == noErr else {
                throw AppleSpeechEngineError.audioEncodingFailed
            }
            try destinationFile.write(from: pcmBuffer)
            wroteFrames = true
        }

        if reader.status == .failed {
            throw reader.error ?? AppleSpeechEngineError.audioEncodingFailed
        }
        guard wroteFrames else {
            throw AppleSpeechEngineError.audioEncodingFailed
        }
    }

    private nonisolated static func buffer(
        from chunk: AudioChunk,
        using resampler: StreamingAudioResampler,
        outputFormat: AVAudioFormat
    ) throws -> (buffer: AVAudioPCMBuffer, startTime: TimeInterval)? {
        let prepared = try resampler.process(chunk)
        guard !prepared.samples.isEmpty else { return nil }
        return try (pcm16MonoBuffer(samples: prepared.samples, format: outputFormat), prepared.startTime)
    }

    private nonisolated static func buffer(
        from chunk: AudioChunk,
        outputFormat: AVAudioFormat
    ) throws -> (buffer: AVAudioPCMBuffer, startTime: TimeInterval) {
        let prepared = try AudioResampler16kMono(targetSampleRate: outputFormat.sampleRate).prepareChunk(chunk)
        return try (pcm16MonoBuffer(samples: prepared.samples, format: outputFormat), prepared.startTime)
    }

    private nonisolated static func pcm16MonoBuffer(samples: [Float], sampleRate: Double) throws -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AppleSpeechEngineError.audioEncodingFailed
        }
        return try pcm16MonoBuffer(samples: samples, format: format)
    }

    private nonisolated static func pcm16MonoBuffer(samples: [Float], format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard format.commonFormat == .pcmFormatInt16,
              format.channelCount == 1,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(samples.count)
              ) else {
            throw AppleSpeechEngineError.audioEncodingFailed
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channel = buffer.int16ChannelData?[0] else {
            throw AppleSpeechEngineError.audioEncodingFailed
        }
        for (index, sample) in samples.enumerated() {
            channel[index] = pcm16Sample(from: sample)
        }

        return buffer
    }

    private nonisolated static func pcm16Sample(from sample: Float) -> Int16 {
        if sample >= 1 {
            return Int16.max
        }
        if sample <= -1 {
            return Int16.min
        }
        return Int16(sample * Float(Int16.max))
    }

    internal nonisolated static func uncommittedSegment(
        from segment: TranscriptSegment,
        after committedSegments: [TranscriptSegment]
    ) -> TranscriptSegment? {
        let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        let trimResult = trimPreviouslyCommittedText(
            in: text,
            after: committedSegments,
            segmentStartTime: segment.startTime
        )
        let trimmedAfterOverlap = (trimResult.removedTokenCount > 0 ? trimResult.text : text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAfterOverlap.isEmpty else { return nil }

        let baseRemainingWords: [TranscriptWord]
        if trimResult.removedTokenCount > 0 {
            baseRemainingWords = trimLeadingWords(
                from: segment.words,
                removingTokenCount: trimResult.removedTokenCount
            )
        } else {
            baseRemainingWords = segment.words
        }

        let deduped = stripDuplicateLeadingPunctuation(
            in: trimmedAfterOverlap,
            words: baseRemainingWords,
            after: committedSegments
        )
        let finalText = deduped.text
        guard !finalText.isEmpty else { return nil }
        let remainingWords = deduped.words

        let startTime: TimeInterval
        if let firstWordStart = remainingWords.first?.startTime,
           trimResult.removedTokenCount > 0 || finalText != trimmedAfterOverlap {
            startTime = max(segment.startTime, firstWordStart)
        } else if trimResult.removedTokenCount > 0 {
            startTime = max(segment.startTime, committedSegments.last?.endTime ?? segment.startTime)
        } else {
            startTime = segment.startTime
        }

        return TranscriptSegment(
            id: segment.id,
            text: finalText,
            startTime: startTime,
            endTime: max(startTime, segment.endTime),
            words: remainingWords,
            speaker: segment.speaker,
            confidence: segment.confidence
        )
    }

    private nonisolated static func trimLeadingWords(
        from words: [TranscriptWord],
        removingTokenCount: Int
    ) -> [TranscriptWord] {
        guard !words.isEmpty, removingTokenCount > 0 else {
            return words
        }

        var droppedTokens = 0
        var index = 0

        while index < words.count && droppedTokens < removingTokenCount {
            let word = words[index]
            let wordTokens = tokens(in: word.text)
            if wordTokens.isEmpty {
                index += 1
                continue
            }

            let nextDropped = droppedTokens + wordTokens.count
            if nextDropped <= removingTokenCount {
                droppedTokens = nextDropped
                index += 1
                continue
            }

            let tokensToDrop = removingTokenCount - droppedTokens
            let cutIndex = wordTokens[tokensToDrop - 1].range.upperBound
            let remainderText = trimLeadingSeparators(String(word.text[cutIndex...]))
            var result: [TranscriptWord] = []
            if !remainderText.isEmpty {
                let fraction = Double(tokensToDrop) / Double(wordTokens.count)
                let adjustedStart = word.startTime + max(0, word.endTime - word.startTime) * fraction
                result.append(TranscriptWord(
                    id: word.id,
                    text: remainderText,
                    startTime: adjustedStart,
                    endTime: max(adjustedStart, word.endTime),
                    confidence: word.confidence,
                    speaker: word.speaker
                ))
            }
            if index + 1 < words.count {
                result.append(contentsOf: words[(index + 1)...])
            }
            return result
        }

        while index < words.count && tokens(in: words[index].text).isEmpty {
            index += 1
        }

        return index < words.count ? Array(words[index...]) : []
    }

    private nonisolated static func trimPreviouslyCommittedText(
        in text: String,
        after committedSegments: [TranscriptSegment],
        segmentStartTime: TimeInterval
    ) -> (text: String, removedTokenCount: Int) {
        guard !committedSegments.isEmpty else {
            return (text, 0)
        }

        if let firstCommittedStart = committedSegments.first?.startTime,
           segmentStartTime <= firstCommittedStart + 0.25 {
            let committedText = committedSegments.map(\.text).joined(separator: " ")
            let trimResult = trimCommonPrefix(in: text, after: committedText)
            if trimResult.removedTokenCount > 0 {
                return trimResult
            }
        }

        let committedOverlap = committedOverlapText(from: committedSegments)
        return trimDuplicatePrefix(in: text, after: committedOverlap)
    }

    private nonisolated static func trimCommonPrefix(
        in text: String,
        after committedText: String
    ) -> (text: String, removedTokenCount: Int) {
        let committedTokens = tokens(in: committedText)
        let newTokens = tokens(in: text)
        guard !committedTokens.isEmpty, !newTokens.isEmpty else {
            return (text, 0)
        }

        let committedNormalized = committedTokens.map(\.normalized)
        let newNormalized = newTokens.map(\.normalized)
        var commonTokenCount = 0
        while commonTokenCount < committedNormalized.count,
              commonTokenCount < newNormalized.count,
              committedNormalized[commonTokenCount] == newNormalized[commonTokenCount] {
            commonTokenCount += 1
        }

        guard commonTokenCount > 0 else {
            return (text, 0)
        }

        let cutIndex = newTokens[commonTokenCount - 1].range.upperBound
        let trimmed = trimLeadingSeparators(String(text[cutIndex...]))
        return (trimmed, commonTokenCount)
    }

    private nonisolated static func committedOverlapText(from segments: [TranscriptSegment]) -> String {
        let maximumOverlapTokenCount = 12
        var collectedTexts: [String] = []
        var collectedTokenCount = 0

        for segment in segments.reversed() {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let textTokens = tokens(in: text)
            guard !textTokens.isEmpty else { continue }

            let neededTokenCount = maximumOverlapTokenCount - collectedTokenCount
            if textTokens.count > neededTokenCount {
                let suffixStart = textTokens[textTokens.count - neededTokenCount].range.lowerBound
                collectedTexts.append(String(text[suffixStart...]).trimmingCharacters(in: .whitespacesAndNewlines))
                break
            }

            collectedTexts.append(text)
            collectedTokenCount += textTokens.count
            if collectedTokenCount >= maximumOverlapTokenCount { break }
        }

        return collectedTexts.reversed().joined(separator: " ")
    }

    private nonisolated static func trimDuplicatePrefix(
        in text: String,
        after committedText: String
    ) -> (text: String, removedTokenCount: Int) {
        let committedTokens = tokens(in: committedText)
        let newTokens = tokens(in: text)
        guard !committedTokens.isEmpty, !newTokens.isEmpty else {
            return (text, 0)
        }

        let maximumOverlap = min(committedTokens.count, newTokens.count, 12)
        var duplicateTokenCount = 0
        for count in stride(from: maximumOverlap, through: 1, by: -1) {
            let committedSuffix = committedTokens.suffix(count).map(\.normalized)
            let newPrefix = newTokens.prefix(count).map(\.normalized)
            if Array(committedSuffix) == Array(newPrefix) {
                duplicateTokenCount = count
                break
            }
        }

        guard duplicateTokenCount > 0 else {
            return (text, 0)
        }

        let cutIndex = newTokens[duplicateTokenCount - 1].range.upperBound
        let trimmed = trimLeadingSeparators(String(text[cutIndex...]))
        return (trimmed, duplicateTokenCount)
    }

    internal nonisolated static func isAttachingPunctuation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: ".,?!;:…)]}”’")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private nonisolated static func stripDuplicateLeadingPunctuation(
        in text: String,
        words: [TranscriptWord],
        after committedSegments: [TranscriptSegment]
    ) -> (text: String, words: [TranscriptWord]) {
        guard let lastCommittedText = committedSegments.last?.text.trimmingCharacters(in: .whitespacesAndNewlines),
              !lastCommittedText.isEmpty else {
            return (text, words)
        }

        if isAttachingPunctuation(text) {
            if lastCommittedText.hasSuffix(text) {
                return ("", [])
            }
            return (text, words)
        }

        let attachingSet = CharacterSet(charactersIn: ".,?!;:…")
        var cursor = text.startIndex
        while cursor < text.endIndex,
              text[cursor].unicodeScalars.allSatisfy({ attachingSet.contains($0) }) {
            cursor = text.index(after: cursor)
        }
        guard cursor > text.startIndex else {
            return (text, words)
        }

        let leadingPunctuation = String(text[..<cursor])
        let lastScalarMatches = lastCommittedText.hasSuffix(leadingPunctuation)
            || (lastCommittedText.unicodeScalars.last.map { attachingSet.contains($0) } ?? false)
        guard lastScalarMatches else {
            return (text, words)
        }

        let strippedText = String(text[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines)
        var strippedWords = words
        while let first = strippedWords.first {
            let trimmedWord = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isAttachingPunctuation(trimmedWord) {
                strippedWords.removeFirst()
                continue
            }
            if trimmedWord.hasPrefix(leadingPunctuation) {
                let remainder = String(trimmedWord.dropFirst(leadingPunctuation.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if remainder.isEmpty {
                    strippedWords.removeFirst()
                } else {
                    strippedWords[0].text = remainder
                }
            }
            break
        }
        return (strippedText, strippedWords)
    }

    private nonisolated static func trimLeadingSeparators(_ text: String) -> String {
        let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        var startIndex = text.startIndex

        while startIndex < text.endIndex,
              text[startIndex].unicodeScalars.allSatisfy({ separators.contains($0) }) {
            startIndex = text.index(after: startIndex)
        }

        return String(text[startIndex...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func tokens(in text: String) -> [TranscriptTextToken] {
        var tokens: [TranscriptTextToken] = []
        var tokenStart: String.Index?

        for index in text.indices {
            let character = text[index]
            if character.isLetter || character.isNumber || character == "'" {
                if tokenStart == nil {
                    tokenStart = index
                }
            } else if let start = tokenStart {
                appendToken(from: start, to: index, in: text, tokens: &tokens)
                tokenStart = nil
            }
        }

        if let start = tokenStart {
            appendToken(from: start, to: text.endIndex, in: text, tokens: &tokens)
        }

        return tokens
    }

    private nonisolated static func appendToken(
        from start: String.Index,
        to end: String.Index,
        in text: String,
        tokens: inout [TranscriptTextToken]
    ) {
        let value = String(text[start..<end])
        tokens.append(TranscriptTextToken(
            normalized: value.lowercased(),
            range: start..<end
        ))
    }
}

struct AppleSpeechAttributedRun: Hashable, Sendable {
    var text: String
    var startTime: TimeInterval?
    var endTime: TimeInterval?
    var confidence: Double?

    init(
        text: String,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil,
        confidence: Double? = nil
    ) {
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.confidence = confidence
    }
}

enum AppleSpeechRunWordExtractor {
    private struct DraftWord {
        var text: String
        var startTime: TimeInterval?
        var endTime: TimeInterval?
        var confidence: Double?
    }

    static func extractWords(
        from runs: [AppleSpeechAttributedRun],
        segmentStartTime: TimeInterval,
        segmentEndTime: TimeInterval
    ) -> [TranscriptWord] {
        var drafts: [DraftWord] = []
        var currentText = ""
        var currentStartTime: TimeInterval?
        var currentEndTime: TimeInterval?
        var confidenceTotal = 0.0
        var confidenceCount = 0
        var pendingWordBoundary = false

        func flushCurrent() {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            defer {
                currentText = ""
                currentStartTime = nil
                currentEndTime = nil
                confidenceTotal = 0
                confidenceCount = 0
            }
            guard !trimmed.isEmpty else { return }
            let averageConfidence: Double? = confidenceCount > 0
                ? confidenceTotal / Double(confidenceCount)
                : nil
            drafts.append(DraftWord(
                text: trimmed,
                startTime: currentStartTime,
                endTime: currentEndTime,
                confidence: averageConfidence
            ))
        }

        func appendPiece(
            _ piece: String,
            startTime: TimeInterval?,
            endTime: TimeInterval?,
            confidence: Double?
        ) {
            if currentText.isEmpty {
                currentStartTime = startTime
                currentEndTime = endTime
            } else {
                if currentStartTime == nil {
                    currentStartTime = startTime
                }
                if let endTime {
                    currentEndTime = max(currentEndTime ?? endTime, endTime)
                }
            }
            currentText += piece
            if let confidence, confidence.isFinite {
                confidenceTotal += confidence
                confidenceCount += 1
            }
        }

        for run in runs {
            guard !run.text.isEmpty else { continue }
            let leadingWhitespace = startsWithWhitespace(run.text)
            let trailingWhitespace = endsWithWhitespace(run.text)
            let parts = run.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if parts.isEmpty {
                flushCurrent()
                pendingWordBoundary = true
                continue
            }

            let validRange = normalizedRange(start: run.startTime, end: run.endTime)
            if parts.count == 1 {
                let part = parts[0]
                if AppleSpeechEngine.isAttachingPunctuation(part) {
                    if !currentText.isEmpty {
                        appendPiece(
                            part,
                            startTime: validRange?.start,
                            endTime: validRange?.end,
                            confidence: run.confidence
                        )
                    } else if !drafts.isEmpty {
                        drafts[drafts.count - 1].text += part
                        if let end = validRange?.end {
                            drafts[drafts.count - 1].endTime = max(drafts[drafts.count - 1].endTime ?? end, end)
                        }
                    } else {
                        appendPiece(
                            part,
                            startTime: validRange?.start,
                            endTime: validRange?.end,
                            confidence: run.confidence
                        )
                    }
                } else {
                    if leadingWhitespace || pendingWordBoundary {
                        flushCurrent()
                    }
                    appendPiece(
                        part,
                        startTime: validRange?.start,
                        endTime: validRange?.end,
                        confidence: run.confidence
                    )
                }
            } else {
                let totalWeight = parts.reduce(0) { $0 + max(1, $1.count) }
                var consumedWeight = 0
                for (index, part) in parts.enumerated() {
                    let weight = max(1, part.count)
                    let subRange: (start: TimeInterval, end: TimeInterval)?
                    if let validRange {
                        let duration = max(0, validRange.end - validRange.start)
                        let partStart = validRange.start + duration * (Double(consumedWeight) / Double(totalWeight))
                        let partEnd = validRange.start + duration * (Double(consumedWeight + weight) / Double(totalWeight))
                        subRange = (partStart, max(partStart, partEnd))
                    } else {
                        subRange = nil
                    }
                    consumedWeight += weight

                    if AppleSpeechEngine.isAttachingPunctuation(part) {
                        if !currentText.isEmpty {
                            appendPiece(
                                part,
                                startTime: subRange?.start,
                                endTime: subRange?.end,
                                confidence: run.confidence
                            )
                        } else if !drafts.isEmpty {
                            drafts[drafts.count - 1].text += part
                            if let end = subRange?.end {
                                drafts[drafts.count - 1].endTime = max(drafts[drafts.count - 1].endTime ?? end, end)
                            }
                        } else {
                            appendPiece(
                                part,
                                startTime: subRange?.start,
                                endTime: subRange?.end,
                                confidence: run.confidence
                            )
                        }
                        continue
                    }

                    if index == 0 {
                        if leadingWhitespace || pendingWordBoundary {
                            flushCurrent()
                        }
                    } else {
                        flushCurrent()
                    }
                    appendPiece(
                        part,
                        startTime: subRange?.start,
                        endTime: subRange?.end,
                        confidence: run.confidence
                    )
                }
            }

            pendingWordBoundary = trailingWhitespace
        }

        flushCurrent()

        guard !drafts.isEmpty else { return [] }
        guard drafts.contains(where: { $0.startTime != nil && $0.endTime != nil }) else {
            return []
        }

        let safeSegmentStart = segmentStartTime.isFinite ? max(0, segmentStartTime) : 0
        let safeSegmentEnd = segmentEndTime.isFinite ? max(safeSegmentStart, segmentEndTime) : safeSegmentStart

        var words: [TranscriptWord] = []
        words.reserveCapacity(drafts.count)

        for index in drafts.indices {
            let draft = drafts[index]
            let startTime: TimeInterval
            let endTime: TimeInterval
            if let draftStart = draft.startTime, let draftEnd = draft.endTime {
                startTime = draftStart
                endTime = max(draftStart, draftEnd)
            } else {
                let previousEnd = words.last?.endTime
                let nextStart = drafts[(index + 1)...].compactMap(\.startTime).first
                startTime = previousEnd ?? nextStart ?? safeSegmentStart
                let fallbackEnd = nextStart ?? safeSegmentEnd
                endTime = max(startTime, fallbackEnd)
            }

            words.append(TranscriptWord(
                text: draft.text,
                startTime: startTime,
                endTime: endTime,
                confidence: draft.confidence
            ))
        }

        return words
    }

    static func averageConfidence(from runs: [AppleSpeechAttributedRun]) -> Double? {
        let confidences = runs.compactMap { run -> Double? in
            guard let confidence = run.confidence, confidence.isFinite else { return nil }
            guard !run.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return confidence
        }
        guard !confidences.isEmpty else { return nil }
        return confidences.reduce(0, +) / Double(confidences.count)
    }

    private static func normalizedRange(
        start: TimeInterval?,
        end: TimeInterval?
    ) -> (start: TimeInterval, end: TimeInterval)? {
        guard let start, let end, start.isFinite, end.isFinite else {
            return nil
        }
        let clampedStart = max(0, start)
        return (clampedStart, max(clampedStart, end))
    }

    private static func startsWithWhitespace(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(first)
    }

    private static func endsWithWhitespace(_ text: String) -> Bool {
        guard let last = text.unicodeScalars.last else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(last)
    }
}

private struct TranscriptTextToken {
    var normalized: String
    var range: Range<String.Index>
}

#if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
extension AppleSpeechEngine {
    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func modernAvailability(locale: Locale) async -> SpeechProviderAvailability {
        guard modernSpeechTranscriberIsAvailable else {
            return .unavailable(.deviceNotEligible)
        }

        switch SFSpeechRecognizer.authorizationStatus() {
        case .denied, .restricted:
            return .unavailable(.speechRecognitionDenied)
        case .authorized, .notDetermined:
            break
        @unknown default:
            break
        }

        guard let supportedLocale = await Speech.SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            return .unavailable(.localeUnsupported)
        }

        return await availabilityForAssets(supporting: assetModules(for: supportedLocale))
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func installAssets(locale: Locale) async throws {
        guard let supportedLocale = await Speech.SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw AppleSpeechEngineError.unavailable(.unavailable(.localeUnsupported))
        }
        try await Speech.AssetInventory.reserve(locale: supportedLocale)
        if let request = try await Speech.AssetInventory.assetInstallationRequest(supporting: assetModules(for: supportedLocale)) {
            try await request.downloadAndInstall()
        }
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func requestSpeechRecognitionAuthorizationIfNeeded() async throws {
        let currentStatus = SFSpeechRecognizer.authorizationStatus()
        if currentStatus == .notDetermined {
            let requestedStatus = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
            try throwIfSpeechRecognitionUnauthorized(requestedStatus)
        } else {
            try throwIfSpeechRecognitionUnauthorized(currentStatus)
        }
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func throwIfSpeechRecognitionUnauthorized(_ status: SFSpeechRecognizerAuthorizationStatus) throws {
        switch status {
        case .authorized, .notDetermined:
            return
        case .denied, .restricted:
            throw AppleSpeechEngineError.unavailable(.unavailable(.speechRecognitionDenied))
        @unknown default:
            throw AppleSpeechEngineError.unavailable(.unavailable(.unknown))
        }
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func assetModules(for supportedLocale: Locale) -> [any Speech.SpeechModule] {
        [
            Speech.SpeechTranscriber(locale: supportedLocale, preset: .transcription),
            Speech.DictationTranscriber(locale: supportedLocale, preset: liveDictationPreset(strategy: .automatic))
        ]
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func liveDictationPreset(
        strategy: StreamingTranscriptionStrategy
    ) -> Speech.DictationTranscriber.Preset {
        var preset: Speech.DictationTranscriber.Preset
        switch strategy {
        case .accurate, .fileQuality:
            preset = .progressiveLongDictation
        case .automatic, .lowestLatency, .balanced:
            preset = .progressiveShortDictation
        }
        preset.reportingOptions.insert(.volatileResults)
        preset.reportingOptions.insert(.frequentFinalization)
        preset.attributeOptions.insert(.audioTimeRange)
        preset.attributeOptions.insert(.transcriptionConfidence)
        return preset
    }

    private nonisolated static func liveDictationPresetName(
        strategy: StreamingTranscriptionStrategy
    ) -> String {
        switch strategy {
        case .accurate, .fileQuality:
            return "progressiveLongDictation"
        case .automatic, .lowestLatency, .balanced:
            return "progressiveShortDictation"
        }
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func liveAnalyzerOptions() -> Speech.SpeechAnalyzer.Options {
        Speech.SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func speechDetectionOptions(for options: VoiceActivityDetectionOptions) -> Speech.SpeechDetector.DetectionOptions {
        let sensitivity: Speech.SpeechDetector.SensitivityLevel
        switch options.sensitivity {
        case .low:
            sensitivity = .low
        case .medium:
            sensitivity = .medium
        case .high:
            sensitivity = .high
        }
        return Speech.SpeechDetector.DetectionOptions(sensitivityLevel: sensitivity)
    }

    private nonisolated static func shouldUseModelVAD(options: TranscriptionOptions, isStreaming: Bool) -> Bool {
        switch options.voiceActivityDetection.mode {
        case .enabled:
            return true
        case .disabled:
            return false
        case .automatic:
            return isStreaming && options.useCase == .dictation
        }
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func availabilityForAssets(supporting modules: [any Speech.SpeechModule]) async -> SpeechProviderAvailability {
        let status = await Speech.AssetInventory.status(forModules: modules)
        switch status {
        case .installed:
            return .available
        case .supported:
            return .unavailable(.assetDownloadRequired)
        case .downloading:
            return .unavailable(.assetNotReady)
        case .unsupported:
            return .unavailable(.localeUnsupported)
        @unknown default:
            return .unavailable(.unknown)
        }
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func ensureAssetsInstalled(supporting modules: [any Speech.SpeechModule]) async throws {
        let availability = await availabilityForAssets(supporting: modules)
        guard availability.isAvailable else {
            throw AppleSpeechEngineError.unavailable(availability)
        }
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func transcribeWithModernSpeech(
        file url: URL,
        locale: Locale,
        options: TranscriptionOptions
    ) async throws -> Transcript {
        guard let supportedLocale = await Speech.SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw AppleSpeechEngineError.unavailable(.unavailable(.localeUnsupported))
        }

        var preset: Speech.SpeechTranscriber.Preset = options.useCase == .dictation
            ? .timeIndexedProgressiveTranscription
            : .transcription
        let includeWords = options.timestampMode == .words
        if includeWords {
            preset.attributeOptions.insert(.audioTimeRange)
            preset.attributeOptions.insert(.transcriptionConfidence)
        }
        let transcriber = Speech.SpeechTranscriber(locale: supportedLocale, preset: preset)
        var modules: [any Speech.SpeechModule] = [transcriber]
        if shouldUseModelVAD(options: options, isStreaming: false) {
            let speechDetector = Speech.SpeechDetector(
                detectionOptions: speechDetectionOptions(for: options.voiceActivityDetection),
                reportResults: false
            )
            modules = [speechDetector, transcriber]
        }
        try await ensureAssetsInstalled(supporting: modules)
        let analyzer = Speech.SpeechAnalyzer(modules: modules)
        let context = Speech.AnalysisContext()
        if !options.contextualStrings.isEmpty {
            context.contextualStrings[.general] = options.contextualStrings
            try await analyzer.setContext(context)
        }

        let analysisInput = try await prepareAnalysisAudioFile(from: url)
        defer {
            if let temporaryURL = analysisInput.temporaryURL {
                try? FileManager.default.removeItem(at: temporaryURL)
            }
        }

        let audioFile = analysisInput.file
        let collector = Task<[TranscriptSegment], Error> {
            var segments: [TranscriptSegment] = []
            for try await result in transcriber.results {
                guard result.isFinal else { continue }

                let segment = segment(from: result, includeWords: includeWords)
                if !segment.text.isEmpty {
                    segments.append(segment)
                }
            }
            return segments
        }

        try await analyzer.prepareToAnalyze(in: audioFile.processingFormat)
        if let lastSampleTime = try await analyzer.analyzeSequence(from: audioFile) {
            try await analyzer.finalizeAndFinish(through: lastSampleTime)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        let segments = try await collector.value
        let duration = audioFile.length > 0
            ? Double(audioFile.length) / audioFile.processingFormat.sampleRate
            : segments.last?.endTime
        return Transcript(
            segments: segments,
            language: SpeechLanguage(code: supportedLocale.identifier),
            duration: duration,
            backend: SpeechBackendDescriptor(
                kind: .appleSpeech,
                displayName: displayName,
                selection: .system(systemModelID)
            )
        )
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func streamWithModernSpeech(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        locale: Locale,
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let unsupported = unsupportedFeatures(for: options.transcription)
                    guard unsupported.isEmpty else {
                        throw AppleSpeechEngineError.unsupportedFeatures(unsupported)
                    }
                    try await requestSpeechRecognitionAuthorizationIfNeeded()
                    guard let supportedLocale = await Speech.DictationTranscriber.supportedLocale(equivalentTo: locale) else {
                        throw AppleSpeechEngineError.unavailable(.unavailable(.localeUnsupported))
                    }

                    let transcriber = Speech.DictationTranscriber(locale: supportedLocale, preset: liveDictationPreset(strategy: options.strategy))
                    var speechDetector: Speech.SpeechDetector?
                    var reportedSpeechDetector: Speech.SpeechDetector?
                    var modules: [any Speech.SpeechModule] = [transcriber]
                    if shouldUseModelVAD(options: options.transcription, isStreaming: true) {
                        let reportDetectorResults = options.transcription.voiceActivityDetection.mode == .enabled
                        let candidate = Speech.SpeechDetector(
                            detectionOptions: speechDetectionOptions(for: options.transcription.voiceActivityDetection),
                            reportResults: reportDetectorResults
                        )
                        let candidateModules: [any Speech.SpeechModule] = [candidate, transcriber]
                        switch options.transcription.voiceActivityDetection.mode {
                        case .enabled:
                            try await ensureAssetsInstalled(supporting: candidateModules)
                            speechDetector = candidate
                            reportedSpeechDetector = candidate
                            modules = candidateModules
                        case .automatic:
                            let availability = await availabilityForAssets(supporting: candidateModules)
                            if availability.isAvailable {
                                speechDetector = candidate
                                if reportDetectorResults {
                                    reportedSpeechDetector = candidate
                                }
                                modules = candidateModules
                            } else {
                                continuation.yield(.diagnostic(TranscriptionDiagnostic(
                                    source: "apple.vad",
                                    message: "SpeechDetector unavailable; falling back to energy voice activity events"
                                )))
                            }
                        case .disabled:
                            break
                        }
                    }
                    try await ensureAssetsInstalled(supporting: modules)
                    guard let analysisFormat = await Speech.SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
                        throw AppleSpeechEngineError.audioEncodingFailed
                    }
                    let analyzer = Speech.SpeechAnalyzer(modules: modules, options: liveAnalyzerOptions())
                    let context = Speech.AnalysisContext()
                    if !options.transcription.contextualStrings.isEmpty {
                        context.contextualStrings[.general] = options.transcription.contextualStrings
                        try await analyzer.setContext(context)
                    }

                    guard analysisFormat.commonFormat == .pcmFormatInt16,
                          analysisFormat.channelCount == 1 else {
                        throw AppleSpeechEngineError.audioEncodingFailed
                    }

                    var inputContinuation: AsyncThrowingStream<Speech.AnalyzerInput, Error>.Continuation?
                    let inputStream = AsyncThrowingStream<Speech.AnalyzerInput, Error>(
                        bufferingPolicy: .bufferingNewest(50)
                    ) { continuation in
                        inputContinuation = continuation
                    }
                    let coordinator = AppleLiveResultCoordinator(
                        language: SpeechLanguage(code: supportedLocale.identifier),
                        backend: backend
                    )

                    continuation.yield(.started(backend))
                    continuation.yield(.diagnostic(TranscriptionDiagnostic(
                        source: "apple.analyzer",
                        message: "modules=\(speechDetector == nil ? "DictationTranscriber" : "SpeechDetector,DictationTranscriber") preset=\(liveDictationPresetName(strategy: options.strategy)) locale=\(supportedLocale.identifier) format=\(describe(format: analysisFormat)) timestamps=implicit"
                    )))
                    try await analyzer.prepareToAnalyze(in: analysisFormat)
                    continuation.yield(.diagnostic(TranscriptionDiagnostic(
                        source: "apple.analyzer",
                        message: "prepared"
                    )))

                    let includeWords = options.transcription.timestampMode == .words
                    let collector = Task<[TranscriptSegment], Error> {
                        var resultCount = 0

                        for try await result in transcriber.results {
                            try Task.checkCancellation()
                            resultCount += 1
                            let segment = segment(from: result, includeWords: includeWords)
                            if shouldLogLiveResult(number: resultCount, isFinal: result.isFinal) {
                                continuation.yield(.diagnostic(TranscriptionDiagnostic(
                                    source: "apple.results",
                                    message: "result #\(resultCount) final=\(result.isFinal) range=\(describe(range: result.range)) words=\(segment.words.count) textLength=\(segment.text.count) text=\(diagnosticPreview(segment.text))"
                                )))
                            }
                            guard !segment.text.isEmpty else { continue }

                            let update = await coordinator.recordResult(
                                segment,
                                isFinal: result.isFinal
                            )
                            for event in update.events {
                                continuation.yield(event)
                            }
                        }

                        return await coordinator.committedSegments()
                    }

                    let detectorCollector: Task<Void, Error>? = reportedSpeechDetector.map { detector in
                        Task {
                            for try await result in detector.results {
                                try Task.checkCancellation()
                                continuation.yield(.voiceActivity(VoiceActivityEvent(
                                    state: result.speechDetected ? .speech : .silence,
                                    startTime: result.range.start.seconds.finiteOrZero,
                                    endTime: result.range.end.seconds.finiteOrZero
                                )))
                            }
                        }
                    }

                    let analyzerTask = Task {
                        if let lastSampleTime = try await analyzer.analyzeSequence(inputStream) {
                            try await analyzer.finalizeAndFinish(through: lastSampleTime)
                        } else {
                            await analyzer.cancelAndFinishNow()
                        }
                    }
                    let analyzerMonitor = Task {
                        do {
                            try await analyzerTask.value
                            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                                source: "apple.analyzer",
                                message: "analyzeSequence finished"
                            )))
                        } catch is CancellationError {
                            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                                source: "apple.analyzer",
                                message: "analyzeSequence cancelled"
                            )))
                        } catch {
                            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                                source: "apple.analyzer",
                                message: "analyzeSequence failed: \(error.localizedDescription)"
                            )))
                            continuation.finish(throwing: error)
                        }
                    }
                    let collectorMonitor = Task {
                        do {
                            let segments = try await collector.value
                            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                                source: "apple.results",
                                message: "result stream finished segments=\(segments.count)"
                            )))
                        } catch is CancellationError {
                            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                                source: "apple.results",
                                message: "result stream cancelled"
                            )))
                        } catch {
                            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                                source: "apple.results",
                                message: "result stream failed: \(error.localizedDescription)"
                            )))
                            continuation.finish(throwing: error)
                        }
                    }
                    defer {
                        inputContinuation?.finish()
                        analyzerTask.cancel()
                        collector.cancel()
                        detectorCollector?.cancel()
                        analyzerMonitor.cancel()
                        collectorMonitor.cancel()
                    }

                    var processedDuration: TimeInterval = 0
                    var inputCount = 0
                    var inputClock = AppleAnalyzerInputClock()
                    let streamResampler = StreamingAudioResampler(
                        targetSampleRate: analysisFormat.sampleRate,
                        targetChannelCount: 1
                    )
                    let fallbackDetector = EnergyVoiceActivityDetector()
                    let shouldReportFallbackVAD = reportedSpeechDetector == nil
                        && options.transcription.voiceActivityDetection.mode != .disabled

                    func yieldConvertedBuffer(_ converted: (buffer: AVAudioPCMBuffer, startTime: TimeInterval)) {
                        let analyzerStartTime = inputClock.claimStartTime(
                            sourceStartTime: converted.startTime,
                            frameCount: Int(converted.buffer.frameLength),
                            sampleRate: converted.buffer.format.sampleRate
                        )
                        let analyzerEndTime = analyzerStartTime + Double(converted.buffer.frameLength) / converted.buffer.format.sampleRate
                        processedDuration = max(processedDuration, analyzerEndTime)
                        continuation.yield(.progress(TranscriptionProgress(processedDuration: processedDuration)))
                        inputCount += 1
                        if inputCount <= 5 || inputCount.isMultiple(of: 20) {
                            let adjusted = analyzerStartTime > converted.startTime + 0.000_001
                            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                                source: "apple.input",
                                message: "chunk #\(inputCount) start=\(analyzerStartTime.formattedDebug)\(adjusted ? " sourceStart=\(converted.startTime.formattedDebug)" : "") frames=\(converted.buffer.frameLength) format=\(describe(format: converted.buffer.format))",
                                time: analyzerStartTime
                            )))
                        }
                        let input = Speech.AnalyzerInput(buffer: converted.buffer)
                        if let inputContinuation {
                            inputContinuation.yield(input)
                        } else {
                            continuation.yield(.diagnostic(TranscriptionDiagnostic(
                                source: "apple.input",
                                message: "input continuation missing",
                                time: analyzerStartTime
                            )))
                        }
                    }

                    for try await chunk in audio {
                        try Task.checkCancellation()

                        continuation.yield(.audioLevel(AudioLevelMeter.measure(samples: chunk.samples, time: chunk.startTime)))
                        if shouldReportFallbackVAD {
                            continuation.yield(.voiceActivity(try fallbackDetector.analyze(chunk)))
                        }
                        if let converted = try buffer(from: chunk, using: streamResampler, outputFormat: analysisFormat) {
                            yieldConvertedBuffer(converted)
                        }
                    }

                    if let tail = try streamResampler.flush(), !tail.samples.isEmpty {
                        let tailBuffer = try pcm16MonoBuffer(samples: tail.samples, format: analysisFormat)
                        yieldConvertedBuffer((buffer: tailBuffer, startTime: tail.startTime))
                    }

                    inputContinuation?.finish()
                    try await analyzerTask.value
                    if let detectorCollector {
                        try await detectorCollector.value
                    }
                    _ = try await collector.value
                    let finalUpdate = await coordinator.finish()
                    for event in finalUpdate.events {
                        continuation.yield(event)
                    }
                    let committedSegments = await coordinator.committedSegments()
                    continuation.yield(.completed(Transcript(
                        segments: committedSegments,
                        language: SpeechLanguage(code: supportedLocale.identifier),
                        duration: processedDuration,
                        backend: backend
                    )))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func segment(
        from result: Speech.SpeechTranscriber.Result,
        includeWords: Bool
    ) -> TranscriptSegment {
        segment(text: result.text, range: result.range, includeWords: includeWords)
    }

    @available(macOS 26.0, iOS 26.0, *)
    private nonisolated static func segment(
        from result: Speech.DictationTranscriber.Result,
        includeWords: Bool
    ) -> TranscriptSegment {
        segment(text: result.text, range: result.range, includeWords: includeWords)
    }

    @available(macOS 26.0, iOS 26.0, *)
    internal nonisolated static func segment(
        text: AttributedString,
        range: CMTimeRange,
        includeWords: Bool = true
    ) -> TranscriptSegment {
        let start = range.start.seconds.finiteOrZero
        let duration = range.duration.seconds.finiteOrZero
        let end = start + max(0, duration)
        let plainText = String(text.characters).trimmingCharacters(in: .whitespacesAndNewlines)

        let runs: [AppleSpeechAttributedRun] = text.runs.map { run in
            let piece = String(text[run.range].characters)
            var runStart: TimeInterval?
            var runEnd: TimeInterval?
            if let timeRange = run.audioTimeRange,
               timeRange.start.seconds.isFinite,
               timeRange.duration.seconds.isFinite {
                let s = max(0, timeRange.start.seconds)
                runStart = s
                runEnd = s + max(0, timeRange.duration.seconds)
            }
            return AppleSpeechAttributedRun(
                text: piece,
                startTime: runStart,
                endTime: runEnd,
                confidence: run.transcriptionConfidence
            )
        }

        let words = includeWords
            ? AppleSpeechRunWordExtractor.extractWords(
                from: runs,
                segmentStartTime: start,
                segmentEndTime: end
            )
            : []
        let confidence = AppleSpeechRunWordExtractor.averageConfidence(from: runs)

        return TranscriptSegment(
            text: plainText,
            startTime: start,
            endTime: end,
            words: words,
            confidence: confidence
        )
    }

    private nonisolated static func shouldLogLiveResult(number: Int, isFinal: Bool) -> Bool {
        isFinal || number <= 5 || number.isMultiple(of: 20)
    }

    private nonisolated static func diagnosticPreview(_ text: String, limit: Int = 120) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return "\(trimmed.prefix(limit))..."
    }

    private nonisolated static func describe(format: AVAudioFormat) -> String {
        "\(describe(commonFormat: format.commonFormat)) \(format.sampleRate.formattedDebug)Hz channels=\(format.channelCount) interleaved=\(format.isInterleaved)"
    }

    private nonisolated static func describe(commonFormat: AVAudioCommonFormat) -> String {
        switch commonFormat {
        case .pcmFormatFloat32:
            return "float32"
        case .pcmFormatFloat64:
            return "float64"
        case .pcmFormatInt16:
            return "int16"
        case .pcmFormatInt32:
            return "int32"
        case .otherFormat:
            return "other"
        @unknown default:
            return "unknown"
        }
    }

    private nonisolated static func describe(range: CMTimeRange) -> String {
        "\(range.start.seconds.finiteOrZero.formattedDebug)-\(range.end.seconds.finiteOrZero.formattedDebug)"
    }

}

internal struct AppleLiveResultUpdate: Sendable {
    var events: [TranscriptEvent] = []
}

internal actor AppleLiveResultCoordinator {
    private struct PromotedUtteranceAnchor {
        var utteranceStartTime: TimeInterval
        var promotedEndTime: TimeInterval
        var tailWordTokens: [String]
    }

    private let language: SpeechLanguage
    private let backend: SpeechBackendDescriptor
    private var committed: [TranscriptSegment] = []
    private var volatile: TranscriptSegment?
    private var lastVolatileEmission = Date.distantPast
    private var promotedAnchor: PromotedUtteranceAnchor?
    private var previousVolatileNormalizedWords: [String] = []

    private let volatileEmissionInterval: TimeInterval = 0.25
    private let minimumTrailingWordsAfterPromotion = 4
    private let sentenceBoundaryTrailingLag: TimeInterval = 2.2
    private let clauseBoundaryTrailingLag: TimeInterval = 3.2
    private let unpunctuatedSpanThreshold: TimeInterval = 8.0
    private let unpunctuatedCharacterThreshold = 240
    private let unpunctuatedTrailingLag: TimeInterval = 3.8

    init(language: SpeechLanguage, backend: SpeechBackendDescriptor) {
        self.language = language
        self.backend = backend
    }

    func committedSegments() -> [TranscriptSegment] {
        committed
    }

    func currentVolatileSegment() -> TranscriptSegment? {
        volatile
    }

    func recordResult(_ segment: TranscriptSegment, isFinal: Bool) -> AppleLiveResultUpdate {
        let utteranceStartTime = promotedAnchor?.utteranceStartTime ?? segment.startTime
        let segmentAfterAnchor: TranscriptSegment?
        if let anchor = promotedAnchor,
           abs(segment.startTime - anchor.utteranceStartTime) <= 0.45
            || segment.startTime < anchor.promotedEndTime - 0.10 {
            segmentAfterAnchor = Self.trimPromotedPrefix(from: segment, anchor: anchor)
        } else {
            if isFinal || segment.startTime >= (promotedAnchor?.promotedEndTime ?? 0) {
                promotedAnchor = nil
            }
            segmentAfterAnchor = segment
        }

        if isFinal {
            volatile = nil
            previousVolatileNormalizedWords = []
            promotedAnchor = nil
            if let segmentAfterAnchor {
                _ = appendCommitted(segmentAfterAnchor)
            }
            return update(events: [.snapshot(snapshot(volatile: nil))])
        }

        guard let segmentAfterAnchor,
              let uncommitted = AppleSpeechEngine.uncommittedSegment(
                from: segmentAfterAnchor,
                after: committed
              ) else {
            volatile = nil
            previousVolatileNormalizedWords = []
            return update(events: [])
        }

        if let remainingVolatile = promoteStablePrefixIfReady(
            from: uncommitted,
            utteranceStartTime: utteranceStartTime
        ) {
            volatile = remainingVolatile
            return update(events: volatileStateEvents(force: true))
        }

        volatile = uncommitted
        return update(events: volatileStateEvents(force: false))
    }

    func finish() -> AppleLiveResultUpdate {
        if let volatile {
            _ = appendCommitted(volatile)
            self.volatile = nil
        }
        previousVolatileNormalizedWords = []
        promotedAnchor = nil
        return update(events: [.snapshot(snapshot(volatile: nil))])
    }

    private func promoteStablePrefixIfReady(
        from uncommitted: TranscriptSegment,
        utteranceStartTime: TimeInterval
    ) -> TranscriptSegment? {
        let words = uncommitted.words
        let currentNormalized = words.map { Self.normalizedWordToken($0.text) }
        var agreedWordCount = 0
        while agreedWordCount < previousVolatileNormalizedWords.count,
              agreedWordCount < currentNormalized.count,
              previousVolatileNormalizedWords[agreedWordCount] == currentNormalized[agreedWordCount] {
            agreedWordCount += 1
        }
        previousVolatileNormalizedWords = currentNormalized

        let maxCutExclusive = min(agreedWordCount, words.count - minimumTrailingWordsAfterPromotion)
        guard words.count >= minimumTrailingWordsAfterPromotion + 4,
              maxCutExclusive > 0 else {
            return nil
        }

        let trailingEnd = max(uncommitted.endTime, words.last?.endTime ?? uncommitted.endTime)
        let uncommittedSpan = max(0, trailingEnd - uncommitted.startTime)
        let allowUnpunctuatedSplit = uncommittedSpan >= unpunctuatedSpanThreshold
            || uncommitted.text.count >= unpunctuatedCharacterThreshold

        var bestSentenceCut: Int?
        var bestClauseCut: Int?
        var bestUnpunctuatedCut: Int?

        for index in 0..<maxCutExclusive {
            let word = words[index]
            let lag = trailingEnd - word.endTime
            if index >= 3, lag >= sentenceBoundaryTrailingLag, Self.endsWithSentencePunctuation(word.text) {
                bestSentenceCut = index
            } else if index >= 5, lag >= clauseBoundaryTrailingLag, Self.endsWithClausePunctuation(word.text) {
                bestClauseCut = index
            }
            if allowUnpunctuatedSplit, index >= 6, lag >= unpunctuatedTrailingLag {
                bestUnpunctuatedCut = index
            }
        }

        guard let chosenCut = bestSentenceCut ?? bestClauseCut ?? bestUnpunctuatedCut else {
            return nil
        }

        let promotedWords = Array(words[0...chosenCut])
        let remainingWords = Array(words[(chosenCut + 1)...])
        guard let firstPromoted = promotedWords.first,
              let lastPromoted = promotedWords.last,
              let firstRemaining = remainingWords.first,
              let lastRemaining = remainingWords.last else {
            return nil
        }

        let promotedConfidences = promotedWords.compactMap(\.confidence)
        let promotedConfidence = promotedConfidences.isEmpty
            ? uncommitted.confidence
            : promotedConfidences.reduce(0, +) / Double(promotedConfidences.count)
        let promotedSegment = TranscriptSegment(
            text: Self.joinWordTexts(promotedWords.map(\.text)),
            startTime: firstPromoted.startTime,
            endTime: max(firstPromoted.startTime, lastPromoted.endTime),
            words: promotedWords,
            speaker: uncommitted.speaker,
            confidence: promotedConfidence
        )
        _ = appendCommitted(promotedSegment)

        let tailTokens = promotedWords
            .map { Self.normalizedWordToken($0.text) }
            .filter { !$0.isEmpty }
        promotedAnchor = PromotedUtteranceAnchor(
            utteranceStartTime: utteranceStartTime,
            promotedEndTime: promotedSegment.endTime,
            tailWordTokens: Array(tailTokens.suffix(8))
        )

        let remainingConfidences = remainingWords.compactMap(\.confidence)
        let remainingConfidence = remainingConfidences.isEmpty
            ? uncommitted.confidence
            : remainingConfidences.reduce(0, +) / Double(remainingConfidences.count)
        previousVolatileNormalizedWords = remainingWords.map { Self.normalizedWordToken($0.text) }
        return TranscriptSegment(
            id: uncommitted.id,
            text: Self.joinWordTexts(remainingWords.map(\.text)),
            startTime: firstRemaining.startTime,
            endTime: max(firstRemaining.startTime, max(uncommitted.endTime, lastRemaining.endTime)),
            words: remainingWords,
            speaker: uncommitted.speaker,
            confidence: remainingConfidence
        )
    }

    private static func trimPromotedPrefix(
        from segment: TranscriptSegment,
        anchor: PromotedUtteranceAnchor
    ) -> TranscriptSegment? {
        let words = segment.words
        guard !words.isEmpty else {
            return segment
        }

        let normalized = words.map { normalizedWordToken($0.text) }
        var cutAfterIndex: Int?

        if anchor.tailWordTokens.count >= 2 {
            let maxLength = min(anchor.tailWordTokens.count, normalized.count)
            var bestMatch: (endIndex: Int, length: Int, timeDelta: TimeInterval)?
            for length in stride(from: maxLength, through: 2, by: -1) {
                let needle = Array(anchor.tailWordTokens.suffix(length))
                for startIndex in 0...(normalized.count - length) {
                    let endIndex = startIndex + length - 1
                    let timeDelta = abs(words[endIndex].endTime - anchor.promotedEndTime)
                    guard timeDelta <= 2.5 else { continue }
                    if Array(normalized[startIndex...endIndex]) == needle {
                        if let currentBest = bestMatch {
                            if length > currentBest.length
                                || (length == currentBest.length && timeDelta < currentBest.timeDelta) {
                                bestMatch = (endIndex, length, timeDelta)
                            }
                        } else {
                            bestMatch = (endIndex, length, timeDelta)
                        }
                    }
                }
                if bestMatch != nil {
                    break
                }
            }
            cutAfterIndex = bestMatch?.endIndex
        }

        let remainingWords: [TranscriptWord]
        if let cutAfterIndex {
            let nextIndex = cutAfterIndex + 1
            remainingWords = nextIndex < words.count ? Array(words[nextIndex...]) : []
        } else {
            remainingWords = words.filter { word in
                word.endTime > anchor.promotedEndTime + 0.05
                    && word.startTime >= anchor.promotedEndTime - 0.08
            }
        }

        guard let first = remainingWords.first,
              let last = remainingWords.last else {
            return nil
        }

        let text = joinWordTexts(remainingWords.map(\.text))
        guard !text.isEmpty else { return nil }

        let confidences = remainingWords.compactMap(\.confidence)
        let averageConfidence = confidences.isEmpty
            ? segment.confidence
            : confidences.reduce(0, +) / Double(confidences.count)

        return TranscriptSegment(
            id: segment.id,
            text: text,
            startTime: first.startTime,
            endTime: max(first.startTime, max(segment.endTime, last.endTime)),
            words: remainingWords,
            speaker: segment.speaker,
            confidence: averageConfidence
        )
    }

    private static func normalizedWordToken(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" })
    }

    private static func endsWithSentencePunctuation(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else {
            return false
        }
        return last == "." || last == "?" || last == "!" || last == "…"
    }

    private static func endsWithClausePunctuation(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else {
            return false
        }
        return last == "," || last == ";" || last == ":"
    }

    private static func joinWordTexts(_ texts: [String]) -> String {
        var result = ""
        for raw in texts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
            } else if AppleSpeechEngine.isAttachingPunctuation(trimmed) {
                result += trimmed
            } else {
                result += " " + trimmed
            }
        }
        return result
    }

    private func volatileStateEvents(force: Bool) -> [TranscriptEvent] {
        guard let volatile else {
            guard force else { return [] }
            return [.snapshot(snapshot(volatile: nil))]
        }

        let now = Date()
        let shouldEmit = force
            || now.timeIntervalSince(lastVolatileEmission) >= volatileEmissionInterval
        guard shouldEmit else { return [] }

        lastVolatileEmission = now
        let volatileTranscript = Transcript(
            segments: [volatile],
            language: language,
            backend: backend
        )
        return [.snapshot(snapshot(volatile: volatileTranscript))]
    }

    private func snapshot(volatile: Transcript?) -> StreamingTranscriptSnapshot {
        StreamingTranscriptSnapshot(
            stable: Transcript(
                segments: committed,
                language: language,
                backend: backend
            ),
            volatile: volatile,
            volatileRange: volatileRange(for: volatile)
        )
    }

    private func update(events: [TranscriptEvent]) -> AppleLiveResultUpdate {
        AppleLiveResultUpdate(events: events)
    }

    private func appendCommitted(_ segment: TranscriptSegment) -> Bool {
        guard let committedSegment = AppleSpeechEngine.uncommittedSegment(
            from: segment,
            after: committed
        ) else {
            return false
        }

        if AppleSpeechEngine.isAttachingPunctuation(committedSegment.text),
           var last = committed.last {
            let punctuation = committedSegment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if last.text.hasSuffix(punctuation) {
                return false
            }
            last.text += punctuation
            last.endTime = max(last.endTime, committedSegment.endTime)
            if !last.words.isEmpty {
                let lastIndex = last.words.count - 1
                last.words[lastIndex].text += punctuation
                last.words[lastIndex].endTime = max(last.words[lastIndex].endTime, committedSegment.endTime)
            }
            committed[committed.count - 1] = last
            return true
        }

        if committed.contains(where: { sameRange($0, committedSegment) && $0.text == committedSegment.text }) {
            return false
        }

        committed.append(committedSegment)
        return true
    }

    private func sameRange(_ lhs: TranscriptSegment, _ rhs: TranscriptSegment) -> Bool {
        abs(lhs.startTime - rhs.startTime) < 0.01
            && abs(lhs.endTime - rhs.endTime) < 0.01
    }

    private func volatileRange(for transcript: Transcript?) -> TranscriptTimeRange? {
        guard let first = transcript?.segments.first,
              let last = transcript?.segments.last else {
            return nil
        }
        return TranscriptTimeRange(
            startTime: first.startTime,
            endTime: max(first.startTime, last.endTime)
        )
    }
}

private extension Double {
    var finiteOrZero: Double {
        isFinite ? self : 0
    }

    var formattedDebug: String {
        String(format: "%.3f", self)
    }
}
#endif
