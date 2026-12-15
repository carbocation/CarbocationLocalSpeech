import Foundation

public struct MeetingAudioLevelSnapshot: Hashable, Sendable {
    public var microphone: AudioLevel
    public var systemAudio: AudioLevel
    public var mixed: AudioLevel

    public init(
        microphone: AudioLevel,
        systemAudio: AudioLevel,
        mixed: AudioLevel
    ) {
        self.microphone = microphone
        self.systemAudio = systemAudio
        self.mixed = mixed
    }
}

public struct MeetingAudioCaptureOptions: Sendable {
    public var microphoneGain: Float
    public var systemAudioGain: Float
    public var enablesMicrophoneVoiceProcessing: Bool
    public var excludesCurrentProcessAudio: Bool
    public var maximumChannelBufferDuration: TimeInterval
    public var onLevels: (@Sendable (MeetingAudioLevelSnapshot) -> Void)?

    public init(
        microphoneGain: Float = 1.0,
        systemAudioGain: Float = 1.0,
        enablesMicrophoneVoiceProcessing: Bool = true,
        excludesCurrentProcessAudio: Bool = true,
        maximumChannelBufferDuration: TimeInterval = 0.4,
        onLevels: (@Sendable (MeetingAudioLevelSnapshot) -> Void)? = nil
    ) {
        self.microphoneGain = max(0, microphoneGain)
        self.systemAudioGain = max(0, systemAudioGain)
        self.enablesMicrophoneVoiceProcessing = enablesMicrophoneVoiceProcessing
        self.excludesCurrentProcessAudio = excludesCurrentProcessAudio
        self.maximumChannelBufferDuration = max(0.2, maximumChannelBufferDuration)
        self.onLevels = onLevels
    }
}

/// Deterministic, lock-free-friendly dual-channel audio mixer that aligns and mixes
/// microphone and system-audio mono sample streams into fixed-duration `AudioChunk`s
/// with bounded buffering (preventing clock-drift latency buildup) and smooth soft-limiting.
public struct MeetingAudioMixer: Sendable {
    public struct MixedEmission: Equatable, Sendable {
        public var chunk: AudioChunk
        public var levels: MeetingAudioLevelSnapshot
    }

    public let sampleRate: Double
    public let frameSampleCount: Int
    public let maximumChannelBufferSamples: Int
    public let microphoneGain: Float
    public let systemAudioGain: Float

    private var microphoneQueue: [Float] = []
    private var systemAudioQueue: [Float] = []
    private var microphoneReadIndex = 0
    private var systemAudioReadIndex = 0
    private var emittedFrameCount: Int64 = 0
    private var pendingRecoveryEvent: AudioCaptureRecoveryEvent?

    public init(
        sampleRate: Double = 16_000,
        frameDuration: TimeInterval = 0.1,
        maximumChannelBufferDuration: TimeInterval = 0.4,
        microphoneGain: Float = 1.0,
        systemAudioGain: Float = 1.0
    ) {
        self.sampleRate = max(1_000, sampleRate)
        let computedFrameSamples = max(160, Int((self.sampleRate * max(0.02, frameDuration)).rounded()))
        self.frameSampleCount = computedFrameSamples
        self.maximumChannelBufferSamples = max(
            computedFrameSamples * 2,
            Int((self.sampleRate * max(0.2, maximumChannelBufferDuration)).rounded())
        )
        self.microphoneGain = max(0, microphoneGain)
        self.systemAudioGain = max(0, systemAudioGain)
    }

    public var availableMicrophoneSamples: Int {
        microphoneQueue.count - microphoneReadIndex
    }

    public var availableSystemAudioSamples: Int {
        systemAudioQueue.count - systemAudioReadIndex
    }

    public mutating func appendMicrophone(
        samples: [Float],
        recoveryEvent: AudioCaptureRecoveryEvent? = nil
    ) -> [MixedEmission] {
        if let recoveryEvent {
            pendingRecoveryEvent = recoveryEvent
        }
        if !samples.isEmpty {
            microphoneQueue.append(contentsOf: samples)
            Self.trimExcess(
                queue: &microphoneQueue,
                readIndex: &microphoneReadIndex,
                maximumSamples: maximumChannelBufferSamples,
                frameSampleCount: frameSampleCount
            )
        }
        return drainReadyEmissions(allowSingleChannelLead: true)
    }

    public mutating func appendSystemAudio(
        samples: [Float],
        recoveryEvent: AudioCaptureRecoveryEvent? = nil
    ) -> [MixedEmission] {
        if let recoveryEvent {
            pendingRecoveryEvent = recoveryEvent
        }
        if !samples.isEmpty {
            systemAudioQueue.append(contentsOf: samples)
            Self.trimExcess(
                queue: &systemAudioQueue,
                readIndex: &systemAudioReadIndex,
                maximumSamples: maximumChannelBufferSamples,
                frameSampleCount: frameSampleCount
            )
        }
        return drainReadyEmissions(allowSingleChannelLead: true)
    }

    /// Periodic tick drain so if only one channel is currently producing audio (e.g. desktop
    /// playback is idle while the user speaks, or vice versa), audio still streams without stalling.
    public mutating func drainAvailableFrame() -> [MixedEmission] {
        guard availableMicrophoneSamples >= frameSampleCount || availableSystemAudioSamples >= frameSampleCount else {
            return []
        }
        var emissions: [MixedEmission] = []
        while availableMicrophoneSamples >= frameSampleCount || availableSystemAudioSamples >= frameSampleCount {
            emissions.append(emitOneFrame(count: frameSampleCount))
        }
        return emissions
    }

    /// Emits any remaining partial samples at stream shutdown.
    public mutating func flushRemaining() -> MixedEmission? {
        let remaining = max(availableMicrophoneSamples, availableSystemAudioSamples)
        guard remaining > 0 else { return nil }
        return emitOneFrame(count: remaining)
    }

    private mutating func drainReadyEmissions(allowSingleChannelLead: Bool) -> [MixedEmission] {
        var emissions: [MixedEmission] = []

        // First drain all paired frames where both channels have audio ready.
        while availableMicrophoneSamples >= frameSampleCount && availableSystemAudioSamples >= frameSampleCount {
            emissions.append(emitOneFrame(count: frameSampleCount))
        }

        // If one channel has accumulated >= 2 frames while the other is silent/idle,
        // emit immediately rather than letting latency grow or dropping samples.
        if allowSingleChannelLead {
            let leadThreshold = frameSampleCount * 2
            while availableMicrophoneSamples >= leadThreshold || availableSystemAudioSamples >= leadThreshold {
                emissions.append(emitOneFrame(count: frameSampleCount))
            }
        }

        return emissions
    }

    private mutating func emitOneFrame(count: Int) -> MixedEmission {
        let micSlice = Self.pop(
            count: count,
            from: &microphoneQueue,
            readIndex: &microphoneReadIndex,
            frameSampleCount: frameSampleCount
        )
        let sysSlice = Self.pop(
            count: count,
            from: &systemAudioQueue,
            readIndex: &systemAudioReadIndex,
            frameSampleCount: frameSampleCount
        )

        var mixed = [Float](repeating: 0, count: count)
        var micSumSquares: Double = 0
        var micPeak: Float = 0
        var sysSumSquares: Double = 0
        var sysPeak: Float = 0
        var mixedSumSquares: Double = 0
        var mixedPeak: Float = 0

        for index in 0..<count {
            let mic = micSlice[index] * microphoneGain
            let sys = sysSlice[index] * systemAudioGain
            let combined = Self.softLimit(mic + sys)
            mixed[index] = combined

            let absMic = abs(mic)
            if absMic > micPeak { micPeak = absMic }
            micSumSquares += Double(mic * mic)

            let absSys = abs(sys)
            if absSys > sysPeak { sysPeak = absSys }
            sysSumSquares += Double(sys * sys)

            let absCombined = abs(combined)
            if absCombined > mixedPeak { mixedPeak = absCombined }
            mixedSumSquares += Double(combined * combined)
        }

        let startTime = Double(emittedFrameCount) / sampleRate
        let duration = Double(count) / sampleRate
        emittedFrameCount += Int64(count)

        let recovery = pendingRecoveryEvent
        pendingRecoveryEvent = nil

        let inverseCount = 1.0 / Double(max(1, count))
        let micLevel = AudioLevel(
            rms: Float(sqrt(micSumSquares * inverseCount)),
            peak: micPeak,
            time: startTime
        )
        let sysLevel = AudioLevel(
            rms: Float(sqrt(sysSumSquares * inverseCount)),
            peak: sysPeak,
            time: startTime
        )
        let mixedLevel = AudioLevel(
            rms: Float(sqrt(mixedSumSquares * inverseCount)),
            peak: mixedPeak,
            time: startTime
        )

        let chunk = AudioChunk(
            samples: mixed,
            sampleRate: sampleRate,
            channelCount: 1,
            startTime: startTime,
            duration: duration,
            recoveryEvent: recovery
        )
        return MixedEmission(
            chunk: chunk,
            levels: MeetingAudioLevelSnapshot(
                microphone: micLevel,
                systemAudio: sysLevel,
                mixed: mixedLevel
            )
        )
    }

    private static func pop(
        count: Int,
        from queue: inout [Float],
        readIndex: inout Int,
        frameSampleCount: Int
    ) -> [Float] {
        let available = queue.count - readIndex
        let copyCount = min(count, available)
        var result = [Float](repeating: 0, count: count)
        if copyCount > 0 {
            for index in 0..<copyCount {
                result[index] = queue[readIndex + index]
            }
            readIndex += copyCount
        }
        compactIfNeeded(queue: &queue, readIndex: &readIndex, frameSampleCount: frameSampleCount)
        return result
    }

    private static func trimExcess(
        queue: inout [Float],
        readIndex: inout Int,
        maximumSamples: Int,
        frameSampleCount: Int
    ) {
        let available = queue.count - readIndex
        if available > maximumSamples {
            readIndex += available - maximumSamples
        }
        compactIfNeeded(queue: &queue, readIndex: &readIndex, frameSampleCount: frameSampleCount)
    }

    private static func compactIfNeeded(
        queue: inout [Float],
        readIndex: inout Int,
        frameSampleCount: Int
    ) {
        if readIndex == queue.count {
            queue.removeAll(keepingCapacity: true)
            readIndex = 0
        } else if readIndex >= frameSampleCount * 4 && readIndex * 2 >= queue.count {
            queue.removeFirst(readIndex)
            readIndex = 0
        }
    }

    /// Passes normal speech linearly (`|x| <= 0.90`) and smoothly soft-limits simultaneous loud peaks
    /// into `[-1.0, 1.0]` so crosstalk never hard-clips.
    public static func softLimit(_ sample: Float) -> Float {
        let knee: Float = 0.90
        let absValue = abs(sample)
        guard absValue > knee else {
            return sample
        }
        let headroom: Float = 1.0 - knee
        let excess = (absValue - knee) / headroom
        let limited = knee + headroom * tanh(excess)
        return sample >= 0 ? limited : -limited
    }
}

/// Captures microphone and system audio simultaneously, resamples both to a shared 16 kHz mono
/// timeline, and emits mixed `AudioChunk`s suitable for single-pass ASR, diarization, and `.m4a` recording.
public final class MeetingAudioCaptureSession: AudioCapturing, @unchecked Sendable {
    private let microphoneSession: any AudioCapturing
    private let systemAudioSession: any AudioCapturing
    private let options: MeetingAudioCaptureOptions
    private let lock = NSLock()

    private var activeGeneration: UInt64 = 0
    private var activeTasks: [Task<Void, Never>] = []
    private var activeContinuation: AsyncThrowingStream<AudioChunk, Error>.Continuation?

    public init(
        microphoneSession: any AudioCapturing,
        systemAudioSession: any AudioCapturing,
        options: MeetingAudioCaptureOptions = MeetingAudioCaptureOptions()
    ) {
        self.microphoneSession = microphoneSession
        self.systemAudioSession = systemAudioSession
        self.options = options
    }

#if os(macOS)
    @available(macOS 15.0, *)
    public convenience init(options: MeetingAudioCaptureOptions = MeetingAudioCaptureOptions()) {
        self.init(
            microphoneSession: AVAudioEngineCaptureSession(),
            systemAudioSession: SystemAudioCaptureSession(
                options: SystemAudioCaptureOptions(
                    excludesCurrentProcessAudio: options.excludesCurrentProcessAudio
                )
            ),
            options: options
        )
    }
#endif

    public func start(
        configuration: AudioCaptureConfiguration = AudioCaptureConfiguration()
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        stop()

        let targetSampleRate = max(8_000, configuration.preferredSampleRate)
        let frameDuration = max(0.02, configuration.frameDuration)
        var micConfiguration = configuration
        micConfiguration.preferredSampleRate = targetSampleRate
        micConfiguration.preferredChannelCount = 1
        micConfiguration.enablesVoiceProcessing = options.enablesMicrophoneVoiceProcessing

        var systemConfiguration = configuration
        systemConfiguration.preferredSampleRate = targetSampleRate
        systemConfiguration.preferredChannelCount = 1
        systemConfiguration.enablesVoiceProcessing = false

        let mixerBox = LockedMeetingAudioMixer(
            mixer: MeetingAudioMixer(
                sampleRate: targetSampleRate,
                frameDuration: frameDuration,
                maximumChannelBufferDuration: options.maximumChannelBufferDuration,
                microphoneGain: options.microphoneGain,
                systemAudioGain: options.systemAudioGain
            )
        )
        let levelCallback = options.onLevels

        return AsyncThrowingStream { continuation in
            let generation = beginSession(continuation: continuation)
            let micStream = microphoneSession.start(configuration: micConfiguration)
            let sysStream = systemAudioSession.start(configuration: systemConfiguration)

            let finishState = LockedMeetingFinishState()

            let emit: @Sendable ([MeetingAudioMixer.MixedEmission]) -> Void = { emissions in
                for emission in emissions {
                    continuation.yield(emission.chunk)
                    levelCallback?(emission.levels)
                }
            }

            let handleChannelEnded: @Sendable (Error?) -> Void = { [weak self] error in
                guard let self else { return }
                let action = finishState.channelEnded(error: error)
                switch action {
                case .waitForPeer:
                    return
                case .fail(let failure):
                    self.stop(expectedGeneration: generation, finishError: failure)
                case .finishCleanly:
                    if let remaining = mixerBox.flushRemaining() {
                        emit([remaining])
                    }
                    self.stop(expectedGeneration: generation, finishError: nil)
                }
            }

            let micTask = Task.detached(priority: .userInitiated) {
                let resampler = StreamingAudioResampler(
                    targetSampleRate: targetSampleRate,
                    targetChannelCount: 1
                )
                do {
                    for try await chunk in micStream {
                        try Task.checkCancellation()
                        let resampled = try resampler.process(chunk)
                        if !resampled.samples.isEmpty || resampled.recoveryEvent != nil {
                            let emissions = mixerBox.appendMicrophone(
                                samples: resampled.samples,
                                recoveryEvent: resampled.recoveryEvent
                            )
                            emit(emissions)
                        }
                    }
                    if let tail = try resampler.flush(), !tail.samples.isEmpty {
                        emit(mixerBox.appendMicrophone(samples: tail.samples, recoveryEvent: nil))
                    }
                    handleChannelEnded(nil)
                } catch is CancellationError {
                    handleChannelEnded(nil)
                } catch {
                    handleChannelEnded(error)
                }
            }

            let sysTask = Task.detached(priority: .userInitiated) {
                let resampler = StreamingAudioResampler(
                    targetSampleRate: targetSampleRate,
                    targetChannelCount: 1
                )
                do {
                    for try await chunk in sysStream {
                        try Task.checkCancellation()
                        let resampled = try resampler.process(chunk)
                        if !resampled.samples.isEmpty || resampled.recoveryEvent != nil {
                            let emissions = mixerBox.appendSystemAudio(
                                samples: resampled.samples,
                                recoveryEvent: resampled.recoveryEvent
                            )
                            emit(emissions)
                        }
                    }
                    if let tail = try resampler.flush(), !tail.samples.isEmpty {
                        emit(mixerBox.appendSystemAudio(samples: tail.samples, recoveryEvent: nil))
                    }
                    handleChannelEnded(nil)
                } catch is CancellationError {
                    handleChannelEnded(nil)
                } catch {
                    handleChannelEnded(error)
                }
            }

            let drainIntervalNanoseconds = UInt64(max(20_000_000, (frameDuration * 1_000_000_000).rounded()))
            let tickerTask = Task.detached(priority: .userInitiated) {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: drainIntervalNanoseconds)
                    guard !Task.isCancelled else { return }
                    let emissions = mixerBox.drainAvailableFrame()
                    if !emissions.isEmpty {
                        emit(emissions)
                    }
                }
            }

            registerTasks([micTask, sysTask, tickerTask], for: generation)

            continuation.onTermination = { [weak self] _ in
                self?.stop(expectedGeneration: generation, finishError: nil)
            }
        }
    }

    public func stop() {
        stop(expectedGeneration: nil, finishError: nil)
    }

    private func beginSession(
        continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation
    ) -> UInt64 {
        lock.lock()
        activeGeneration &+= 1
        let generation = activeGeneration
        activeContinuation = continuation
        activeTasks = []
        lock.unlock()
        return generation
    }

    private func registerTasks(_ tasks: [Task<Void, Never>], for generation: UInt64) {
        lock.lock()
        guard activeGeneration == generation else {
            lock.unlock()
            for task in tasks {
                task.cancel()
            }
            return
        }
        activeTasks = tasks
        lock.unlock()
    }

    private func stop(expectedGeneration: UInt64?, finishError: Error?) {
        lock.lock()
        if let expectedGeneration, activeGeneration != expectedGeneration {
            lock.unlock()
            return
        }
        activeGeneration &+= 1
        let tasks = activeTasks
        activeTasks = []
        let continuation = activeContinuation
        activeContinuation = nil
        lock.unlock()

        for task in tasks {
            task.cancel()
        }
        microphoneSession.stop()
        systemAudioSession.stop()
        if let finishError {
            continuation?.finish(throwing: finishError)
        } else {
            continuation?.finish()
        }
    }
}

private final class LockedMeetingAudioMixer: @unchecked Sendable {
    private let lock = NSLock()
    private var mixer: MeetingAudioMixer

    init(mixer: MeetingAudioMixer) {
        self.mixer = mixer
    }

    func appendMicrophone(
        samples: [Float],
        recoveryEvent: AudioCaptureRecoveryEvent?
    ) -> [MeetingAudioMixer.MixedEmission] {
        lock.lock()
        defer { lock.unlock() }
        return mixer.appendMicrophone(samples: samples, recoveryEvent: recoveryEvent)
    }

    func appendSystemAudio(
        samples: [Float],
        recoveryEvent: AudioCaptureRecoveryEvent?
    ) -> [MeetingAudioMixer.MixedEmission] {
        lock.lock()
        defer { lock.unlock() }
        return mixer.appendSystemAudio(samples: samples, recoveryEvent: recoveryEvent)
    }

    func drainAvailableFrame() -> [MeetingAudioMixer.MixedEmission] {
        lock.lock()
        defer { lock.unlock() }
        return mixer.drainAvailableFrame()
    }

    func flushRemaining() -> MeetingAudioMixer.MixedEmission? {
        lock.lock()
        defer { lock.unlock() }
        return mixer.flushRemaining()
    }
}

private final class LockedMeetingFinishState: @unchecked Sendable {
    enum Action {
        case waitForPeer
        case finishCleanly
        case fail(Error)
    }

    private let lock = NSLock()
    private var completedChannels = 0
    private var didTerminate = false

    func channelEnded(error: Error?) -> Action {
        lock.lock()
        defer { lock.unlock() }
        guard !didTerminate else {
            return .waitForPeer
        }
        if let error {
            didTerminate = true
            return .fail(error)
        }
        completedChannels += 1
        if completedChannels >= 2 {
            didTerminate = true
            return .finishCleanly
        }
        return .waitForPeer
    }
}
