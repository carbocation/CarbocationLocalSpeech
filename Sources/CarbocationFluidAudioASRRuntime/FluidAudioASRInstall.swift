import CarbocationLocalSpeech
import FluidAudio
import Foundation

#if canImport(Darwin)
import Dispatch
#endif

public enum FluidAudioASRInstallPhase: Hashable, Sendable {
    case starting(FluidAudioASRModelID)
    case listing
    case downloading(completedFiles: Int, totalFiles: Int)
    case compiling(modelName: String)
    case finished(FluidAudioASRModelID)
}

public struct FluidAudioASRInstallProgress: Hashable, Sendable {
    public var fractionCompleted: Double
    public var phase: FluidAudioASRInstallPhase

    public init(fractionCompleted: Double, phase: FluidAudioASRInstallPhase) {
        self.fractionCompleted = min(1, max(0, fractionCompleted))
        self.phase = phase
    }

    public func providerInstallProgress(
        model: FluidAudioASRModelID? = nil
    ) -> SpeechProviderInstallProgress {
        let resolvedModel: FluidAudioASRModelID?
        let mappedPhase: SpeechProviderInstallPhase
        switch phase {
        case .starting(let phaseModel):
            resolvedModel = model ?? phaseModel
            mappedPhase = .starting
        case .listing:
            resolvedModel = model
            mappedPhase = .listing
        case .downloading(let completedFiles, let totalFiles):
            resolvedModel = model
            mappedPhase = .downloading(completedFiles: completedFiles, totalFiles: totalFiles)
        case .compiling(let modelName):
            resolvedModel = model
            mappedPhase = .compiling(modelName: modelName)
        case .finished(let phaseModel):
            resolvedModel = model ?? phaseModel
            mappedPhase = .finished
        }

        let descriptor = resolvedModel.map { FluidAudioASRModelCatalog.descriptor(for: $0) }
        return SpeechProviderInstallProgress(
            selection: resolvedModel.map { .fluidAudio($0) },
            displayName: descriptor?.displayName,
            fractionCompleted: fractionCompleted,
            phase: mappedPhase
        )
    }
}

public enum FluidAudioASRMemoryPressurePolicy: String, Codable, Hashable, Sendable {
    case disabled
    case evictWhenIdle
}

internal enum FluidAudioASRMemoryPressureEvent: Sendable {
    case warning
}

internal final class FluidAudioASRMemoryPressureMonitor: @unchecked Sendable {
#if canImport(Darwin)
    private let source: DispatchSourceMemoryPressure

    init(handler: @escaping @Sendable (FluidAudioASRMemoryPressureEvent) -> Void) {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue(label: "CarbocationFluidAudioASRRuntime.MemoryPressure")
        )
        self.source = source
        source.setEventHandler {
            handler(.warning)
        }
        source.resume()
    }

    deinit {
        source.cancel()
    }
#else
    init(handler: @escaping @Sendable (FluidAudioASRMemoryPressureEvent) -> Void) {
        _ = handler
    }
#endif
}

internal enum FluidAudioASRInstallFailureKind: Sendable {
    case downloadFailed
    case lowDiskSpace
    case compilationFailed
    case compilationTimeout
    case modelAssetsMissing
}

internal enum FluidAudioASRInstallDiagnostics {
    static func mapProgress(_ progress: DownloadProgress) -> FluidAudioASRInstallProgress {
        let phase: FluidAudioASRInstallPhase
        switch progress.phase {
        case .listing:
            phase = .listing
        case .downloading(let completedFiles, let totalFiles):
            phase = .downloading(completedFiles: completedFiles, totalFiles: totalFiles)
        case .compiling(let modelName):
            phase = .compiling(modelName: modelName)
        }
        return FluidAudioASRInstallProgress(
            fractionCompleted: progress.fractionCompleted,
            phase: phase
        )
    }

    static func classify(_ error: Error) -> (FluidAudioASRInstallFailureKind, String) {
        let detail = diagnosticDetail(for: error)
        let lowercased = detail.lowercased()

        if containsLowDiskSpace(error) || containsAny(lowercased, ["no space left", "disk full", "out of space"]) {
            return (.lowDiskSpace, detail)
        }

        if containsAny(lowercased, ["timed out", "timeout"]),
           containsAny(lowercased, ["compile", "compiling", "coreml", "mlmodel"]) {
            return (.compilationTimeout, detail)
        }

        if containsAny(lowercased, ["compile", "compiling", "coreml", "mlmodel", "model path is not a directory"]) {
            return (.compilationFailed, detail)
        }

        if containsAny(lowercased, [
            "download",
            "hugging face",
            "huggingface",
            "rate limit",
            "http",
            "network",
            "offline",
            "internet",
            "cannot connect",
            "connection",
            "not connected"
        ]) {
            return (.downloadFailed, detail)
        }

        return (.modelAssetsMissing, detail)
    }

    private static func containsAny(_ value: String, _ needles: [String]) -> Bool {
        needles.contains { value.contains($0) }
    }

    private static func diagnosticDetail(for error: Error) -> String {
        let nsError = error as NSError
        var details = [error.localizedDescription]
        if let failureReason = nsError.localizedFailureReason {
            details.append(failureReason)
        }
        if let recoverySuggestion = nsError.localizedRecoverySuggestion {
            details.append(recoverySuggestion)
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            details.append(diagnosticDetail(for: underlying))
        }
        return details
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func containsLowDiskSpace(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == 28 {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return containsLowDiskSpace(underlying)
        }
        return false
    }
}
