import CarbocationLocalSpeech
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
}
