@testable import CarbocationLocalSpeech
import Foundation
import XCTest

final class MeetingAudioCaptureSessionTests: XCTestCase {
    private final class MockCaptureSession: AudioCapturing, @unchecked Sendable {
        private let lock = NSLock()
        private let chunks: [AudioChunk]
        private let failureError: Error?
        private let delayNanoseconds: UInt64

        private(set) var lastConfiguration: AudioCaptureConfiguration?
        private(set) var stopCallCount = 0

        init(
            chunks: [AudioChunk] = [],
            failureError: Error? = nil,
            delayNanoseconds: UInt64 = 0
        ) {
            self.chunks = chunks
            self.failureError = failureError
            self.delayNanoseconds = delayNanoseconds
        }

        func start(configuration: AudioCaptureConfiguration) -> AsyncThrowingStream<AudioChunk, Error> {
            lock.lock()
            lastConfiguration = configuration
            lock.unlock()

            let chunks = self.chunks
            let failureError = self.failureError
            let delayNanoseconds = self.delayNanoseconds

            return AsyncThrowingStream { continuation in
                let task = Task {
                    for chunk in chunks {
                        if Task.isCancelled { break }
                        if delayNanoseconds > 0 {
                            try? await Task.sleep(nanoseconds: delayNanoseconds)
                        }
                        continuation.yield(chunk)
                    }
                    if let failureError {
                        continuation.finish(throwing: failureError)
                    } else {
                        continuation.finish()
                    }
                }
                continuation.onTermination = { _ in
                    task.cancel()
                }
            }
        }

        func stop() {
            lock.lock()
            stopCallCount += 1
            lock.unlock()
        }
    }

    private final class LevelCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshots: [MeetingAudioLevelSnapshot] = []

        func append(_ snapshot: MeetingAudioLevelSnapshot) {
            lock.lock()
            snapshots.append(snapshot)
            lock.unlock()
        }

        func all() -> [MeetingAudioLevelSnapshot] {
            lock.lock()
            defer { lock.unlock() }
            return snapshots
        }
    }

    func testMeetingAudioMixerMixesLinearlyAndSoftLimitsLoudCrosstalk() {
        var mixer = MeetingAudioMixer(sampleRate: 16_000, frameDuration: 0.1)
        let count = mixer.frameSampleCount
        XCTAssertEqual(count, 1_600)

        // Linear region: 0.30 + 0.25 = 0.55 untouched.
        let linearMic = Array(repeating: Float(0.30), count: count)
        let linearSys = Array(repeating: Float(0.25), count: count)
        XCTAssertTrue(mixer.appendMicrophone(samples: linearMic).isEmpty)
        let linearEmissions = mixer.appendSystemAudio(samples: linearSys)
        XCTAssertEqual(linearEmissions.count, 1)

        let first = linearEmissions[0]
        XCTAssertEqual(first.chunk.startTime, 0.0, accuracy: 0.000_1)
        XCTAssertEqual(first.chunk.duration, 0.1, accuracy: 0.000_1)
        XCTAssertEqual(first.chunk.samples.first ?? 0, 0.55, accuracy: 0.000_1)
        XCTAssertEqual(first.levels.microphone.rms, 0.30, accuracy: 0.001)
        XCTAssertEqual(first.levels.systemAudio.rms, 0.25, accuracy: 0.001)

        // Loud crosstalk region: 0.80 + 0.80 = 1.60 soft-limited cleanly inside (0.90, 1.0].
        let loudMic = Array(repeating: Float(0.80), count: count)
        let loudSys = Array(repeating: Float(0.80), count: count)
        XCTAssertTrue(mixer.appendMicrophone(samples: loudMic).isEmpty)
        let loudEmissions = mixer.appendSystemAudio(samples: loudSys)
        XCTAssertEqual(loudEmissions.count, 1)

        let limitedSample = loudEmissions[0].chunk.samples[0]
        XCTAssertGreaterThan(limitedSample, 0.90)
        XCTAssertLessThanOrEqual(limitedSample, 1.0)
        XCTAssertEqual(loudEmissions[0].chunk.startTime, 0.1, accuracy: 0.000_1)

        // Symmetric negative soft-limiting.
        let negativeLimited = MeetingAudioMixer.softLimit(-1.60)
        XCTAssertEqual(negativeLimited, -limitedSample, accuracy: 0.000_1)
    }

    func testMeetingAudioMixerStreamsWhenPeerChannelIsSilentAndBoundsClockDrift() {
        var mixer = MeetingAudioMixer(
            sampleRate: 16_000,
            frameDuration: 0.1,
            maximumChannelBufferDuration: 0.3
        )
        let frame = mixer.frameSampleCount

        // Only microphone produces audio (system audio completely idle).
        let firstBatch = mixer.appendMicrophone(samples: Array(repeating: Float(0.20), count: frame * 3))
        XCTAssertFalse(firstBatch.isEmpty)
        for emission in firstBatch {
            XCTAssertGreaterThan(emission.levels.microphone.rms, 0.15)
            XCTAssertEqual(emission.levels.systemAudio.rms, 0, accuracy: 0.000_1)
        }
        XCTAssertLessThanOrEqual(mixer.availableMicrophoneSamples, mixer.maximumChannelBufferSamples)

        // Remaining single frame drains cleanly on periodic tick.
        let drained = mixer.drainAvailableFrame()
        XCTAssertGreaterThanOrEqual(drained.count, 0)
        let all = firstBatch + drained
        for index in 1..<all.count {
            XCTAssertEqual(
                all[index].chunk.startTime,
                all[index - 1].chunk.startTime + all[index - 1].chunk.duration,
                accuracy: 0.000_1
            )
        }
    }

    func testMeetingAudioCaptureSessionResamplesMixesRoutesVoiceProcessingAndStopsBothPeers() async throws {
        // 48 kHz mono mic (0.2s) + 44.1 kHz stereo system audio (0.2s) -> 16 kHz mono mixed stream.
        let micChunk = AudioChunk(
            samples: Array(repeating: Float(0.25), count: 9_600),
            sampleRate: 48_000,
            channelCount: 1,
            startTime: 0,
            duration: 0.2
        )
        let sysChunk = AudioChunk(
            samples: Array(repeating: Float(0.15), count: 8_820 * 2),
            sampleRate: 44_100,
            channelCount: 2,
            startTime: 0,
            duration: 0.2
        )

        let micSession = MockCaptureSession(chunks: [micChunk], delayNanoseconds: 5_000_000)
        let sysSession = MockCaptureSession(chunks: [sysChunk], delayNanoseconds: 5_000_000)
        let collector = LevelCollector()

        let meeting = MeetingAudioCaptureSession(
            microphoneSession: micSession,
            systemAudioSession: sysSession,
            options: MeetingAudioCaptureOptions(
                enablesMicrophoneVoiceProcessing: true,
                onLevels: { snapshot in
                    collector.append(snapshot)
                }
            )
        )

        var emittedChunks: [AudioChunk] = []
        let stream = meeting.start(configuration: AudioCaptureConfiguration(
            preferredSampleRate: 16_000,
            preferredChannelCount: 1,
            frameDuration: 0.1
        ))
        for try await chunk in stream {
            emittedChunks.append(chunk)
        }

        XCTAssertFalse(emittedChunks.isEmpty)
        XCTAssertTrue(emittedChunks.allSatisfy { $0.sampleRate == 16_000 && $0.channelCount == 1 })
        let totalDuration = emittedChunks.reduce(0) { $0 + $1.duration }
        XCTAssertGreaterThanOrEqual(totalDuration, 0.15)

        // Verify voice processing AEC was enabled only on microphone capture, not system audio tap.
        XCTAssertEqual(micSession.lastConfiguration?.enablesVoiceProcessing, true)
        XCTAssertEqual(sysSession.lastConfiguration?.enablesVoiceProcessing, false)

        // Both child sessions were stopped cleanly on teardown.
        XCTAssertGreaterThanOrEqual(micSession.stopCallCount, 1)
        XCTAssertGreaterThanOrEqual(sysSession.stopCallCount, 1)

        // Dual level snapshots captured signal on both channels.
        let levels = collector.all()
        XCTAssertFalse(levels.isEmpty)
        XCTAssertTrue(levels.contains { $0.microphone.rms > 0.05 })
        XCTAssertTrue(levels.contains { $0.systemAudio.rms > 0.05 })
    }

    func testMeetingAudioCaptureSessionPropagatesChildFailureAndStopsPeer() async {
        let micSession = MockCaptureSession(failureError: AudioCaptureError.microphonePermissionDenied)
        let sysSession = MockCaptureSession(
            chunks: [AudioChunk(samples: Array(repeating: 0.1, count: 1_600), sampleRate: 16_000, channelCount: 1, startTime: 0)],
            delayNanoseconds: 50_000_000
        )

        let meeting = MeetingAudioCaptureSession(
            microphoneSession: micSession,
            systemAudioSession: sysSession
        )

        let stream = meeting.start(configuration: AudioCaptureConfiguration())
        do {
            for try await _ in stream {}
            XCTFail("Expected MeetingAudioCaptureSession to propagate microphone capture error.")
        } catch {
            XCTAssertTrue(error is AudioCaptureError)
        }
        XCTAssertGreaterThanOrEqual(sysSession.stopCallCount, 1)
    }
}
