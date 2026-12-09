import CarbocationAppleSpeechRuntime
import CarbocationFluidAudioASRRuntime
import CarbocationLocalSpeech
import CarbocationWhisperBenchmarkSupport
import Foundation

enum FluidAudioBenchmarkModelAlias {
    static let aliases: [(alias: String, model: FluidAudioASRModelID)] = [
        ("parakeet-tdt-v3", .parakeetTDTv3),
        ("parakeet-tdt-v2", .parakeetTDTv2),
        ("parakeet-eou", .parakeetEOU),
        ("cohere-2-nano", .cohereTranscribe2Nano),
        ("cohere-2", .cohereTranscribe2),
        ("nemotron-unified", .nemotronUnified),
        ("nemotron-lite", .nemotronTranscribeLite),
        ("sense-voice", .senseVoice)
    ]

    static func resolve(_ raw: String) -> FluidAudioASRModelID? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if let exact = FluidAudioASRModelID(rawValue: normalized) {
            return exact
        }
        if let matched = aliases.first(where: { $0.alias == normalized }) {
            return matched.model
        }
        switch normalized {
        case "cohere-transcribe-2-nano", "cohere2nano", "cohere-nano":
            return .cohereTranscribe2Nano
        case "cohere-transcribe-2", "cohere2", "cohere":
            return .cohereTranscribe2
        case "nemotron-3.5-transcribe-lite", "nemotron-transcribe-lite":
            return .nemotronTranscribeLite
        case "nemotron-unified-0.6b":
            return .nemotronUnified
        case "sensevoice", "sensevoicesmall":
            return .senseVoice
        default:
            return nil
        }
    }

    static var formattedList: String {
        aliases.map { alias, model in
            let descriptor = FluidAudioASRModelCatalog.descriptor(for: model)
            return "  \(alias.padding(toLength: 18, withPad: " ", startingAt: 0)) \(descriptor.displayName) (\(model.rawValue))"
        }.joined(separator: "\n")
    }
}

enum MultiBackendBenchmarkRunner {
    static func runFluidAudio(
        model: FluidAudioASRModelID,
        modelsRootPath: String?,
        fixture: KnownSpeechFixture,
        iterations: Int,
        warmups: Int
    ) async throws -> WhisperBenchmarkReport {
        let effectiveIterations = max(1, iterations)
        let effectiveWarmups = max(0, warmups)
        let (preparedAudio, audioPreparationSeconds) = try await measure {
            try await AudioResampler16kMono().prepareFile(at: fixture.audioURL)
        }

        let modelsRoot = modelsRootPath.map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
        }
        let config = FluidAudioASRConfiguration(modelsDirectory: modelsRoot)
        let descriptor = FluidAudioASRModelCatalog.descriptor(for: model)
        let engine = FluidAudioASREngine(configuration: config)

        let (_, loadSeconds) = try await measure {
            try await engine.load(model: model, configuration: config, installIfNeeded: true)
        }

        let options = TranscriptionOptions(
            language: fixture.language.isEmpty ? nil : fixture.language,
            timestampMode: descriptor.capabilities.supportsWordTimestamps ? .words : .segments,
            suppressBlankAudio: false,
            temperature: 0
        )

        let (firstTranscript, firstTranscriptionSeconds) = try await measure {
            try await engine.transcribe(audio: preparedAudio, options: options)
        }

        var warmupTimes: [Double] = []
        for _ in 0..<effectiveWarmups {
            let (_, seconds) = try await measure {
                try await engine.transcribe(audio: preparedAudio, options: options)
            }
            warmupTimes.append(seconds)
        }

        var warmTimes: [Double] = []
        for _ in 0..<effectiveIterations {
            let (_, seconds) = try await measure {
                try await engine.transcribe(audio: preparedAudio, options: options)
            }
            warmTimes.append(seconds)
        }
        await engine.unload()

        return makeReport(
            backendStatus: "fluid-audio",
            backendDescription: "FluidAudio CoreML (\(model.rawValue))",
            displayName: descriptor.displayName,
            variant: model.rawValue,
            modelsRootPath: modelsRoot?.path ?? "FluidAudio default cache",
            coreMLActive: descriptor.capabilities.supportsCoreMLAcceleration,
            iterations: effectiveIterations,
            warmups: effectiveWarmups,
            fixture: fixture,
            audioDuration: preparedAudio.duration,
            audioPreparationSeconds: audioPreparationSeconds,
            loadSeconds: loadSeconds,
            firstTranscriptionSeconds: firstTranscriptionSeconds,
            warmupTimes: warmupTimes,
            warmTimes: warmTimes,
            firstTranscript: firstTranscript
        )
    }

    static func runAppleSpeech(
        fixture: KnownSpeechFixture,
        iterations: Int,
        warmups: Int
    ) async throws -> WhisperBenchmarkReport {
        let effectiveIterations = max(1, iterations)
        let effectiveWarmups = max(0, warmups)
        let (preparedAudio, audioPreparationSeconds) = try await measure {
            try await AudioResampler16kMono().prepareFile(at: fixture.audioURL)
        }

        let engine = AppleSpeechEngine()
        let locale = Locale(identifier: fixture.language.isEmpty ? Locale.current.identifier : fixture.language)
        let (_, loadSeconds) = try await measure {
            try await engine.prepare(locale: locale, installAssetsIfNeeded: true)
        }

        let options = TranscriptionOptions(
            language: fixture.language.isEmpty ? nil : fixture.language,
            timestampMode: .words,
            suppressBlankAudio: false,
            temperature: 0
        )

        let (firstTranscript, firstTranscriptionSeconds) = try await measure {
            try await engine.transcribe(file: fixture.audioURL, options: options)
        }

        var warmupTimes: [Double] = []
        for _ in 0..<effectiveWarmups {
            let (_, seconds) = try await measure {
                try await engine.transcribe(file: fixture.audioURL, options: options)
            }
            warmupTimes.append(seconds)
        }

        var warmTimes: [Double] = []
        for _ in 0..<effectiveIterations {
            let (_, seconds) = try await measure {
                try await engine.transcribe(file: fixture.audioURL, options: options)
            }
            warmTimes.append(seconds)
        }

        return makeReport(
            backendStatus: "apple-speech",
            backendDescription: "Apple Speech (on-device SpeechAnalyzer)",
            displayName: AppleSpeechEngine.displayName,
            variant: locale.identifier,
            modelsRootPath: "System Speech Assets",
            coreMLActive: true,
            iterations: effectiveIterations,
            warmups: effectiveWarmups,
            fixture: fixture,
            audioDuration: preparedAudio.duration,
            audioPreparationSeconds: audioPreparationSeconds,
            loadSeconds: loadSeconds,
            firstTranscriptionSeconds: firstTranscriptionSeconds,
            warmupTimes: warmupTimes,
            warmTimes: warmTimes,
            firstTranscript: firstTranscript
        )
    }

    private static func makeReport(
        backendStatus: String,
        backendDescription: String,
        displayName: String,
        variant: String,
        modelsRootPath: String,
        coreMLActive: Bool,
        iterations: Int,
        warmups: Int,
        fixture: KnownSpeechFixture,
        audioDuration: Double,
        audioPreparationSeconds: Double,
        loadSeconds: Double,
        firstTranscriptionSeconds: Double,
        warmupTimes: [Double],
        warmTimes: [Double],
        firstTranscript: Transcript
    ) -> WhisperBenchmarkReport {
        let hypothesis = firstTranscript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let werReport: WhisperWERReport? = fixture.referenceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : WhisperWERCalculator.report(referenceText: fixture.referenceText, hypothesisText: hypothesis)
        let medianWarm = WhisperBenchmarkRunner.median(warmTimes)
        let bestWarm = WhisperBenchmarkRunner.best(warmTimes)

        return WhisperBenchmarkReport(
            configuration: WhisperBenchmarkConfigurationSummary(
                explicitModelPath: nil,
                libraryRootPath: modelsRootPath,
                variant: variant,
                iterations: iterations,
                warmups: warmups,
                threadCount: nil,
                useMetal: true,
                useCoreML: coreMLActive,
                suppressNativeLogs: true
            ),
            runtime: WhisperBenchmarkRuntimeSummary(
                backendStatus: backendStatus,
                backendStatusDescription: backendDescription,
                systemInfo: ProcessInfo.processInfo.operatingSystemVersionString,
                coreMLCompiledIn: true,
                coreMLRequested: coreMLActive,
                modelDeclaresCoreMLEncoder: coreMLActive,
                expectedCoreMLEncoderPath: nil,
                expectedCoreMLEncoderExists: coreMLActive,
                expectedCoreMLActive: coreMLActive
            ),
            model: WhisperBenchmarkModelSummary(
                id: UUID(),
                displayName: displayName,
                variant: variant,
                primaryWeightsPath: modelsRootPath,
                libraryRootPath: modelsRootPath,
                assetRoles: [backendStatus]
            ),
            fixture: WhisperBenchmarkFixtureSummary(
                name: fixture.name,
                audioPath: fixture.audioURL.path,
                language: fixture.language,
                durationSeconds: audioDuration,
                referenceWordCount: werReport?.referenceWordCount ?? 0
            ),
            timings: WhisperBenchmarkTimingSummary(
                audioPreparationSeconds: audioPreparationSeconds,
                loadSeconds: loadSeconds,
                contextInitSeconds: loadSeconds,
                firstTranscriptionSeconds: firstTranscriptionSeconds,
                warmupTranscriptionSeconds: warmupTimes,
                warmTranscriptionSeconds: warmTimes,
                medianWarmTranscriptionSeconds: medianWarm,
                bestWarmTranscriptionSeconds: bestWarm,
                medianWarmRealTimeFactor: medianWarm > 0 ? audioDuration / medianWarm : 0,
                bestWarmRealTimeFactor: bestWarm > 0 ? audioDuration / bestWarm : 0
            ),
            wer: werReport.map {
                WhisperBenchmarkWERSummary(
                    substitutions: $0.substitutions,
                    deletions: $0.deletions,
                    insertions: $0.insertions,
                    referenceWordCount: $0.referenceWordCount,
                    hypothesisWordCount: $0.hypothesisWordCount,
                    wordErrorRate: $0.wordErrorRate,
                    summaryText: $0.summaryText
                )
            },
            transcriptExcerpt: excerpt(hypothesis)
        )
    }

    private static func measure<T>(_ operation: () async throws -> T) async throws -> (T, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let value = try await operation()
        let end = DispatchTime.now().uptimeNanoseconds
        return (value, Double(end - start) / 1_000_000_000)
    }

    private static func excerpt(_ text: String, limit: Int = 240) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > limit else { return singleLine }
        return "\(singleLine.prefix(limit))..."
    }
}
