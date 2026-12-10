@_spi(Internal) import CarbocationLocalSpeech
import XCTest

final class AudioInputSilenceMonitorTests: XCTestCase {
    func testSustainedSilenceTriggersAtThresholdAndResetsOnSignal() {
        var monitor = AudioInputSilenceMonitor(
            silencePeakThreshold: 0.002,
            silenceRMSThreshold: 0.0005,
            silenceDurationThreshold: 3.0
        )

        XCTAssertFalse(monitor.isSustainedSilence)
        XCTAssertEqual(monitor.normalizedLevel, 0)

        XCTAssertFalse(monitor.record(AudioLevel(rms: 0, peak: 0, time: 0.0)))
        XCTAssertFalse(monitor.record(AudioLevel(rms: 0, peak: 0.001, time: 2.9)))
        XCTAssertFalse(monitor.isSustainedSilence)
        XCTAssertEqual(monitor.continuousSilenceDuration, 2.9, accuracy: 1e-6)

        XCTAssertTrue(monitor.record(AudioLevel(rms: 0, peak: 0, time: 3.0)))
        XCTAssertTrue(monitor.isSustainedSilence)
        XCTAssertFalse(monitor.hasDetectedSignal)

        // Incoming speech immediately clears sustained silence.
        XCTAssertFalse(monitor.record(AudioLevel(rms: 0.05, peak: 0.25, time: 3.1)))
        XCTAssertFalse(monitor.isSustainedSilence)
        XCTAssertTrue(monitor.hasDetectedSignal)
        XCTAssertEqual(monitor.continuousSilenceDuration, 0)
        XCTAssertNil(monitor.silentSince)
        XCTAssertGreaterThan(monitor.normalizedLevel, 0.5)
    }

    func testTimestampRewindRestartsSilenceClockSafely() {
        var monitor = AudioInputSilenceMonitor(silenceDurationThreshold: 3.0)

        monitor.record(AudioLevel(rms: 0, peak: 0, time: 5.0))
        monitor.record(AudioLevel(rms: 0, peak: 0, time: 7.0))
        XCTAssertEqual(monitor.continuousSilenceDuration, 2.0, accuracy: 1e-6)

        // Rewind (e.g., new stream or route reset) does not produce negative duration.
        monitor.record(AudioLevel(rms: 0, peak: 0, time: 1.0))
        XCTAssertEqual(monitor.silentSince, 1.0)
        XCTAssertEqual(monitor.continuousSilenceDuration, 0)
        XCTAssertFalse(monitor.isSustainedSilence)

        monitor.record(AudioLevel(rms: 0, peak: 0, time: 4.1))
        XCTAssertTrue(monitor.isSustainedSilence)
    }

    func testNormalizedLevelIsMonotonicAndClamped() {
        var monitor = AudioInputSilenceMonitor()

        monitor.record(AudioLevel(rms: 0, peak: 0, time: 0.0))
        let silent = monitor.normalizedLevel
        XCTAssertEqual(silent, 0)

        monitor.record(AudioLevel(rms: 0.01, peak: 0.02, time: 0.1))
        let quiet = monitor.normalizedLevel

        monitor.record(AudioLevel(rms: 0.1, peak: 0.3, time: 0.2))
        let speaking = monitor.normalizedLevel

        monitor.record(AudioLevel(rms: 1.5, peak: 2.0, time: 0.3))
        let clipped = monitor.normalizedLevel

        XCTAssertGreaterThan(quiet, silent)
        XCTAssertGreaterThan(speaking, quiet)
        XCTAssertEqual(clipped, 1.0)
    }

    func testResetClearsAllTrackingState() {
        var monitor = AudioInputSilenceMonitor(silenceDurationThreshold: 1.0)
        monitor.record(AudioLevel(rms: 0, peak: 0, time: 0.0))
        monitor.record(AudioLevel(rms: 0, peak: 0, time: 1.5))
        XCTAssertTrue(monitor.isSustainedSilence)

        monitor.reset()
        XCTAssertFalse(monitor.isSustainedSilence)
        XCTAssertFalse(monitor.hasDetectedSignal)
        XCTAssertNil(monitor.latestLevel)
        XCTAssertNil(monitor.silentSince)
        XCTAssertEqual(monitor.continuousSilenceDuration, 0)
    }

    func testNoVADContextualRollingFlushesPendingTailWordOnPauseAndStopsRedundantSilentDecodes() async throws {
        // 3s of speech followed by 5s of quiet pause (16 x 0.5s chunks).
        let audio = AsyncThrowingStream<AudioChunk, Error> { continuation in
            Task {
                for index in 0..<16 {
                    let amplitude: Float = index < 6 ? 0.05 : 0.001
                    continuation.yield(AudioChunk(
                        samples: Array(repeating: amplitude, count: 8_000),
                        sampleRate: 16_000,
                        channelCount: 1,
                        startTime: TimeInterval(index) * 0.5,
                        duration: 0.5
                    ))
                    try? await Task.sleep(nanoseconds: 15_000_000)
                }
                continuation.finish()
            }
        }

        let backend = SpeechBackendDescriptor(kind: .mock, displayName: "Mock")
        let options = StreamingTranscriptionOptions(
            transcription: TranscriptionOptions(
                timestampMode: .words,
                voiceActivityDetection: .disabled
            ),
            commitment: .localAgreement(iterations: 2),
            strategy: .balanced,
            implementation: .emulated,
            emulation: EmulatedStreamingOptions(
                window: .contextualRollingBuffer(maxDuration: 15.0, updateInterval: 1.0, finalSilenceDelay: 0.6)
            )
        )

        actor CallTracker {
            var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        let tracker = CallTracker()

        var events: [TranscriptEvent] = []
        let stream = SpeechChunkStreamingPipeline.stream(
            audio: audio,
            backend: backend,
            options: options,
            transcribeTimedResult: { chunk, _ in
                let callIndex = await tracker.next()
                let words: [SpeechChunkStreamingPipeline.StreamingAlignmentWord]
                let text: String
                switch callIndex {
                case 1:
                    text = "Everything is working now"
                    words = [
                        .init(text: "Everything", startTime: 0.1, endTime: 0.4),
                        .init(text: "is", startTime: 0.4, endTime: 0.5),
                        .init(text: "working", startTime: 0.5, endTime: 0.8),
                        .init(text: "now", startTime: 0.8, endTime: 1.0)
                    ]
                case 2:
                    text = "Everything is working now I am"
                    words = [
                        .init(text: "Everything", startTime: 0.1, endTime: 0.4),
                        .init(text: "is", startTime: 0.4, endTime: 0.5),
                        .init(text: "working", startTime: 0.5, endTime: 0.8),
                        .init(text: "now", startTime: 0.8, endTime: 1.0),
                        .init(text: "I", startTime: 1.1, endTime: 1.3),
                        .init(text: "am", startTime: 1.3, endTime: 1.6)
                    ]
                case 3:
                    text = "Everything is working now I am delighted."
                    words = [
                        .init(text: "Everything", startTime: 0.1, endTime: 0.4),
                        .init(text: "is", startTime: 0.4, endTime: 0.5),
                        .init(text: "working", startTime: 0.5, endTime: 0.8),
                        .init(text: "now", startTime: 0.8, endTime: 1.0),
                        .init(text: "I", startTime: 1.1, endTime: 1.3),
                        .init(text: "am", startTime: 1.3, endTime: 1.6),
                        .init(text: "delighted.", startTime: 2.1, endTime: 2.8)
                    ]
                default:
                    // Subsequent passes during pause return empty segments (simulating scrolled silence).
                    return .init(transcript: Transcript(segments: []))
                }
                return .init(
                    transcript: Transcript(segments: [
                        TranscriptSegment(text: text, startTime: 0, endTime: chunk.audio.duration)
                    ]),
                    alignmentWords: words
                )
            }
        )

        for try await event in stream {
            events.append(event)
        }

        let totalDecodes = await tracker.count
        XCTAssertTrue(events.contains { event in
            if case .diagnostic(let diagnostic) = event {
                return diagnostic.message.hasPrefix("contextual_silence_flush=")
            }
            return false
        })

        // Verify "delighted." committed cleanly before completion with volatile cleared!
        XCTAssertTrue(events.contains { event in
            if case .snapshot(let snapshot) = event {
                return snapshot.stable.text.contains("delighted.")
                    && (snapshot.volatile?.text.isEmpty ?? true)
            }
            return false
        })

        // 3 speech decodes + at most 1 endpoint decode on pause — NOT 8+ decodes during 5s of silence!
        XCTAssertLessThanOrEqual(totalDecodes, 4)
    }

    func testVectorizedAudioRecorderPreservesStereoWAVAndStereoCAF() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CarbocationRecorderVec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("stereo.wav")
        let wavRecorder = AudioChunkFileRecorder(configuration: AudioRecordingConfiguration(
            fileURL: wavURL,
            format: .wavPCM16
        ))
        let stereoSamples: [Float] = [-1.5, 0.5, 0.25, -0.25, 1.5, -1.0]
        try await wavRecorder.record(AudioChunk(
            samples: stereoSamples,
            sampleRate: 48_000,
            channelCount: 2,
            startTime: 0
        ))
        let maybeWavSummary = try await wavRecorder.finish()
        let wavSummary = try XCTUnwrap(maybeWavSummary)
        XCTAssertEqual(wavSummary.frameCount, 3)
        XCTAssertEqual(wavSummary.channelCount, 2)

        let cafURL = dir.appendingPathComponent("stereo.caf")
        let cafRecorder = AudioChunkFileRecorder(configuration: AudioRecordingConfiguration(
            fileURL: cafURL,
            format: .cafFloat32
        ))
        let cafSamples: [Float] = [0.1, 0.2, 0.3, -0.4, -0.5, -0.6]
        try await cafRecorder.record(AudioChunk(
            samples: cafSamples,
            sampleRate: 48_000,
            channelCount: 2,
            startTime: 0
        ))
        let maybeCafSummary = try await cafRecorder.finish()
        let cafSummary = try XCTUnwrap(maybeCafSummary)
        XCTAssertEqual(cafSummary.frameCount, 3)
        XCTAssertEqual(cafSummary.channelCount, 2)
    }
}
