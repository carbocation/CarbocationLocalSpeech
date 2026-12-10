@testable import CarbocationAppleSpeechRuntime
import AVFoundation
import CarbocationLocalSpeech
#if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
import CoreMedia
import Speech
#endif
import XCTest

final class CarbocationAppleSpeechRuntimeTests: XCTestCase {
    func testAvailabilityAndSystemOptionUseSameDisplayPolicy() async {
        let locale = Locale(identifier: "en_US")
        let availability = await AppleSpeechEngine.availability(locale: locale)
        let option = await AppleSpeechEngine.systemModelOption(locale: locale)

        XCTAssertEqual(option != nil, availability.shouldDisplayModelOption)
        if let option {
            XCTAssertEqual(option.selection, .system(.appleSpeech))
        }
    }

    func testIOS26AvailabilityHonorsGlobalDeviceEligibilityGate() async {
#if os(iOS)
        guard #available(iOS 26.0, *) else { return }
        guard AppleSpeechEngine.isBuiltWithModernSpeechSDK else { return }
        guard !AppleSpeechEngine.modernSpeechTranscriberIsAvailable else { return }

        let availability = await AppleSpeechEngine.availability(locale: Locale(identifier: "en_US"))
        XCTAssertEqual(availability, .unavailable(.deviceNotEligible))
#endif
    }

    func testUnsupportedFeatureMapping() {
        let unsupported = AppleSpeechEngine.unsupportedFeatures(for: TranscriptionOptions(
            task: .translate,
            timestampMode: .words
        ))

        XCTAssertTrue(unsupported.contains(.translation))
        XCTAssertFalse(unsupported.contains(.wordTimestamps))
        XCTAssertFalse(unsupported.contains(.diarization))
    }

    func testAnalyzerInputClockPreventsResamplingRoundingOverlap() {
        var clock = AppleAnalyzerInputClock()

        let first = clock.claimStartTime(
            sourceStartTime: 0,
            frameCount: 1_601,
            sampleRate: 16_000
        )
        let second = clock.claimStartTime(
            sourceStartTime: 0.1,
            frameCount: 1_600,
            sampleRate: 16_000
        )

        XCTAssertEqual(first, 0, accuracy: 0.000_001)
        XCTAssertEqual(second, 1_601.0 / 16_000.0, accuracy: 0.000_001)
    }

    func testAnalyzerInputClockPreservesRealInputGap() {
        var clock = AppleAnalyzerInputClock()

        _ = clock.claimStartTime(
            sourceStartTime: 0,
            frameCount: 1_600,
            sampleRate: 16_000
        )
        let afterGap = clock.claimStartTime(
            sourceStartTime: 2,
            frameCount: 1_600,
            sampleRate: 16_000
        )

        XCTAssertEqual(afterGap, 2, accuracy: 0.000_001)
    }

    func testTemporaryAnalysisAudioFileWritesPreparedAudio() throws {
        let audio = PreparedAudio(
            samples: [0.0, 0.25, -0.25, 0.5, -0.5],
            sampleRate: 16_000
        )

        let url = try AppleSpeechEngine.writeTemporaryAudioFile(audio)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = try AVAudioFile(forReading: url)

        XCTAssertEqual(file.length, AVAudioFramePosition(audio.samples.count))
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000, accuracy: 0.01)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
    }

    func testPrepareAnalysisAudioFileReusesMatchingPCM16MonoFileWithoutTempCopy() async throws {
        let audio = PreparedAudio(
            samples: [0.0, 0.25, -0.25, 0.5, -0.5],
            sampleRate: 16_000
        )
        let url = try AppleSpeechEngine.writeTemporaryAudioFile(audio)
        defer { try? FileManager.default.removeItem(at: url) }

        let prepared = try await AppleSpeechEngine.prepareAnalysisAudioFile(from: url)
        XCTAssertNil(prepared.temporaryURL)
        XCTAssertEqual(prepared.file.processingFormat.sampleRate, 16_000, accuracy: 0.01)
        XCTAssertEqual(prepared.file.processingFormat.channelCount, 1)
        XCTAssertEqual(prepared.file.length, AVAudioFramePosition(audio.samples.count))
    }

    func testPrepareAnalysisAudioFileStreamTranscodes48kStereoTo16kMonoPCM16() async throws {
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cls-apple-speech-48k-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let sampleRate = 48_000.0
        let frames = 9_600 // 200 ms
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData
        else {
            XCTFail("Could not allocate test audio buffer.")
            return
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        for index in 0..<frames {
            let sample = Float(0.4 * sin(2.0 * Double.pi * 440.0 * Double(index) / sampleRate))
            channels[0][index] = sample
            channels[1][index] = sample
        }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        do {
            let file = try AVAudioFile(
                forWriting: sourceURL,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try file.write(from: buffer)
        }

        let prepared = try await AppleSpeechEngine.prepareAnalysisAudioFile(from: sourceURL)
        defer {
            if let temp = prepared.temporaryURL {
                try? FileManager.default.removeItem(at: temp)
            }
        }

        XCTAssertNotNil(prepared.temporaryURL)
        let asbd = prepared.file.fileFormat.streamDescription.pointee
        XCTAssertEqual(asbd.mFormatID, kAudioFormatLinearPCM)
        XCTAssertEqual(asbd.mBitsPerChannel, 16)
        XCTAssertEqual(asbd.mFormatFlags & kAudioFormatFlagIsFloat, 0)
        XCTAssertEqual(prepared.file.fileFormat.sampleRate, 16_000, accuracy: 0.01)
        XCTAssertEqual(prepared.file.fileFormat.channelCount, 1)
        let duration = Double(prepared.file.length) / prepared.file.processingFormat.sampleRate
        XCTAssertEqual(duration, 0.2, accuracy: 0.02)
    }

    func testRunWordExtractorMergesSubwordsSplitsMultiWordRunsAndPreservesConfidence() {
        let runs: [AppleSpeechAttributedRun] = [
            AppleSpeechAttributedRun(text: "Don", startTime: 0.10, endTime: 0.22, confidence: 0.9),
            AppleSpeechAttributedRun(text: "'t", startTime: 0.22, endTime: 0.30, confidence: 0.7),
            AppleSpeechAttributedRun(text: " ", startTime: nil, endTime: nil, confidence: nil),
            AppleSpeechAttributedRun(text: "New York", startTime: 0.40, endTime: 1.10, confidence: 0.95),
            AppleSpeechAttributedRun(text: "!", startTime: nil, endTime: nil, confidence: nil)
        ]

        let words = AppleSpeechRunWordExtractor.extractWords(
            from: runs,
            segmentStartTime: 0.0,
            segmentEndTime: 1.2
        )

        XCTAssertEqual(words.map(\.text), ["Don't", "New", "York!"])
        XCTAssertEqual(words[0].startTime, 0.10, accuracy: 0.001)
        XCTAssertEqual(words[0].endTime, 0.30, accuracy: 0.001)
        XCTAssertEqual(words[0].confidence ?? 0, 0.80, accuracy: 0.001)

        XCTAssertEqual(words[1].startTime, 0.40, accuracy: 0.001)
        XCTAssertEqual(words[1].endTime, 0.70, accuracy: 0.001)
        XCTAssertEqual(words[2].startTime, 0.70, accuracy: 0.001)
        XCTAssertEqual(words[2].endTime, 1.10, accuracy: 0.001)
        XCTAssertEqual(words[2].confidence ?? 0, 0.95, accuracy: 0.001)
    }

    func testRunWordExtractorReturnsEmptyWhenNoRunsCarryTimestamps() {
        let runs = [
            AppleSpeechAttributedRun(text: "Hello world", startTime: nil, endTime: nil, confidence: 0.9)
        ]
        let words = AppleSpeechRunWordExtractor.extractWords(
            from: runs,
            segmentStartTime: 0,
            segmentEndTime: 1
        )
        XCTAssertTrue(words.isEmpty)
    }

    func testUncommittedSegmentPreservesAndTrimsWordTimestampsForLiveDeduplication() {
        let committed = [
            TranscriptSegment(
                text: "Hello world",
                startTime: 0.0,
                endTime: 1.0,
                words: [
                    TranscriptWord(text: "Hello", startTime: 0.0, endTime: 0.4),
                    TranscriptWord(text: "world", startTime: 0.5, endTime: 1.0)
                ]
            )
        ]
        let cumulative = TranscriptSegment(
            text: "Hello world, how are you?",
            startTime: 0.0,
            endTime: 2.5,
            words: [
                TranscriptWord(text: "Hello", startTime: 0.0, endTime: 0.4, confidence: 0.95),
                TranscriptWord(text: "world,", startTime: 0.5, endTime: 1.0, confidence: 0.92),
                TranscriptWord(text: "how", startTime: 1.2, endTime: 1.5, confidence: 0.90),
                TranscriptWord(text: "are", startTime: 1.6, endTime: 1.9, confidence: 0.88),
                TranscriptWord(text: "you?", startTime: 2.0, endTime: 2.5, confidence: 0.96)
            ]
        )

        let uncommitted = AppleSpeechEngine.uncommittedSegment(from: cumulative, after: committed)

        XCTAssertEqual(uncommitted?.text, "how are you?")
        XCTAssertEqual(uncommitted?.words.map(\.text), ["how", "are", "you?"])
        XCTAssertEqual(uncommitted?.startTime ?? -1, 1.2, accuracy: 0.001)
        XCTAssertEqual(uncommitted?.endTime ?? -1, 2.5, accuracy: 0.001)
        XCTAssertEqual(uncommitted?.words.first?.startTime ?? -1, 1.2, accuracy: 0.001)
        XCTAssertEqual(uncommitted?.words.last?.endTime ?? -1, 2.5, accuracy: 0.001)
    }

    func testAppleSpeechSegmentWordsEnableWordLevelSpeakerAttributionSplitting() {
        let runs: [AppleSpeechAttributedRun] = [
            AppleSpeechAttributedRun(text: "Good ", startTime: 0.0, endTime: 0.4, confidence: 0.95),
            AppleSpeechAttributedRun(text: "morning ", startTime: 0.4, endTime: 0.9, confidence: 0.94),
            AppleSpeechAttributedRun(text: "everyone ", startTime: 1.1, endTime: 1.7, confidence: 0.93),
            AppleSpeechAttributedRun(text: "welcome.", startTime: 1.7, endTime: 2.3, confidence: 0.96)
        ]
        let words = AppleSpeechRunWordExtractor.extractWords(
            from: runs,
            segmentStartTime: 0.0,
            segmentEndTime: 2.3
        )
        let transcript = Transcript(segments: [
            TranscriptSegment(
                text: "Good morning everyone welcome.",
                startTime: 0.0,
                endTime: 2.3,
                words: words
            )
        ])
        let speakerA = SpeakerID(rawValue: "S1")
        let speakerB = SpeakerID(rawValue: "S2")
        let diarization = DiarizationResult(
            turns: [
                SpeakerTurn(speaker: speakerA, startTime: 0.0, endTime: 1.0),
                SpeakerTurn(speaker: speakerB, startTime: 1.0, endTime: 2.4)
            ],
            speakers: [Speaker(id: speakerA), Speaker(id: speakerB)],
            duration: 2.4
        )

        let merged = SpeakerAttributionMerger.merge(
            transcript: transcript,
            diarization: diarization,
            policy: .preferStandardWordLevel
        )

        XCTAssertEqual(merged.transcript.segments.count, 2)
        XCTAssertEqual(merged.transcript.segments[0].speaker, speakerA)
        XCTAssertEqual(merged.transcript.segments[0].text, "Good morning")
        XCTAssertEqual(merged.transcript.segments[1].speaker, speakerB)
        XCTAssertEqual(merged.transcript.segments[1].text, "everyone welcome.")
    }

    func testAppleSpeechExtractorAttachesStandalonePunctuationRunsToPrecedingWord() {
        let runs: [AppleSpeechAttributedRun] = [
            AppleSpeechAttributedRun(text: "with ", startTime: 0.0, endTime: 0.3, confidence: 0.95),
            AppleSpeechAttributedRun(text: "transcription ", startTime: 0.3, endTime: 0.9, confidence: 0.94),
            AppleSpeechAttributedRun(text: "?", startTime: nil, endTime: nil, confidence: nil)
        ]

        let words = AppleSpeechRunWordExtractor.extractWords(
            from: runs,
            segmentStartTime: 0.0,
            segmentEndTime: 0.9
        )

        XCTAssertEqual(words.map(\.text), ["with", "transcription?"])
        XCTAssertEqual(words.last?.startTime ?? -1, 0.3, accuracy: 0.001)
        XCTAssertEqual(words.last?.endTime ?? -1, 0.9, accuracy: 0.001)
    }

    func testAppleSpeechUncommittedSegmentStripsDuplicateLeadingPunctuationAfterCommittedPunctuation() {
        let committed = [
            TranscriptSegment(
                text: "with this transcription?",
                startTime: 0.0,
                endTime: 2.0,
                words: [
                    TranscriptWord(text: "with", startTime: 0.0, endTime: 0.4),
                    TranscriptWord(text: "this", startTime: 0.5, endTime: 0.9),
                    TranscriptWord(text: "transcription?", startTime: 1.0, endTime: 2.0)
                ]
            )
        ]

        let duplicateOnly = TranscriptSegment(text: "?", startTime: 2.0, endTime: 2.0)
        XCTAssertNil(AppleSpeechEngine.uncommittedSegment(from: duplicateOnly, after: committed))

        let repeatedLead = TranscriptSegment(
            text: "? Wow this is great",
            startTime: 2.0,
            endTime: 3.5,
            words: [
                TranscriptWord(text: "?", startTime: 2.0, endTime: 2.0),
                TranscriptWord(text: "Wow", startTime: 2.1, endTime: 2.5),
                TranscriptWord(text: "this", startTime: 2.6, endTime: 2.9),
                TranscriptWord(text: "is", startTime: 3.0, endTime: 3.1),
                TranscriptWord(text: "great", startTime: 3.2, endTime: 3.5)
            ]
        )
        let cleaned = AppleSpeechEngine.uncommittedSegment(from: repeatedLead, after: committed)
        XCTAssertEqual(cleaned?.text, "Wow this is great")
        XCTAssertEqual(cleaned?.words.map(\.text), ["Wow", "this", "is", "great"])
    }

#if canImport(Speech) && CARBOCATION_HAS_MODERN_SPEECH
    func testModernAttributedStringBridgeExtractsSpeechAttributes() {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }

        var first = AttributedString("Hello ")
        first.audioTimeRange = CMTimeRange(
            start: CMTime(seconds: 0.25, preferredTimescale: 600),
            duration: CMTime(seconds: 0.45, preferredTimescale: 600)
        )
        first.transcriptionConfidence = 0.92

        var second = AttributedString("world")
        second.audioTimeRange = CMTimeRange(
            start: CMTime(seconds: 0.75, preferredTimescale: 600),
            duration: CMTime(seconds: 0.55, preferredTimescale: 600)
        )
        second.transcriptionConfidence = 0.88

        var combined = first
        combined.append(second)
        let segmentRange = CMTimeRange(
            start: CMTime(seconds: 0.25, preferredTimescale: 600),
            duration: CMTime(seconds: 1.05, preferredTimescale: 600)
        )

        let segmentWithWords = AppleSpeechEngine.segment(
            text: combined,
            range: segmentRange,
            includeWords: true
        )
        XCTAssertEqual(segmentWithWords.text, "Hello world")
        XCTAssertEqual(segmentWithWords.words.map(\.text), ["Hello", "world"])
        XCTAssertEqual(segmentWithWords.words[0].startTime, 0.25, accuracy: 0.005)
        XCTAssertEqual(segmentWithWords.words[0].endTime, 0.70, accuracy: 0.005)
        XCTAssertEqual(segmentWithWords.words[1].startTime, 0.75, accuracy: 0.005)
        XCTAssertEqual(segmentWithWords.words[1].endTime, 1.30, accuracy: 0.005)
        XCTAssertEqual(segmentWithWords.confidence ?? 0, 0.90, accuracy: 0.001)

        let segmentWithoutWords = AppleSpeechEngine.segment(
            text: combined,
            range: segmentRange,
            includeWords: false
        )
        XCTAssertTrue(segmentWithoutWords.words.isEmpty)
        XCTAssertEqual(segmentWithoutWords.confidence ?? 0, 0.90, accuracy: 0.001)
    }

    func testAppleLiveResultCoordinatorPromotesStablePrefixDuringFastSpeechWithoutDuplicatingRevisedFinal() async {
        let coordinator = AppleLiveResultCoordinator(
            language: SpeechLanguage(code: "en"),
            backend: SpeechBackendDescriptor(kind: .appleSpeech, displayName: "Apple Speech")
        )

        func makeSegment(words texts: [String], start: TimeInterval, step: TimeInterval = 0.45) -> TranscriptSegment {
            let wordTimings: [TranscriptWord] = texts.enumerated().map { index, word in
                let wordStart = start + Double(index) * step
                return TranscriptWord(text: word, startTime: wordStart, endTime: wordStart + step * 0.85)
            }
            return TranscriptSegment(
                text: texts.joined(separator: " "),
                startTime: start,
                endTime: wordTimings.last?.endTime ?? start,
                words: wordTimings
            )
        }

        let sentence1 = ["The", "second", "group", "of", "agents", "tried", "to", "replace", "the", "task."]
        let sentence2 = ["There", "is", "serious", "evidence", "they", "made", "real", "progress", "there."]
        let tail = ["And", "then", "they", "checked", "the", "score."]

        // Update 1: sentence 1 + start of sentence 2 (establishes initial volatile prefix).
        _ = await coordinator.recordResult(
            makeSegment(words: sentence1 + Array(sentence2.prefix(6)), start: 120.0),
            isFinal: false
        )
        let afterFirst = await coordinator.committedSegments()
        XCTAssertTrue(afterFirst.isEmpty)

        // Update 2: sentence 1 is now unchanged across updates and > 2.2s behind the live frontier -> commits!
        let secondUpdate = await coordinator.recordResult(
            makeSegment(words: sentence1 + sentence2, start: 120.0),
            isFinal: false
        )
        let afterSecond = await coordinator.committedSegments()
        XCTAssertEqual(afterSecond.count, 1)
        XCTAssertEqual(afterSecond[0].text, sentence1.joined(separator: " "))
        XCTAssertFalse(secondUpdate.events.isEmpty)

        let remainingVolatile = await coordinator.currentVolatileSegment()
        XCTAssertEqual(remainingVolatile?.text, sentence2.joined(separator: " "))

        // Final update arrives much later with an earlier word revised ("tried" -> "try") in sentence 1:
        // boundary anchor must still cut cleanly after sentence 1 with zero duplication!
        var revisedSentence1 = sentence1
        revisedSentence1[5] = "try"
        _ = await coordinator.recordResult(
            makeSegment(words: revisedSentence1 + sentence2 + tail, start: 120.0),
            isFinal: true
        )
        let finalCommitted = await coordinator.committedSegments()
        XCTAssertEqual(finalCommitted.count, 2)
        XCTAssertEqual(finalCommitted[0].text, sentence1.joined(separator: " "))
        XCTAssertEqual(finalCommitted[1].text, (sentence2 + tail).joined(separator: " "))
        let finalVolatile = await coordinator.currentVolatileSegment()
        XCTAssertNil(finalVolatile)
    }

    func testAppleLiveResultCoordinatorFoldsStandalonePunctuationAndDeduplicatesLeadingQuestionMark() async {
        let coordinator = AppleLiveResultCoordinator(
            language: SpeechLanguage(code: "en"),
            backend: SpeechBackendDescriptor(kind: .appleSpeech, displayName: "Apple Speech")
        )

        _ = await coordinator.recordResult(
            TranscriptSegment(
                text: "with this transcription",
                startTime: 20.0,
                endTime: 22.0,
                words: [
                    TranscriptWord(text: "with", startTime: 20.0, endTime: 20.5),
                    TranscriptWord(text: "this", startTime: 20.5, endTime: 21.0),
                    TranscriptWord(text: "transcription", startTime: 21.0, endTime: 22.0)
                ]
            ),
            isFinal: true
        )
        _ = await coordinator.recordResult(
            TranscriptSegment(text: "?", startTime: 22.0, endTime: 22.0),
            isFinal: true
        )
        _ = await coordinator.recordResult(
            TranscriptSegment(text: "?", startTime: 22.1, endTime: 22.1),
            isFinal: true
        )
        _ = await coordinator.recordResult(
            TranscriptSegment(
                text: "? Wow this is great",
                startTime: 22.1,
                endTime: 23.5,
                words: [
                    TranscriptWord(text: "?", startTime: 22.1, endTime: 22.1),
                    TranscriptWord(text: "Wow", startTime: 22.2, endTime: 22.6),
                    TranscriptWord(text: "this", startTime: 22.6, endTime: 22.9),
                    TranscriptWord(text: "is", startTime: 22.9, endTime: 23.1),
                    TranscriptWord(text: "great", startTime: 23.1, endTime: 23.5)
                ]
            ),
            isFinal: false
        )

        let committed = await coordinator.committedSegments()
        XCTAssertEqual(committed.count, 1)
        XCTAssertEqual(committed[0].text, "with this transcription?")
        XCTAssertEqual(committed[0].words.last?.text, "transcription?")

        let volatile = await coordinator.currentVolatileSegment()
        XCTAssertEqual(volatile?.text, "Wow this is great")
    }
#endif
}
