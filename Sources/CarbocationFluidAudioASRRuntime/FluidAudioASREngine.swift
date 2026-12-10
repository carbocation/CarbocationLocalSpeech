import AVFoundation
@_spi(Internal) import CarbocationLocalSpeech
@preconcurrency import CoreML
import FluidAudio
import Foundation

public enum FluidAudioASRUnsupportedFeature: String, Hashable, Sendable {
    case translation
    case wordTimestamps
}

public enum FluidAudioASREngineError: Error, LocalizedError, Sendable {
    case noModelLoaded
    case unavailable(SpeechProviderAvailability, detail: String? = nil)
    case unsupportedFeatures(Set<FluidAudioASRUnsupportedFeature>)
    case modelAssetsMissing(String)
    case modelDownloadFailed(String)
    case lowDiskSpace(String)
    case modelCompilationFailed(String)
    case modelCompilationTimeout(String)
    case inferenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noModelLoaded:
            return "No FluidAudio ASR model is loaded."
        case .unavailable(let availability, let detail):
            return detail ?? availability.displayMessage
        case .unsupportedFeatures(let features):
            let names = features.map(\.rawValue).sorted().joined(separator: ", ")
            return "The loaded FluidAudio ASR model does not support requested features: \(names)"
        case .modelAssetsMissing(let details):
            return "FluidAudio ASR model assets missing: \(details)"
        case .modelDownloadFailed(let details):
            return "FluidAudio ASR model download failed: \(details)"
        case .lowDiskSpace(let details):
            return "FluidAudio ASR model installation failed because disk space is low: \(details)"
        case .modelCompilationFailed(let details):
            return "FluidAudio ASR model compilation failed: \(details)"
        case .modelCompilationTimeout(let details):
            return "FluidAudio ASR model compilation timed out: \(details)"
        case .inferenceFailed(let details):
            return "FluidAudio ASR inference failed: \(details)"
        }
    }
}

public struct FluidAudioASRConfiguration: Equatable, Sendable {
    public var modelsDirectory: URL?
    public var encoderPrecision: ParakeetEncoderPrecision
    public var eouChunkSize: StreamingChunkSize
    public var eouDebounceMs: Int
    public var unifiedEncoderPrecision: UnifiedEncoderPrecision
    public var senseVoicePrecision: SenseVoiceEncoderPrecision
    public var cohereTranscriptMode: CohereAsrConfig.TranscriptMode
    public var computeUnits: MLComputeUnits
    public var memoryPressurePolicy: FluidAudioASRMemoryPressurePolicy

    public init(
        modelsDirectory: URL? = nil,
        encoderPrecision: ParakeetEncoderPrecision = .int8,
        eouChunkSize: StreamingChunkSize = .ms320,
        eouDebounceMs: Int = 1280,
        unifiedEncoderPrecision: UnifiedEncoderPrecision = .int8,
        senseVoicePrecision: SenseVoiceEncoderPrecision = .int8,
        cohereTranscriptMode: CohereAsrConfig.TranscriptMode = .verbatim,
        computeUnits: MLComputeUnits = .all,
        memoryPressurePolicy: FluidAudioASRMemoryPressurePolicy = .evictWhenIdle
    ) {
        self.modelsDirectory = modelsDirectory
        self.encoderPrecision = encoderPrecision
        self.eouChunkSize = eouChunkSize
        self.eouDebounceMs = max(0, eouDebounceMs)
        self.unifiedEncoderPrecision = unifiedEncoderPrecision
        self.senseVoicePrecision = senseVoicePrecision
        self.cohereTranscriptMode = cohereTranscriptMode
        self.computeUnits = computeUnits
        self.memoryPressurePolicy = memoryPressurePolicy
    }
}

public struct FluidAudioASRLoadedModelInfo: Hashable, Sendable {
    public var modelID: FluidAudioASRModelID
    public var displayName: String
    public var backend: SpeechBackendDescriptor
    public var capabilities: SpeechModelCapabilities

    public init(
        modelID: FluidAudioASRModelID,
        displayName: String,
        backend: SpeechBackendDescriptor,
        capabilities: SpeechModelCapabilities
    ) {
        self.modelID = modelID
        self.displayName = displayName
        self.backend = backend
        self.capabilities = capabilities
    }
}

internal struct FluidAudioASRTranscriptionOutput: Sendable {
    var transcript: Transcript
    var alignmentWords: [SpeechChunkStreamingPipeline.StreamingAlignmentWord]

    init(
        transcript: Transcript,
        alignmentWords: [SpeechChunkStreamingPipeline.StreamingAlignmentWord] = []
    ) {
        self.transcript = transcript
        self.alignmentWords = alignmentWords
    }
}

internal struct FluidAudioNativeStreamingStep: Sendable {
    var committedText: String?
    var partialText: String?

    init(committedText: String? = nil, partialText: String? = nil) {
        self.committedText = committedText
        self.partialText = partialText
    }
}

internal protocol FluidAudioNativeStreamingSession: Sendable {
    func process(samples: [Float], sampleRate: Double) async throws -> FluidAudioNativeStreamingStep
    func finish() async throws -> String?
    func reset() async
}

internal protocol FluidAudioASRLoadedBackend: Sendable {
    var modelID: FluidAudioASRModelID { get }
    func transcribe(
        file url: URL,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor
    ) async throws -> FluidAudioASRTranscriptionOutput
    func transcribe(
        audio: PreparedAudio,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor,
        includeAlignmentWords: Bool
    ) async throws -> FluidAudioASRTranscriptionOutput
    func makeNativeStreamingSession(
        options: StreamingTranscriptionOptions
    ) async throws -> (any FluidAudioNativeStreamingSession)?
    func unload() async
}

internal protocol FluidAudioASRBackendFactory: Sendable {
    func load(
        model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration,
        installIfNeeded: Bool,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws -> any FluidAudioASRLoadedBackend

    func install(
        model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws
}

extension FluidAudioASRBackendFactory {
    func install(
        model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws {
        _ = try await load(
            model: model,
            configuration: configuration,
            installIfNeeded: true,
            onProgress: onProgress
        )
    }
}

@available(macOS 14.0, iOS 17.0, *)
public actor FluidAudioASREngine: CarbocationLocalSpeech.SpeechTranscriber {
    public static let shared = FluidAudioASREngine()

    private let defaultConfiguration: FluidAudioASRConfiguration
    private let backendFactory: any FluidAudioASRBackendFactory
    nonisolated(unsafe) private var memoryPressureMonitor: FluidAudioASRMemoryPressureMonitor?

    private var loadedBackend: (any FluidAudioASRLoadedBackend)?
    private var loadedInfo: FluidAudioASRLoadedModelInfo?
    private var loadedConfiguration: FluidAudioASRConfiguration?
    private var activeOperationCount = 0
    private var pendingMemoryPressureEviction = false

    public init(configuration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()) {
        self.defaultConfiguration = configuration
        self.backendFactory = LiveFluidAudioASRBackendFactory()
        if configuration.memoryPressurePolicy != .disabled {
            self.memoryPressureMonitor = FluidAudioASRMemoryPressureMonitor { [weak self] _ in
                Task {
                    await self?.handleMemoryPressure()
                }
            }
        } else {
            self.memoryPressureMonitor = nil
        }
    }

    internal init(
        configuration: FluidAudioASRConfiguration = FluidAudioASRConfiguration(),
        backendFactory: any FluidAudioASRBackendFactory
    ) {
        self.defaultConfiguration = configuration
        self.backendFactory = backendFactory
        self.memoryPressureMonitor = nil
    }

    public nonisolated static func availability(
        for model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()
    ) -> SpeechProviderAvailability {
        #if !arch(arm64)
        return .unavailable(.deviceNotEligible)
        #else
        switch model {
        case .parakeetTDTv3:
            let directory = resolvedParakeetTDTDirectory(version: .v3, configuration: configuration)
            return AsrModels.modelsExist(
                at: directory,
                version: .v3,
                encoderPrecision: configuration.encoderPrecision
            ) ? .available : .unavailable(.assetDownloadRequired)
        case .parakeetTDTv2:
            let directory = resolvedParakeetTDTDirectory(version: .v2, configuration: configuration)
            return AsrModels.modelsExist(
                at: directory,
                version: .v2,
                encoderPrecision: configuration.encoderPrecision
            ) ? .available : .unavailable(.assetDownloadRequired)
        case .parakeetEOU:
            let modelDir = resolvedParakeetEOUModelDirectory(configuration: configuration)
            return modelArtifactsComplete(
                at: modelDir,
                requiredFiles: ModelNames.ParakeetEOU.requiredModels
            ) ? .available : .unavailable(.assetDownloadRequired)
        case .nemotronUnified:
            let modelDir = resolvedNemotronUnifiedModelDirectory(configuration: configuration)
            let family = UnifiedModelFamily.nemotronMultilingual(.auto)
            let requiredFiles: Set<String> = [
                family.offlineEncoderFile(precision: configuration.unifiedEncoderPrecision),
                family.decoderFile,
                family.jointDecisionFile,
                family.vocab
            ]
            return modelArtifactsComplete(at: modelDir, requiredFiles: requiredFiles)
                ? .available
                : .unavailable(.assetDownloadRequired)
        case .nemotronTranscribeLite:
            guard #available(macOS 15.0, iOS 18.0, *) else {
                return .unavailable(.operatingSystemUnavailable)
            }
            let modelDir = resolvedNemotronTranscribeLiteModelDirectory(configuration: configuration)
            return modelArtifactsComplete(
                at: modelDir,
                requiredFiles: ModelNames.NemotronTranscribeLite.requiredModels
            ) ? .available : .unavailable(.assetDownloadRequired)
        case .cohereTranscribe2Nano:
            let modelDir = resolvedCohereModelDirectory(model: .transcribe2Nano, configuration: configuration)
            return modelArtifactsComplete(
                at: modelDir,
                requiredFiles: ModelNames.CohereTranscribe.requiredModels
            ) ? .available : .unavailable(.assetDownloadRequired)
        case .cohereTranscribe2:
            let modelDir = resolvedCohereModelDirectory(model: .transcribe2, configuration: configuration)
            return modelArtifactsComplete(
                at: modelDir,
                requiredFiles: ModelNames.CohereTranscribe.requiredModels
            ) ? .available : .unavailable(.assetDownloadRequired)
        case .senseVoice:
            let modelDir = resolvedSenseVoiceModelDirectory(configuration: configuration)
            return SenseVoiceModels.modelsExist(
                at: modelDir,
                precision: configuration.senseVoicePrecision
            ) ? .available : .unavailable(.assetDownloadRequired)
        }
        #endif
    }

    public nonisolated static func defaultModelsRootDirectory(
        configuration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()
    ) -> URL {
        configuration.modelsDirectory ?? resolvedFluidAudioDefaultModelsRoot()
    }

    public nonisolated static func modelDirectory(
        for model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()
    ) -> URL {
        switch model {
        case .parakeetTDTv3:
            return resolvedParakeetTDTDirectory(version: .v3, configuration: configuration)
        case .parakeetTDTv2:
            return resolvedParakeetTDTDirectory(version: .v2, configuration: configuration)
        case .parakeetEOU:
            return resolvedParakeetEOUModelDirectory(configuration: configuration)
        case .nemotronUnified:
            return resolvedNemotronUnifiedModelDirectory(configuration: configuration)
        case .nemotronTranscribeLite:
            return resolvedNemotronTranscribeLiteModelDirectory(configuration: configuration)
        case .cohereTranscribe2Nano:
            return resolvedCohereModelDirectory(model: .transcribe2Nano, configuration: configuration)
        case .cohereTranscribe2:
            return resolvedCohereModelDirectory(model: .transcribe2, configuration: configuration)
        case .senseVoice:
            return resolvedSenseVoiceModelDirectory(configuration: configuration)
        }
    }

    public nonisolated static func storageState(
        for model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()
    ) -> SpeechProviderStorageState {
        let descriptor = FluidAudioASRModelCatalog.descriptor(for: model)
        let directory = modelDirectory(for: model, configuration: configuration)
        let availability = self.availability(for: model, configuration: configuration)
        let bytesOnDisk = directoryDiskUsageBytes(at: directory)

        if availability == .available && !containsPartialDownloadFiles(at: directory) {
            return .installed(
                bytesOnDisk: bytesOnDisk,
                directoryURL: FileManager.default.fileExists(atPath: directory.path) ? directory : nil
            )
        }

        if bytesOnDisk > 0 {
            return .partial(
                bytesOnDisk: bytesOnDisk,
                approximateTotalBytes: descriptor.approximateSizeBytes,
                directoryURL: directory
            )
        }

        return .notInstalled(approximateBytes: descriptor.approximateSizeBytes)
    }

    public nonisolated static func modelOption(
        for model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()
    ) -> SpeechSystemModelOption? {
        let availability = self.availability(for: model, configuration: configuration)
        guard availability.shouldDisplayModelOption else {
            return nil
        }
        let storageState = self.storageState(for: model, configuration: configuration)
        return FluidAudioASRModelCatalog.descriptor(for: model).option(
            availability: availability,
            storageState: storageState
        )
    }

    public nonisolated static func modelOptions(
        configuration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()
    ) -> [SpeechSystemModelOption] {
        FluidAudioASRModelCatalog.all.compactMap { descriptor in
            modelOption(for: descriptor.id, configuration: configuration)
        }
    }

    public nonisolated static func unsupportedFeatures(
        for options: TranscriptionOptions,
        model: FluidAudioASRModelID
    ) -> Set<FluidAudioASRUnsupportedFeature> {
        var unsupported = Set<FluidAudioASRUnsupportedFeature>()
        if options.task == .translate {
            unsupported.insert(.translation)
        }
        let capabilities = FluidAudioASRModelCatalog.descriptor(for: model).capabilities
        if options.timestampMode == .words && !capabilities.supportsWordTimestamps {
            unsupported.insert(.wordTimestamps)
        }
        return unsupported
    }

    @discardableResult
    public func load(
        model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration? = nil,
        installIfNeeded: Bool = true,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void = { _ in }
    ) async throws -> FluidAudioASRLoadedModelInfo {
        let effectiveConfig = configuration ?? defaultConfiguration

        if loadedBackend != nil,
           let loadedInfo,
           loadedInfo.modelID == model,
           loadedConfiguration == effectiveConfig {
            pendingMemoryPressureEviction = false
            onProgress(FluidAudioASRInstallProgress(fractionCompleted: 1, phase: .finished(model)))
            return loadedInfo
        }

        beginOperation()
        defer { endOperation() }

        onProgress(FluidAudioASRInstallProgress(fractionCompleted: 0, phase: .starting(model)))
        do {
            try Task.checkCancellation()
            let backend = try await backendFactory.load(
                model: model,
                configuration: effectiveConfig,
                installIfNeeded: installIfNeeded,
                onProgress: onProgress
            )
            try Task.checkCancellation()

            if let previous = loadedBackend {
                await previous.unload()
            }

            let descriptor = FluidAudioASRModelCatalog.descriptor(for: model)
            let info = FluidAudioASRLoadedModelInfo(
                modelID: model,
                displayName: descriptor.displayName,
                backend: SpeechBackendDescriptor(
                    kind: .fluidAudio,
                    displayName: descriptor.displayName,
                    selection: .fluidAudio(model)
                ),
                capabilities: descriptor.capabilities
            )
            loadedBackend = backend
            loadedInfo = info
            loadedConfiguration = effectiveConfig
            pendingMemoryPressureEviction = false
            onProgress(FluidAudioASRInstallProgress(fractionCompleted: 1, phase: .finished(model)))
            return info
        } catch let error as FluidAudioASREngineError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.mapInstallError(error)
        }
    }

    /// Downloads (or resumes downloading) the cached CoreML assets for `model` on disk
    /// without loading it into memory or displacing the currently active model.
    public func install(
        model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration? = nil,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void = { _ in }
    ) async throws {
        let effectiveConfig = configuration ?? defaultConfiguration
        if Self.storageState(for: model, configuration: effectiveConfig).isInstalled {
            onProgress(FluidAudioASRInstallProgress(fractionCompleted: 1, phase: .finished(model)))
            return
        }

        onProgress(FluidAudioASRInstallProgress(fractionCompleted: 0, phase: .starting(model)))
        do {
            try Task.checkCancellation()
            try await backendFactory.install(
                model: model,
                configuration: effectiveConfig,
                onProgress: onProgress
            )
            try Task.checkCancellation()
            onProgress(FluidAudioASRInstallProgress(fractionCompleted: 1, phase: .finished(model)))
        } catch let error as FluidAudioASREngineError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.mapInstallError(error)
        }
    }

    /// Removes any downloaded or partial cached assets for `model` from disk.
    /// Unloads the model first if it is currently active.
    public func deleteCachedModel(
        _ model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration? = nil
    ) async throws {
        let effectiveConfig = configuration ?? defaultConfiguration
        if loadedInfo?.modelID == model {
            await unload()
        }

        let directory = Self.modelDirectory(for: model, configuration: effectiveConfig)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: directory.path) {
            try fileManager.removeItem(at: directory)
        }
    }

    public func unload() async {
        pendingMemoryPressureEviction = false
        let previous = loadedBackend
        loadedBackend = nil
        loadedInfo = nil
        loadedConfiguration = nil
        if let previous {
            await previous.unload()
        }
    }

    public func currentModelInfo() -> FluidAudioASRLoadedModelInfo? {
        loadedInfo
    }

    public func transcribe(
        file url: URL,
        options: TranscriptionOptions = TranscriptionOptions()
    ) async throws -> Transcript {
        guard let backend = loadedBackend, let info = loadedInfo else {
            throw FluidAudioASREngineError.noModelLoaded
        }
        let unsupported = Self.unsupportedFeatures(for: options, model: info.modelID)
        guard unsupported.isEmpty else {
            throw FluidAudioASREngineError.unsupportedFeatures(unsupported)
        }

        beginOperation()
        defer { endOperation() }

        do {
            try Task.checkCancellation()
            let output = try await backend.transcribe(file: url, options: options, backend: info.backend)
            try Task.checkCancellation()
            return output.transcript
        } catch let error as FluidAudioASREngineError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FluidAudioASREngineError.inferenceFailed(error.localizedDescription)
        }
    }

    public func transcribe(
        audio: PreparedAudio,
        options: TranscriptionOptions = TranscriptionOptions()
    ) async throws -> Transcript {
        guard let backend = loadedBackend, let info = loadedInfo else {
            throw FluidAudioASREngineError.noModelLoaded
        }
        let unsupported = Self.unsupportedFeatures(for: options, model: info.modelID)
        guard unsupported.isEmpty else {
            throw FluidAudioASREngineError.unsupportedFeatures(unsupported)
        }

        beginOperation()
        defer { endOperation() }

        do {
            try Task.checkCancellation()
            let output = try await backend.transcribe(
                audio: audio,
                options: options,
                backend: info.backend,
                includeAlignmentWords: false
            )
            try Task.checkCancellation()
            return output.transcript
        } catch let error as FluidAudioASREngineError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FluidAudioASREngineError.inferenceFailed(error.localizedDescription)
        }
    }

    public nonisolated func stream(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        options: StreamingTranscriptionOptions = StreamingTranscriptionOptions()
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let (backend, info) = await self.acquireStreamingBackend() else {
                        throw FluidAudioASREngineError.noModelLoaded
                    }
                    defer {
                        Task {
                            await self.releaseStreamingOperation()
                        }
                    }

                    let unsupported = Self.unsupportedFeatures(for: options.transcription, model: info.modelID)
                    guard unsupported.isEmpty else {
                        throw FluidAudioASREngineError.unsupportedFeatures(unsupported)
                    }

                    let normalizedAudio = AudioChunkStreams.resampling(
                        audio,
                        toSampleRate: 16_000,
                        channelCount: 1
                    )

                    if options.implementation != .emulated,
                       let nativeSession = try await backend.makeNativeStreamingSession(options: options) {
                        try await Self.runNativeStreaming(
                            audio: normalizedAudio,
                            session: nativeSession,
                            backend: info.backend,
                            options: options,
                            continuation: continuation
                        )
                        continuation.finish()
                        return
                    }

                    if options.implementation == .native {
                        throw FluidAudioASREngineError.unavailable(
                            .unavailable(.unknown),
                            detail: "\(info.displayName) does not expose a native streaming encoder; use automatic or emulated streaming."
                        )
                    }

                    let resolvedOptions = Self.resolvedStreamingOptions(for: options, model: info.modelID)

                    let includeAlignmentWords = info.capabilities.supportsWordTimestamps
                    let startupDiagnostics = [
                        TranscriptionDiagnostic(
                            source: "fluid-audio.asr",
                            message: "model=\(info.modelID.rawValue) mode=windowed-streaming word_alignment=\(includeAlignmentWords)"
                        )
                    ]

                    let pipelineStream = SpeechChunkStreamingPipeline.stream(
                        audio: normalizedAudio,
                        backend: info.backend,
                        options: resolvedOptions,
                        transcribeTimedResult: { speechChunk, chunkOptions in
                            let output = try await backend.transcribe(
                                audio: speechChunk.audio,
                                options: chunkOptions,
                                backend: info.backend,
                                includeAlignmentWords: includeAlignmentWords
                            )
                            return SpeechChunkStreamingPipeline.StreamingChunkTranscriptionResult(
                                transcript: output.transcript,
                                alignmentWords: output.alignmentWords
                            )
                        },
                        voiceActivityDetector: nil,
                        startupDiagnostics: startupDiagnostics
                    )

                    for try await event in pipelineStream {
                        try Task.checkCancellation()
                        continuation.yield(event)
                    }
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

    internal nonisolated static func resolvedStreamingOptions(
        for options: StreamingTranscriptionOptions,
        model: FluidAudioASRModelID
    ) -> StreamingTranscriptionOptions {
        var resolved = options
        if resolved.implementation == .automatic {
            resolved.emulation = defaultStreamingEmulation(for: options.strategy, model: model)
        }
        if resolved.commitment == .automatic {
            resolved.commitment = .localAgreement(iterations: 2)
        }
        return resolved
    }

    private nonisolated static func defaultStreamingEmulation(
        for strategy: StreamingTranscriptionStrategy,
        model: FluidAudioASRModelID
    ) -> EmulatedStreamingOptions {
        switch model {
        case .cohereTranscribe2Nano, .cohereTranscribe2:
            switch strategy {
            case .lowestLatency:
                return EmulatedStreamingOptions(
                    window: .contextualRollingBuffer(maxDuration: 10.0, updateInterval: 0.6, finalSilenceDelay: 0.55)
                )
            case .automatic, .balanced:
                return EmulatedStreamingOptions(
                    window: .contextualRollingBuffer(maxDuration: 15.0, updateInterval: 1.0, finalSilenceDelay: 0.65)
                )
            case .accurate:
                return EmulatedStreamingOptions(
                    window: .contextualRollingBuffer(maxDuration: 20.0, updateInterval: 1.5, finalSilenceDelay: 0.85)
                )
            case .fileQuality:
                return EmulatedStreamingOptions(
                    window: .contextualRollingBuffer(maxDuration: 30.0, updateInterval: 2.5, finalSilenceDelay: 1.0)
                )
            }
        case .parakeetTDTv3, .parakeetTDTv2, .parakeetEOU, .nemotronUnified, .nemotronTranscribeLite, .senseVoice:
            switch strategy {
            case .lowestLatency:
                return EmulatedStreamingOptions(
                    window: .contextualRollingBuffer(maxDuration: 8.0, updateInterval: 0.35, finalSilenceDelay: 0.45)
                )
            case .automatic, .balanced:
                // Stay strictly below the 14.96s (239,360-sample) frame-aligned
                // CoreML encoder window in Parakeet TDT / Nemotron Unified so every
                // rolling update decodes in a single encoder pass with no internal seam.
                return EmulatedStreamingOptions(
                    window: .contextualRollingBuffer(maxDuration: 14.8, updateInterval: 0.55, finalSilenceDelay: 0.55)
                )
            case .accurate:
                return EmulatedStreamingOptions(
                    window: .contextualRollingBuffer(maxDuration: 20.0, updateInterval: 1.0, finalSilenceDelay: 0.75)
                )
            case .fileQuality:
                return EmulatedStreamingOptions(
                    window: .contextualRollingBuffer(maxDuration: 30.0, updateInterval: 2.0, finalSilenceDelay: 1.0)
                )
            }
        }
    }

    internal func simulateMemoryPressureWarning() async {
        await handleMemoryPressure()
    }

    private func acquireStreamingBackend() -> ((any FluidAudioASRLoadedBackend), FluidAudioASRLoadedModelInfo)? {
        guard let loadedBackend, let loadedInfo else { return nil }
        beginOperation()
        return (loadedBackend, loadedInfo)
    }

    private func releaseStreamingOperation() {
        endOperation()
    }

    private func beginOperation() {
        activeOperationCount += 1
    }

    private func endOperation() {
        activeOperationCount = max(0, activeOperationCount - 1)
        if activeOperationCount == 0 && pendingMemoryPressureEviction {
            pendingMemoryPressureEviction = false
            let previous = loadedBackend
            loadedBackend = nil
            loadedInfo = nil
            loadedConfiguration = nil
            if let previous {
                Task {
                    await previous.unload()
                }
            }
        }
    }

    private func handleMemoryPressure() async {
        guard defaultConfiguration.memoryPressurePolicy == .evictWhenIdle else { return }
        if activeOperationCount > 0 {
            pendingMemoryPressureEviction = true
            return
        }
        await unload()
    }

    private nonisolated static func runNativeStreaming(
        audio: AsyncThrowingStream<AudioChunk, Error>,
        session: any FluidAudioNativeStreamingSession,
        backend: SpeechBackendDescriptor,
        options: StreamingTranscriptionOptions,
        continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    ) async throws {
        continuation.yield(.started(backend))
        continuation.yield(.diagnostic(TranscriptionDiagnostic(
            source: "fluid-audio.eou",
            message: "mode=native-streaming"
        )))

        let language = SpeechLanguage(code: Self.normalizedLanguageCode(options.transcription.language) ?? "en")
        let vadDetector: EnergyVoiceActivityDetector? = options.transcription.voiceActivityDetection.mode == .disabled
            ? nil
            : EnergyVoiceActivityDetector(sensitivity: options.transcription.voiceActivityDetection.sensitivity)

        var committed: [TranscriptSegment] = []
        var currentUtteranceStart: TimeInterval?
        var lastPartialText = ""
        var processedDuration: TimeInterval = 0

        func makeSnapshot(volatileText: String?) -> StreamingTranscriptSnapshot {
            let stable = Transcript(
                segments: committed,
                language: language,
                duration: processedDuration,
                backend: backend
            )
            let trimmedVolatile = volatileText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedVolatile.isEmpty else {
                return StreamingTranscriptSnapshot(stable: stable, volatile: nil, volatileRange: nil)
            }
            let start = currentUtteranceStart ?? max(0, processedDuration)
            let end = max(start, processedDuration)
            let volatileSegment = TranscriptSegment(
                text: trimmedVolatile,
                startTime: start,
                endTime: end
            )
            return StreamingTranscriptSnapshot(
                stable: stable,
                volatile: Transcript(segments: [volatileSegment], language: language, backend: backend),
                volatileRange: TranscriptTimeRange(startTime: start, endTime: end)
            )
        }

        func commitUtterance(_ rawText: String, endTime: TimeInterval) {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            defer {
                currentUtteranceStart = nil
                lastPartialText = ""
            }
            guard !trimmed.isEmpty else { return }
            let start = currentUtteranceStart ?? max(0, endTime)
            committed.append(TranscriptSegment(
                text: trimmed,
                startTime: start,
                endTime: max(start, endTime)
            ))
        }

        for try await chunk in audio {
            try Task.checkCancellation()

            if chunk.recoveryEvent != nil {
                if let flushed = try await session.finish() {
                    commitUtterance(flushed, endTime: processedDuration)
                    continuation.yield(.snapshot(makeSnapshot(volatileText: nil)))
                }
                await session.reset()
                currentUtteranceStart = nil
                lastPartialText = ""
                continuation.yield(.diagnostic(TranscriptionDiagnostic(
                    source: "fluid-audio.eou",
                    message: "reset streaming state after audio recovery event",
                    time: chunk.startTime
                )))
            }

            let chunkEnd = chunk.startTime + chunk.duration
            processedDuration = max(processedDuration, chunkEnd)

            continuation.yield(.audioLevel(AudioLevelMeter.measure(samples: chunk.samples, time: chunk.startTime)))
            if let vadDetector {
                continuation.yield(.voiceActivity(try vadDetector.analyze(chunk)))
            }
            continuation.yield(.progress(TranscriptionProgress(processedDuration: processedDuration)))

            if currentUtteranceStart == nil && !chunk.samples.isEmpty {
                currentUtteranceStart = chunk.startTime
            }

            let step = try await session.process(samples: chunk.samples, sampleRate: chunk.sampleRate)
            if let committedText = step.committedText {
                commitUtterance(committedText, endTime: processedDuration)
                await session.reset()
                continuation.yield(.snapshot(makeSnapshot(volatileText: nil)))
            } else if let partialText = step.partialText {
                let trimmed = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && trimmed != lastPartialText {
                    lastPartialText = trimmed
                    continuation.yield(.snapshot(makeSnapshot(volatileText: trimmed)))
                }
            }
        }

        if let finalText = try await session.finish() {
            commitUtterance(finalText, endTime: processedDuration)
        } else if !lastPartialText.isEmpty {
            commitUtterance(lastPartialText, endTime: processedDuration)
        }
        continuation.yield(.snapshot(makeSnapshot(volatileText: nil)))
        continuation.yield(.completed(Transcript(
            segments: committed,
            language: language,
            duration: processedDuration,
            backend: backend
        )))
    }

    internal nonisolated static func mapInstallError(_ error: Error) -> FluidAudioASREngineError {
        if let error = error as? FluidAudioASREngineError {
            return error
        }
        let (kind, detail) = FluidAudioASRInstallDiagnostics.classify(error)
        switch kind {
        case .downloadFailed:
            return .modelDownloadFailed(detail)
        case .lowDiskSpace:
            return .lowDiskSpace(detail)
        case .compilationFailed:
            return .modelCompilationFailed(detail)
        case .compilationTimeout:
            return .modelCompilationTimeout(detail)
        case .modelAssetsMissing:
            return .modelAssetsMissing(detail)
        }
    }

    internal nonisolated static func resampleTo16kMono(
        _ audio: PreparedAudio,
        using resampler: AudioResampler16kMono
    ) throws -> PreparedAudio {
        guard !audio.samples.isEmpty else {
            return PreparedAudio(samples: [], sampleRate: 16_000, duration: audio.duration)
        }
        if abs(audio.sampleRate - 16_000) <= 0.01 {
            return audio
        }
        let converted = try resampler.prepareChunk(AudioChunk(
            samples: audio.samples,
            sampleRate: audio.sampleRate,
            channelCount: 1,
            startTime: 0
        ))
        return PreparedAudio(samples: converted.samples, sampleRate: converted.sampleRate)
    }

    internal nonisolated static func normalizedLanguageCode(_ language: String?) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let lowercased = raw.lowercased()
        if lowercased == "auto" {
            return nil
        }
        if let separatorIndex = lowercased.firstIndex(where: { $0 == "-" || $0 == "_" }) {
            let prefix = String(lowercased[..<separatorIndex])
            return prefix.isEmpty ? nil : prefix
        }
        return lowercased
    }

    internal nonisolated static func resolvedParakeetTDTDirectory(
        version: AsrModelVersion,
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        let defaultDir = AsrModels.defaultCacheDirectory(for: version)
        guard let root = configuration.modelsDirectory else {
            return defaultDir
        }
        return root.appendingPathComponent(defaultDir.lastPathComponent, isDirectory: true)
    }

    internal nonisolated static func resolvedParakeetEOURootDirectory(
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        if let root = configuration.modelsDirectory {
            return root
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("parakeet-eou-streaming", isDirectory: true)
    }

    internal nonisolated static func resolvedParakeetEOUModelDirectory(
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        let repo: Repo
        switch configuration.eouChunkSize {
        case .ms160:
            repo = .parakeetEou160
        case .ms320:
            repo = .parakeetEou320
        case .ms1280:
            repo = .parakeetEou1280
        }
        return resolvedParakeetEOURootDirectory(configuration: configuration)
            .appendingPathComponent(repo.folderName, isDirectory: true)
    }

    internal nonisolated static func modelArtifactsComplete(
        at directory: URL,
        requiredFiles: Set<String>
    ) -> Bool {
        let fm = FileManager.default
        guard !containsPartialDownloadFiles(at: directory) else {
            return false
        }
        return requiredFiles.allSatisfy { file in
            let path = directory.appendingPathComponent(file)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: path.path, isDirectory: &isDirectory) else { return false }
            if file.hasSuffix(".mlmodelc") && isDirectory.boolValue {
                return fm.fileExists(atPath: path.appendingPathComponent("coremldata.bin").path)
            }
            return true
        }
    }

    internal nonisolated static func containsPartialDownloadFiles(at directory: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            return false
        }
        for case let fileURL as URL in enumerator {
            if fileURL.pathExtension == "partial" {
                return true
            }
        }
        return false
    }

    internal nonisolated static func directoryDiskUsageBytes(at directory: URL) -> Int64 {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDirectory) else {
            return 0
        }
        if !isDirectory.boolValue {
            let values = try? directory.resourceValues(forKeys: [.fileSizeKey])
            return Int64(values?.fileSize ?? 0)
        }
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }

    internal nonisolated static func downloadAssets(
        for model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration,
        fractionScale: Double = 2.0,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws {
        #if !arch(arm64)
        throw FluidAudioASREngineError.unavailable(
            .unavailable(.deviceNotEligible),
            detail: "FluidAudio CoreML ASR models require Apple Silicon (arm64)."
        )
        #else
        let forwardProgress: @Sendable (DownloadProgress) -> Void = { progress in
            let mapped = FluidAudioASRInstallDiagnostics.mapProgress(progress)
            let scaledFraction: Double
            switch mapped.phase {
            case .downloading:
                scaledFraction = min(1.0, max(0.0, mapped.fractionCompleted * fractionScale))
            default:
                scaledFraction = mapped.fractionCompleted
            }
            onProgress(FluidAudioASRInstallProgress(
                fractionCompleted: scaledFraction,
                phase: mapped.phase
            ))
        }

        switch model {
        case .parakeetTDTv3:
            let targetDir = resolvedParakeetTDTDirectory(version: .v3, configuration: configuration)
            let parentDir = targetDir.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try await ModelHub.download(
                .parakeetV3,
                to: parentDir,
                variant: configuration.encoderPrecision.rawValue,
                additionalModelNames: [ModelNames.ASR.vocabularyFile],
                progressHandler: forwardProgress
            )
        case .parakeetTDTv2:
            let targetDir = resolvedParakeetTDTDirectory(version: .v2, configuration: configuration)
            let parentDir = targetDir.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try await ModelHub.download(
                .parakeetV2,
                to: parentDir,
                additionalModelNames: [ModelNames.ASR.vocabularyFile],
                progressHandler: forwardProgress
            )
        case .parakeetEOU:
            let modelsRoot = resolvedParakeetEOURootDirectory(configuration: configuration)
            try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
            let repo: Repo
            switch configuration.eouChunkSize {
            case .ms160:
                repo = .parakeetEou160
            case .ms320:
                repo = .parakeetEou320
            case .ms1280:
                repo = .parakeetEou1280
            }
            try await ModelHub.download(
                repo,
                to: modelsRoot,
                progressHandler: forwardProgress
            )
        case .nemotronUnified:
            let modelsRoot = resolvedNemotronUnifiedRootDirectory(configuration: configuration)
            try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
            let family = UnifiedModelFamily.nemotronMultilingual(.auto)
            let variant = configuration.unifiedEncoderPrecision == .fp16 ? "offline-fp16" : "offline"
            let requiredFiles: Set<String> = [
                family.offlineEncoderFile(precision: configuration.unifiedEncoderPrecision),
                family.decoderFile,
                family.jointDecisionFile,
                family.vocab
            ]
            try await ModelHub.download(
                .nemotronUnified,
                to: modelsRoot,
                variant: variant,
                additionalModelNames: requiredFiles,
                progressHandler: forwardProgress
            )
        case .nemotronTranscribeLite:
            guard #available(macOS 15.0, iOS 18.0, *) else {
                throw FluidAudioASREngineError.unavailable(
                    .unavailable(.operatingSystemUnavailable),
                    detail: "Nemotron 3.5 Transcribe Lite requires macOS 15 / iOS 18 or newer."
                )
            }
            let modelsRoot = resolvedNemotronTranscribeLiteRootDirectory(configuration: configuration)
            try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
            try await ModelHub.download(
                .nemotron35TranscribeLite,
                to: modelsRoot,
                progressHandler: forwardProgress
            )
        case .cohereTranscribe2Nano:
            let modelsRoot = resolvedCohereRootDirectory(configuration: configuration)
            try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
            try await ModelHub.download(
                CohereAsrConfig.Model.transcribe2Nano.repo,
                to: modelsRoot,
                progressHandler: forwardProgress
            )
        case .cohereTranscribe2:
            let modelsRoot = resolvedCohereRootDirectory(configuration: configuration)
            try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
            try await ModelHub.download(
                CohereAsrConfig.Model.transcribe2.repo,
                to: modelsRoot,
                progressHandler: forwardProgress
            )
        case .senseVoice:
            let modelsRoot = resolvedSenseVoiceRootDirectory(configuration: configuration)
            try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
            try await ModelHub.download(
                .senseVoiceSmall,
                to: modelsRoot,
                variant: configuration.senseVoicePrecision.rawValue,
                progressHandler: forwardProgress
            )
        }
        #endif
    }

    internal nonisolated static func resolvedFluidAudioDefaultModelsRoot() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    internal nonisolated static func resolvedNemotronUnifiedRootDirectory(
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        configuration.modelsDirectory ?? resolvedFluidAudioDefaultModelsRoot()
    }

    internal nonisolated static func resolvedNemotronUnifiedModelDirectory(
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        resolvedNemotronUnifiedRootDirectory(configuration: configuration)
            .appendingPathComponent(Repo.nemotronUnified.folderName, isDirectory: true)
    }

    internal nonisolated static func resolvedSenseVoiceRootDirectory(
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        configuration.modelsDirectory ?? resolvedFluidAudioDefaultModelsRoot()
    }

    internal nonisolated static func resolvedSenseVoiceModelDirectory(
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        resolvedSenseVoiceRootDirectory(configuration: configuration)
            .appendingPathComponent(Repo.senseVoiceSmall.folderName, isDirectory: true)
    }

    internal nonisolated static func resolvedCohereRootDirectory(
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        configuration.modelsDirectory ?? resolvedFluidAudioDefaultModelsRoot()
    }

    internal nonisolated static func resolvedCohereModelDirectory(
        model: CohereAsrConfig.Model,
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        resolvedCohereRootDirectory(configuration: configuration)
            .appendingPathComponent(model.repo.folderName, isDirectory: true)
    }

    internal nonisolated static func resolvedNemotronTranscribeLiteRootDirectory(
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        configuration.modelsDirectory ?? resolvedFluidAudioDefaultModelsRoot()
    }

    internal nonisolated static func resolvedNemotronTranscribeLiteModelDirectory(
        configuration: FluidAudioASRConfiguration
    ) -> URL {
        resolvedNemotronTranscribeLiteRootDirectory(configuration: configuration)
            .appendingPathComponent(Repo.nemotron35TranscribeLite.folderName, isDirectory: true)
    }
}

// MARK: - Live FluidAudio Backends

@available(macOS 14.0, iOS 17.0, *)
private struct LiveFluidAudioASRBackendFactory: FluidAudioASRBackendFactory {
    func load(
        model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration,
        installIfNeeded: Bool,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws -> any FluidAudioASRLoadedBackend {
        #if !arch(arm64)
        throw FluidAudioASREngineError.unavailable(
            .unavailable(.deviceNotEligible),
            detail: "FluidAudio CoreML ASR models require Apple Silicon (arm64)."
        )
        #else
        switch model {
        case .parakeetTDTv3:
            return try await ParakeetTDTBackend.load(
                modelID: .parakeetTDTv3,
                version: .v3,
                configuration: configuration,
                installIfNeeded: installIfNeeded,
                onProgress: onProgress
            )
        case .parakeetTDTv2:
            return try await ParakeetTDTBackend.load(
                modelID: .parakeetTDTv2,
                version: .v2,
                configuration: configuration,
                installIfNeeded: installIfNeeded,
                onProgress: onProgress
            )
        case .parakeetEOU:
            return try await ParakeetEOUBackend.load(
                configuration: configuration,
                installIfNeeded: installIfNeeded,
                onProgress: onProgress
            )
        case .nemotronUnified:
            return try await NemotronUnifiedBackend.load(
                configuration: configuration,
                installIfNeeded: installIfNeeded,
                onProgress: onProgress
            )
        case .nemotronTranscribeLite:
            return try await NemotronTranscribeLiteBackend.load(
                configuration: configuration,
                installIfNeeded: installIfNeeded,
                onProgress: onProgress
            )
        case .cohereTranscribe2Nano:
            return try await CohereTranscribeBackend.load(
                modelID: .cohereTranscribe2Nano,
                cohereModel: .transcribe2Nano,
                configuration: configuration,
                installIfNeeded: installIfNeeded,
                onProgress: onProgress
            )
        case .cohereTranscribe2:
            return try await CohereTranscribeBackend.load(
                modelID: .cohereTranscribe2,
                cohereModel: .transcribe2,
                configuration: configuration,
                installIfNeeded: installIfNeeded,
                onProgress: onProgress
            )
        case .senseVoice:
            return try await SenseVoiceBackend.load(
                configuration: configuration,
                installIfNeeded: installIfNeeded,
                onProgress: onProgress
            )
        }
        #endif
    }

    func install(
        model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws {
        try await FluidAudioASREngine.downloadAssets(
            for: model,
            configuration: configuration,
            fractionScale: 2.0,
            onProgress: onProgress
        )
    }
}

@available(macOS 14.0, iOS 17.0, *)
private actor ParakeetTDTBackend: FluidAudioASRLoadedBackend {
    private static let minimumRequiredSamples = 4_800 // 300ms @ 16 kHz

    nonisolated let modelID: FluidAudioASRModelID
    private let version: AsrModelVersion
    private var manager: AsrManager?
    private let resampler = AudioResampler16kMono(targetSampleRate: 16_000)

    private init(modelID: FluidAudioASRModelID, version: AsrModelVersion, manager: AsrManager) {
        self.modelID = modelID
        self.version = version
        self.manager = manager
    }

    static func load(
        modelID: FluidAudioASRModelID,
        version: AsrModelVersion,
        configuration: FluidAudioASRConfiguration,
        installIfNeeded: Bool,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws -> ParakeetTDTBackend {
        let targetDir = FluidAudioASREngine.resolvedParakeetTDTDirectory(
            version: version,
            configuration: configuration
        )
        let exists = AsrModels.modelsExist(
            at: targetDir,
            version: version,
            encoderPrecision: configuration.encoderPrecision
        )
        if !exists && !installIfNeeded {
            throw FluidAudioASREngineError.modelAssetsMissing(
                "Parakeet TDT (\(version)) assets are not downloaded at \(targetDir.path)."
            )
        }

        let mlConfig = MLModelConfiguration()
        mlConfig.computeUnits = configuration.computeUnits

        let models: AsrModels
        if !exists {
            try await FluidAudioASREngine.downloadAssets(
                for: modelID,
                configuration: configuration,
                fractionScale: 1.0,
                onProgress: onProgress
            )
        }
        onProgress(FluidAudioASRInstallProgress(
            fractionCompleted: 0.55,
            phase: .compiling(modelName: "Parakeet TDT")
        ))
        models = try await AsrModels.load(
            from: targetDir,
            configuration: mlConfig,
            version: version,
            encoderPrecision: configuration.encoderPrecision,
            progressHandler: { progress in
                let mapped = FluidAudioASRInstallDiagnostics.mapProgress(progress)
                let monotonicFraction = max(0.55, mapped.fractionCompleted)
                onProgress(FluidAudioASRInstallProgress(
                    fractionCompleted: monotonicFraction,
                    phase: mapped.phase
                ))
            }
        )

        let asrConfig = ASRConfig(
            sampleRate: 16_000,
            melChunkContext: version == .v2
        )
        let manager = AsrManager(config: asrConfig, models: models)
        return ParakeetTDTBackend(modelID: modelID, version: version, manager: manager)
    }

    func transcribe(
        file url: URL,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor
    ) async throws -> FluidAudioASRTranscriptionOutput {
        guard let manager else {
            throw FluidAudioASREngineError.noModelLoaded
        }

        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let languageHint = Self.fluidAudioLanguage(from: options.language, version: version)

        do {
            let result = try await manager.transcribe(url, decoderState: &decoderState, language: languageHint)
            return Self.buildOutput(
                from: result,
                actualDuration: result.duration,
                options: options,
                backend: backend,
                version: version,
                includeAlignmentWords: false
            )
        } catch ASRError.invalidAudioData {
            // Very short (<300ms) files throw invalidAudioData in FluidAudio; pad safely.
            let prepared = try await resampler.prepareFile(at: url)
            return try await transcribe(
                audio: prepared,
                options: options,
                backend: backend,
                includeAlignmentWords: false
            )
        }
    }

    func transcribe(
        audio: PreparedAudio,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor,
        includeAlignmentWords: Bool
    ) async throws -> FluidAudioASRTranscriptionOutput {
        guard let manager else {
            throw FluidAudioASREngineError.noModelLoaded
        }

        let prepared = try FluidAudioASREngine.resampleTo16kMono(audio, using: resampler)

        guard !prepared.samples.isEmpty else {
            return FluidAudioASRTranscriptionOutput(
                transcript: Transcript(
                    segments: [],
                    language: Self.resolvedLanguage(options: options, version: version),
                    duration: prepared.duration,
                    backend: backend
                )
            )
        }

        var samples = prepared.samples
        if samples.count < Self.minimumRequiredSamples {
            samples.append(contentsOf: repeatElement(Float(0), count: Self.minimumRequiredSamples - samples.count))
        }

        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let languageHint = Self.fluidAudioLanguage(from: options.language, version: version)
        let result = try await manager.transcribe(samples, decoderState: &decoderState, language: languageHint)
        return Self.buildOutput(
            from: result,
            actualDuration: prepared.duration,
            options: options,
            backend: backend,
            version: version,
            includeAlignmentWords: includeAlignmentWords
        )
    }

    func makeNativeStreamingSession(
        options _: StreamingTranscriptionOptions
    ) async throws -> (any FluidAudioNativeStreamingSession)? {
        nil
    }

    func unload() async {
        await manager?.cleanup()
        manager = nil
    }

    private static func buildOutput(
        from result: ASRResult,
        actualDuration: TimeInterval,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor,
        version: AsrModelVersion,
        includeAlignmentWords: Bool
    ) -> FluidAudioASRTranscriptionOutput {
        let decodedTokens: [FluidAudioDecodedToken] = (result.tokenTimings ?? []).map { timing in
            FluidAudioDecodedToken(
                text: timing.token,
                startTime: timing.startTime,
                endTime: timing.endTime,
                confidence: Double(timing.confidence)
            )
        }

        let words = FluidAudioTokenWordGrouping.transcriptWords(
            from: decodedTokens,
            clampingTo: actualDuration
        )
        let segments = FluidAudioTokenWordGrouping.segments(
            from: words,
            fallbackText: result.text,
            duration: actualDuration,
            fallbackConfidence: Double(result.confidence),
            includeWords: options.timestampMode == .words
        )
        let alignmentWords: [SpeechChunkStreamingPipeline.StreamingAlignmentWord] = includeAlignmentWords
            ? words.map { word in
                SpeechChunkStreamingPipeline.StreamingAlignmentWord(
                    text: word.text,
                    startTime: word.startTime,
                    endTime: word.endTime,
                    confidence: word.confidence
                )
            }
            : []

        return FluidAudioASRTranscriptionOutput(
            transcript: Transcript(
                segments: segments,
                language: resolvedLanguage(options: options, version: version),
                duration: actualDuration,
                backend: backend
            ),
            alignmentWords: alignmentWords
        )
    }

    private static func fluidAudioLanguage(from code: String?, version: AsrModelVersion) -> Language? {
        guard version == .v3,
              let normalized = FluidAudioASREngine.normalizedLanguageCode(code) else {
            return nil
        }
        return Language(rawValue: normalized)
    }

    private static func resolvedLanguage(options: TranscriptionOptions, version: AsrModelVersion) -> SpeechLanguage? {
        if let normalized = FluidAudioASREngine.normalizedLanguageCode(options.language) {
            return SpeechLanguage(code: normalized)
        }
        return version == .v2 ? SpeechLanguage(code: "en") : nil
    }
}

@available(macOS 14.0, iOS 17.0, *)
private actor ParakeetEOUBackend: FluidAudioASRLoadedBackend {
    nonisolated let modelID: FluidAudioASRModelID = .parakeetEOU
    private var manager: StreamingEouAsrManager?
    private let resampler = AudioResampler16kMono(targetSampleRate: 16_000)

    private init(manager: StreamingEouAsrManager) {
        self.manager = manager
    }

    static func load(
        configuration: FluidAudioASRConfiguration,
        installIfNeeded: Bool,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws -> ParakeetEOUBackend {
        let modelsRoot = FluidAudioASREngine.resolvedParakeetEOURootDirectory(configuration: configuration)
        let modelDir = FluidAudioASREngine.resolvedParakeetEOUModelDirectory(configuration: configuration)
        let exists = FluidAudioASREngine.modelArtifactsComplete(
            at: modelDir,
            requiredFiles: ModelNames.ParakeetEOU.requiredModels
        )
        if !exists && !installIfNeeded {
            throw FluidAudioASREngineError.modelAssetsMissing(
                "Parakeet EOU assets are not downloaded at \(modelDir.path)."
            )
        }

        if !exists {
            try await FluidAudioASREngine.downloadAssets(
                for: .parakeetEOU,
                configuration: configuration,
                fractionScale: 1.0,
                onProgress: onProgress
            )
        }

        let mlConfig = MLModelConfiguration()
        mlConfig.computeUnits = configuration.computeUnits

        onProgress(FluidAudioASRInstallProgress(
            fractionCompleted: 0.6,
            phase: .compiling(modelName: "Parakeet EOU 120M")
        ))
        let manager = StreamingEouAsrManager(
            configuration: mlConfig,
            chunkSize: configuration.eouChunkSize,
            eouDebounceMs: configuration.eouDebounceMs
        )
        try await manager.loadModels(
            to: modelsRoot,
            configuration: mlConfig,
            progressHandler: { progress in
                let mapped = FluidAudioASRInstallDiagnostics.mapProgress(progress)
                onProgress(FluidAudioASRInstallProgress(
                    fractionCompleted: max(0.6, mapped.fractionCompleted),
                    phase: mapped.phase
                ))
            }
        )
        return ParakeetEOUBackend(manager: manager)
    }

    func transcribe(
        file url: URL,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor
    ) async throws -> FluidAudioASRTranscriptionOutput {
        let prepared = try await resampler.prepareFile(at: url)
        return try await transcribe(
            audio: prepared,
            options: options,
            backend: backend,
            includeAlignmentWords: false
        )
    }

    func transcribe(
        audio: PreparedAudio,
        options _: TranscriptionOptions,
        backend: SpeechBackendDescriptor,
        includeAlignmentWords _: Bool
    ) async throws -> FluidAudioASRTranscriptionOutput {
        guard let manager else {
            throw FluidAudioASREngineError.noModelLoaded
        }

        let prepared = try FluidAudioASREngine.resampleTo16kMono(audio, using: resampler)

        guard !prepared.samples.isEmpty else {
            return FluidAudioASRTranscriptionOutput(
                transcript: Transcript(
                    segments: [],
                    language: SpeechLanguage(code: "en"),
                    duration: prepared.duration,
                    backend: backend
                )
            )
        }

        let session = ParakeetEOUNativeStreamingSession(manager: manager)
        await session.reset()

        let sliceSamples = 3_200 // 200ms @ 16 kHz
        var segments: [TranscriptSegment] = []
        var utteranceStart: TimeInterval = 0
        var offset = 0

        while offset < prepared.samples.count {
            try Task.checkCancellation()
            let end = min(offset + sliceSamples, prepared.samples.count)
            let slice = Array(prepared.samples[offset..<end])
            let step = try await session.process(samples: slice, sampleRate: 16_000)
            let currentTime = Double(end) / 16_000.0
            if let committed = step.committedText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !committed.isEmpty {
                segments.append(TranscriptSegment(
                    text: committed,
                    startTime: utteranceStart,
                    endTime: max(utteranceStart, currentTime)
                ))
                await session.reset()
                utteranceStart = currentTime
            }
            offset = end
        }

        if let tail = try await session.finish()?.trimmingCharacters(in: .whitespacesAndNewlines),
           !tail.isEmpty {
            segments.append(TranscriptSegment(
                text: tail,
                startTime: utteranceStart,
                endTime: max(utteranceStart, prepared.duration)
            ))
        }
        await session.reset()

        return FluidAudioASRTranscriptionOutput(
            transcript: Transcript(
                segments: segments,
                language: SpeechLanguage(code: "en"),
                duration: prepared.duration,
                backend: backend
            )
        )
    }

    func makeNativeStreamingSession(
        options _: StreamingTranscriptionOptions
    ) async throws -> (any FluidAudioNativeStreamingSession)? {
        guard let manager else {
            throw FluidAudioASREngineError.noModelLoaded
        }
        let session = ParakeetEOUNativeStreamingSession(manager: manager)
        await session.reset()
        return session
    }

    func unload() async {
        await manager?.cleanup()
        manager = nil
    }
}

@available(macOS 14.0, iOS 17.0, *)
private actor ParakeetEOUNativeStreamingSession: FluidAudioNativeStreamingSession {
    private final class CallbackCapture: @unchecked Sendable {
        private let lock = NSLock()
        private var partial: String?
        private var eou: String?

        func setPartial(_ text: String) {
            lock.lock()
            partial = text
            lock.unlock()
        }

        func setEOU(_ text: String) {
            lock.lock()
            eou = text
            lock.unlock()
        }

        func drain() -> FluidAudioNativeStreamingStep {
            lock.lock()
            let result = FluidAudioNativeStreamingStep(committedText: eou, partialText: partial)
            eou = nil
            partial = nil
            lock.unlock()
            return result
        }

        func clear() {
            lock.lock()
            partial = nil
            eou = nil
            lock.unlock()
        }
    }

    private let manager: StreamingEouAsrManager
    private let capture = CallbackCapture()
    private var callbacksInstalled = false

    init(manager: StreamingEouAsrManager) {
        self.manager = manager
    }

    private func installCallbacksIfNeeded() async {
        guard !callbacksInstalled else { return }
        callbacksInstalled = true
        let capture = self.capture
        await manager.setPartialCallback { text in
            capture.setPartial(text)
        }
        await manager.setEouCallback { text in
            capture.setEOU(text)
        }
    }

    func process(samples: [Float], sampleRate: Double) async throws -> FluidAudioNativeStreamingStep {
        guard !samples.isEmpty else {
            return FluidAudioNativeStreamingStep()
        }
        await installCallbacksIfNeeded()
        let buffer = try Self.makePCMFloatBuffer(samples: samples, sampleRate: sampleRate)
        _ = try await manager.process(audioBuffer: buffer)
        return capture.drain()
    }

    func finish() async throws -> String? {
        let text = try await manager.finish().trimmingCharacters(in: .whitespacesAndNewlines)
        capture.clear()
        return text.isEmpty ? nil : text
    }

    func reset() async {
        capture.clear()
        await manager.reset()
    }

    private static func makePCMFloatBuffer(samples: [Float], sampleRate: Double) throws -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ),
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(samples.count)
              ),
              let channel = buffer.floatChannelData?[0]
        else {
            throw FluidAudioASREngineError.inferenceFailed("Could not allocate 16 kHz mono Float32 buffer for Parakeet EOU.")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let baseAddress = source.baseAddress {
                channel.update(from: baseAddress, count: samples.count)
            }
        }
        return buffer
    }
}

@available(macOS 14.0, iOS 17.0, *)
private actor NemotronUnifiedBackend: FluidAudioASRLoadedBackend {
    nonisolated let modelID: FluidAudioASRModelID = .nemotronUnified
    private var manager: UnifiedAsrManager?
    private let resampler = AudioResampler16kMono(targetSampleRate: 16_000)

    private init(manager: UnifiedAsrManager) {
        self.manager = manager
    }

    static func load(
        configuration: FluidAudioASRConfiguration,
        installIfNeeded: Bool,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws -> NemotronUnifiedBackend {
        let family = UnifiedModelFamily.nemotronMultilingual(.auto)
        let modelDir = FluidAudioASREngine.resolvedNemotronUnifiedModelDirectory(configuration: configuration)
        let requiredFiles: Set<String> = [
            family.offlineEncoderFile(precision: configuration.unifiedEncoderPrecision),
            family.decoderFile,
            family.jointDecisionFile,
            family.vocab
        ]
        let exists = FluidAudioASREngine.modelArtifactsComplete(at: modelDir, requiredFiles: requiredFiles)
        if !exists && !installIfNeeded {
            throw FluidAudioASREngineError.modelAssetsMissing(
                "Nemotron Unified assets are not downloaded at \(modelDir.path)."
            )
        }

        let mlConfig = MLModelConfiguration()
        mlConfig.computeUnits = configuration.computeUnits

        let manager = UnifiedAsrManager(
            configuration: mlConfig,
            config: UnifiedConfig(family: family),
            encoderPrecision: configuration.unifiedEncoderPrecision
        )
        if !exists {
            try await FluidAudioASREngine.downloadAssets(
                for: .nemotronUnified,
                configuration: configuration,
                fractionScale: 1.0,
                onProgress: onProgress
            )
        }
        onProgress(FluidAudioASRInstallProgress(
            fractionCompleted: 0.6,
            phase: .compiling(modelName: "Nemotron Unified")
        ))
        try await manager.loadModels(from: modelDir)
        return NemotronUnifiedBackend(manager: manager)
    }

    func transcribe(
        file url: URL,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor
    ) async throws -> FluidAudioASRTranscriptionOutput {
        let prepared = try await resampler.prepareFile(at: url)
        return try await transcribe(
            audio: prepared,
            options: options,
            backend: backend,
            includeAlignmentWords: false
        )
    }

    func transcribe(
        audio: PreparedAudio,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor,
        includeAlignmentWords: Bool
    ) async throws -> FluidAudioASRTranscriptionOutput {
        guard let manager else {
            throw FluidAudioASREngineError.noModelLoaded
        }

        let prepared = try FluidAudioASREngine.resampleTo16kMono(audio, using: resampler)
        let speechLanguage = FluidAudioASREngine.normalizedLanguageCode(options.language).map { SpeechLanguage(code: $0) }
        guard !prepared.samples.isEmpty else {
            return FluidAudioASRTranscriptionOutput(
                transcript: Transcript(
                    segments: [],
                    language: speechLanguage,
                    duration: prepared.duration,
                    backend: backend
                )
            )
        }

        let result = try await manager.transcribeDetailed(prepared.samples)
        let decodedTokens: [FluidAudioDecodedToken] = (result.tokenTimings ?? []).map { timing in
            FluidAudioDecodedToken(
                text: timing.token,
                startTime: timing.startTime,
                endTime: timing.endTime,
                confidence: Double(timing.confidence)
            )
        }
        let words = FluidAudioTokenWordGrouping.transcriptWords(
            from: decodedTokens,
            clampingTo: prepared.duration
        )
        let segments = FluidAudioTokenWordGrouping.segments(
            from: words,
            fallbackText: result.text,
            duration: prepared.duration,
            fallbackConfidence: Double(result.confidence),
            includeWords: options.timestampMode == .words
        )
        let alignmentWords: [SpeechChunkStreamingPipeline.StreamingAlignmentWord] = includeAlignmentWords
            ? words.map { word in
                SpeechChunkStreamingPipeline.StreamingAlignmentWord(
                    text: word.text,
                    startTime: word.startTime,
                    endTime: word.endTime,
                    confidence: word.confidence
                )
            }
            : []

        return FluidAudioASRTranscriptionOutput(
            transcript: Transcript(
                segments: segments,
                language: speechLanguage,
                duration: prepared.duration,
                backend: backend
            ),
            alignmentWords: alignmentWords
        )
    }

    func makeNativeStreamingSession(
        options _: StreamingTranscriptionOptions
    ) async throws -> (any FluidAudioNativeStreamingSession)? {
        nil
    }

    func unload() async {
        await manager?.cleanup()
        manager = nil
    }
}

@available(macOS 14.0, iOS 17.0, *)
private actor SenseVoiceBackend: FluidAudioASRLoadedBackend {
    nonisolated let modelID: FluidAudioASRModelID = .senseVoice
    private var manager: SenseVoiceManager?
    private let resampler = AudioResampler16kMono(targetSampleRate: 16_000)

    private init(manager: SenseVoiceManager) {
        self.manager = manager
    }

    static func load(
        configuration: FluidAudioASRConfiguration,
        installIfNeeded: Bool,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws -> SenseVoiceBackend {
        let modelDir = FluidAudioASREngine.resolvedSenseVoiceModelDirectory(configuration: configuration)
        let exists = SenseVoiceModels.modelsExist(at: modelDir, precision: configuration.senseVoicePrecision)
        if !exists && !installIfNeeded {
            throw FluidAudioASREngineError.modelAssetsMissing(
                "SenseVoice assets are not downloaded at \(modelDir.path)."
            )
        }

        if !exists {
            try await FluidAudioASREngine.downloadAssets(
                for: .senseVoice,
                configuration: configuration,
                fractionScale: 1.0,
                onProgress: onProgress
            )
        }
        onProgress(FluidAudioASRInstallProgress(
            fractionCompleted: 0.6,
            phase: .compiling(modelName: "SenseVoice Small")
        ))
        let models = try SenseVoiceModels.load(from: modelDir, precision: configuration.senseVoicePrecision)

        return SenseVoiceBackend(manager: SenseVoiceManager(models: models))
    }

    func transcribe(
        file url: URL,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor
    ) async throws -> FluidAudioASRTranscriptionOutput {
        let prepared = try await resampler.prepareFile(at: url)
        return try await transcribe(
            audio: prepared,
            options: options,
            backend: backend,
            includeAlignmentWords: false
        )
    }

    func transcribe(
        audio: PreparedAudio,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor,
        includeAlignmentWords _: Bool
    ) async throws -> FluidAudioASRTranscriptionOutput {
        guard let manager else {
            throw FluidAudioASREngineError.noModelLoaded
        }

        let prepared = try FluidAudioASREngine.resampleTo16kMono(audio, using: resampler)
        let requestedLanguage = FluidAudioASREngine.normalizedLanguageCode(options.language).map { SpeechLanguage(code: $0) }
        guard !prepared.samples.isEmpty else {
            return FluidAudioASRTranscriptionOutput(
                transcript: Transcript(
                    segments: [],
                    language: requestedLanguage,
                    duration: prepared.duration,
                    backend: backend
                )
            )
        }

        let windows = FluidAudioTokenWordGrouping.chunkAudioForWindowedModel(
            samples: prepared.samples,
            sampleRate: prepared.sampleRate,
            maximumWindowSeconds: 90.0
        )

        var segments: [TranscriptSegment] = []
        segments.reserveCapacity(windows.count)
        var detectedLanguage: SpeechLanguage?

        for window in windows {
            try Task.checkCancellation()
            let detailed = try await manager.transcribeDetailed(audio: window.samples)
            if detectedLanguage == nil,
               let lang = detailed.language,
               lang != "nospeech",
               !lang.isEmpty {
                detectedLanguage = SpeechLanguage(code: lang)
            }
            let text = detailed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                segments.append(TranscriptSegment(
                    text: text,
                    startTime: window.startTime,
                    endTime: max(window.startTime, window.endTime)
                ))
            }
        }

        return FluidAudioASRTranscriptionOutput(
            transcript: Transcript(
                segments: segments,
                language: requestedLanguage ?? detectedLanguage,
                duration: prepared.duration,
                backend: backend
            )
        )
    }

    func makeNativeStreamingSession(
        options _: StreamingTranscriptionOptions
    ) async throws -> (any FluidAudioNativeStreamingSession)? {
        nil
    }

    func unload() async {
        manager = nil
    }
}

@available(macOS 14.0, iOS 17.0, *)
private actor CohereTranscribeBackend: FluidAudioASRLoadedBackend {
    nonisolated let modelID: FluidAudioASRModelID
    private let cohereModel: CohereAsrConfig.Model
    private let transcriptMode: CohereAsrConfig.TranscriptMode
    private var pipeline: CoherePipeline?
    private var loadedModels: CoherePipeline.LoadedModels?
    private let resampler = AudioResampler16kMono(targetSampleRate: 16_000)

    private init(
        modelID: FluidAudioASRModelID,
        cohereModel: CohereAsrConfig.Model,
        transcriptMode: CohereAsrConfig.TranscriptMode,
        pipeline: CoherePipeline,
        loadedModels: CoherePipeline.LoadedModels
    ) {
        self.modelID = modelID
        self.cohereModel = cohereModel
        self.transcriptMode = transcriptMode
        self.pipeline = pipeline
        self.loadedModels = loadedModels
    }

    static func load(
        modelID: FluidAudioASRModelID,
        cohereModel: CohereAsrConfig.Model,
        configuration: FluidAudioASRConfiguration,
        installIfNeeded: Bool,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws -> CohereTranscribeBackend {
        let modelDir = FluidAudioASREngine.resolvedCohereModelDirectory(
            model: cohereModel,
            configuration: configuration
        )
        let exists = FluidAudioASREngine.modelArtifactsComplete(
            at: modelDir,
            requiredFiles: ModelNames.CohereTranscribe.requiredModels
        )
        if !exists && !installIfNeeded {
            throw FluidAudioASREngineError.modelAssetsMissing(
                "Cohere Transcribe \(cohereModel.rawValue) assets are not downloaded at \(modelDir.path)."
            )
        }

        if !exists {
            try await FluidAudioASREngine.downloadAssets(
                for: modelID,
                configuration: configuration,
                fractionScale: 1.0,
                onProgress: onProgress
            )
        }

        onProgress(FluidAudioASRInstallProgress(
            fractionCompleted: 0.6,
            phase: .compiling(modelName: FluidAudioASRModelCatalog.descriptor(for: modelID).displayName)
        ))
        // Leave computeUnits nil so FluidAudio uses its memory-safe ANE defaults
        // (.cpuAndNeuralEngine) rather than placing the large Conformer encoder on GPU.
        let loadedModels = try await CoherePipeline.loadModels(
            encoderDir: modelDir,
            decoderDir: modelDir,
            vocabDir: modelDir,
            model: cohereModel,
            decoderVariant: .v3,
            computeUnits: nil
        )
        return CohereTranscribeBackend(
            modelID: modelID,
            cohereModel: cohereModel,
            transcriptMode: configuration.cohereTranscriptMode,
            pipeline: CoherePipeline(),
            loadedModels: loadedModels
        )
    }

    func transcribe(
        file url: URL,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor
    ) async throws -> FluidAudioASRTranscriptionOutput {
        let prepared = try await resampler.prepareFile(at: url)
        return try await transcribe(
            audio: prepared,
            options: options,
            backend: backend,
            includeAlignmentWords: false
        )
    }

    func transcribe(
        audio: PreparedAudio,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor,
        includeAlignmentWords _: Bool
    ) async throws -> FluidAudioASRTranscriptionOutput {
        guard let pipeline, let loadedModels else {
            throw FluidAudioASREngineError.noModelLoaded
        }

        let prepared = try FluidAudioASREngine.resampleTo16kMono(audio, using: resampler)
        let normalizedCode = FluidAudioASREngine.normalizedLanguageCode(options.language)
        let cohereLanguage = normalizedCode.flatMap { CohereAsrConfig.Language(rawValue: $0) }
        let speechLanguage = (cohereLanguage?.rawValue ?? normalizedCode).map { SpeechLanguage(code: $0) }

        guard !prepared.samples.isEmpty else {
            return FluidAudioASRTranscriptionOutput(
                transcript: Transcript(
                    segments: [],
                    language: speechLanguage,
                    duration: prepared.duration,
                    backend: backend
                )
            )
        }

        let result = try await pipeline.transcribeLong(
            audio: prepared.samples,
            models: loadedModels,
            language: cohereLanguage,
            transcriptMode: transcriptMode,
            chunking: .automatic,
            skipSilentWindows: true
        )

        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let segments: [TranscriptSegment] = text.isEmpty
            ? []
            : [
                TranscriptSegment(
                    text: text,
                    startTime: 0,
                    endTime: max(0, prepared.duration)
                )
            ]

        return FluidAudioASRTranscriptionOutput(
            transcript: Transcript(
                segments: segments,
                language: speechLanguage,
                duration: prepared.duration,
                backend: backend
            )
        )
    }

    func makeNativeStreamingSession(
        options _: StreamingTranscriptionOptions
    ) async throws -> (any FluidAudioNativeStreamingSession)? {
        nil
    }

    func unload() async {
        pipeline = nil
        loadedModels = nil
    }
}

@available(macOS 14.0, iOS 17.0, *)
private actor NemotronTranscribeLiteBackend: FluidAudioASRLoadedBackend {
    nonisolated let modelID: FluidAudioASRModelID = .nemotronTranscribeLite
    private var manager: NemotronTranscribeLiteManager?
    private let resampler = AudioResampler16kMono(targetSampleRate: 16_000)

    private init(manager: NemotronTranscribeLiteManager) {
        self.manager = manager
    }

    static func load(
        configuration: FluidAudioASRConfiguration,
        installIfNeeded: Bool,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws -> NemotronTranscribeLiteBackend {
        guard #available(macOS 15.0, iOS 18.0, *) else {
            throw FluidAudioASREngineError.unavailable(
                .unavailable(.operatingSystemUnavailable),
                detail: "Nemotron 3.5 Transcribe Lite requires macOS 15 / iOS 18 or newer."
            )
        }

        let modelDir = FluidAudioASREngine.resolvedNemotronTranscribeLiteModelDirectory(configuration: configuration)
        let exists = FluidAudioASREngine.modelArtifactsComplete(
            at: modelDir,
            requiredFiles: ModelNames.NemotronTranscribeLite.requiredModels
        )
        if !exists && !installIfNeeded {
            throw FluidAudioASREngineError.modelAssetsMissing(
                "Nemotron 3.5 Transcribe Lite assets are not downloaded at \(modelDir.path)."
            )
        }

        // NemotronTranscribeLiteModels recommends .cpuAndGPU on Apple silicon (~2.5x faster than ANE).
        let computeUnits: MLComputeUnits = configuration.computeUnits == .all
            ? .cpuAndGPU
            : configuration.computeUnits

        if !exists {
            try await FluidAudioASREngine.downloadAssets(
                for: .nemotronTranscribeLite,
                configuration: configuration,
                fractionScale: 1.0,
                onProgress: onProgress
            )
        }
        onProgress(FluidAudioASRInstallProgress(
            fractionCompleted: 0.6,
            phase: .compiling(modelName: "Nemotron 3.5 Transcribe Lite")
        ))
        let models = try NemotronTranscribeLiteModels.load(from: modelDir, computeUnits: computeUnits)

        return NemotronTranscribeLiteBackend(manager: NemotronTranscribeLiteManager(models: models))
    }

    func transcribe(
        file url: URL,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor
    ) async throws -> FluidAudioASRTranscriptionOutput {
        let prepared = try await resampler.prepareFile(at: url)
        return try await transcribe(
            audio: prepared,
            options: options,
            backend: backend,
            includeAlignmentWords: false
        )
    }

    func transcribe(
        audio: PreparedAudio,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor,
        includeAlignmentWords: Bool
    ) async throws -> FluidAudioASRTranscriptionOutput {
        guard let manager else {
            throw FluidAudioASREngineError.noModelLoaded
        }

        let prepared = try FluidAudioASREngine.resampleTo16kMono(audio, using: resampler)
        let speechLanguage = FluidAudioASREngine.normalizedLanguageCode(options.language).map { SpeechLanguage(code: $0) }
        guard !prepared.samples.isEmpty else {
            return FluidAudioASRTranscriptionOutput(
                transcript: Transcript(
                    segments: [],
                    language: speechLanguage,
                    duration: prepared.duration,
                    backend: backend
                )
            )
        }

        let result = try await manager.transcribe(audio: prepared.samples)
        let clampedDuration = max(0, prepared.duration)
        let words: [TranscriptWord] = result.words.enumerated().compactMap { index, word in
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let start = min(clampedDuration, max(0, word.start))
            let nextStart = index + 1 < result.words.count ? result.words[index + 1].start : clampedDuration
            let end = min(clampedDuration, max(start, nextStart))
            return TranscriptWord(text: text, startTime: start, endTime: end)
        }

        let segments = FluidAudioTokenWordGrouping.segments(
            from: words,
            fallbackText: result.text,
            duration: clampedDuration,
            fallbackConfidence: nil,
            includeWords: options.timestampMode == .words
        )
        let alignmentWords: [SpeechChunkStreamingPipeline.StreamingAlignmentWord] = includeAlignmentWords
            ? words.map { word in
                SpeechChunkStreamingPipeline.StreamingAlignmentWord(
                    text: word.text,
                    startTime: word.startTime,
                    endTime: word.endTime,
                    confidence: word.confidence
                )
            }
            : []

        return FluidAudioASRTranscriptionOutput(
            transcript: Transcript(
                segments: segments,
                language: speechLanguage,
                duration: prepared.duration,
                backend: backend
            ),
            alignmentWords: alignmentWords
        )
    }

    func makeNativeStreamingSession(
        options _: StreamingTranscriptionOptions
    ) async throws -> (any FluidAudioNativeStreamingSession)? {
        nil
    }

    func unload() async {
        manager = nil
    }
}
