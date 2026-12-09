import Foundation

#if os(macOS)
import AudioToolbox
import CoreAudio
import Darwin
import OSLog

private let systemAudioCaptureLog = Logger(
    subsystem: "com.carbocation.CarbocationLocalSpeech",
    category: "SystemAudioCapture"
)

@available(macOS 15.0, *)
public struct SystemAudioCaptureOptions: Hashable, Sendable {
    public var excludesCurrentProcessAudio: Bool
    public var tapName: String

    public init(
        excludesCurrentProcessAudio: Bool = true,
        tapName: String = "Carbocation Local Speech System Audio"
    ) {
        self.excludesCurrentProcessAudio = excludesCurrentProcessAudio
        self.tapName = tapName
    }
}

@available(macOS 15.0, *)
public enum SystemAudioCaptureError: Error, LocalizedError, Sendable {
    case sdkUnavailable
    case processTapCreationFailed
    case aggregateDeviceCreationFailed
    case inputAudioUnitUnavailable
    case audioUnitDeviceSelectionFailed(OSStatus)
    case processTapFormatUnavailable(OSStatus)
    case unsupportedProcessTapFormat(String)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .sdkUnavailable:
            return "System audio capture requires a newer Core Audio SDK."
        case .processTapCreationFailed:
            return "Could not create a system audio tap."
        case .aggregateDeviceCreationFailed:
            return "Could not create a system audio aggregate device."
        case .inputAudioUnitUnavailable:
            return "Could not access the system audio input unit."
        case .audioUnitDeviceSelectionFailed(let status):
            return "Could not route system audio into the capture engine. Core Audio status: \(status)."
        case .processTapFormatUnavailable(let status):
            return "Could not read the system audio tap format. Core Audio status: \(status)."
        case .unsupportedProcessTapFormat(let detail):
            return "Unsupported system audio tap format: \(detail)"
        case .ioProcCreationFailed(let status):
            return "Could not create the system audio input callback. Core Audio status: \(status)."
        case .deviceStartFailed(let status):
            return "Could not start system audio capture. Core Audio status: \(status)."
        }
    }
}
#if CARBOCATION_HAS_SYSTEM_AUDIO_TAPS
@available(macOS 15.0, *)
private final class LockedAudioChunkAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var accumulator: AudioChunkAccumulator

    init(targetFrameDuration: TimeInterval) {
        self.accumulator = AudioChunkAccumulator(targetFrameDuration: targetFrameDuration)
    }

    func append(_ chunk: AudioChunk) -> [AudioChunk] {
        lock.lock()
        defer { lock.unlock() }
        return accumulator.append(chunk)
    }

    func flush() -> AudioChunk? {
        lock.lock()
        defer { lock.unlock() }
        return accumulator.flush()
    }
}

@available(macOS 15.0, *)
private struct CoreAudioPropertyListenerRegistration: @unchecked Sendable {
    let objectID: AudioObjectID
    var address: AudioObjectPropertyAddress
    let queue: DispatchQueue
    let block: AudioObjectPropertyListenerBlock

    func remove() {
        var mutableAddress = address
        _ = AudioObjectRemovePropertyListenerBlock(objectID, &mutableAddress, queue, block)
    }
}

@available(macOS 15.0, *)
public final class SystemAudioCaptureSession: AudioCapturing, @unchecked Sendable {
    private enum CaptureLifecycleState {
        case idle
        case starting
        case running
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

    private let options: SystemAudioCaptureOptions
    private let lock = NSLock()
    private let stopQueue = DispatchQueue(
        label: "CarbocationLocalSpeech.SystemAudioCaptureSession.stop",
        qos: .userInitiated
    )
    private let listenerQueue = DispatchQueue(
        label: "CarbocationLocalSpeech.SystemAudioCaptureSession.listeners",
        qos: .userInitiated
    )

    private var lifecycleState: CaptureLifecycleState = .idle
    private var sessionGeneration: UInt64 = 0
    private var tapGeneration: UInt64 = 0
    private var state: SystemAudioCaptureState?
    private var buffer: CaptureChunkBuffer?
    private var timing: CaptureTiming?
    private var activeConfiguration: AudioCaptureConfiguration?
    private var recoveryTask: Task<Void, Never>?
    private var pendingRecoveryReason: AudioCaptureRecoveryReason?
    private var recoveryStartedAt: CaptureMonotonicTimestamp?
    private var consecutiveRecoveryAttempts = 0

    public init(options: SystemAudioCaptureOptions = SystemAudioCaptureOptions()) {
        self.options = options
    }

    public func start(configuration: AudioCaptureConfiguration = AudioCaptureConfiguration()) -> AsyncThrowingStream<AudioChunk, Error> {
        stop()
        let buffer = CaptureChunkBuffer(
            label: "CarbocationLocalSpeech.SystemAudioCaptureSession.drain",
            maximumBufferedDuration: configuration.resilience.retainedBufferDuration
        )
        let sessionGeneration = beginSession(configuration: configuration, buffer: buffer)

        let startTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try Task.checkCancellation()
                _ = try startTap(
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

    public func stop() {
        stop(sessionGeneration: nil)
    }

    private func beginSession(
        configuration: AudioCaptureConfiguration,
        buffer: CaptureChunkBuffer
    ) -> UInt64 {
        lock.lock()
        sessionGeneration &+= 1
        tapGeneration &+= 1
        let generation = sessionGeneration
        lifecycleState = .starting
        self.buffer = buffer
        self.timing = CaptureTiming()
        activeConfiguration = configuration
        pendingRecoveryReason = nil
        recoveryStartedAt = nil
        consecutiveRecoveryAttempts = 0
        lock.unlock()

        systemAudioCaptureLog.info("Starting system audio capture session generation=\(generation, privacy: .public)")
        return generation
    }

    private func startTap(
        configuration: AudioCaptureConfiguration,
        sessionGeneration: UInt64,
        recoveryContext: CaptureRecoveryMarker.Context?
    ) throws -> Bool {
        guard let resources = reserveTapStart(for: sessionGeneration) else {
            throw CancellationError()
        }

        let tapGeneration = resources.tapGeneration
        let buffer = resources.buffer
        let timing = resources.timing
        let newState = try makeStartedState(
            options: options,
            configuration: configuration,
            sessionGeneration: sessionGeneration,
            tapGeneration: tapGeneration,
            buffer: buffer,
            timing: timing,
            recoveryContext: recoveryContext
        )

        guard activateState(
            newState,
            sessionGeneration: sessionGeneration,
            tapGeneration: tapGeneration
        ) else {
            stopState(newState, flushTo: nil)
            return false
        }

        if let recoveryContext {
            systemAudioCaptureLog.info(
                "Recovered system audio capture reason=\(recoveryContext.reason.rawValue, privacy: .public) attempt=\(recoveryContext.attemptCount, privacy: .public)"
            )
        }
        return true
    }

    private func stop(sessionGeneration expectedGeneration: UInt64?) {
        lock.lock()
        if let expectedGeneration, self.sessionGeneration != expectedGeneration {
            lock.unlock()
            return
        }
        sessionGeneration &+= 1
        tapGeneration &+= 1
        lifecycleState = .stopping
        let state = state
        self.state = nil
        let buffer = buffer
        self.buffer = nil
        timing = nil
        activeConfiguration = nil
        pendingRecoveryReason = nil
        recoveryStartedAt = nil
        consecutiveRecoveryAttempts = 0
        let recoveryTask = recoveryTask
        self.recoveryTask = nil
        lifecycleState = .idle
        lock.unlock()

        recoveryTask?.cancel()

        if let state {
            stopQueue.async {
                state.stop(flushingInto: buffer)
                buffer?.finish()
            }
        } else {
            buffer?.finish()
        }
    }

    private func reserveTapStart(
        for sessionGeneration: UInt64
    ) -> (tapGeneration: UInt64, buffer: CaptureChunkBuffer, timing: CaptureTiming)? {
        lock.lock()
        defer { lock.unlock() }
        guard self.sessionGeneration == sessionGeneration,
              lifecycleState != .stopping,
              lifecycleState != .failed,
              let buffer,
              let timing
        else {
            return nil
        }
        tapGeneration &+= 1
        return (tapGeneration, buffer, timing)
    }

    private func activateState(
        _ newState: SystemAudioCaptureState,
        sessionGeneration: UInt64,
        tapGeneration: UInt64
    ) -> Bool {
        lock.lock()
        guard self.sessionGeneration == sessionGeneration,
              self.tapGeneration == tapGeneration,
              lifecycleState != .stopping,
              lifecycleState != .failed
        else {
            lock.unlock()
            return false
        }

        let oldState = state
        state = newState
        lifecycleState = .running
        pendingRecoveryReason = nil
        recoveryStartedAt = nil
        consecutiveRecoveryAttempts = 0
        lock.unlock()

        if let oldState, oldState !== newState {
            stopState(oldState, flushTo: nil)
        }
        return true
    }

    private func isCurrentTap(sessionGeneration: UInt64, tapGeneration: UInt64) -> Bool {
        lock.lock()
        let isCurrent = self.sessionGeneration == sessionGeneration
            && self.tapGeneration == tapGeneration
            && lifecycleState != .stopping
            && lifecycleState != .failed
        lock.unlock()
        return isCurrent
    }

    private func handleRecoveryTrigger(
        reason: AudioCaptureRecoveryReason,
        sessionGeneration: UInt64,
        tapGeneration: UInt64
    ) {
        let shouldSchedule = detachTapForRecovery(
            reason: reason,
            sessionGeneration: sessionGeneration,
            tapGeneration: tapGeneration
        )
        guard shouldSchedule else { return }

        systemAudioCaptureLog.info("Scheduling system audio capture recovery reason=\(reason.rawValue, privacy: .public)")
        scheduleRecovery(sessionGeneration: sessionGeneration)
    }

    private func detachTapForRecovery(
        reason: AudioCaptureRecoveryReason,
        sessionGeneration: UInt64,
        tapGeneration: UInt64
    ) -> Bool {
        lock.lock()
        guard self.sessionGeneration == sessionGeneration,
              self.tapGeneration == tapGeneration,
              lifecycleState != .idle,
              lifecycleState != .stopping,
              lifecycleState != .failed,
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

        lifecycleState = .recovering
        self.tapGeneration &+= 1
        pendingRecoveryReason = reason
        if recoveryStartedAt == nil {
            recoveryStartedAt = .now()
        }
        let oldState = state
        state = nil
        let activeBuffer = buffer
        lock.unlock()

        if let oldState {
            stopState(oldState, flushTo: activeBuffer)
        }
        return true
    }

    private func scheduleRecovery(sessionGeneration: UInt64) {
        lock.lock()
        guard self.sessionGeneration == sessionGeneration,
              let configuration = activeConfiguration,
              lifecycleState != .stopping,
              lifecycleState != .failed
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
                    _ = try startTap(
                        configuration: attempt.configuration,
                        sessionGeneration: sessionGeneration,
                        recoveryContext: CaptureRecoveryMarker.Context(
                            reason: attempt.reason,
                            attemptCount: attempt.attemptCount,
                            startedAt: attempt.startedAt,
                            message: "recovered"
                        )
                    )
                    return
                } catch is CancellationError {
                    return
                } catch {
                    systemAudioCaptureLog.error(
                        "System audio capture recovery attempt \(attempt.attemptCount, privacy: .public) failed: \(error.localizedDescription, privacy: .public)"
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
              lifecycleState != .stopping,
              lifecycleState != .failed,
              let configuration = activeConfiguration,
              timing != nil
        else {
            return nil
        }

        lifecycleState = .recovering
        consecutiveRecoveryAttempts += 1
        let startedAt = recoveryStartedAt ?? .now()
        recoveryStartedAt = startedAt
        return RecoveryAttempt(
            configuration: configuration,
            reason: pendingRecoveryReason ?? .routeChanged,
            startedAt: startedAt,
            attemptCount: consecutiveRecoveryAttempts
        )
    }

    private func failSession(sessionGeneration: UInt64, error: Error) {
        lock.lock()
        guard self.sessionGeneration == sessionGeneration,
              lifecycleState != .idle,
              lifecycleState != .stopping,
              lifecycleState != .failed
        else {
            lock.unlock()
            return
        }

        lifecycleState = .failed
        tapGeneration &+= 1
        let state = state
        self.state = nil
        let buffer = buffer
        self.buffer = nil
        timing = nil
        activeConfiguration = nil
        pendingRecoveryReason = nil
        recoveryStartedAt = nil
        consecutiveRecoveryAttempts = 0
        let recoveryTask = recoveryTask
        self.recoveryTask = nil
        lifecycleState = .idle
        lock.unlock()

        recoveryTask?.cancel()
        if let state {
            stopQueue.async {
                state.stop(flushingInto: nil)
                buffer?.finish(throwing: error)
            }
        } else {
            buffer?.finish(throwing: error)
        }
    }

    private func stopState(_ state: SystemAudioCaptureState, flushTo buffer: CaptureChunkBuffer?) {
        stopQueue.async {
            state.stop(flushingInto: buffer)
        }
    }

    private func sleep(seconds: TimeInterval) async throws {
        let nanoseconds = UInt64(max(0, seconds) * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanoseconds)
    }

    private func makeStartedState(
        options: SystemAudioCaptureOptions,
        configuration: AudioCaptureConfiguration,
        sessionGeneration: UInt64,
        tapGeneration: UInt64,
        buffer: CaptureChunkBuffer,
        timing: CaptureTiming,
        recoveryContext: CaptureRecoveryMarker.Context?
    ) throws -> SystemAudioCaptureState {
        let processTap = try Self.makeProcessTap(options: options, configuration: configuration)
        var aggregateDevice: AudioHardwareAggregateDevice?
        do {
            let device = try Self.makeAggregateDevice(for: processTap, options: options)
            aggregateDevice = device
            return try makeStartedIOProc(
                aggregateDevice: device,
                processTap: processTap,
                configuration: configuration,
                sessionGeneration: sessionGeneration,
                tapGeneration: tapGeneration,
                buffer: buffer,
                timing: timing,
                recoveryContext: recoveryContext
            )
        } catch {
            if let aggregateDevice {
                try? AudioHardwareSystem.shared.destroyAggregateDevice(aggregateDevice)
            }
            try? AudioHardwareSystem.shared.destroyProcessTap(processTap)
            throw error
        }
    }

    private static func makeProcessTap(
        options: SystemAudioCaptureOptions,
        configuration: AudioCaptureConfiguration
    ) throws -> AudioHardwareTap {
        let excludedProcessIDs = currentProcessIDsToExclude(options: options)
        let targetChannelCount = max(1, configuration.preferredChannelCount)
        let description = targetChannelCount == 1
            ? CATapDescription(monoGlobalTapButExcludeProcesses: excludedProcessIDs)
            : CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcessIDs)
        description.name = options.tapName
        description.isPrivate = true
        description.muteBehavior = .unmuted

        guard let tap = try AudioHardwareSystem.shared.makeProcessTap(description: description) else {
            throw SystemAudioCaptureError.processTapCreationFailed
        }
        return tap
    }

    private static func currentProcessIDsToExclude(options: SystemAudioCaptureOptions) -> [AudioObjectID] {
        guard options.excludesCurrentProcessAudio,
              let process = try? AudioHardwareSystem.shared.process(for: getpid())
        else {
            return []
        }
        return [process.id]
    }

    private static func makeAggregateDevice(
        for tap: AudioHardwareTap,
        options: SystemAudioCaptureOptions
    ) throws -> AudioHardwareAggregateDevice {
        let tapDescription: [String: Any] = [
            kAudioSubTapUIDKey: try tap.uid,
            kAudioSubTapDriftCompensationKey: true,
            kAudioSubTapDriftCompensationQualityKey: kAudioAggregateDriftCompensationMaxQuality
        ]
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "\(options.tapName) Aggregate",
            kAudioAggregateDeviceUIDKey: "com.carbocation.localspeech.system-audio.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [tapDescription]
        ]

        guard let device = try AudioHardwareSystem.shared.makeAggregateDevice(description: aggregateDescription) else {
            throw SystemAudioCaptureError.aggregateDeviceCreationFailed
        }
        return device
    }

    private func makeStartedIOProc(
        aggregateDevice: AudioHardwareAggregateDevice,
        processTap: AudioHardwareTap,
        configuration: AudioCaptureConfiguration,
        sessionGeneration: UInt64,
        tapGeneration: UInt64,
        buffer: CaptureChunkBuffer,
        timing: CaptureTiming,
        recoveryContext: CaptureRecoveryMarker.Context?
    ) throws -> SystemAudioCaptureState {
        let targetChannelCount = max(1, configuration.preferredChannelCount)
        let format = try Self.processTapFormat(for: processTap)
        let accumulator = LockedAudioChunkAccumulator(targetFrameDuration: configuration.frameDuration)
        let recoveryMarker = CaptureRecoveryMarker(context: recoveryContext, timing: timing)
        let callbackQueue = DispatchQueue(
            label: "CarbocationLocalSpeech.SystemAudioCaptureSession.io",
            qos: .userInitiated
        )
        var ioProcID: AudioDeviceIOProcID?

        let createStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateDevice.id, callbackQueue) { [weak self] _, inputData, _, _, _ in
            guard let self,
                  self.isCurrentTap(sessionGeneration: sessionGeneration, tapGeneration: tapGeneration),
                  let rawChunk = AudioChunk(
                    audioBufferList: inputData,
                    format: format,
                    targetChannelCount: targetChannelCount,
                    timing: timing,
                    recoveryMarker: recoveryMarker
                  )
            else {
                return
            }
            for emitted in accumulator.append(rawChunk) {
                buffer.enqueue(emitted)
            }
        }
        guard createStatus == noErr, let ioProcID else {
            throw SystemAudioCaptureError.ioProcCreationFailed(createStatus)
        }

        let listeners = installRecoveryListeners(
            aggregateDeviceID: aggregateDevice.id,
            processTapID: processTap.id,
            sessionGeneration: sessionGeneration,
            tapGeneration: tapGeneration
        )

        let startStatus = AudioDeviceStart(aggregateDevice.id, ioProcID)
        guard startStatus == noErr else {
            for listener in listeners {
                listener.remove()
            }
            AudioDeviceDestroyIOProcID(aggregateDevice.id, ioProcID)
            throw SystemAudioCaptureError.deviceStartFailed(startStatus)
        }

        return SystemAudioCaptureState(
            aggregateDevice: aggregateDevice,
            processTap: processTap,
            ioProcID: ioProcID,
            accumulator: accumulator,
            listeners: listeners
        )
    }

    private func installRecoveryListeners(
        aggregateDeviceID: AudioObjectID,
        processTapID: AudioObjectID,
        sessionGeneration: UInt64,
        tapGeneration: UInt64
    ) -> [CoreAudioPropertyListenerRegistration] {
        var registrations: [CoreAudioPropertyListenerRegistration] = []

        var defaultOutputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defaultOutputBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleRecoveryTrigger(
                reason: .routeChanged,
                sessionGeneration: sessionGeneration,
                tapGeneration: tapGeneration
            )
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutputAddress,
            listenerQueue,
            defaultOutputBlock
        ) == noErr {
            registrations.append(CoreAudioPropertyListenerRegistration(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                address: defaultOutputAddress,
                queue: listenerQueue,
                block: defaultOutputBlock
            ))
        }

        var deviceAliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let deviceAliveBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            if !Self.deviceIsAlive(aggregateDeviceID) {
                self.handleRecoveryTrigger(
                    reason: .engineConfigurationChanged,
                    sessionGeneration: sessionGeneration,
                    tapGeneration: tapGeneration
                )
            }
        }
        if AudioObjectAddPropertyListenerBlock(
            aggregateDeviceID,
            &deviceAliveAddress,
            listenerQueue,
            deviceAliveBlock
        ) == noErr {
            registrations.append(CoreAudioPropertyListenerRegistration(
                objectID: aggregateDeviceID,
                address: deviceAliveAddress,
                queue: listenerQueue,
                block: deviceAliveBlock
            ))
        }

        var tapFormatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let tapFormatBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleRecoveryTrigger(
                reason: .engineConfigurationChanged,
                sessionGeneration: sessionGeneration,
                tapGeneration: tapGeneration
            )
        }
        if AudioObjectAddPropertyListenerBlock(
            processTapID,
            &tapFormatAddress,
            listenerQueue,
            tapFormatBlock
        ) == noErr {
            registrations.append(CoreAudioPropertyListenerRegistration(
                objectID: processTapID,
                address: tapFormatAddress,
                queue: listenerQueue,
                block: tapFormatBlock
            ))
        }

        return registrations
    }

    private static func deviceIsAlive(_ deviceID: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isAlive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &isAlive)
        return status == noErr && isAlive != 0
    }

    private static func processTapFormat(for tap: AudioHardwareTap) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tap.id, &address, 0, nil, &size, &format)
        guard status == noErr else {
            throw SystemAudioCaptureError.processTapFormatUnavailable(status)
        }
        guard format.mFormatID == kAudioFormatLinearPCM else {
            throw SystemAudioCaptureError.unsupportedProcessTapFormat("Expected linear PCM.")
        }
        guard format.mSampleRate > 0, format.mChannelsPerFrame > 0 else {
            throw SystemAudioCaptureError.unsupportedProcessTapFormat("Expected a positive sample rate and at least one channel.")
        }
        guard format.mBitsPerChannel == 16 || format.mBitsPerChannel == 32 else {
            throw SystemAudioCaptureError.unsupportedProcessTapFormat("Expected 16-bit or 32-bit PCM.")
        }
        return format
    }
}

@available(macOS 15.0, *)
private final class SystemAudioCaptureState: @unchecked Sendable {
    private let aggregateDevice: AudioHardwareAggregateDevice
    private let processTap: AudioHardwareTap
    private let ioProcID: AudioDeviceIOProcID
    private let accumulator: LockedAudioChunkAccumulator
    private let listeners: [CoreAudioPropertyListenerRegistration]

    init(
        aggregateDevice: AudioHardwareAggregateDevice,
        processTap: AudioHardwareTap,
        ioProcID: AudioDeviceIOProcID,
        accumulator: LockedAudioChunkAccumulator,
        listeners: [CoreAudioPropertyListenerRegistration]
    ) {
        self.aggregateDevice = aggregateDevice
        self.processTap = processTap
        self.ioProcID = ioProcID
        self.accumulator = accumulator
        self.listeners = listeners
    }

    func stop(flushingInto buffer: CaptureChunkBuffer?) {
        for listener in listeners {
            listener.remove()
        }
        AudioDeviceStop(aggregateDevice.id, ioProcID)
        AudioDeviceDestroyIOProcID(aggregateDevice.id, ioProcID)
        if let buffer, let tail = accumulator.flush() {
            buffer.enqueue(tail)
        }
        try? AudioHardwareSystem.shared.destroyAggregateDevice(aggregateDevice)
        try? AudioHardwareSystem.shared.destroyProcessTap(processTap)
    }
}
#else
@available(macOS 15.0, *)
public final class SystemAudioCaptureSession: AudioCapturing, @unchecked Sendable {
    private let options: SystemAudioCaptureOptions

    public init(options: SystemAudioCaptureOptions = SystemAudioCaptureOptions()) {
        self.options = options
    }

    public func start(configuration: AudioCaptureConfiguration = AudioCaptureConfiguration()) -> AsyncThrowingStream<AudioChunk, Error> {
        _ = options
        _ = configuration
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: SystemAudioCaptureError.sdkUnavailable)
        }
    }

    public func stop() {}
}
#endif

private extension AudioChunk {
    init?(
        audioBufferList inputData: UnsafePointer<AudioBufferList>,
        format: AudioStreamBasicDescription,
        targetChannelCount: Int,
        timing: CaptureTiming,
        recoveryMarker: CaptureRecoveryMarker? = nil
    ) {
        let channelCount = Int(format.mChannelsPerFrame)
        let bytesPerSample = max(1, Int(format.mBitsPerChannel / 8))
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isNonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard channelCount > 0, !buffers.isEmpty else { return nil }

        let frameLength: Int
        if isNonInterleaved {
            frameLength = buffers.map { Int($0.mDataByteSize) / bytesPerSample }.min() ?? 0
        } else {
            let bytesPerFrame = max(bytesPerSample * channelCount, Int(format.mBytesPerFrame))
            frameLength = Int(buffers[0].mDataByteSize) / bytesPerFrame
        }
        guard frameLength > 0 else { return nil }

        let samples: [Float]
        let emittedChannelCount: Int
        if targetChannelCount == 1 {
            emittedChannelCount = 1
            if isFloat, bytesPerSample == MemoryLayout<Float>.size {
                if !isNonInterleaved, let data = buffers[0].mData {
                    let interleaved = Array(UnsafeBufferPointer(
                        start: data.assumingMemoryBound(to: Float.self),
                        count: frameLength * channelCount
                    ))
                    samples = AudioPCMUtilities.mixToMono(interleaved, channelCount: channelCount)
                } else if isNonInterleaved, buffers.count >= channelCount {
                    var channelPointers: [UnsafeMutablePointer<Float>] = []
                    channelPointers.reserveCapacity(channelCount)
                    for channel in 0..<channelCount {
                        if let ptr = buffers[channel].mData?.assumingMemoryBound(to: Float.self) {
                            channelPointers.append(ptr)
                        }
                    }
                    if channelPointers.count == channelCount {
                        samples = channelPointers.withUnsafeBufferPointer { pointerBuffer in
                            AudioPCMUtilities.mixDeinterleavedToMono(
                                channels: pointerBuffer.baseAddress!,
                                channelCount: channelCount,
                                frameLength: frameLength
                            )
                        }
                    } else {
                        samples = Self.scalarDownmix(
                            buffers: buffers,
                            format: format,
                            frameLength: frameLength,
                            channelCount: channelCount,
                            bytesPerSample: bytesPerSample,
                            isFloat: isFloat,
                            isNonInterleaved: isNonInterleaved
                        )
                    }
                } else {
                    samples = Self.scalarDownmix(
                        buffers: buffers,
                        format: format,
                        frameLength: frameLength,
                        channelCount: channelCount,
                        bytesPerSample: bytesPerSample,
                        isFloat: isFloat,
                        isNonInterleaved: isNonInterleaved
                    )
                }
            } else {
                samples = Self.scalarDownmix(
                    buffers: buffers,
                    format: format,
                    frameLength: frameLength,
                    channelCount: channelCount,
                    bytesPerSample: bytesPerSample,
                    isFloat: isFloat,
                    isNonInterleaved: isNonInterleaved
                )
            }
        } else {
            emittedChannelCount = channelCount
            var interleaved: [Float] = []
            interleaved.reserveCapacity(frameLength * channelCount)
            for frame in 0..<frameLength {
                for channel in 0..<channelCount {
                    interleaved.append(Self.sample(
                        in: buffers,
                        format: format,
                        frame: frame,
                        channel: channel,
                        bytesPerSample: bytesPerSample,
                        isFloat: isFloat,
                        isNonInterleaved: isNonInterleaved
                    ))
                }
            }
            samples = interleaved
        }

        let duration = Double(frameLength) / format.mSampleRate
        let recoveryEvent = recoveryMarker?.take()
        self.init(
            samples: samples,
            sampleRate: format.mSampleRate,
            channelCount: emittedChannelCount,
            startTime: timing.claim(duration: duration),
            duration: duration,
            recoveryEvent: recoveryEvent
        )
    }

    private static func scalarDownmix(
        buffers: UnsafeMutableAudioBufferListPointer,
        format: AudioStreamBasicDescription,
        frameLength: Int,
        channelCount: Int,
        bytesPerSample: Int,
        isFloat: Bool,
        isNonInterleaved: Bool
    ) -> [Float] {
        var samples: [Float] = []
        samples.reserveCapacity(frameLength)
        for frame in 0..<frameLength {
            var sample: Float = 0
            for channel in 0..<channelCount {
                sample += Self.sample(
                    in: buffers,
                    format: format,
                    frame: frame,
                    channel: channel,
                    bytesPerSample: bytesPerSample,
                    isFloat: isFloat,
                    isNonInterleaved: isNonInterleaved
                )
            }
            samples.append(sample / Float(max(1, channelCount)))
        }
        return samples
    }

    private static func sample(
        in buffers: UnsafeMutableAudioBufferListPointer,
        format: AudioStreamBasicDescription,
        frame: Int,
        channel: Int,
        bytesPerSample: Int,
        isFloat: Bool,
        isNonInterleaved: Bool
    ) -> Float {
        if isNonInterleaved {
            guard channel < buffers.count, let data = buffers[channel].mData else { return 0 }
            return sample(in: data, sampleIndex: frame, bytesPerSample: bytesPerSample, isFloat: isFloat)
        }

        guard let data = buffers[0].mData else { return 0 }
        let channelCount = max(1, Int(format.mChannelsPerFrame))
        return sample(
            in: data,
            sampleIndex: frame * channelCount + channel,
            bytesPerSample: bytesPerSample,
            isFloat: isFloat
        )
    }

    private static func sample(
        in data: UnsafeMutableRawPointer,
        sampleIndex: Int,
        bytesPerSample: Int,
        isFloat: Bool
    ) -> Float {
        if isFloat, bytesPerSample == MemoryLayout<Float>.size {
            return data.assumingMemoryBound(to: Float.self)[sampleIndex]
        }
        if bytesPerSample == MemoryLayout<Int16>.size {
            return Float(data.assumingMemoryBound(to: Int16.self)[sampleIndex]) / Float(Int16.max)
        }
        if bytesPerSample == MemoryLayout<Int32>.size {
            return Float(data.assumingMemoryBound(to: Int32.self)[sampleIndex]) / Float(Int32.max)
        }
        return 0
    }
}
#else
@available(iOS, unavailable, message: "System audio capture uses macOS Core Audio process taps and is unavailable on iOS.")
public struct SystemAudioCaptureOptions: Hashable, Sendable {
    public var excludesCurrentProcessAudio: Bool
    public var tapName: String

    public init(
        excludesCurrentProcessAudio: Bool = true,
        tapName: String = "Carbocation Local Speech System Audio"
    ) {
        self.excludesCurrentProcessAudio = excludesCurrentProcessAudio
        self.tapName = tapName
    }
}

@available(iOS, unavailable, message: "System audio capture uses macOS Core Audio process taps and is unavailable on iOS.")
public enum SystemAudioCaptureError: Error, LocalizedError, Sendable {
    case sdkUnavailable

    public var errorDescription: String? {
        "System audio capture uses macOS Core Audio process taps and is unavailable on iOS."
    }
}

@available(iOS, unavailable, message: "System audio capture uses macOS Core Audio process taps and is unavailable on iOS.")
public final class SystemAudioCaptureSession: AudioCapturing, @unchecked Sendable {
    public init(options: SystemAudioCaptureOptions = SystemAudioCaptureOptions()) {
        _ = options
    }

    public func start(configuration: AudioCaptureConfiguration = AudioCaptureConfiguration()) -> AsyncThrowingStream<AudioChunk, Error> {
        _ = configuration
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: SystemAudioCaptureError.sdkUnavailable)
        }
    }

    public func stop() {}
}
#endif
