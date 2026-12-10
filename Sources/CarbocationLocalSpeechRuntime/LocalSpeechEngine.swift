import CarbocationAppleSpeechRuntime
import CarbocationFluidAudioASRRuntime
import CarbocationLocalSpeech
import CarbocationWhisperRuntime
import Foundation

public struct SpeechLoadOptions: Hashable, Sendable {
    public var locale: Locale
    public var preload: Bool
    public var installSystemAssetsIfNeeded: Bool
    public var installFluidAudioAssetsIfNeeded: Bool?
    public var fluidAudioModelsDirectory: URL?

    public init(
        locale: Locale = .current,
        preload: Bool = true,
        installSystemAssetsIfNeeded: Bool = false,
        installFluidAudioAssetsIfNeeded: Bool? = nil,
        fluidAudioModelsDirectory: URL? = nil
    ) {
        self.locale = locale
        self.preload = preload
        self.installSystemAssetsIfNeeded = installSystemAssetsIfNeeded
        self.installFluidAudioAssetsIfNeeded = installFluidAudioAssetsIfNeeded
        self.fluidAudioModelsDirectory = fluidAudioModelsDirectory
    }
}

public struct LocalSpeechLoadedModelInfo: Hashable, Sendable {
    public var selection: SpeechModelSelection
    public var displayName: String
    public var backend: SpeechBackendDescriptor
    public var capabilities: SpeechModelCapabilities

    public init(
        selection: SpeechModelSelection,
        displayName: String,
        backend: SpeechBackendDescriptor,
        capabilities: SpeechModelCapabilities
    ) {
        self.selection = selection
        self.displayName = displayName
        self.backend = backend
        self.capabilities = capabilities
    }
}

public struct LocalSpeechLoadPlan: Hashable, Sendable {
    public var selection: SpeechModelSelection
    public var displayName: String
    public var capabilities: SpeechModelCapabilities
    public var availability: SpeechProviderAvailability

    public init(
        selection: SpeechModelSelection,
        displayName: String,
        capabilities: SpeechModelCapabilities,
        availability: SpeechProviderAvailability
    ) {
        self.selection = selection
        self.displayName = displayName
        self.capabilities = capabilities
        self.availability = availability
    }
}

public enum LocalSpeechEngineError: Error, LocalizedError, Sendable {
    case invalidSelection(String)
    case installedModelNotFound(UUID)
    case noSelectionLoaded
    case unavailableSystemModel(SpeechSystemModelID)
    case unsupportedFeature(String)
    case providerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSelection(let value):
            return "Selected speech model identifier is not valid: \(value)"
        case .installedModelNotFound(let id):
            return "Installed speech model was not found: \(id.uuidString)"
        case .noSelectionLoaded:
            return "No speech model selection is loaded."
        case .unavailableSystemModel(let id):
            return "System speech model is unavailable: \(id.rawValue)"
        case .unsupportedFeature(let detail):
            return "Unsupported speech feature: \(detail)"
        case .providerFailed(let detail):
            return "Speech provider failed: \(detail)"
        }
    }
}

public actor LocalSpeechEngine: CarbocationLocalSpeech.SpeechTranscriber {
    public static let shared = LocalSpeechEngine()

    private let whisperEngine: WhisperEngine
    private let appleSpeechEngine: AppleSpeechEngine
    private let fluidAudioASREngine: FluidAudioASREngine
    private var loadedInfo: LocalSpeechLoadedModelInfo?
    private var registeredDiarizer: (any SpeakerDiarizer)?
    private var registeredStreamingDiarizer: (any StreamingSpeakerDiarizer)?

    public init(
        whisperEngine: WhisperEngine = WhisperEngine(),
        appleSpeechEngine: AppleSpeechEngine = AppleSpeechEngine(),
        fluidAudioASREngine: FluidAudioASREngine = FluidAudioASREngine()
    ) {
        self.whisperEngine = whisperEngine
        self.appleSpeechEngine = appleSpeechEngine
        self.fluidAudioASREngine = fluidAudioASREngine
    }

    public func registerDiarizer(_ diarizer: any SpeakerDiarizer) {
        registeredDiarizer = diarizer
    }

    public func registerStreamingDiarizer(_ diarizer: any StreamingSpeakerDiarizer) {
        registeredStreamingDiarizer = diarizer
    }

    public func activeDiarizer() -> (any SpeakerDiarizer)? {
        registeredDiarizer
    }

    public func activeStreamingDiarizer() -> (any StreamingSpeakerDiarizer)? {
        registeredStreamingDiarizer
    }

    public func makeAnalyzer() -> LocalSpeechAnalyzer {
        LocalSpeechAnalyzer(
            transcriber: self,
            diarizer: registeredDiarizer,
            streamingDiarizer: registeredStreamingDiarizer
        )
    }

    public nonisolated static func systemModelOptions(locale: Locale) async -> [SpeechSystemModelOption] {
        await AppleSpeechEngine.systemModelOption(locale: locale).map { [$0] } ?? []
    }

    public nonisolated static func fluidAudioModelOptions(
        configuration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()
    ) -> [SpeechSystemModelOption] {
        FluidAudioASREngine.modelOptions(configuration: configuration)
    }

    public nonisolated static func fluidAudioModelsDirectory(
        configuration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()
    ) -> URL {
        FluidAudioASREngine.defaultModelsRootDirectory(configuration: configuration)
    }

    public nonisolated static func providerModelOptions(
        locale: Locale,
        fluidAudioConfiguration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()
    ) async -> [SpeechSystemModelOption] {
        let system = await systemModelOptions(locale: locale)
        let fluidAudio = fluidAudioModelOptions(configuration: fluidAudioConfiguration)
        return system + fluidAudio
    }

    public nonisolated static func selection(from storageValue: String) throws -> SpeechModelSelection {
        guard let selection = SpeechModelSelection(storageValue: storageValue) else {
            throw LocalSpeechEngineError.invalidSelection(storageValue)
        }
        return selection
    }

    public nonisolated static func loadPlan(
        from storageValue: String,
        in library: SpeechModelLibrary,
        locale: Locale = .current,
        refreshingLibrary: Bool = true,
        fluidAudioConfiguration: FluidAudioASRConfiguration = FluidAudioASRConfiguration()
    ) async -> LocalSpeechLoadPlan? {
        guard let selection = SpeechModelSelection(storageValue: storageValue) else {
            return nil
        }

        switch selection {
        case .installed(let id):
            guard let model = await library.resolveInstalledModel(id: id, refreshing: refreshingLibrary) else {
                return nil
            }
            return LocalSpeechLoadPlan(
                selection: selection,
                displayName: model.displayName,
                capabilities: model.capabilities,
                availability: .available
            )
        case .system:
            guard let option = await systemModelOptions(locale: locale).first(where: { $0.selection == selection }),
                  option.availability.isLoadPlannable
            else {
                return nil
            }
            return LocalSpeechLoadPlan(
                selection: option.selection,
                displayName: option.displayName,
                capabilities: option.capabilities,
                availability: option.availability
            )
        case .fluidAudio(let id):
            guard let option = FluidAudioASREngine.modelOption(for: id, configuration: fluidAudioConfiguration),
                  option.availability.isLoadPlannable
            else {
                return nil
            }
            return LocalSpeechLoadPlan(
                selection: option.selection,
                displayName: option.displayName,
                capabilities: option.capabilities,
                availability: option.availability
            )
        }
    }

    public nonisolated static func capabilities(
        for selection: SpeechModelSelection,
        in library: SpeechModelLibrary?
    ) async -> SpeechModelCapabilities {
        switch selection {
        case .installed(let id):
            guard let library else { return .whisperCppDefault }
            let model = await library.model(id: id)
            return model?.capabilities ?? .whisperCppDefault
        case .system(.appleSpeech):
            return .appleSpeechDefault
        case .fluidAudio(let id):
            return FluidAudioASRModelCatalog.descriptor(for: id).capabilities
        }
    }

    @discardableResult
    public func load(
        selection: SpeechModelSelection,
        from library: SpeechModelLibrary,
        options: SpeechLoadOptions = SpeechLoadOptions(),
        onProgress: (@Sendable (SpeechProviderInstallProgress) -> Void)? = nil
    ) async throws -> LocalSpeechLoadedModelInfo {
        switch selection {
        case .installed(let id):
            let model = await library.model(id: id)
            let root = library.root
            guard let model else {
                throw LocalSpeechEngineError.installedModelNotFound(id)
            }
            onProgress?(SpeechProviderInstallProgress(
                selection: selection,
                displayName: model.displayName,
                fractionCompleted: 0.2,
                phase: .loading
            ))
            await fluidAudioASREngine.unload()
            let loaded = try await whisperEngine.load(
                model: model,
                from: root,
                configuration: WhisperLoadConfiguration(
                    language: options.locale.language.languageCode?.identifier,
                    useCoreML: model.assets.contains { $0.role == .coreMLEncoder }
                )
            )
            if options.preload {
                try await whisperEngine.preload()
            }
            let info = LocalSpeechLoadedModelInfo(
                selection: selection,
                displayName: loaded.displayName ?? URL(fileURLWithPath: loaded.modelPath).lastPathComponent,
                backend: loaded.backend,
                capabilities: loaded.capabilities
            )
            loadedInfo = info
            onProgress?(SpeechProviderInstallProgress(
                selection: selection,
                displayName: info.displayName,
                fractionCompleted: 1,
                phase: .finished
            ))
            return info
        case .system(.appleSpeech):
            do {
                onProgress?(SpeechProviderInstallProgress(
                    selection: selection,
                    displayName: AppleSpeechEngine.displayName,
                    fractionCompleted: 0.25,
                    phase: .loading
                ))
                try await appleSpeechEngine.prepare(
                    locale: options.locale,
                    installAssetsIfNeeded: options.installSystemAssetsIfNeeded
                )
                await whisperEngine.unload()
                await fluidAudioASREngine.unload()
                let info = LocalSpeechLoadedModelInfo(
                    selection: selection,
                    displayName: AppleSpeechEngine.displayName,
                    backend: SpeechBackendDescriptor(
                        kind: .appleSpeech,
                        displayName: AppleSpeechEngine.displayName,
                        selection: selection
                    ),
                    capabilities: .appleSpeechDefault
                )
                loadedInfo = info
                onProgress?(SpeechProviderInstallProgress(
                    selection: selection,
                    displayName: info.displayName,
                    fractionCompleted: 1,
                    phase: .finished
                ))
                return info
            } catch {
                throw LocalSpeechEngineError.unavailableSystemModel(.appleSpeech)
            }
        case .fluidAudio(let id):
            do {
                await whisperEngine.unload()
                let customConfiguration: FluidAudioASRConfiguration? = options.fluidAudioModelsDirectory.map {
                    FluidAudioASRConfiguration(modelsDirectory: $0)
                }
                let loaded = try await fluidAudioASREngine.load(
                    model: id,
                    configuration: customConfiguration,
                    installIfNeeded: options.installFluidAudioAssetsIfNeeded ?? options.installSystemAssetsIfNeeded,
                    onProgress: { progress in
                        onProgress?(progress.providerInstallProgress(model: id))
                    }
                )
                let info = LocalSpeechLoadedModelInfo(
                    selection: selection,
                    displayName: loaded.displayName,
                    backend: loaded.backend,
                    capabilities: loaded.capabilities
                )
                loadedInfo = info
                return info
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            }
        }
    }

    public func installFluidAudioModel(
        _ model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration? = nil,
        onProgress: @escaping @Sendable (SpeechProviderInstallProgress) -> Void = { _ in }
    ) async throws {
        do {
            try await fluidAudioASREngine.install(
                model: model,
                configuration: configuration,
                onProgress: { progress in
                    onProgress(progress.providerInstallProgress(model: model))
                }
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
        }
    }

    public func deleteFluidAudioModel(
        _ model: FluidAudioASRModelID,
        configuration: FluidAudioASRConfiguration? = nil
    ) async throws {
        if loadedInfo?.selection == .fluidAudio(model) {
            loadedInfo = nil
        }
        try await fluidAudioASREngine.deleteCachedModel(model, configuration: configuration)
    }

    public func unload() async {
        loadedInfo = nil
        await whisperEngine.unload()
        await fluidAudioASREngine.unload()
        try? await unloadDiarizers()
    }

    public func unloadDiarizers() async throws {
        if let registeredDiarizer = registeredDiarizer as? any DiarizationModelLifecycle {
            try await registeredDiarizer.unloadModels()
        }
        if let registeredStreamingDiarizer = registeredStreamingDiarizer as? any DiarizationModelLifecycle {
            try await registeredStreamingDiarizer.unloadModels()
        }
    }

    public func currentSelection() -> SpeechModelSelection? {
        loadedInfo?.selection
    }

    public func currentLoadedModelInfo() -> LocalSpeechLoadedModelInfo? {
        loadedInfo
    }

    public func transcribe(file url: URL, options: TranscriptionOptions) async throws -> Transcript {
        guard let loadedInfo else {
            throw LocalSpeechEngineError.noSelectionLoaded
        }
        switch loadedInfo.selection {
        case .installed:
            do {
                return try await whisperEngine.transcribe(file: url, options: options)
            } catch {
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            }
        case .system(.appleSpeech):
            do {
                return try await appleSpeechEngine.transcribe(file: url, options: options)
            } catch let error as AppleSpeechEngineError {
                if case .unsupportedFeatures(let features) = error {
                    throw LocalSpeechEngineError.unsupportedFeature(features.map(\.rawValue).sorted().joined(separator: ", "))
                }
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            } catch {
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            }
        case .fluidAudio:
            do {
                return try await fluidAudioASREngine.transcribe(file: url, options: options)
            } catch let error as FluidAudioASREngineError {
                if case .unsupportedFeatures(let features) = error {
                    throw LocalSpeechEngineError.unsupportedFeature(features.map(\.rawValue).sorted().joined(separator: ", "))
                }
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            } catch {
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            }
        }
    }

    public func transcribe(audio: PreparedAudio, options: TranscriptionOptions) async throws -> Transcript {
        guard let loadedInfo else {
            throw LocalSpeechEngineError.noSelectionLoaded
        }
        switch loadedInfo.selection {
        case .installed:
            do {
                return try await whisperEngine.transcribe(audio: audio, options: options)
            } catch {
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            }
        case .system(.appleSpeech):
            do {
                return try await appleSpeechEngine.transcribe(audio: audio, options: options)
            } catch let error as AppleSpeechEngineError {
                if case .unsupportedFeatures(let features) = error {
                    throw LocalSpeechEngineError.unsupportedFeature(features.map(\.rawValue).sorted().joined(separator: ", "))
                }
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            } catch {
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            }
        case .fluidAudio:
            do {
                return try await fluidAudioASREngine.transcribe(audio: audio, options: options)
            } catch let error as FluidAudioASREngineError {
                if case .unsupportedFeatures(let features) = error {
                    throw LocalSpeechEngineError.unsupportedFeature(features.map(\.rawValue).sorted().joined(separator: ", "))
                }
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            } catch {
                throw LocalSpeechEngineError.providerFailed(error.localizedDescription)
            }
        }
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
        guard let loadedInfo else {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: LocalSpeechEngineError.noSelectionLoaded)
            }
        }

        switch loadedInfo.selection {
        case .installed:
            return AsyncThrowingStream { continuation in
                let task = Task {
                    let providerStream = whisperEngine.stream(audio: audio, options: options)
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
        case .system(.appleSpeech):
            return AsyncThrowingStream { continuation in
                let task = Task {
                    let providerStream = appleSpeechEngine.stream(audio: audio, options: options)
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
        case .fluidAudio:
            return AsyncThrowingStream { continuation in
                let task = Task {
                    let providerStream = fluidAudioASREngine.stream(audio: audio, options: options)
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
    }
}

private extension SpeechProviderAvailability {
    var isLoadPlannable: Bool {
        switch self {
        case .available, .unavailable(.assetDownloadRequired):
            return true
        case .unavailable:
            return false
        }
    }
}
