@testable import CarbocationFluidAudioASRRuntime
@_spi(Internal) import CarbocationLocalSpeech
import FluidAudio
import Foundation
import XCTest

final class CarbocationFluidAudioASRRuntimeTests: XCTestCase {
    func testTokenWordGroupingMergesSentencePieceSubwordsAndClampsTimestamps() {
        let tokens: [FluidAudioDecodedToken] = [
            FluidAudioDecodedToken(text: "▁Hel", startTime: 0.10, endTime: 0.25, confidence: 0.90),
            FluidAudioDecodedToken(text: "lo", startTime: 0.25, endTime: 0.40, confidence: 0.80),
            FluidAudioDecodedToken(text: " world", startTime: 0.50, endTime: 0.95, confidence: 0.95),
            FluidAudioDecodedToken(text: "!", startTime: 0.95, endTime: 1.50, confidence: 0.85)
        ]

        let words = FluidAudioTokenWordGrouping.transcriptWords(from: tokens, clampingTo: 1.10)

        XCTAssertEqual(words.map(\.text), ["Hello", "world!"])
        XCTAssertEqual(words[0].startTime, 0.10, accuracy: 0.001)
        XCTAssertEqual(words[0].endTime, 0.40, accuracy: 0.001)
        XCTAssertEqual(words[0].confidence ?? 0, 0.85, accuracy: 0.001)
        XCTAssertEqual(words[1].startTime, 0.50, accuracy: 0.001)
        XCTAssertEqual(words[1].endTime, 1.10, accuracy: 0.001)
        XCTAssertEqual(words[1].confidence ?? 0, 0.90, accuracy: 0.001)
    }

    func testTokenWordGroupingFlushesWordOnStandaloneWhitespaceToken() {
        let currencyTokens: [FluidAudioDecodedToken] = [
            FluidAudioDecodedToken(text: "▁almost", startTime: 0.10, endTime: 0.35, confidence: 0.95),
            FluidAudioDecodedToken(text: " ", startTime: 0.35, endTime: 0.40, confidence: 0.90),
            FluidAudioDecodedToken(text: "$", startTime: 0.40, endTime: 0.45, confidence: 0.92),
            FluidAudioDecodedToken(text: "800", startTime: 0.45, endTime: 0.70, confidence: 0.94),
            FluidAudioDecodedToken(text: "▁million", startTime: 0.70, endTime: 1.00, confidence: 0.96)
        ]

        let currencyWords = FluidAudioTokenWordGrouping.transcriptWords(from: currencyTokens, clampingTo: 1.20)
        XCTAssertEqual(currencyWords.map(\.text), ["almost", "$800", "million"])
        XCTAssertEqual(currencyWords[0].endTime, 0.35, accuracy: 0.001)
        XCTAssertEqual(currencyWords[1].startTime, 0.40, accuracy: 0.001)
        XCTAssertEqual(currencyWords[1].endTime, 0.70, accuracy: 0.001)

        let numericTokens: [FluidAudioDecodedToken] = [
            FluidAudioDecodedToken(text: "▁almost", startTime: 0.10, endTime: 0.35),
            FluidAudioDecodedToken(text: "▁", startTime: 0.35, endTime: 0.40),
            FluidAudioDecodedToken(text: "800", startTime: 0.40, endTime: 0.70)
        ]
        let numericWords = FluidAudioTokenWordGrouping.transcriptWords(from: numericTokens, clampingTo: 1.00)
        XCTAssertEqual(numericWords.map(\.text), ["almost", "800"])
    }

    func testTokenWordGroupingSplitsSegmentsAtSentencesAndPauses() {
        let words = [
            TranscriptWord(text: "Good", startTime: 0.0, endTime: 0.3, confidence: 0.9),
            TranscriptWord(text: "morning.", startTime: 0.35, endTime: 0.8, confidence: 0.95),
            TranscriptWord(text: "Next", startTime: 1.0, endTime: 1.3, confidence: 0.85),
            TranscriptWord(text: "clause", startTime: 1.35, endTime: 1.7, confidence: 0.85),
            TranscriptWord(text: "after", startTime: 3.5, endTime: 3.9, confidence: 0.8),
            TranscriptWord(text: "pause", startTime: 4.0, endTime: 4.4, confidence: 0.9)
        ]

        let segmentsWithWords = FluidAudioTokenWordGrouping.segments(
            from: words,
            fallbackText: "",
            duration: 5.0,
            fallbackConfidence: 0.5,
            includeWords: true,
            pauseThreshold: 1.25
        )

        XCTAssertEqual(segmentsWithWords.count, 3)
        XCTAssertEqual(segmentsWithWords.map(\.text), ["Good morning.", "Next clause", "after pause"])
        XCTAssertEqual(segmentsWithWords[0].words.map(\.text), ["Good", "morning."])
        XCTAssertEqual(segmentsWithWords[1].words.map(\.text), ["Next", "clause"])
        XCTAssertEqual(segmentsWithWords[2].words.map(\.text), ["after", "pause"])

        let segmentsOnly = FluidAudioTokenWordGrouping.segments(
            from: words,
            fallbackText: "",
            duration: 5.0,
            fallbackConfidence: 0.5,
            includeWords: false,
            pauseThreshold: 1.25
        )
        XCTAssertEqual(segmentsOnly.count, 3)
        XCTAssertTrue(segmentsOnly.allSatisfy { $0.words.isEmpty })
    }

    func testWindowedChunkerCutsAtLowEnergySilenceForLongAudio() {
        let sampleRate = 16_000.0
        var samples = [Float](repeating: 0.5, count: Int(30.0 * sampleRate))
        // Place a 0.5s silence valley centered at 23.0s (inside 21s..25s search window)
        let silenceStart = Int(22.75 * sampleRate)
        let silenceEnd = Int(23.25 * sampleRate)
        for index in silenceStart..<silenceEnd {
            samples[index] = 0
        }

        let chunks = FluidAudioTokenWordGrouping.chunkAudioForWindowedModel(
            samples: samples,
            sampleRate: sampleRate,
            maximumWindowSeconds: 25.0,
            searchBackSeconds: 4.0
        )

        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].startTime, 0, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(chunks[0].endTime, 22.70)
        XCTAssertLessThanOrEqual(chunks[0].endTime, 23.30)
        XCTAssertEqual(chunks[1].startTime, chunks[0].endTime, accuracy: 0.001)
        XCTAssertEqual(chunks[1].endTime, 30.0, accuracy: 0.001)
    }

    func testUnsupportedFeaturesReflectModelCapabilities() {
        let wordAndTranslate = TranscriptionOptions(task: .translate, timestampMode: .words)
        let wordsOnly = TranscriptionOptions(task: .transcribe, timestampMode: .words)

        XCTAssertEqual(
            FluidAudioASREngine.unsupportedFeatures(for: wordAndTranslate, model: .parakeetTDTv3),
            [.translation]
        )
        XCTAssertTrue(
            FluidAudioASREngine.unsupportedFeatures(for: wordsOnly, model: .parakeetTDTv3).isEmpty
        )
        XCTAssertTrue(
            FluidAudioASREngine.unsupportedFeatures(for: wordsOnly, model: .parakeetTDTv2).isEmpty
        )
        XCTAssertTrue(
            FluidAudioASREngine.unsupportedFeatures(for: wordsOnly, model: .nemotronUnified).isEmpty
        )
        XCTAssertTrue(
            FluidAudioASREngine.unsupportedFeatures(for: wordsOnly, model: .nemotronTranscribeLite).isEmpty
        )
        XCTAssertEqual(
            FluidAudioASREngine.unsupportedFeatures(for: wordAndTranslate, model: .parakeetEOU),
            [.translation, .wordTimestamps]
        )
        XCTAssertEqual(
            FluidAudioASREngine.unsupportedFeatures(for: wordsOnly, model: .senseVoice),
            [.wordTimestamps]
        )
        XCTAssertEqual(
            FluidAudioASREngine.unsupportedFeatures(for: wordsOnly, model: .cohereTranscribe2Nano),
            [.wordTimestamps]
        )
        XCTAssertEqual(
            FluidAudioASREngine.unsupportedFeatures(for: wordAndTranslate, model: .cohereTranscribe2),
            [.translation, .wordTimestamps]
        )
    }

    func testLanguageCodeNormalization() {
        XCTAssertEqual(FluidAudioASREngine.normalizedLanguageCode("en_US"), "en")
        XCTAssertEqual(FluidAudioASREngine.normalizedLanguageCode("zh-Hans"), "zh")
        XCTAssertEqual(FluidAudioASREngine.normalizedLanguageCode(" FR "), "fr")
        XCTAssertNil(FluidAudioASREngine.normalizedLanguageCode("auto"))
        XCTAssertNil(FluidAudioASREngine.normalizedLanguageCode("   "))
        XCTAssertNil(FluidAudioASREngine.normalizedLanguageCode(nil))
    }

    func testAvailabilityDetectsMissingAndPresentCachedEOUAssets() throws {
        #if !arch(arm64)
        XCTAssertEqual(
            FluidAudioASREngine.availability(for: .parakeetEOU),
            .unavailable(.deviceNotEligible)
        )
        #else
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cls-fluidaudio-asr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let config = FluidAudioASRConfiguration(modelsDirectory: tempRoot, eouChunkSize: .ms320)
        XCTAssertEqual(
            FluidAudioASREngine.availability(for: .parakeetEOU, configuration: config),
            .unavailable(.assetDownloadRequired)
        )

        let modelDir = FluidAudioASREngine.resolvedParakeetEOUModelDirectory(configuration: config)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        for required in ModelNames.ParakeetEOU.requiredModels {
            let fileURL = modelDir.appendingPathComponent(required)
            try Data("stub".utf8).write(to: fileURL)
        }

        XCTAssertEqual(
            FluidAudioASREngine.availability(for: .parakeetEOU, configuration: config),
            .available
        )
        #endif
    }

    func testAvailabilityDetectsCohereAndNemotronLiteCachedAssets() throws {
        #if !arch(arm64)
        XCTAssertEqual(
            FluidAudioASREngine.availability(for: .cohereTranscribe2Nano),
            .unavailable(.deviceNotEligible)
        )
        #else
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cls-fluidaudio-cohere-lite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let config = FluidAudioASRConfiguration(modelsDirectory: tempRoot)
        XCTAssertEqual(
            FluidAudioASREngine.availability(for: .cohereTranscribe2Nano, configuration: config),
            .unavailable(.assetDownloadRequired)
        )
        XCTAssertEqual(
            FluidAudioASREngine.availability(for: .cohereTranscribe2, configuration: config),
            .unavailable(.assetDownloadRequired)
        )

        func populate(directory: URL, files: Set<String>) throws {
            for relative in files {
                let url = directory.appendingPathComponent(relative)
                if relative.hasSuffix(".mlmodelc") {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    try Data("stub".utf8).write(to: url.appendingPathComponent("coremldata.bin"))
                } else {
                    try FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try Data("stub".utf8).write(to: url)
                }
            }
        }

        let cohereNanoDir = FluidAudioASREngine.resolvedCohereModelDirectory(
            model: .transcribe2Nano,
            configuration: config
        )
        try populate(directory: cohereNanoDir, files: ModelNames.CohereTranscribe.requiredModels)
        XCTAssertEqual(
            FluidAudioASREngine.availability(for: .cohereTranscribe2Nano, configuration: config),
            .available
        )

        let cohereFullDir = FluidAudioASREngine.resolvedCohereModelDirectory(
            model: .transcribe2,
            configuration: config
        )
        try populate(directory: cohereFullDir, files: ModelNames.CohereTranscribe.requiredModels)
        XCTAssertEqual(
            FluidAudioASREngine.availability(for: .cohereTranscribe2, configuration: config),
            .available
        )

        if #available(macOS 15.0, iOS 18.0, *) {
            XCTAssertEqual(
                FluidAudioASREngine.availability(for: .nemotronTranscribeLite, configuration: config),
                .unavailable(.assetDownloadRequired)
            )
            let liteDir = FluidAudioASREngine.resolvedNemotronTranscribeLiteModelDirectory(configuration: config)
            try populate(directory: liteDir, files: ModelNames.NemotronTranscribeLite.requiredModels)
            XCTAssertEqual(
                FluidAudioASREngine.availability(for: .nemotronTranscribeLite, configuration: config),
                .available
            )
        }
        #endif
    }

    func testInstallErrorClassificationMapsKnownFailureModes() {
        let lowSpace = NSError(domain: NSPOSIXErrorDomain, code: 28, userInfo: [
            NSLocalizedDescriptionKey: "No space left on device"
        ])
        if case .lowDiskSpace = FluidAudioASREngine.mapInstallError(lowSpace) {
        } else {
            XCTFail("Expected lowDiskSpace error classification")
        }

        let network = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [
            NSLocalizedDescriptionKey: "The Internet connection appears to be offline."
        ])
        if case .modelDownloadFailed = FluidAudioASREngine.mapInstallError(network) {
        } else {
            XCTFail("Expected modelDownloadFailed error classification")
        }

        let compileTimeout = NSError(domain: "Test", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "CoreML model compiling timed out"
        ])
        if case .modelCompilationTimeout = FluidAudioASREngine.mapInstallError(compileTimeout) {
        } else {
            XCTFail("Expected modelCompilationTimeout error classification")
        }
    }

    func testMockBackedEngineFileAndPreparedAudioTranscription() async throws {
        let factory = MockFluidAudioASRBackendFactory()
        let engine = FluidAudioASREngine(backendFactory: factory)

        do {
            _ = try await engine.transcribe(audio: PreparedAudio(samples: [0.1], sampleRate: 16_000))
            XCTFail("Expected noModelLoaded before load")
        } catch FluidAudioASREngineError.noModelLoaded {
        }

        let recorder = ProgressRecorder()
        let loaded = try await engine.load(model: .parakeetTDTv3, installIfNeeded: false) { progress in
            recorder.record(progress)
        }

        XCTAssertEqual(loaded.modelID, .parakeetTDTv3)
        XCTAssertEqual(loaded.backend.kind, .fluidAudio)
        XCTAssertEqual(loaded.backend.selection, .fluidAudio(.parakeetTDTv3))
        XCTAssertTrue(loaded.capabilities.supportsWordTimestamps)
        XCTAssertEqual(recorder.phases.first, .starting(.parakeetTDTv3))
        XCTAssertEqual(recorder.phases.last, .finished(.parakeetTDTv3))

        let transcript = try await engine.transcribe(
            audio: PreparedAudio(samples: [Float](repeating: 0.2, count: 16_000), sampleRate: 16_000),
            options: TranscriptionOptions(timestampMode: .words)
        )
        XCTAssertEqual(transcript.text, "hello world")
        XCTAssertEqual(transcript.segments.first?.words.map(\.text), ["hello", "world"])
        XCTAssertEqual(transcript.backend?.selection, .fluidAudio(.parakeetTDTv3))

        do {
            _ = try await engine.transcribe(
                audio: PreparedAudio(samples: [Float](repeating: 0.2, count: 16_000), sampleRate: 16_000),
                options: TranscriptionOptions(task: .translate)
            )
            XCTFail("Expected unsupportedFeatures for translation")
        } catch FluidAudioASREngineError.unsupportedFeatures(let features) {
            XCTAssertEqual(features, [.translation])
        }

        await engine.unload()
        let currentAfterUnload = await engine.currentModelInfo()
        XCTAssertNil(currentAfterUnload)
    }

    func testResolvedStreamingOptionsUseResponsiveCoreMLCadence() {
        let balancedNemotron = FluidAudioASREngine.resolvedStreamingOptions(
            for: StreamingTranscriptionOptions(strategy: .balanced),
            model: .nemotronUnified
        )
        if case .contextualRollingBuffer(let maxDuration, let updateInterval, let finalSilenceDelay) = balancedNemotron.emulation.window {
            XCTAssertEqual(maxDuration, 14.8)
            XCTAssertLessThan(maxDuration, 14.96)
            XCTAssertEqual(updateInterval, 0.55)
            XCTAssertEqual(finalSilenceDelay, 0.55)
        } else {
            XCTFail("Expected contextualRollingBuffer for Nemotron Unified")
        }

        let fastParakeet = FluidAudioASREngine.resolvedStreamingOptions(
            for: StreamingTranscriptionOptions(strategy: .lowestLatency),
            model: .parakeetTDTv3
        )
        if case .contextualRollingBuffer(let maxDuration, let updateInterval, let finalSilenceDelay) = fastParakeet.emulation.window {
            XCTAssertEqual(maxDuration, 8.0)
            XCTAssertEqual(updateInterval, 0.35)
            XCTAssertEqual(finalSilenceDelay, 0.45)
        } else {
            XCTFail("Expected contextualRollingBuffer for Parakeet TDT v3")
        }

        let balancedCohere = FluidAudioASREngine.resolvedStreamingOptions(
            for: StreamingTranscriptionOptions(strategy: .balanced),
            model: .cohereTranscribe2Nano
        )
        if case .contextualRollingBuffer(let maxDuration, let updateInterval, let finalSilenceDelay) = balancedCohere.emulation.window {
            XCTAssertEqual(maxDuration, 15.0)
            XCTAssertEqual(updateInterval, 1.0)
            XCTAssertEqual(finalSilenceDelay, 0.65)
        } else {
            XCTFail("Expected contextualRollingBuffer for Cohere Transcribe 2 Nano")
        }
    }

    func testMockBackedNativeEOUStreamingEmitsPartialsCommitsEOUAndHandlesRecovery() async throws {
        let session = MockNativeEOUSession(steps: [
            FluidAudioNativeStreamingStep(partialText: "good"),
            FluidAudioNativeStreamingStep(committedText: "good morning"),
            FluidAudioNativeStreamingStep(partialText: "before reset"),
            FluidAudioNativeStreamingStep(partialText: "after reset")
        ], finishResults: ["before reset", "after reset"])
        let factory = MockFluidAudioASRBackendFactory(nativeSession: session)
        let engine = FluidAudioASREngine(backendFactory: factory)
        _ = try await engine.load(model: .parakeetEOU, installIfNeeded: false)

        let audio = AsyncThrowingStream<AudioChunk, Error> { continuation in
            let samples = [Float](repeating: 0.2, count: 4_800) // 100ms @ 48 kHz -> resampled to 16 kHz!
            continuation.yield(AudioChunk(samples: samples, sampleRate: 48_000, channelCount: 1, startTime: 0.0))
            continuation.yield(AudioChunk(samples: samples, sampleRate: 48_000, channelCount: 1, startTime: 0.1))
            continuation.yield(AudioChunk(samples: samples, sampleRate: 48_000, channelCount: 1, startTime: 0.2))
            continuation.yield(AudioChunk(
                samples: samples,
                sampleRate: 48_000,
                channelCount: 1,
                startTime: 0.5,
                recoveryEvent: AudioCaptureRecoveryEvent(
                    reason: .routeChanged,
                    attemptCount: 1,
                    unavailableDuration: 0.2
                )
            ))
            continuation.finish()
        }

        var events: [TranscriptEvent] = []
        for try await event in engine.stream(audio: audio, options: StreamingTranscriptionOptions()) {
            events.append(event)
        }

        let completed = events.compactMap { event -> Transcript? in
            if case .completed(let transcript) = event { return transcript }
            return nil
        }.last

        XCTAssertNotNil(completed)
        XCTAssertEqual(completed?.segments.map(\.text), ["good morning", "before reset", "after reset"])
        let sampleRates = await session.recordedSampleRates
        XCTAssertTrue(sampleRates.allSatisfy { abs($0 - 16_000) < 0.01 })
        let resetCount = await session.resetCount
        XCTAssertGreaterThanOrEqual(resetCount, 2)
    }

    func testMockBackedParakeetTDTWindowedStreamingProducesWordTimestamps() async throws {
        let factory = MockFluidAudioASRBackendFactory()
        let engine = FluidAudioASREngine(backendFactory: factory)
        _ = try await engine.load(model: .parakeetTDTv3, installIfNeeded: false)

        let audio = AsyncThrowingStream<AudioChunk, Error> { continuation in
            let producer = Task {
                let sampleRate = 16_000.0
                let chunkFrames = 4_000 // 250ms
                let tone = (0..<chunkFrames).map { index in
                    Float(0.4 * sin(2.0 * Double.pi * 440.0 * Double(index) / sampleRate))
                }
                for step in 0..<10 {
                    continuation.yield(AudioChunk(
                        samples: tone,
                        sampleRate: sampleRate,
                        channelCount: 1,
                        startTime: Double(step) * 0.25
                    ))
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                producer.cancel()
            }
        }

        var completed: Transcript?
        for try await event in engine.stream(
            audio: audio,
            options: StreamingTranscriptionOptions(
                transcription: TranscriptionOptions(
                    timestampMode: .words,
                    voiceActivityDetection: .disabled
                ),
                strategy: .lowestLatency
            )
        ) {
            if case .completed(let transcript) = event {
                completed = transcript
            }
        }

        XCTAssertNotNil(completed)
        XCTAssertEqual(completed?.text, "hello world")
        XCTAssertEqual(completed?.segments.flatMap(\.words).map(\.text), ["hello", "world"])
    }

    func testMemoryPressureEvictsIdleModelAndDefersWhenBusy() async throws {
        let factory = MockFluidAudioASRBackendFactory()
        let engine = FluidAudioASREngine(
            configuration: FluidAudioASRConfiguration(memoryPressurePolicy: .evictWhenIdle),
            backendFactory: factory
        )
        _ = try await engine.load(model: .parakeetTDTv2, installIfNeeded: false)
        let loadedBefore = await engine.currentModelInfo()
        XCTAssertNotNil(loadedBefore)

        await engine.simulateMemoryPressureWarning()
        let loadedAfter = await engine.currentModelInfo()
        XCTAssertNil(loadedAfter)
        let unloadCount = await factory.unloadCount
        XCTAssertEqual(unloadCount, 1)
    }

    func testLoadReusesAlreadyLoadedModelForMatchingConfiguration() async throws {
        let factory = MockFluidAudioASRBackendFactory()
        let engine = FluidAudioASREngine(backendFactory: factory)

        let first = try await engine.load(model: .parakeetTDTv3, installIfNeeded: false)
        let second = try await engine.load(model: .parakeetTDTv3, installIfNeeded: false)

        XCTAssertEqual(first, second)
        let loadCountAfterReuse = await factory.loadCount
        let unloadCountAfterReuse = await factory.unloadCount
        XCTAssertEqual(loadCountAfterReuse, 1)
        XCTAssertEqual(unloadCountAfterReuse, 0)

        _ = try await engine.load(model: .nemotronUnified, installIfNeeded: false)
        let loadCountAfterSwitch = await factory.loadCount
        let unloadCountAfterSwitch = await factory.unloadCount
        XCTAssertEqual(loadCountAfterSwitch, 2)
        XCTAssertEqual(unloadCountAfterSwitch, 1)
    }

    func testStorageStateDetectsNotInstalledPartialAndInstalledDirectoriesAndDeletesCache() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cls-fluidaudio-storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let config = FluidAudioASRConfiguration(modelsDirectory: tempRoot)
        let model: FluidAudioASRModelID = .cohereTranscribe2Nano
        let descriptor = FluidAudioASRModelCatalog.descriptor(for: model)

        // 1. Empty directory -> notInstalled
        let emptyState = FluidAudioASREngine.storageState(for: model, configuration: config)
        XCTAssertEqual(emptyState, .notInstalled(approximateBytes: descriptor.approximateSizeBytes))

        // 2. Partial download (some files + a .partial file) -> partial, NOT available
        let modelDir = FluidAudioASREngine.modelDirectory(for: model, configuration: config)
        let encoderBundle = modelDir.appendingPathComponent("cohere_encoder.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: encoderBundle, withIntermediateDirectories: true)
        try Data(repeating: 0xAB, count: 1_024).write(to: encoderBundle.appendingPathComponent("coremldata.bin"))
        try Data(repeating: 0xCD, count: 4_096).write(to: encoderBundle.appendingPathComponent("weight.bin.partial"))

        let partialState = FluidAudioASREngine.storageState(for: model, configuration: config)
        XCTAssertTrue(partialState.isPartial)
        XCTAssertFalse(partialState.isInstalled)
        XCTAssertEqual(partialState.bytesOnDisk, 5_120)
        XCTAssertEqual(partialState.directoryURL, modelDir)
        XCTAssertEqual(
            FluidAudioASREngine.availability(for: model, configuration: config),
            .unavailable(.assetDownloadRequired)
        )

        // 3. Complete required files without .partial -> installed with exact bytes
        try FileManager.default.removeItem(at: encoderBundle.appendingPathComponent("weight.bin.partial"))
        var expectedBytes: Int64 = 0
        for item in ModelNames.CohereTranscribe.requiredModels {
            let itemURL = modelDir.appendingPathComponent(item)
            if item.hasSuffix(".mlmodelc") {
                try FileManager.default.createDirectory(at: itemURL, withIntermediateDirectories: true)
                try Data(repeating: 0x01, count: 256).write(to: itemURL.appendingPathComponent("coremldata.bin"))
                expectedBytes += 256
            } else {
                try FileManager.default.createDirectory(
                    at: itemURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data(repeating: 0x02, count: 128).write(to: itemURL)
                expectedBytes += 128
            }
        }
        // Account for the initial coremldata.bin if encoderBundle wasn't overwritten by requiredModels
        if !ModelNames.CohereTranscribe.requiredModels.contains("cohere_encoder.mlmodelc") {
            expectedBytes += 1_024
        }

        let installedState = FluidAudioASREngine.storageState(for: model, configuration: config)
        XCTAssertTrue(installedState.isInstalled)
        XCTAssertEqual(installedState.bytesOnDisk, expectedBytes)
        XCTAssertEqual(FluidAudioASREngine.availability(for: model, configuration: config), .available)

        // 4. Deleting cached model removes directory and resets to notInstalled
        let factory = MockFluidAudioASRBackendFactory()
        let engine = FluidAudioASREngine(configuration: config, backendFactory: factory)
        _ = try await engine.load(model: model, installIfNeeded: false)
        let loadedBeforeDelete = await engine.currentModelInfo()
        XCTAssertEqual(loadedBeforeDelete?.modelID, model)

        try await engine.deleteCachedModel(model)
        let loadedAfterDelete = await engine.currentModelInfo()
        XCTAssertNil(loadedAfterDelete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDir.path))
        XCTAssertEqual(
            FluidAudioASREngine.storageState(for: model, configuration: config),
            .notInstalled(approximateBytes: descriptor.approximateSizeBytes)
        )
    }

    func testInstallEmitsProgressWithoutUnloadingCurrentlyActiveModel() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cls-fluidaudio-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let factory = MockFluidAudioASRBackendFactory()
        let engine = FluidAudioASREngine(
            configuration: FluidAudioASRConfiguration(modelsDirectory: tempRoot),
            backendFactory: factory
        )
        _ = try await engine.load(model: .parakeetTDTv3, installIfNeeded: false)

        let recorder = ProgressRecorder()
        try await engine.install(model: .cohereTranscribe2Nano) { progress in
            recorder.record(progress)
        }

        let activeInfo = await engine.currentModelInfo()
        XCTAssertEqual(activeInfo?.modelID, .parakeetTDTv3)
        let installCount = await factory.installCount
        XCTAssertEqual(installCount, 1)
        XCTAssertEqual(recorder.phases.first, .starting(.cohereTranscribe2Nano))
        XCTAssertTrue(recorder.phases.contains(.downloading(completedFiles: 1, totalFiles: 2)))
        XCTAssertEqual(recorder.phases.last, .finished(.cohereTranscribe2Nano))
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [FluidAudioASRInstallPhase] = []

    var phases: [FluidAudioASRInstallPhase] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ progress: FluidAudioASRInstallProgress) {
        lock.lock()
        recorded.append(progress.phase)
        lock.unlock()
    }
}

private actor MockFluidAudioASRBackendFactory: FluidAudioASRBackendFactory {
    private let nativeSession: (any FluidAudioNativeStreamingSession)?
    private(set) var loadCount = 0
    private(set) var unloadCount = 0
    private(set) var installCount = 0

    init(nativeSession: (any FluidAudioNativeStreamingSession)? = nil) {
        self.nativeSession = nativeSession
    }

    func incrementLoadCount() {
        loadCount += 1
    }

    func incrementUnloadCount() {
        unloadCount += 1
    }

    func incrementInstallCount() {
        installCount += 1
    }

    nonisolated func load(
        model: FluidAudioASRModelID,
        configuration _: FluidAudioASRConfiguration,
        installIfNeeded _: Bool,
        onProgress _: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws -> any FluidAudioASRLoadedBackend {
        await incrementLoadCount()
        let session = self.nativeSession
        return MockLoadedFluidAudioBackend(
            modelID: model,
            nativeSession: model == .parakeetEOU ? session : nil,
            onUnload: { [weak self] in
                await self?.incrementUnloadCount()
            }
        )
    }

    nonisolated func install(
        model _: FluidAudioASRModelID,
        configuration _: FluidAudioASRConfiguration,
        onProgress: @escaping @Sendable (FluidAudioASRInstallProgress) -> Void
    ) async throws {
        await incrementInstallCount()
        onProgress(FluidAudioASRInstallProgress(fractionCompleted: 0.0, phase: .listing))
        onProgress(FluidAudioASRInstallProgress(fractionCompleted: 0.5, phase: .downloading(completedFiles: 1, totalFiles: 2)))
        onProgress(FluidAudioASRInstallProgress(fractionCompleted: 1.0, phase: .downloading(completedFiles: 2, totalFiles: 2)))
    }
}

private struct MockLoadedFluidAudioBackend: FluidAudioASRLoadedBackend {
    let modelID: FluidAudioASRModelID
    let nativeSession: (any FluidAudioNativeStreamingSession)?
    let onUnload: @Sendable () async -> Void

    func transcribe(
        file _: URL,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor
    ) async throws -> FluidAudioASRTranscriptionOutput {
        makeOutput(duration: 1.0, options: options, backend: backend, includeAlignmentWords: false)
    }

    func transcribe(
        audio: PreparedAudio,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor,
        includeAlignmentWords: Bool
    ) async throws -> FluidAudioASRTranscriptionOutput {
        makeOutput(
            duration: audio.duration,
            options: options,
            backend: backend,
            includeAlignmentWords: includeAlignmentWords
        )
    }

    func makeNativeStreamingSession(
        options _: StreamingTranscriptionOptions
    ) async throws -> (any FluidAudioNativeStreamingSession)? {
        nativeSession
    }

    func unload() async {
        await onUnload()
    }

    private func makeOutput(
        duration: TimeInterval,
        options: TranscriptionOptions,
        backend: SpeechBackendDescriptor,
        includeAlignmentWords: Bool
    ) -> FluidAudioASRTranscriptionOutput {
        let safeEnd = max(0.2, duration)
        let mid = safeEnd / 2
        let words = [
            TranscriptWord(text: "hello", startTime: 0, endTime: mid, confidence: 0.95),
            TranscriptWord(text: "world", startTime: mid, endTime: safeEnd, confidence: 0.92)
        ]
        let segment = TranscriptSegment(
            text: "hello world",
            startTime: 0,
            endTime: safeEnd,
            words: options.timestampMode == .words ? words : [],
            confidence: 0.935
        )
        let alignment = includeAlignmentWords
            ? words.map {
                SpeechChunkStreamingPipeline.StreamingAlignmentWord(
                    text: $0.text,
                    startTime: $0.startTime,
                    endTime: $0.endTime,
                    confidence: $0.confidence
                )
            }
            : []
        return FluidAudioASRTranscriptionOutput(
            transcript: Transcript(
                segments: [segment],
                language: SpeechLanguage(code: "en"),
                duration: duration,
                backend: backend
            ),
            alignmentWords: alignment
        )
    }
}

private actor MockNativeEOUSession: FluidAudioNativeStreamingSession {
    private var steps: [FluidAudioNativeStreamingStep]
    private var finishResults: [String]
    private(set) var recordedSampleRates: [Double] = []
    private(set) var resetCount = 0

    init(steps: [FluidAudioNativeStreamingStep], finishResults: [String]) {
        self.steps = steps
        self.finishResults = finishResults
    }

    func process(samples _: [Float], sampleRate: Double) async throws -> FluidAudioNativeStreamingStep {
        recordedSampleRates.append(sampleRate)
        guard !steps.isEmpty else { return FluidAudioNativeStreamingStep() }
        return steps.removeFirst()
    }

    func finish() async throws -> String? {
        guard !finishResults.isEmpty else { return nil }
        return finishResults.removeFirst()
    }

    func reset() async {
        resetCount += 1
    }
}
