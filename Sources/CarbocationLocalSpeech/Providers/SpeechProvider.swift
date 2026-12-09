import Foundation

public enum SpeechSystemModelID: String, Codable, Hashable, Sendable {
    case appleSpeech = "system.apple-speech"
}

public enum FluidAudioASRModelID: String, Codable, Hashable, Sendable, CaseIterable {
    case parakeetTDTv3 = "asr.fluid-audio.parakeet-tdt-v3"
    case parakeetTDTv2 = "asr.fluid-audio.parakeet-tdt-v2"
    case parakeetEOU = "asr.fluid-audio.parakeet-eou"
    case nemotronUnified = "asr.fluid-audio.nemotron-unified"
    case nemotronTranscribeLite = "asr.fluid-audio.nemotron-3.5-transcribe-lite"
    case cohereTranscribe2Nano = "asr.fluid-audio.cohere-transcribe-2-nano"
    case cohereTranscribe2 = "asr.fluid-audio.cohere-transcribe-2"
    case senseVoice = "asr.fluid-audio.sensevoice-small"
}

public enum SpeechModelSelection: Codable, Hashable, Sendable {
    case installed(UUID)
    case system(SpeechSystemModelID)
    case fluidAudio(FluidAudioASRModelID)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let selection = SpeechModelSelection(storageValue: value) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid speech model selection: \(value)"
            )
        }
        self = selection
    }

    public init?(storageValue: String) {
        if let systemModel = SpeechSystemModelID(rawValue: storageValue) {
            self = .system(systemModel)
            return
        }
        if let fluidAudioModel = FluidAudioASRModelID(rawValue: storageValue) {
            self = .fluidAudio(fluidAudioModel)
            return
        }
        guard let uuid = UUID(uuidString: storageValue) else {
            return nil
        }
        self = .installed(uuid)
    }

    public var storageValue: String {
        switch self {
        case .installed(let id):
            return id.uuidString
        case .system(let id):
            return id.rawValue
        case .fluidAudio(let id):
            return id.rawValue
        }
    }

    public var fluidAudioID: FluidAudioASRModelID? {
        if case .fluidAudio(let id) = self {
            return id
        }
        return nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storageValue)
    }
}

public enum SpeechProviderKind: String, Codable, Hashable, Sendable {
    case whisperCpp
    case appleSpeech
    case whisperKit
    case fluidAudio
    case mock
}

public enum SpeechProviderUnavailableReason: String, Codable, Hashable, Sendable {
    case sdkUnavailable
    case operatingSystemUnavailable
    case speechRecognitionDenied
    case localeUnsupported
    case assetDownloadRequired
    case assetNotReady
    case deviceNotEligible
    case unknown

    public var displayMessage: String {
        switch self {
        case .sdkUnavailable:
            return "This app was built without the required Speech SDK."
        case .operatingSystemUnavailable:
            return "Apple Speech requires macOS 26 or iOS 26 or newer."
        case .speechRecognitionDenied:
            return "Speech recognition permission is denied."
        case .localeUnsupported:
            return "Speech recognition is not available for this locale."
        case .assetDownloadRequired:
            return "Speech recognition assets need to be installed."
        case .assetNotReady:
            return "Speech recognition assets are not ready yet."
        case .deviceNotEligible:
            return "This device does not support the requested speech provider."
        case .unknown:
            return "The speech provider is not available."
        }
    }
}

public enum SpeechProviderAvailability: Hashable, Sendable {
    case available
    case unavailable(SpeechProviderUnavailableReason)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var unavailableReason: SpeechProviderUnavailableReason? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }

    public var shouldOfferModelOption: Bool {
        switch self {
        case .available:
            return true
        case .unavailable(.assetDownloadRequired), .unavailable(.assetNotReady):
            return true
        case .unavailable:
            return false
        }
    }

    public var shouldDisplayModelOption: Bool {
        switch self {
        case .available:
            return true
        case .unavailable(.sdkUnavailable), .unavailable(.operatingSystemUnavailable):
            return false
        case .unavailable:
            return true
        }
    }

    public var displayMessage: String {
        switch self {
        case .available:
            return "Available"
        case .unavailable(let reason):
            return reason.displayMessage
        }
    }
}

public struct SpeechModelCapabilities: Codable, Hashable, Sendable {
    public var supportsFileTranscription: Bool
    public var supportsLiveTranscription: Bool
    public var supportsDictationPreset: Bool
    public var supportsTranslation: Bool
    public var supportsWordTimestamps: Bool
    public var supportsLanguageDetection: Bool
    public var supportsDiarization: Bool
    public var supportsCoreMLAcceleration: Bool
    public var supportedLanguages: [String]

    public init(
        supportsFileTranscription: Bool = false,
        supportsLiveTranscription: Bool = false,
        supportsDictationPreset: Bool = false,
        supportsTranslation: Bool = false,
        supportsWordTimestamps: Bool = false,
        supportsLanguageDetection: Bool = false,
        supportsDiarization: Bool = false,
        supportsCoreMLAcceleration: Bool = false,
        supportedLanguages: [String] = []
    ) {
        self.supportsFileTranscription = supportsFileTranscription
        self.supportsLiveTranscription = supportsLiveTranscription
        self.supportsDictationPreset = supportsDictationPreset
        self.supportsTranslation = supportsTranslation
        self.supportsWordTimestamps = supportsWordTimestamps
        self.supportsLanguageDetection = supportsLanguageDetection
        self.supportsDiarization = supportsDiarization
        self.supportsCoreMLAcceleration = supportsCoreMLAcceleration
        self.supportedLanguages = supportedLanguages
    }

    public static let whisperCppDefault = SpeechModelCapabilities(
        supportsFileTranscription: true,
        supportsLiveTranscription: true,
        supportsDictationPreset: true,
        supportsTranslation: true,
        supportsWordTimestamps: true,
        supportsLanguageDetection: true,
        supportsDiarization: false,
        supportsCoreMLAcceleration: true,
        supportedLanguages: []
    )

    public static let appleSpeechDefault = SpeechModelCapabilities(
        supportsFileTranscription: true,
        supportsLiveTranscription: true,
        supportsDictationPreset: true,
        supportsTranslation: false,
        supportsWordTimestamps: true,
        supportsLanguageDetection: false,
        supportsDiarization: false,
        supportsCoreMLAcceleration: false,
        supportedLanguages: []
    )

    public static let fluidAudioParakeetTDTv3Default = SpeechModelCapabilities(
        supportsFileTranscription: true,
        supportsLiveTranscription: true,
        supportsDictationPreset: true,
        supportsTranslation: false,
        supportsWordTimestamps: true,
        supportsLanguageDetection: true,
        supportsDiarization: false,
        supportsCoreMLAcceleration: true,
        supportedLanguages: [
            "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de",
            "el", "hu", "it", "lv", "lt", "mt", "pl", "pt", "ro", "ru",
            "sk", "sl", "es", "sv", "uk"
        ]
    )

    public static let fluidAudioParakeetTDTv2Default = SpeechModelCapabilities(
        supportsFileTranscription: true,
        supportsLiveTranscription: true,
        supportsDictationPreset: true,
        supportsTranslation: false,
        supportsWordTimestamps: true,
        supportsLanguageDetection: false,
        supportsDiarization: false,
        supportsCoreMLAcceleration: true,
        supportedLanguages: ["en"]
    )

    public static let fluidAudioParakeetEOUDefault = SpeechModelCapabilities(
        supportsFileTranscription: true,
        supportsLiveTranscription: true,
        supportsDictationPreset: true,
        supportsTranslation: false,
        supportsWordTimestamps: false,
        supportsLanguageDetection: false,
        supportsDiarization: false,
        supportsCoreMLAcceleration: true,
        supportedLanguages: ["en"]
    )

    public static let fluidAudioNemotronUnifiedDefault = SpeechModelCapabilities(
        supportsFileTranscription: true,
        supportsLiveTranscription: true,
        supportsDictationPreset: true,
        supportsTranslation: false,
        supportsWordTimestamps: true,
        supportsLanguageDetection: true,
        supportsDiarization: false,
        supportsCoreMLAcceleration: true,
        supportedLanguages: [
            "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de",
            "el", "hu", "it", "lv", "lt", "mt", "pl", "pt", "ro", "ru",
            "sk", "sl", "es", "sv", "uk"
        ]
    )

    public static let fluidAudioSenseVoiceDefault = SpeechModelCapabilities(
        supportsFileTranscription: true,
        supportsLiveTranscription: true,
        supportsDictationPreset: true,
        supportsTranslation: false,
        supportsWordTimestamps: false,
        supportsLanguageDetection: true,
        supportsDiarization: false,
        supportsCoreMLAcceleration: true,
        supportedLanguages: ["zh", "en", "yue", "ja", "ko"]
    )

    public static let fluidAudioCohereTranscribe2Default = SpeechModelCapabilities(
        supportsFileTranscription: true,
        supportsLiveTranscription: true,
        supportsDictationPreset: true,
        supportsTranslation: false,
        supportsWordTimestamps: false,
        supportsLanguageDetection: true,
        supportsDiarization: false,
        supportsCoreMLAcceleration: true,
        supportedLanguages: [
            "en", "fr", "de", "es", "it", "pt", "nl", "pl",
            "el", "ar", "ja", "zh", "vi", "ko"
        ]
    )

    public static let fluidAudioNemotronTranscribeLiteDefault = SpeechModelCapabilities(
        supportsFileTranscription: true,
        supportsLiveTranscription: true,
        supportsDictationPreset: true,
        supportsTranslation: false,
        supportsWordTimestamps: true,
        supportsLanguageDetection: true,
        supportsDiarization: false,
        supportsCoreMLAcceleration: true,
        supportedLanguages: []
    )
}

public struct FluidAudioASRModelDescriptor: Identifiable, Hashable, Sendable {
    public var id: FluidAudioASRModelID
    public var displayName: String
    public var subtitle: String
    public var systemImageName: String
    public var approximateSizeBytes: Int64
    public var capabilities: SpeechModelCapabilities

    public var selection: SpeechModelSelection {
        .fluidAudio(id)
    }

    public init(
        id: FluidAudioASRModelID,
        displayName: String,
        subtitle: String,
        systemImageName: String,
        approximateSizeBytes: Int64,
        capabilities: SpeechModelCapabilities
    ) {
        self.id = id
        self.displayName = displayName
        self.subtitle = subtitle
        self.systemImageName = systemImageName
        self.approximateSizeBytes = approximateSizeBytes
        self.capabilities = capabilities
    }

    public func option(availability: SpeechProviderAvailability) -> SpeechSystemModelOption {
        SpeechSystemModelOption(
            selection: selection,
            displayName: displayName,
            subtitle: subtitle,
            systemImageName: systemImageName,
            capabilities: capabilities,
            availability: availability
        )
    }
}

public enum FluidAudioASRModelCatalog {
    public static let parakeetTDTv3 = FluidAudioASRModelDescriptor(
        id: .parakeetTDTv3,
        displayName: "Parakeet TDT v3 (CoreML)",
        subtitle: "Apple Neural Engine, 25 European languages + English, word timestamps.",
        systemImageName: "cpu",
        approximateSizeBytes: 620_000_000,
        capabilities: .fluidAudioParakeetTDTv3Default
    )

    public static let parakeetTDTv2 = FluidAudioASRModelDescriptor(
        id: .parakeetTDTv2,
        displayName: "Parakeet TDT v2 (CoreML)",
        subtitle: "Apple Neural Engine, English-optimized, word timestamps.",
        systemImageName: "cpu",
        approximateSizeBytes: 620_000_000,
        capabilities: .fluidAudioParakeetTDTv2Default
    )

    public static let parakeetEOU = FluidAudioASRModelDescriptor(
        id: .parakeetEOU,
        displayName: "Parakeet EOU 120M (CoreML)",
        subtitle: "Native low-latency English streaming with end-of-utterance detection.",
        systemImageName: "bolt.horizontal.circle",
        approximateSizeBytes: 250_000_000,
        capabilities: .fluidAudioParakeetEOUDefault
    )

    public static let nemotronUnified = FluidAudioASRModelDescriptor(
        id: .nemotronUnified,
        displayName: "Nemotron Unified 0.6B (CoreML)",
        subtitle: "Apple Neural Engine FastConformer-RNNT, 25 European languages, word timestamps.",
        systemImageName: "cpu.fill",
        approximateSizeBytes: 620_000_000,
        capabilities: .fluidAudioNemotronUnifiedDefault
    )

    public static let nemotronTranscribeLite = FluidAudioASRModelDescriptor(
        id: .nemotronTranscribeLite,
        displayName: "Nemotron 3.5 Transcribe Lite (CoreML)",
        subtitle: "Fast 40 ms CTC word timestamps without the LLM (macOS 15+ / iOS 18+).",
        systemImageName: "bolt.fill",
        approximateSizeBytes: 1_300_000_000,
        capabilities: .fluidAudioNemotronTranscribeLiteDefault
    )

    public static let cohereTranscribe2Nano = FluidAudioASRModelDescriptor(
        id: .cohereTranscribe2Nano,
        displayName: "Cohere Transcribe 2 Nano (CoreML)",
        subtitle: "Compact 450M ANE model (INT8/FP16), 14 languages, auto language detection.",
        systemImageName: "waveform.badge.magnifyingglass",
        approximateSizeBytes: 600_000_000,
        capabilities: .fluidAudioCohereTranscribe2Default
    )

    public static let cohereTranscribe2 = FluidAudioASRModelDescriptor(
        id: .cohereTranscribe2,
        displayName: "Cohere Transcribe 2 (CoreML)",
        subtitle: "Full 2B FP16 ANE model, 14 languages, auto language detection.",
        systemImageName: "waveform.and.magnifyingglass",
        approximateSizeBytes: 4_200_000_000,
        capabilities: .fluidAudioCohereTranscribe2Default
    )

    public static let senseVoice = FluidAudioASRModelDescriptor(
        id: .senseVoice,
        displayName: "SenseVoice Small (CoreML)",
        subtitle: "Fast non-autoregressive ANE model for Mandarin, Cantonese, English, Japanese, and Korean.",
        systemImageName: "globe",
        approximateSizeBytes: 250_000_000,
        capabilities: .fluidAudioSenseVoiceDefault
    )

    public static let all: [FluidAudioASRModelDescriptor] = [
        parakeetTDTv3,
        parakeetTDTv2,
        parakeetEOU,
        cohereTranscribe2Nano,
        cohereTranscribe2,
        nemotronUnified,
        nemotronTranscribeLite,
        senseVoice
    ]

    public static func descriptor(for id: FluidAudioASRModelID) -> FluidAudioASRModelDescriptor {
        switch id {
        case .parakeetTDTv3:
            return parakeetTDTv3
        case .parakeetTDTv2:
            return parakeetTDTv2
        case .parakeetEOU:
            return parakeetEOU
        case .cohereTranscribe2Nano:
            return cohereTranscribe2Nano
        case .cohereTranscribe2:
            return cohereTranscribe2
        case .nemotronUnified:
            return nemotronUnified
        case .nemotronTranscribeLite:
            return nemotronTranscribeLite
        case .senseVoice:
            return senseVoice
        }
    }
}

public struct SpeechSystemModelOption: Identifiable, Hashable, Sendable {
    public var selection: SpeechModelSelection
    public var displayName: String
    public var subtitle: String
    public var systemImageName: String
    public var capabilities: SpeechModelCapabilities
    public var availability: SpeechProviderAvailability

    public var id: String {
        selection.storageValue
    }

    public init(
        selection: SpeechModelSelection,
        displayName: String,
        subtitle: String,
        systemImageName: String,
        capabilities: SpeechModelCapabilities,
        availability: SpeechProviderAvailability
    ) {
        self.selection = selection
        self.displayName = displayName
        self.subtitle = subtitle
        self.systemImageName = systemImageName
        self.capabilities = capabilities
        self.availability = availability
    }
}

public struct SpeechBackendDescriptor: Codable, Hashable, Sendable {
    public var kind: SpeechProviderKind
    public var displayName: String
    public var version: String?
    public var selection: SpeechModelSelection?

    public init(
        kind: SpeechProviderKind,
        displayName: String,
        version: String? = nil,
        selection: SpeechModelSelection? = nil
    ) {
        self.kind = kind
        self.displayName = displayName
        self.version = version
        self.selection = selection
    }
}
