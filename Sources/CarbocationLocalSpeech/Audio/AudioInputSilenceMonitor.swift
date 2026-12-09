import Foundation

/// Tracks live `AudioLevel` samples to render a normalized input level meter
/// and detect sustained digital/near-zero silence on an active capture source.
public struct AudioInputSilenceMonitor: Hashable, Sendable {
    public var silencePeakThreshold: Float
    public var silenceRMSThreshold: Float
    public var silenceDurationThreshold: TimeInterval

    public private(set) var latestLevel: AudioLevel?
    public private(set) var silentSince: TimeInterval?
    public private(set) var continuousSilenceDuration: TimeInterval
    public private(set) var hasDetectedSignal: Bool

    public init(
        silencePeakThreshold: Float = 0.002,
        silenceRMSThreshold: Float = 0.0005,
        silenceDurationThreshold: TimeInterval = 3.0
    ) {
        self.silencePeakThreshold = max(0, silencePeakThreshold)
        self.silenceRMSThreshold = max(0, silenceRMSThreshold)
        self.silenceDurationThreshold = max(0, silenceDurationThreshold)
        self.latestLevel = nil
        self.silentSince = nil
        self.continuousSilenceDuration = 0
        self.hasDetectedSignal = false
    }

    /// True once the active capture source has produced consecutive silent samples
    /// spanning at least `silenceDurationThreshold` seconds.
    public var isSustainedSilence: Bool {
        continuousSilenceDuration >= silenceDurationThreshold && silentSince != nil
    }

    /// Perceptual [0, 1] meter level mapped from the latest `AudioLevel` (-60 dBFS .. 0 dBFS).
    public var normalizedLevel: Double {
        guard let latestLevel else { return 0 }
        let amplitude = max(latestLevel.rms, latestLevel.peak * 0.5)
        guard amplitude.isFinite, amplitude > 0.000_01 else { return 0 }
        let decibels = 20.0 * log10(Double(amplitude))
        let floorDB = -60.0
        guard decibels > floorDB else { return 0 }
        return min(1.0, max(0.0, (decibels - floorDB) / -floorDB))
    }

    /// Records the next `AudioLevel` event and returns whether sustained silence is now active.
    @discardableResult
    public mutating func record(_ level: AudioLevel) -> Bool {
        latestLevel = level
        let peak = level.peak.isFinite ? max(0, level.peak) : 0
        let rms = level.rms.isFinite ? max(0, level.rms) : 0
        let hasSignal = peak >= silencePeakThreshold || rms >= silenceRMSThreshold

        if hasSignal {
            hasDetectedSignal = true
            silentSince = nil
            continuousSilenceDuration = 0
            return false
        }

        if let started = silentSince, level.time >= started {
            continuousSilenceDuration = level.time - started
        } else {
            silentSince = level.time
            continuousSilenceDuration = 0
        }
        return isSustainedSilence
    }

    public mutating func reset() {
        latestLevel = nil
        silentSince = nil
        continuousSilenceDuration = 0
        hasDetectedSignal = false
    }
}
